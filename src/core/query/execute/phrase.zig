//! Phrase alignment and position scratch. No IndexReader ownership or dispatch.

const deletion_codec = @import("../../storage/deletions.zig");
const scorer_api = @import("scorer.zig");
const formats = @import("../../storage/formats.zig");
const posting_codec = @import("../../storage/postings.zig");
const query_stats = @import("../statistics.zig");
const highlight_mod = @import("../../text/snippet.zig");
const offsets_mod = @import("../../storage/token_offsets.zig");
const stream_mod = @import("stream.zig");
const execution_mod = @import("../../runtime/execution.zig");
const intersection_mod = @import("intersection.zig");
const exact_positions = @import("phrase_exact.zig");
const sloppy_positions = @import("phrase_slop.zig");
const norm_table_mod = @import("../score/norm_table.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Scorer = struct {
    /// Original query order owns both the posting cursor and its semantic
    /// position. Exact intersections follow a separate immutable cost chain;
    /// document alignment, slop, and capture retain the original order.
    pub const Term = struct {
        postings: posting_codec.PostingsIterator,
        text: []const u8,
        position: u32,
        position_next: ?u8 = null,
    };
    pub fn handle(self: *Scorer, comptime scoring: bool, pure_score: bool) scorer_api.Scorer {
        return scorer_api.Scorer.initNative(self, .generic, .{
            .nextFn = next,
            .advanceFn = advance,
            .docFn = doc,
            .scoreFn = if (scoring) score else scorer_api.zeroScore,
            .streamFn = if (scoring and pure_score) stream else null,
            .pure_score = pure_score,
        });
    }

    pub fn stream(context: *anyopaque, consumer: *stream_mod.Consumer) anyerror!void {
        const self: *Scorer = @ptrCast(@alignCast(context));
        var docs_buf: [stream_mod.capacity]u32 = undefined;
        var scores_buf: [stream_mod.capacity]f32 = undefined;
        var scope = execution_mod.borrowCurrent();
        var pending_seek: ?u32 = null;
        while (true) {
            var count: usize = 0;
            while (count < stream_mod.capacity) {
                const moved = if (pending_seek) |target| blk_s: {
                    pending_seek = null;
                    if (!try self.terms[self.lead].postings.advanceInScope(target, &scope)) {
                        self.cur_doc = std.math.maxInt(u32);
                        break :blk_s false;
                    }
                    break :blk_s try self.seekMatchInScope(scope);
                } else blk_n: {
                    if (!try self.terms[self.lead].postings.nextDocInScope(&scope)) {
                        self.cur_doc = std.math.maxInt(u32);
                        break :blk_n false;
                    }
                    break :blk_n try self.seekMatchInScope(scope);
                };
                if (!moved) break;
                const d = self.cur_doc;
                docs_buf[count] = d;
                scores_buf[count] = self.score_stats.score(self.cur_freq, norm_table_mod.documentLength(self.norms, d));
                count += 1;
            }
            if (count == 0) return;
            try consumer.consume(stream_mod.Block.scored(docs_buf[0..count], scores_buf[0..count]));
            scope = execution_mod.borrowCurrent();
            switch (consumer.action) {
                .exhausted => {
                    if (count < stream_mod.capacity) return;
                },
                .stop => return,
                .seek => |target| {
                    if (target == std.math.maxInt(u32)) return;
                    pending_seek = target;
                },
            }
        }
    }
    needs_frequency: bool = true,
    terms: []Term,
    lead: usize,
    slop: u32,
    arena: Allocator,
    score_stats: query_stats.Scoring,
    norms: []const u8,
    del: ?*const deletion_codec.DelBitmap,
    cur_doc: u32 = std.math.maxInt(u32),
    cur_freq: f32 = 0,
    exact_starts: std.ArrayList(u32) = .empty,
    slop_lists: [][]const u32 = &.{},
    slop_indices: []usize = &.{},
    slop_best: []u32 = &.{},
    slop_heap: sloppy_positions.Queue = .empty,
    has_repeated_terms: bool = false,
    capture: ?*highlight_mod.Context = null,
    capture_tokens: []const offsets_mod.Entry = &.{},

    /// Lowering already limits a phrase to 64 terms and selects its minimum-DF
    /// document lead. Build the positional order once, without another array
    /// or moving the document cursors. Equal costs retain query order.
    pub fn preparePositionOrder(self: *Scorer) void {
        var remaining = @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - self.terms.len));
        remaining &= ~(@as(u64, 1) << @as(u6, @intCast(self.lead)));
        var current = self.lead;
        while (remaining != 0) {
            var candidates = remaining;
            var successor: usize = @ctz(candidates);
            while (candidates != 0) {
                const index: usize = @ctz(candidates);
                candidates &= candidates - 1;
                if (self.terms[index].postings.docFreq() < self.terms[successor].postings.docFreq()) successor = index;
            }
            self.terms[current].position_next = @intCast(successor);
            remaining &= ~(@as(u64, 1) << @as(u6, @intCast(successor)));
            current = successor;
        }
        self.terms[current].position_next = null;
        var repeated = false;
        for (self.terms, 0..) |t1, i| {
            for (self.terms[0..i]) |t0| {
                if (std.mem.eql(u8, t0.text, t1.text)) {
                    repeated = true;
                    break;
                }
            }
            if (repeated) break;
        }
        self.has_repeated_terms = repeated;
    }

    pub fn deleted(self: *Scorer, d: u32) bool {
        if (self.del) |del| return del.isDeleted(d);
        return false;
    }

    pub fn verifyPositions(self: *Scorer) !bool {
        var scope = execution_mod.borrowCurrent();
        return self.verifyPositionsInScope(&scope);
    }

    fn verifyPositionsInScope(self: *Scorer, scope: *?*execution_mod.Scope) !bool {
        if (self.slop > 0) return self.verifySloppyPositionsInScope(scope);
        return if (self.capture != null) self.verifyExactPositionsInScope(scope, true) else self.verifyExactPositionsInScope(scope, false);
    }

    fn verifySloppyPositionsInScope(self: *Scorer, scope: *?*execution_mod.Scope) !bool {
        if (self.slop_lists.len == 0) {
            self.slop_lists = try self.arena.alloc([]const u32, self.terms.len);
            self.slop_indices = try self.arena.alloc(usize, self.terms.len);
            var repeated = false;
            for (self.terms, 0..) |t1, i| {
                for (self.terms[0..i]) |t0| {
                    if (std.mem.eql(u8, t0.text, t1.text)) {
                        repeated = true;
                        break;
                    }
                }
                if (repeated) break;
            }
            self.has_repeated_terms = repeated;
        }
        if (self.capture != null and self.slop_best.len == 0) {
            self.slop_best = try self.arena.alloc(u32, self.terms.len);
        }
        for (self.terms, self.slop_lists) |*term, *list| list.* = try term.postings.positionsInScope(scope);
        var matcher = sloppy_positions.Matcher(Scorer){ .owner = self };
        self.cur_freq = try matcher.frequency();
        return self.cur_freq > 0;
    }

    fn verifyExactPositionsInScope(self: *Scorer, scope: *?*execution_mod.Scope, comptime capture: bool) !bool {
        return exact_positions.verify(self, scope, capture);
    }

    pub fn positionGap(self: *const Scorer, index: usize) u32 {
        return self.terms[index].position - self.terms[0].position;
    }

    pub fn next(ctx: *anyopaque) anyerror!bool {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        var scope = execution_mod.borrowCurrent();
        if (!try self.terms[self.lead].postings.nextDocInScope(&scope)) {
            self.cur_doc = std.math.maxInt(u32);
            return false;
        }
        return self.seekMatchInScope(scope);
    }

    pub fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        if (self.cur_doc != std.math.maxInt(u32) and self.cur_doc >= target) return true;
        var scope = execution_mod.borrowCurrent();
        if (!try self.terms[self.lead].postings.advanceInScope(target, &scope)) {
            self.cur_doc = std.math.maxInt(u32);
            return false;
        }
        return self.seekMatchInScope(scope);
    }

    fn seekMatchInScope(self: *Scorer, initial_scope: ?*execution_mod.Scope) !bool {
        // This frame owns the borrow until returning. The caller performs no
        // further work with it; only allocation/callback boundaries refresh it.
        var scope = initial_scope;
        const Sources = struct {
            owner: *Scorer,
            scope: *?*execution_mod.Scope,
            fn index(self_: *@This(), ordinal: usize) usize {
                return if (ordinal == 0) self_.owner.lead else if (ordinal <= self_.owner.lead) ordinal - 1 else ordinal;
            }
            pub fn count(self_: *@This()) usize {
                return self_.owner.terms.len;
            }
            pub fn document(self_: *@This(), ordinal: usize) u32 {
                return self_.owner.terms[self_.index(ordinal)].postings.doc();
            }
            pub fn seek(self_: *@This(), ordinal: usize, target: u32) !bool {
                return self_.owner.terms[self_.index(ordinal)].postings.advanceInScope(target, self_.scope);
            }
            pub fn nextLead(self_: *@This()) !bool {
                return self_.owner.terms[self_.owner.lead].postings.nextDocInScope(self_.scope);
            }
            pub fn eligible(self_: *@This(), candidate: u32) bool {
                return !self_.owner.deleted(candidate);
            }
        };
        var sources = Sources{ .owner = self, .scope = &scope };
        while (try intersection_mod.alignDocuments(&sources)) {
            const candidate = self.terms[self.lead].postings.doc();
            if (try self.verifyPositionsInScope(&scope)) {
                self.cur_doc = candidate;
                return true;
            }
            // Slop/capture can allocate or invoke output callbacks. Their
            // existing consumer owns checkpoints; refresh before navigation.
            if (self.slop > 0 or self.capture != null) scope = execution_mod.borrowCurrent();
            if (!try self.terms[self.lead].postings.nextDocInScope(&scope)) {
                self.cur_doc = std.math.maxInt(u32);
                return false;
            }
        }
        self.cur_doc = std.math.maxInt(u32);
        return false;
    }

    pub fn doc(ctx: *anyopaque) u32 {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        return self.cur_doc;
    }

    pub fn score(ctx: *anyopaque) f32 {
        const self: *Scorer = @ptrCast(@alignCast(ctx));
        const flen = norm_table_mod.documentLength(self.norms, self.cur_doc);
        return self.score_stats.score(self.cur_freq, flen);
    }
};

