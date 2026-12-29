//! First-class term union operator. It keeps its own bounded posting window,
//! remains usable under any parent scorer, and does not synchronize siblings.
//! Sparse seeks stay point probes; nearby repeated seeks reuse a local window.
const scorer_api = @import("scorer.zig");
const formats = @import("../../storage/formats.zig");
const execution = @import("../../runtime/execution.zig");
const stream_mod = @import("stream.zig");

const std = @import("std");

const probe_width: u32 = formats.postings_block_len;
// Sequential consumers amortize traversal across a wider local horizon, as in
// Tantivy's buffered union. Isolated/nearby seeks retain a small probe window.
const stream_width: u32 = 4096;

// Test-only module dependencies.
const test_postings = @import("../../storage/postings.zig");
const test_deletions = @import("../../storage/deletions.zig");
const test_term = @import("term.zig");

pub const Mode = enum { membership, scored, lazy_scored };

pub fn Operator(comptime Term: type, comptime functions: anytype, comptime mode: Mode) type {
    const scoring = mode != .membership;
    const lazy = mode == .lazy_scored;
    return struct {
        const Self = @This();
        const Phase = enum { initial, positioned, buffered, exhausted };
        const no_scores: [stream_mod.capacity]f32 = @splat(0);
        allocator: std.mem.Allocator,
        terms: []const *Term,
        doc_limit: u32,
        scores: []f32 = &.{},
        bits: [stream_width / 64]u64 = undefined,
        // Only bound/window consumers need this proof. Monotonic traversal
        // cannot revisit an earlier word, so one cached bound is sufficient.
        bound_cache: if (scoring) struct {
            word: usize = std.math.maxInt(usize),
            upper: f32 = 0,
        } else struct {} = .{},
        first: u32 = 0,
        end: u64 = 0,
        word: usize = 0,
        words: usize = 0,
        current: u32 = std.math.maxInt(u32),
        phase: Phase = .initial,
        score_ready: bool = false,
        current_score: f32 = 0,
        horizon: u32 = stream_width,

        pub fn init(allocator: std.mem.Allocator, terms: []const *Term, horizon: u32) Self {
            std.debug.assert(terms.len != 0);
            std.debug.assert(horizon != 0 and horizon <= stream_width);
            var doc_limit: u32 = 0;
            for (terms) |term| doc_limit = @max(doc_limit, term.it.doc_limit);
            return .{ .allocator = allocator, .terms = terms, .doc_limit = doc_limit, .horizon = horizon };
        }
        pub fn create(allocator: std.mem.Allocator, terms: []const *Term) !scorer_api.Scorer {
            comptime std.debug.assert(!lazy);
            return createWithHorizon(allocator, terms, stream_width);
        }
        /// A column-pruned consumer must be able to reject a block before the
        /// union decodes the following blocks. This is consumer demand, not a
        /// query-shape or corpus-specific choice.
        pub fn createWithHorizon(allocator: std.mem.Allocator, terms: []const *Term, horizon: u32) !scorer_api.Scorer {
            comptime std.debug.assert(!lazy);
            const self = try allocator.create(Self);
            var df: u64 = 0;
            for (terms) |term| df += term.it.df;
            self.* = init(allocator, terms, horizon);
            return scorer_api.Scorer.initNative(self, if (scoring) .scored_term_union else .membership_union, .{ .approx_df = @intCast(@min(df, std.math.maxInt(u32))), .nextFn = vNext, .advanceFn = vAdvance, .docFn = vDoc, .scoreFn = vScore, .boundFn = if (scoring) vBound else null, .pure_score = true, .windowFn = vWindow, .streamFn = if (scoring) null else vStream, .block_stream = !scoring });
        }
        /// Sequential consumers drain the owned buffer using its full horizon.
        /// Ordinary advance remains a narrow probe for filtering parents.
        fn vStream(ctx: *anyopaque, consumer: *stream_mod.Consumer) anyerror!void {
            comptime std.debug.assert(!scoring);
            const self: *Self = @ptrCast(@alignCast(ctx));
            // Positional parents still borrow sparse windows. Only an explicit
            // membership receiver can omit IDs; filtering parents retain them.
            var docs: [stream_mod.capacity]u32 = undefined;
            var count: usize = 0;
            var alive = try self.next();
            while (alive) {
                try execution.charge(1);
                const current_window = (try self.window()).?;
                if (!try consumer.consumeMembership(current_window.first, current_window.bits)) {
                    var bits = current_window.bits;
                    while (bits != 0) {
                        docs[count] = current_window.first + @as(u32, @ctz(bits));
                        count += 1;
                        bits &= bits - 1;
                        if (count == docs.len) {
                            try consumer.consume(stream_mod.Block.scored(&docs, &no_scores));
                            count = 0;
                        }
                    }
                }
                self.bits[self.word] = 0;
                self.word += 1;
                alive = try self.pop(self.horizon);
            }
            if (count != 0) try consumer.consume(stream_mod.Block.scored(docs[0..count], no_scores[0..count]));
        }
        fn position(self: *Self, target: ?u32) !bool {
            try execution.charge(self.terms.len);
            for (self.terms) |term| {
                if (self.phase == .initial or (target != null and !term.it.exhausted and term.it.doc() < target.?)) {
                    try execution.charge(1);
                    _ = if (target) |to| try functions.advance(term, to) else try functions.next(term);
                }
            }
            self.phase = .positioned;
            self.score_ready = false;
            self.current = std.math.maxInt(u32);
            for (self.terms) |term| if (!term.it.exhausted) {
                self.current = @min(self.current, term.it.doc());
            };
            if (self.current == std.math.maxInt(u32)) self.phase = .exhausted;
            return self.phase != .exhausted;
        }
        // Keep the hot membership loop on a 32-byte function boundary. The
        // measured benefit is layout-sensitive; preserve scored alignment.
        fn fillWindow(self: *Self, first: u32, width: u32) align(if (scoring) 16 else 32) !void {
            self.first = first;
            self.end = @as(u64, self.first) + width;
            self.word = 0;
            self.words = (width + 63) / 64;
            @memset(self.bits[0..self.words], 0);
            if (scoring) {
                if (self.scores.len < width) self.scores = try self.allocator.alloc(f32, width);
                try execution.charge(width);
                @memset(self.scores[0..width], 0);
            }
            for (self.terms) |term| {
                while (!term.it.exhausted and term.it.doc() < self.end) {
                    const batch = try term.it.currentBlockBefore(self.end);
                    try execution.charge(batch.docs.len);
                    // Membership needs only presence. Scored rows keep their
                    // direct bit update beside the per-row score contribution.
                    var pending_word: usize = 0;
                    var pending_mask: u64 = 0;
                    for (batch.docs, 0..) |id, row| {
                        if (functions.deleted(term, id)) continue;
                        const offset = id - self.first;
                        if (scoring) {
                            self.bits[offset / 64] |= @as(u64, 1) << @intCast(offset % 64);
                        } else {
                            const word = offset / 64;
                            if (word != pending_word) {
                                if (pending_mask != 0) self.bits[pending_word] |= pending_mask;
                                pending_word = word;
                                pending_mask = 0;
                            }
                            pending_mask |= @as(u64, 1) << @intCast(offset % 64);
                        }
                        // Consume the decoded frequency once, in original term
                        // order. The node owns one score column, not one copied
                        // frequency column per child followed by a second pass.
                        if (scoring) self.scores[offset] += functions.score(term, id, batch.freqs[row]);
                    }
                    if (!scoring and pending_mask != 0) self.bits[pending_word] |= pending_mask;
                    try execution.charge(1);
                    _ = try functions.next(term);
                }
            }
            if (scoring) self.bound_cache.word = std.math.maxInt(usize);
            self.phase = .buffered;
        }
        fn fill(self: *Self, target: ?u32, requested_width: u32) !bool {
            if (!try self.position(target)) return false;
            const width = @min(requested_width, self.doc_limit - self.current);
            try self.fillWindow(self.current, width);
            return true;
        }
        fn wordUpper(self: *Self, word: usize) !f32 {
            if (!scoring) return 0;
            if (self.bound_cache.word == word) return self.bound_cache.upper;
            // pop removed the current bit before exposing this cursor. Include
            // it in the proof; consumed earlier rows need not contribute.
            const offset = word * 64;
            const bits = self.bits[word] | (@as(u64, 1) << @intCast(self.current - self.first - offset));
            try execution.charge(@popCount(bits));
            const upper = scorer_api.ScoreWindow.maximum(self.scores[offset..], bits);
            self.bound_cache = .{ .word = word, .upper = upper };
            return upper;
        }
        fn pop(self: *Self, refill_width: u32) !bool {
            while (true) {
                while (self.word < self.words) : (self.word += 1) {
                    const bits = self.bits[self.word];
                    if (bits == 0) continue;
                    self.bits[self.word] = bits & (bits - 1);
                    self.current = self.first + @as(u32, @intCast(self.word * 64 + @ctz(bits)));
                    self.score_ready = false;
                    return true;
                }
                if (lazy) return self.position(null);
                if (!try self.fill(null, refill_width)) return false;
            }
        }
        pub fn next(self: *Self) !bool {
            if (lazy) try execution.charge(1);
            if (self.phase == .exhausted) return false;
            if (lazy) {
                if (self.phase == .initial) return self.position(null);
                if (self.phase != .buffered) return self.advance(self.current + 1);
                return self.pop(self.horizon);
            }
            if (self.phase != .buffered) {
                const target: ?u32 = if (self.phase == .initial) null else self.current + 1;
                if (!try self.fill(target, self.horizon)) return false;
            }
            return self.pop(self.horizon);
        }
        pub fn advance(self: *Self, target: u32) !bool {
            if (lazy) try execution.charge(1);
            if (self.phase == .exhausted) return false;
            if (self.phase != .initial and self.current >= target) return true;
            if (self.phase == .buffered and target < self.end) {
                self.word = (target - self.first) / 64;
                self.bits[self.word] &= @as(u64, std.math.maxInt(u64)) << @intCast((target - self.first) % 64);
                // Draining an owned window retains the consumer's horizon.
                // Otherwise sequential window consumers silently fall back to
                // probe-sized refills after exhausting the first window.
                return self.pop(self.horizon);
            }
            if (lazy) return self.position(target);
            if (self.phase == .buffered and target == self.end) {
                if (!try self.fill(target, self.horizon)) return false;
                return self.pop(self.horizon);
            }
            // One isolated seek need not stage neighboring scores.
            // Repeated requests in this same bounded interval amortize a window.
            if (self.phase != .initial and target / probe_width == self.current / probe_width) {
                if (!try self.fill(target, probe_width)) return false;
                return self.pop(probe_width);
            }
            return self.position(target);
        }
        pub inline fn doc(self: *const Self) u32 {
            return self.current;
        }
        pub fn window(self: *Self) anyerror!?scorer_api.ScoreWindow {
            if (self.phase == .initial or self.phase == .exhausted) return null;
            if (self.phase != .buffered) {
                const current = self.current;
                if (!try self.fill(current, probe_width) or !try self.pop(probe_width)) return null;
                std.debug.assert(self.current == current);
            }
            const word = (self.current - self.first) / 64;
            const offset = word * 64;
            const first = self.first + offset;
            const end = @min(@as(u64, first) + 64, self.end);
            return .{
                .first = first,
                .end_doc = @intCast(end - 1),
                .bits = self.bits[word] | (@as(u64, 1) << @intCast(self.current - first)),
                .scores = if (scoring) self.scores[offset..][0..@intCast(end - first)] else no_scores[0..@intCast(end - first)],
                .upper = try self.wordUpper(word),
            };
        }
        pub fn score(self: *Self) if (lazy) anyerror!f32 else f32 {
            if (!scoring) return 0;
            if (lazy) {
                if (self.phase != .buffered) {
                    const first = self.current / self.horizon * self.horizon;
                    try self.fillWindow(first, self.horizon);
                    const offset = self.current - self.first;
                    self.word = offset / 64;
                    self.bits[self.word] &= ~(@as(u64, 1) << @intCast(offset % 64));
                }
                return self.scores[self.current - self.first];
            }
            if (self.phase == .buffered) return self.scores[self.current - self.first];
            if (!self.score_ready) {
                self.current_score = 0;
                for (self.terms) |term| {
                    const frequency = if (!term.it.exhausted and term.it.doc() == self.current) term.it.freq() else 0;
                    if (frequency != 0) self.current_score += functions.score(term, self.current, frequency);
                }
                self.score_ready = true;
            }
            return self.current_score;
        }
        pub fn bound(self: *Self) anyerror!?scorer_api.ScoreBound {
            if (!scoring) return null;
            if (self.phase == .initial or self.phase == .exhausted) return null;
            if (self.phase == .buffered) {
                const word = (self.current - self.first) / 64;
                const end = @as(u64, self.first) + (word + 1) * 64;
                return .{ .score = try self.wordUpper(word), .end_doc = @intCast(@min(@min(end, self.end) - 1, std.math.maxInt(u32) - 1)) };
            }
            var result = scorer_api.ScoreBound{ .score = 0, .end_doc = std.math.maxInt(u32) - 1 };
            for (self.terms) |term| {
                if (term.it.exhausted) continue;
                if (term.it.doc() > self.current) {
                    result.end_doc = @min(result.end_doc, term.it.doc() - 1);
                    continue;
                }
                const value = (try functions.bound(term)) orelse return null;
                result.score = scorer_api.ScoreBound.add(result.score, value.score);
                result.end_doc = @min(result.end_doc, value.end_doc);
            }
            return result;
        }
        fn vNext(ctx: *anyopaque) anyerror!bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.next();
        }
        fn vAdvance(ctx: *anyopaque, target: u32) anyerror!bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.advance(target);
        }
        fn vDoc(ctx: *anyopaque) u32 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.doc();
        }
        fn vWindow(ctx: *anyopaque) anyerror!?scorer_api.ScoreWindow {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.window();
        }
        fn vScore(ctx: *anyopaque) f32 {
            comptime std.debug.assert(!lazy);
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.score();
        }
        fn vBound(ctx: *anyopaque) anyerror!?scorer_api.ScoreBound {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.bound();
        }
    };
}