test "phrase positional plan preserves original bindings and stable costs through 64 terms" {
    for ([_]usize{ 2, 3, 17, 64 }) |n| {
        var terms: [64]Scorer.Term = undefined;
        var lead: usize = 0;
        for (terms[0..n], 0..) |*term, i| {
            term.* = .{ .postings = undefined, .text = "a", .position = @intCast(9 + i * 2) };
            term.postings.df = @intCast((n - i) % 7 + 1);
            if (term.postings.df < terms[lead].postings.df) lead = i;
        }
        var scorer = Scorer{ .terms = terms[0..n], .lead = lead, .slop = 0, .arena = std.testing.allocator, .score_stats = undefined, .norms = &.{}, .del = null };
        scorer.preparePositionOrder();
        var visited: u64 = 0;
        var current = lead;
        var count: usize = 0;
        while (true) {
            const bit = @as(u64, 1) << @as(u6, @intCast(current));
            try std.testing.expect(visited & bit == 0);
            visited |= bit;
            count += 1;
            try std.testing.expectEqual(@as(u32, @intCast(9 + current * 2)), terms[current].position);
            const next = terms[current].position_next orelse break;
            try std.testing.expect(terms[current].postings.df <= terms[next].postings.df);
            if (terms[current].postings.df == terms[next].postings.df) try std.testing.expect(current < next);
            current = next;
        }
        try std.testing.expectEqual(n, count);
    }
}