test "direct term union word runs preserve sparse dense deleted and shared words" {
    const Term = test_term.Scorer;
    const Node = Operator(Term, .{ .next = Term.next, .advance = Term.advance, .score = Term.scoreFrequency, .bound = Term.bound, .deleted = Term.deleted }, .membership);
    const limit = 20000;
    for ([_]u32{ 1, 67 }) |stride| {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const a = memory.allocator();
        var covered: [limit]bool = @splat(false);
        var images: [3][]const u8 = undefined;
        var positions_images: [3][]const u8 = undefined;
        var offsets: [3]u64 = undefined;
        for (&images, &positions_images, &offsets, 0..) |*image, *positions_image, *off, term_index| {
            const n: usize = if (term_index == 0) 257 else if (term_index == 1) 139 else 8;
            const docs = try a.alloc(u32, n);
            const freqs = try a.alloc(u32, n);
            for (docs, freqs, 0..) |*doc_id, *freq, i| {
                doc_id.* = if (term_index < 2)
                    5 + @as(u32, @intCast(term_index)) + @as(u32, @intCast(i)) * stride
                else
                    ([_]u32{ 5, 68, 69, 132, 133, 4101, 4164, 10001 })[i];
                freq.* = 1;
                covered[doc_id.*] = true;
            }
            var bytes: std.ArrayList(u8) = .empty;
            var positions_bytes: std.ArrayList(u8) = .empty;
            off.* = try @import("../../testing/postings.zig").appendPostings(&bytes, &positions_bytes, a, docs, freqs, &.{}, false);
            image.* = bytes.items;
            positions_image.* = positions_bytes.items;
        }
        for ([_]bool{ false, true }) |with_deletions| {
            var deletions = try test_deletions.DelBitmap.init(a, limit);
            // Include deletion gaps and a wholly deleted tail, independently
            // of the union's word/batch representation.
            if (with_deletions) for (0..limit) |doc_id| {
                if (doc_id % 9 == 0 or (doc_id >= 4100 and doc_id < 4170)) deletions.deleteDoc(@intCast(doc_id));
            };
            var expected: std.ArrayList(u32) = .empty;
            for (covered, 0..) |present, doc_id| {
                const deleted = with_deletions and (doc_id % 9 == 0 or (doc_id >= 4100 and doc_id < 4170));
                if (present and !deleted) try expected.append(a, @intCast(doc_id));
            }
            for ([_]u32{ probe_width, stream_width }) |horizon| {
                var previous_work: ?usize = null;
                for ([_]bool{ false, true }) |membership| {
                    var terms: [3]Term = undefined;
                    for (&terms, images, positions_images, offsets) |*term, image, positions_image, off| {
                        term.* = .{
                            .it = try test_postings.PostingsIterator.initMembership(a, image, positions_image, off, false),
                            .scoring = .{ .idf = 0, .avgdl = 1 },
                            .norms = &.{},
                            .del = if (with_deletions) &deletions else null,
                        };
                        term.it.doc_limit = limit;
                    }
                    var cursor = try Node.createWithHorizon(a, &.{ &terms[0], &terms[1], &terms[2] }, horizon);
                    const Check = struct {
                        expected: []const u32,
                        seen: usize = 0,
                        blocks: usize = 0,
                        masks: usize = 0,
                        fn check(self: *@This(), id: u32) !void {
                            try std.testing.expect(self.seen < self.expected.len);
                            try std.testing.expectEqual(self.expected[self.seen], id);
                            self.seen += 1;
                        }
                        fn consume(context: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
                            const self: *@This() = @ptrCast(@alignCast(context));
                            self.blocks += 1;
                            try execution.charge(@popCount(block.live));
                            var live = block.live;
                            while (live != 0) {
                                const slot = @ctz(live);
                                try self.check(block.docs[slot]);
                                live &= live - 1;
                            }
                            return .{};
                        }
                        fn consumeMembership(context: *anyopaque, first: u32, bits: stream_mod.Mask) anyerror!void {
                            const self: *@This() = @ptrCast(@alignCast(context));
                            self.masks += 1;
                            try execution.charge(@popCount(bits));
                            var live = bits;
                            while (live != 0) {
                                try self.check(first + @as(u32, @ctz(live)));
                                live &= live - 1;
                            }
                        }
                    };
                    var check = Check{ .expected = expected.items };
                    var consumer = stream_mod.Consumer{ .complete = true, .context = &check, .consume_fn = Check.consume, .consume_membership_fn = if (membership) Check.consumeMembership else null };
                    var scope = execution.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize), .local_only = true };
                    scope.enter();
                    defer scope.leave();
                    try cursor.stream(&consumer);
                    try std.testing.expectEqual(expected.items.len, check.seen);
                    try std.testing.expectEqual(membership, check.masks != 0);
                    try std.testing.expectEqual(!membership, check.blocks != 0);
                    const work = scope.work.load(.monotonic);
                    if (previous_work) |before| try std.testing.expectEqual(before, work);
                    previous_work = work;
                    const state: *Node = cursor.native(Node).?;
                    try std.testing.expectEqual(horizon, state.horizon);
                }
            }
        }
    }
}