test "exact phrase shares allocation-refreshed scope through positions and intermediate intersection" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const backing = memory.allocator();
    var cancelled = std.atomic.Value(bool).init(false);
    const SwitchingAllocator = struct {
        backing: Allocator,
        children: [12]execution_mod.Scope = @splat(.{ .cancelled = null, .max_work = std.math.maxInt(usize), .local_only = true }),
        entered: usize = 0,
        armed: bool = false,
        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = free } };
        }
        fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            const result = self.backing.rawAlloc(len, alignment, ra) orelse return null;
            if (self.armed) {
                self.children[self.entered].enter();
                self.entered += 1;
            }
            return result;
        }
        fn free(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.backing.rawFree(bytes, alignment, ra);
        }
        fn leave(self: *@This()) void {
            while (self.entered != 0) {
                self.entered -= 1;
                self.children[self.entered].leave();
            }
        }
    };
    var allocator = SwitchingAllocator{ .backing = backing };
    const a = allocator.allocator();
    var bytes: std.ArrayList(u8) = .empty;
    var positions_bytes: std.ArrayList(u8) = .empty;
    var terms: [3]Scorer.Term = undefined;
    for (&terms, 0..) |*term, index| {
        const positions = [_]u32{ @intCast(index), @intCast(index + 5), @intCast(index + 10), @intCast(index + 15) };
        const count: u32 = if (index == 2) 4 else 3;
        const offset = try @import("../../testing/postings.zig").appendPostings(&bytes, &positions_bytes, backing, &.{0}, &.{count}, positions[0..count], true);
        term.* = .{ .postings = try posting_codec.PostingsIterator.init(a, bytes.items, positions_bytes.items, offset, true), .text = "a", .position = @intCast(index) };
    }
    // Writer growth above may move both images. Bind their final immutable
    // views before the real phrase cursors are positioned.
    for (&terms) |*term| {
        term.postings.image = bytes.items;
        term.postings.positions_image = positions_bytes.items;
        try std.testing.expect(try term.postings.nextDoc());
    }
    var scorer = Scorer{ .terms = &terms, .lead = 0, .slop = 0, .arena = a, .score_stats = undefined, .norms = &.{}, .del = null };
    scorer.preparePositionOrder();
    var parent = execution_mod.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize), .local_only = true };
    parent.enter();
    defer parent.leave();
    defer allocator.leave();
    allocator.armed = true;
    try std.testing.expect(try scorer.verifyPositions());
    try std.testing.expectEqual(@as(f32, 3), scorer.cur_freq);
    // Three Reader/buffer pairs plus the first intermediate intersection.
    try std.testing.expectEqual(@as(usize, 7), allocator.entered);
    try std.testing.expectEqual(@as(usize, 35), parent.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 15), allocator.children[4].work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 7), allocator.children[6].work.load(.monotonic));
    allocator.children[6].cancelled = &cancelled;
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, scorer.verifyPositions());
    cancelled.store(false, .release);
    allocator.children[6].max_work = 9;
    try std.testing.expectError(error.QueryTooComplex, scorer.verifyPositions());

    // Exercise public navigation, including allocations in compact posting
    // decode before the same positional core. No nested scope may be skipped.
    allocator.leave();
    allocator.children = @splat(.{ .cancelled = null, .max_work = std.math.maxInt(usize), .local_only = true });
    parent.work.store(0, .monotonic);
    for (&terms) |*term| {
        term.postings = try posting_codec.PostingsIterator.init(a, bytes.items, positions_bytes.items, term.postings.base, true);
    }
    try std.testing.expect(try Scorer.advance(&scorer, 0));
    try std.testing.expectEqual(@as(f32, 3), scorer.cur_freq);
    // Three compact document allocations and three Reader/buffer pairs. The
    // intermediate intersection reuses its allocation and needs no reborrow.
    try std.testing.expectEqual(@as(usize, 9), allocator.entered);
    try std.testing.expectEqual(@as(usize, 41), parent.work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 35), allocator.children[2].work.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 7), allocator.children[8].work.load(.monotonic));
    allocator.children[8].cancelled = &cancelled;
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, Scorer.next(&scorer));
    // Entry cancellation precedes the cursor mutation/poisoning boundary.
    try std.testing.expect(!scorer.terms[scorer.lead].postings.failed);
    try std.testing.expectEqual(@as(u32, 0), scorer.terms[scorer.lead].postings.doc());
    try std.testing.expectEqual(@as(usize, 41), parent.work.load(.monotonic));
}
