//! Arbitrary-N union/intersection over borrowed decoded posting blocks.
const scorer_api = @import("scorer.zig");
const formats = @import("../../storage/formats.zig");
const execution = @import("../../runtime/execution.zig");
const transport = @import("stream.zig");
const block_search_mod = @import("../../storage/block_search.zig");
const intersection_mod = @import("intersection.zig");

const std = @import("std");

pub const Group = struct { start: usize, end: usize };
/// Caller owns distinct native iterators and decode arrays with one deletion
/// snapshot. Native term operations do not enter scopes or invoke callbacks
/// after their first decode allocation. Public all-required matching alone
/// does not prove these ownership and execution-scope guarantees.
pub fn runIndependent(comptime Term: type, comptime ops: anytype, allocator: std.mem.Allocator, terms: []const *Term, consumer: *transport.Consumer) !void {
    return switch (consumer.score_demand) {
        .all => runKernel(Term, ops, true, false, false, .all, allocator, terms, &.{}, @intCast(terms.len), false, consumer),
        .selected => runKernel(Term, ops, true, false, true, .all, allocator, terms, &.{}, @intCast(terms.len), false, consumer),
    };
}
pub fn run(comptime Term: type, comptime ops: anytype, allocator: std.mem.Allocator, terms: []const *Term, minimum: u32, consumer: *transport.Consumer) !void {
    return runImpl(Term, ops, false, allocator, terms, &.{}, minimum, false, consumer);
}
/// Borrow each current decoded block until consume returns. Positioned cursors
/// retain their first unread posting across a buffered-to-competitive handoff.
pub fn runGrouped(comptime Term: type, comptime ops: anytype, allocator: std.mem.Allocator, terms: []const *Term, groups: []const Group, minimum: u32, positioned: bool, consumer: *transport.Consumer) !void {
    return runImpl(Term, ops, true, allocator, terms, groups, minimum, positioned, consumer);
}
fn runImpl(comptime Term: type, comptime ops: anytype, comptime grouped: bool, allocator: std.mem.Allocator, terms: []const *Term, groups: []const Group, minimum: u32, positioned: bool, consumer: *transport.Consumer) !void {
    return switch (consumer.score_demand) {
        .all => runDemand(Term, ops, grouped, false, allocator, terms, groups, minimum, positioned, consumer),
        .selected => runDemand(Term, ops, grouped, true, allocator, terms, groups, minimum, positioned, consumer),
    };
}
fn runDemand(comptime Term: type, comptime ops: anytype, comptime grouped: bool, comptime deferred: bool, allocator: std.mem.Allocator, terms: []const *Term, groups: []const Group, minimum: u32, positioned: bool, consumer: *transport.Consumer) !void {
    if (!grouped and minimum == terms.len)
        return runKernel(Term, ops, false, grouped, deferred, .all, allocator, terms, groups, minimum, positioned, consumer);
    if (minimum <= 1)
        return runKernel(Term, ops, false, grouped, deferred, .any, allocator, terms, groups, minimum, positioned, consumer);
    return runKernel(Term, ops, false, grouped, deferred, .minimum, allocator, terms, groups, minimum, positioned, consumer);
}
const MatchMode = enum { all, any, minimum };
fn runKernel(comptime Term: type, comptime ops: anytype, comptime owned: bool, comptime grouped: bool, comptime deferred: bool, comptime mode: MatchMode, allocator: std.mem.Allocator, terms: []const *Term, groups: []const Group, minimum: u32, positioned: bool, consumer: *transport.Consumer) !void {
    if (terms.len == 0) return;
    const all_terms_required = mode == .all;
    const rounding_terms = terms.len + if (grouped) groups.len + 1 else @as(usize, 0);
    if (grouped) {
        var offset: usize = 0;
        for (groups) |group| {
            std.debug.assert(group.start == offset and group.end > group.start and group.end <= terms.len);
            offset = group.end;
        }
        std.debug.assert(offset == terms.len);
    }
    const Row = struct {
        term: *Term,
        live: bool,
        batch: formats.PostingsIterator.DocFreqBatch = .{ .docs = &.{}, .freqs = &.{} },
        at: usize = 0,
        limit: usize = 0,
        upper: if (owned) void else f32 = if (owned) {} else 0,
        required: if (owned) void else bool = if (owned) {} else false,
        slots: *[transport.capacity]u8 = undefined,
        // Sole authoritative first-unread position is at. The iterator remains
        // frozen until release; accounted excludes its already charged row.
        accounted: if (owned) usize else void = if (owned) 0 else {},
        fn borrow(self: *@This()) !void {
            const position = try self.term.it.borrowPosition();
            // Native scored construction and borrowPosition prove the first
            // docs.len frequency slots initialized; unused capacity is never read.
            self.batch = .{ .docs = position.docs, .freqs = self.term.it.freqs_buf };
            self.at = position.at;
            self.limit = position.docs.len;
            self.accounted = position.at + 1;
        }
        fn account(self: *@This(), scope: ?*execution.Scope) !void {
            const consumed = self.at -| self.accounted;
            // Distinct posting-consumption and operator-visit units, as in the
            // generic currentBlockBefore + interval processing boundary.
            try execution.chargeScope(scope, consumed);
            try execution.chargeScope(scope, consumed);
            self.accounted = @max(self.accounted, self.at);
        }
        fn release(self: *@This()) !void {
            // The owner accounts before release, with no pending score payload.
            // commit supplies its own cancellation/publication checkpoint.
            const position = formats.PostingsIterator.BorrowedPosition{ .owner = &self.term.it, .docs = self.batch.docs, .at = self.at };
            try position.commit();
        }
        fn seekOwned(self: *@This(), target: u32, scope: ?*execution.Scope) !bool {
            // Navigation only, after the prior window was accounted/emitted.
            // This method owns fixed movement charging and prepaid-position
            // reset; callers never turn alignment skips into consumption debt.
            // A depleted physical view is not global EOF. No iterator position
            // is read while this row owns a live first-unread position.
            // Match outer Sources.seek's operator unit. A physical movement
            // supplies its own posting unit; a borrowed local advance pays it
            // here, including the no-op case. Alignment skips are not visits.
            try execution.chargeScope(scope, 1);
            if (self.at < self.limit and target <= self.batch.docs[self.limit - 1]) {
                try execution.chargeScope(scope, 1);
                if (self.doc() < target) {
                    if (self.batch.docs.len == formats.postings_block_len) {
                        self.at = block_search_mod.lowerBound(self.batch.docs, target);
                    } else {
                        self.at += block_search_mod.lowerBound(self.batch.docs[self.at..self.limit], target);
                    }
                }
                // Validated target<=last proves at<limit<=128. The positioned
                // row is prepaid; no skipped alignment prefix becomes debt.
                self.accounted = self.at +% 1;
                return true;
            }
            const last = self.batch.docs[self.limit - 1];
            try self.release();
            self.live = if (target > last) try ops.advance(self.term, target) else try ops.next(self.term);
            if (self.live) try self.borrow();
            return self.live;
        }
        fn doc(self: *const @This()) u32 {
            return if (self.at < self.limit) self.batch.docs[self.at] else std.math.maxInt(u32);
        }
        fn seek(self: *@This(), target: u32) !void {
            // Scalar fallback for the remaining union matching modes. Owned
            // conjunctions and ordinary required-driver unions filter a batch.
            if (self.doc() >= target) return;
            const remaining = self.limit - self.at;
            if (self.batch.docs.len == formats.postings_block_len) {
                try execution.charge(7);
                self.at = @min(self.limit, block_search_mod.lowerBound(self.batch.docs, target));
            } else {
                try execution.charge(std.math.log2_int(usize, remaining) + 1);
                self.at += block_search_mod.lowerBound(self.batch.docs[self.at..self.limit], target);
            }
        }
    };
    const slots: []u8 = if (deferred) try allocator.alloc(u8, std.math.mul(usize, terms.len, transport.capacity) catch return error.QueryTooComplex) else &.{};
    defer if (deferred) allocator.free(slots);
    const Deferred = struct {
        rows: []const Row,
        groups: []const Group,
        docs: []const u32,
        fn scoreUnchecked(self: *const @This(), slot: usize) f32 {
            var value: f32 = 0;
            if (grouped) {
                for (self.groups) |group| {
                    var subtotal: f32 = 0;
                    for (self.rows[group.start..group.end]) |row| {
                        const index = row.slots[slot];
                        if (index != 255) subtotal += ops.score_frequency(row.term, self.docs[slot], row.batch.freqs[index]);
                    }
                    value += subtotal;
                }
            } else for (self.rows) |row| {
                const index = row.slots[slot];
                if (index != 255) value += ops.score_frequency(row.term, self.docs[slot], row.batch.freqs[index]);
            }
            return value;
        }
        fn score(context: *anyopaque, slot: usize) anyerror!f32 {
            const self: *@This() = @ptrCast(@alignCast(context));
            try execution.charge(0);
            return self.scoreUnchecked(slot);
        }
        fn batch(context: *anyopaque, mask: transport.Mask, out: []f32) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            try execution.charge(0);
            var live = mask;
            while (live != 0) {
                const slot: usize = @ctz(live);
                out[slot] = self.scoreUnchecked(slot);
                live &= live - 1;
            }
        }
        fn emit(block_rows: []const Row, group_ranges: []const Group, candidate_docs: []const u32, ready_scores: []const f32, live: transport.Mask, selected: bool, output: *transport.Consumer) !void {
            if (!selected) {
                var block = transport.Block.scored(candidate_docs, ready_scores);
                block.live = live;
                return output.consume(block);
            }
            var source = @This(){ .rows = block_rows, .groups = group_ranges, .docs = candidate_docs };
            try output.consume(.{ .docs = candidate_docs, .live = live, .score_context = &source, .score_fn = score, .score_batch_fn = batch });
        }
    };
    const rows = try allocator.alloc(Row, terms.len);
    defer allocator.free(rows);
    errdefer if (owned) {
        for (terms) |term| term.it.failed = true;
    };
    var alignment_lead: usize = 0;
    for (rows, terms, 0..) |*row, term, i| {
        row.* = .{ .term = term, .live = false };
        if (deferred) row.slots = slots[i * transport.capacity ..][0..transport.capacity];
        if (term.it.df < terms[alignment_lead].it.df) alignment_lead = i;
    }
    if (positioned) {
        for (rows) |*row| row.live = !row.term.it.exhausted;
    } else if (all_terms_required) {
        // Restore the pre-loss alignment intent all the way to first decode:
        // dense followers must seek to the sparse lead before loading a block.
        try execution.charge(1);
        rows[alignment_lead].live = try ops.next(terms[alignment_lead]);
        if (!rows[alignment_lead].live) {
            if (owned) for (rows) |r| r.term.it.markExhausted();
            return;
        }
        const first = terms[alignment_lead].it.doc();
        for (rows, 0..) |*row, i| if (i != alignment_lead) {
            try execution.charge(1);
            row.live = try ops.advance(row.term, first);
            if (!row.live) {
                if (owned) for (rows) |r| r.term.it.markExhausted();
                return;
            }
        };
    } else for (rows) |*row| {
        try execution.charge(1);
        row.live = try ops.next(row.term);
    }
    var docs: if (owned) void else [transport.capacity]u32 = undefined;
    var scores: [transport.capacity]f32 = undefined;
    if (owned) for (rows) |*row| try row.borrow();
    while (true) {
        // Initial allocations/first decodes are complete. Native operations
        // reuse their buffers and cannot change the active scope. Borrow only
        // its address; every charge still reads live cancellation/budget state.
        // Consumer callbacks end this borrow, including deferred score calls.
        const scope: ?*execution.Scope = if (owned) execution.borrowCurrent() else null;
        if (owned) {
            const lead = &rows[alignment_lead];
            if (lead.at == lead.limit and !try lead.seekOwned(lead.batch.docs[lead.limit - 1], scope)) {
                for (rows) |r| r.term.it.markExhausted();
                return;
            }
        } else if (all_terms_required) {
            for (rows) |row| if (!row.live) return;
            const Sources = struct {
                rows: []Row,
                lead: usize,
                fn index(self: *@This(), i: usize) usize {
                    return if (i == 0) self.lead else if (i <= self.lead) i - 1 else i;
                }
                pub fn count(self: *@This()) usize {
                    return self.rows.len;
                }
                pub fn document(self: *@This(), i: usize) u32 {
                    return self.rows[self.index(i)].term.it.doc();
                }
                pub fn seek(self: *@This(), i: usize, target: u32) !bool {
                    try execution.charge(1);
                    const row = &self.rows[self.index(i)];
                    row.live = try ops.advance(row.term, target);
                    return row.live;
                }
                pub fn nextLead(self: *@This()) !bool {
                    try execution.charge(1);
                    self.rows[self.lead].live = try ops.next(self.rows[self.lead].term);
                    return self.rows[self.lead].live;
                }
            };
            var sources = Sources{ .rows = rows, .lead = alignment_lead };
            if (!try intersection_mod.alignDocuments(&sources)) return;
        }
        try execution.chargeScope(if (owned) scope else execution.borrowCurrent(), rows.len);
        var live_count: usize = 0;
        var end: u64 = std.math.maxInt(u32);
        var known = true;
        var upper: f64 = 0;
        if (owned) {
            // Selected scores need each block's end and score proof while the
            // frequency borrow stays frozen. Eager scores own their payload,
            // so one lead interval can span several follower blocks. Actual
            // follower movement waits for the surviving candidate mask.
            const start = rows[alignment_lead].doc();
            const lead_last = rows[alignment_lead].batch.docs[rows[alignment_lead].limit - 1];
            if (!deferred) end = @as(u64, lead_last) + 1;
            for (rows) |*row| {
                if (!row.live) {
                    for (rows) |r| r.term.it.markExhausted();
                    return;
                }
                live_count += 1;
                const last = row.batch.docs[row.limit - 1];
                if (!deferred and (row.at == row.limit or last < lead_last)) {
                    // Eager scores belong to scores[], not the posting borrow.
                    // A follower may refill while filtering this lead block.
                    // Use its existing global proof when one loaded block
                    // cannot bound the whole lead interval; no metadata seek.
                    const maximum = ops.maximum(row.term);
                    if (!std.math.isFinite(maximum) or maximum < 0) known = false;
                    upper += maximum;
                } else if (row.at < row.limit and last >= start) {
                    if (deferred) end = @min(end, @as(u64, last) + 1);
                    if (try ops.bound(row.term)) |bound| {
                        if (!std.math.isFinite(bound.score) or bound.score < 0) known = false;
                        upper += bound.score;
                    } else known = false;
                } else {
                    const bound = try ops.shallowBound(row.term, start);
                    if (bound.end_doc == std.math.maxInt(u32)) {
                        for (rows) |r| r.term.it.markExhausted();
                        return;
                    }
                    end = @min(end, @as(u64, bound.end_doc) + 1);
                    if (!std.math.isFinite(bound.score) or bound.score < 0) known = false;
                    upper += bound.score;
                }
            }
        } else for (rows) |row| if (row.live) {
            live_count += 1;
            const last = row.term.it.blockLastDoc() orelse return error.CorruptFile;
            end = @min(end, @as(u64, last) + 1);
        };
        if (live_count == 0 or (!grouped and live_count < minimum)) return;
        if (grouped) {
            var live_groups: usize = 0;
            for (groups) |group| {
                for (rows[group.start..group.end]) |row| if (row.live) {
                    live_groups += 1;
                    break;
                };
            }
            if (live_groups < minimum) return;
        }
        if (!owned) for (rows) |*row| {
            row.upper = 0;
            row.required = all_terms_required;
            if (!row.live or row.term.it.doc() >= end) continue;
            if (try ops.bound(row.term)) |bound| {
                if (!std.math.isFinite(bound.score) or bound.score < 0) known = false;
                row.upper = bound.score;
                upper += bound.score;
            } else known = false;
        };
        if (known and scorer_api.ScoreBound.unorderedSum(upper, rounding_terms) < consumer.threshold) {
            if (owned) {
                // No score payload exists for a rejected window. Move only the
                // lead; followers retain their borrow until a live mask needs
                // them. Selected mode prepares its next end from metadata.
                const lead = &rows[alignment_lead];
                try lead.release();
                try execution.chargeScope(scope, 1);
                lead.live = try ops.advance(lead.term, @intCast(end));
                if (!lead.live) {
                    for (rows) |r| r.term.it.markExhausted();
                    return;
                }
                try lead.borrow();
            } else for (rows) |*row| if (row.live and row.term.it.doc() < end) {
                try execution.charge(1);
                row.live = try ops.advance(row.term, @intCast(end));
            };
            continue;
        }
        if (!owned) for (rows) |*row| {
            row.at = 0;
            row.limit = 0;
            row.batch = .{ .docs = &.{}, .freqs = &.{} };
            if (row.live and row.term.it.doc() < end) {
                row.at = row.term.it.block_i;
                const active = try row.term.it.currentBlockBefore(end);
                row.limit = row.at + active.docs.len;
                // Preserve the validated physical block shape independently of
                // the active interval. Slots are absolute within this block.
                row.batch = .{ .docs = row.term.it.docs_buf[0..row.term.it.block_n], .freqs = row.term.it.freqs_buf[0..row.term.it.block_n] };
                try execution.charge(active.docs.len - 1);
            }
        };
        var driver: ?usize = null;
        if (!owned) {
            if (!all_terms_required and known and consumer.threshold > 0) {
                for (rows, 0..) |*row, i| {
                    var others: f64 = 0;
                    for (rows, 0..) |other, j| if (i != j) {
                        others += other.upper;
                    };
                    row.required = row.required or scorer_api.ScoreBound.unorderedSum(others, rounding_terms) < consumer.threshold;
                }
                try execution.charge(rows.len * rows.len);
            }
            for (rows, 0..) |row, i| if (row.required) {
                if (driver == null or row.limit - row.at < rows[driver.?].limit - rows[driver.?].at) driver = i;
            };
        }
        const Kernels = struct {
            inline fn runBlockIntersection(
                k_rows: []Row,
                k_terms: []const *Term,
                k_groups: []const Group,
                k_scores: []f32,
                driver_index: usize,
                k_end: u64,
                k_scope: ?*execution.Scope,
                k_consumer: *transport.Consumer,
            ) !bool {
                const lead = &k_rows[driver_index];
                const first = lead.at;
                var used: usize = 0;
                var live: transport.Mask = 0;
                var exhausted = false;
                for (lead.batch.docs[first..lead.limit]) |candidate| {
                    if (candidate >= k_end) break;
                    if (!ops.deleted(k_terms[0], candidate)) {
                        live |= @as(transport.Mask, 1) << @as(u7, @intCast(used));
                        if (!deferred) k_scores[used] = 0;
                    }
                    used += 1;
                }
                const candidates = lead.batch.docs[first..][0..used];
                const Matches = struct {
                    row: *Row,
                    candidates: []const u32,
                    scores: []f32,
                    pub inline fn matched(self: @This(), slot: usize, posting: usize) void {
                        if (deferred) {
                            self.row.slots[slot] = @intCast(posting);
                        } else {
                            self.scores[slot] += ops.score_frequency(self.row.term, self.candidates[slot], self.row.batch.freqs[posting]);
                        }
                    }
                };
                for (k_rows, 0..) |*row, i| {
                    if (live == 0) break;
                    if (owned) try execution.chargeScope(k_scope, @popCount(live)) else try execution.charge(@popCount(live));
                    if (!owned and deferred) @memset(row.slots[0..used], 255);
                    const matches = Matches{ .row = row, .candidates = candidates, .scores = k_scores[0..used] };
                    var pending = live;
                    if (i == driver_index) {
                        while (pending != 0) {
                            const slot: usize = @ctz(pending);
                            matches.matched(slot, first + slot);
                            pending &= pending - 1;
                        }
                    } else {
                        var survivors: transport.Mask = 0;
                        while (pending != 0) {
                            if (!owned and (row.at == row.limit or row.batch.docs.len == 0)) break;
                            const target = candidates[@ctz(pending)];
                            if (owned and (row.at == row.limit or row.batch.docs[row.limit - 1] < target)) {
                                if (!deferred and pending != live) try row.account(k_scope);
                                if (!try row.seekOwned(target, k_scope)) {
                                    exhausted = true;
                                    break;
                                }
                            }
                            if (row.batch.docs.len == formats.postings_block_len) {
                                intersection_mod.retainCurrentBlock(row.batch.docs[0..formats.postings_block_len], &row.at, candidates, &pending, &survivors, matches);
                            } else {
                                intersection_mod.retainCurrentBlock(row.batch.docs, &row.at, candidates, &pending, &survivors, matches);
                            }
                            if (deferred or !owned) break;
                        }
                        if (owned) live = survivors else if (row.required) live &= survivors;
                    }
                }
                lead.at = first + used;
                if (owned) for (k_rows) |*row| try row.account(k_scope);
                if (live != 0) try Deferred.emit(k_rows, k_groups, candidates, k_scores[0..used], live, deferred, k_consumer);
                if (exhausted) {
                    if (owned) for (k_rows) |r| r.term.it.markExhausted();
                    return true;
                }
                if (!owned) for (k_rows) |*row| if (row.batch.docs.len != 0) {
                    try execution.charge(1);
                    row.live = try ops.next(row.term);
                };
                return false;
            }

            inline fn runBufferedWindowUnion(
                k_rows: []Row,
                k_terms: []const *Term,
                k_docs: []u32,
                k_scores: []f32,
                k_end: u64,
                k_consumer: *transport.Consumer,
            ) !void {
                var win_scores: [transport.capacity]f32 = undefined;
                while (true) {
                    var first: u32 = std.math.maxInt(u32);
                    for (k_rows) |row| first = @min(first, row.doc());
                    if (first == std.math.maxInt(u32)) break;
                    const win_end = @min(k_end, @as(u64, first) + transport.capacity);
                    var bits: transport.Mask = 0;
                    @memset(&win_scores, 0);
                    try execution.charge(k_rows.len);
                    for (k_rows) |*row| {
                        while (row.at < row.limit) {
                            const d = row.batch.docs[row.at];
                            if (d >= win_end) break;
                            if (!ops.deleted(k_terms[0], d)) {
                                const slot: usize = @intCast(d - first);
                                bits |= @as(transport.Mask, 1) << @as(u7, @intCast(slot));
                                win_scores[slot] += ops.score_frequency(row.term, d, row.batch.freqs[row.at]);
                            }
                            row.at += 1;
                        }
                    }
                    if (bits != 0) {
                        var count: usize = 0;
                        var present = bits;
                        while (present != 0) {
                            const slot: usize = @ctz(present);
                            present &= present - 1;
                            k_docs[count] = first + @as(u32, @intCast(slot));
                            k_scores[count] = win_scores[slot];
                            count += 1;
                        }
                        try k_consumer.consume(transport.Block.scored(k_docs[0..count], k_scores[0..count]));
                    }
                }
                for (k_rows) |*row| if (row.batch.docs.len != 0) {
                    try execution.charge(1);
                    row.live = try ops.next(row.term);
                };
            }

            inline fn runScalarMerge(
                k_rows: []Row,
                k_terms: []const *Term,
                k_groups: []const Group,
                k_minimum: u32,
                k_driver: ?usize,
                k_docs: []u32,
                k_scores: []f32,
                k_consumer: *transport.Consumer,
            ) !void {
                var used: usize = 0;
                candidates: while (true) {
                    try execution.charge(k_rows.len);
                    var candidate: u32 = std.math.maxInt(u32);
                    if (k_driver) |lead| {
                        candidate = k_rows[lead].doc();
                        if (candidate == std.math.maxInt(u32)) break;
                        for (k_rows, 0..) |*row, i| {
                            if (i == lead) continue;
                            try row.seek(candidate);
                            if (row.required and row.doc() != candidate) {
                                if (row.doc() == std.math.maxInt(u32)) break :candidates;
                                try k_rows[lead].seek(row.doc());
                                continue :candidates;
                            }
                        }
                    } else {
                        for (k_rows) |row| candidate = @min(candidate, row.doc());
                        if (candidate == std.math.maxInt(u32)) break;
                    }
                    var matches: usize = 0;
                    if (mode == .minimum) {
                        if (grouped) {
                            for (k_groups) |group| {
                                for (k_rows[group.start..group.end]) |row| if (row.doc() == candidate) {
                                    matches += 1;
                                    break;
                                };
                            }
                        } else for (k_rows) |row| if (row.doc() == candidate) {
                            matches += 1;
                        };
                    }
                    const eligible = (mode != .minimum or matches >= k_minimum) and !ops.deleted(k_terms[0], candidate);
                    var score: f32 = 0;
                    if (deferred) {
                        for (k_rows) |*row| {
                            const present = all_terms_required or row.doc() == candidate;
                            if (eligible) row.slots[used] = if (present) @intCast(row.at) else 255;
                            if (present) row.at += 1;
                        }
                    } else if (all_terms_required) {
                        for (k_rows) |*row| {
                            if (eligible) score += ops.score_frequency(row.term, candidate, row.batch.freqs[row.at]);
                            row.at += 1;
                        }
                    } else if (grouped) {
                        for (k_groups) |group| {
                            var subtotal: f32 = 0;
                            for (k_rows[group.start..group.end]) |*row| if (row.doc() == candidate) {
                                if (eligible) subtotal += ops.score_frequency(row.term, candidate, row.batch.freqs[row.at]);
                                row.at += 1;
                            };
                            score += subtotal;
                        }
                    } else for (k_rows) |*row| if (row.doc() == candidate) {
                        if (eligible) score += ops.score_frequency(row.term, candidate, row.batch.freqs[row.at]);
                        row.at += 1;
                    };
                    if (!eligible) continue;
                    k_docs[used] = candidate;
                    if (!deferred) k_scores[used] = score;
                    used += 1;
                    if (used == transport.capacity) {
                        try Deferred.emit(k_rows, k_groups, k_docs[0..used], k_scores[0..used], transport.fullMask(used), deferred, k_consumer);
                        used = 0;
                    }
                }
                if (used != 0) try Deferred.emit(k_rows, k_groups, k_docs[0..used], k_scores[0..used], transport.fullMask(used), deferred, k_consumer);
                for (k_rows) |*row| if (row.batch.docs.len != 0) {
                    try execution.charge(1);
                    row.live = try ops.next(row.term);
                };
            }
        };

        if (owned or (mode == .any and !grouped and driver != null)) {
            const driver_index = if (owned) alignment_lead else driver.?;
            if (try Kernels.runBlockIntersection(rows, terms, groups, scores[0..], driver_index, end, scope, consumer)) return;
            continue;
        }
        if (comptime !owned and mode == .any and !grouped and !deferred) {
            try Kernels.runBufferedWindowUnion(rows, terms, docs[0..], scores[0..], end, consumer);
            continue;
        }
        try Kernels.runScalarMerge(rows, terms, groups, minimum, driver, docs[0..], scores[0..], consumer);
    }
}

test "intersection restores sparse lead alignment before first follower decode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Probe = struct {
        it: formats.PostingsIterator,
        initial_nexts: usize = 0,
        fn next(self: *@This()) !bool {
            if (self.it.block_loaded < 0) self.initial_nexts += 1;
            return self.it.nextDoc();
        }
        fn advance(self: *@This(), target: u32) !bool {
            return self.it.advance(target);
        }
        fn bound(self: *@This()) !?scorer_api.ScoreBound {
            return .{ .score = 1, .end_doc = self.it.blockLastDoc().? };
        }
        fn deleted(_: *@This(), _: u32) bool {
            return false;
        }
        fn scoreFrequency(_: *@This(), _: u32, frequency: u32) f32 {
            return @floatFromInt(frequency);
        }
    };
    var docs: [1024]u32 = undefined;
    const freqs: [1024]u32 = @splat(1);
    for (&docs, 0..) |*doc, i| doc.* = @intCast(i);
    var dense_bytes: std.ArrayList(u8) = .empty;
    var sparse_bytes: std.ArrayList(u8) = .empty;
    var dense_positions_bytes: std.ArrayList(u8) = .empty;
    var sparse_positions_bytes: std.ArrayList(u8) = .empty;
    const dense_off = try @import("../../testing/postings.zig").appendPostings(&dense_bytes, &dense_positions_bytes, a, &docs, &freqs, &.{}, false);
    const sparse_off = try @import("../../testing/postings.zig").appendPostings(&sparse_bytes, &sparse_positions_bytes, a, &.{900}, &.{1}, &.{}, false);
    var dense = Probe{ .it = try formats.PostingsIterator.init(a, dense_bytes.items, dense_positions_bytes.items, dense_off, false) };
    var sparse = Probe{ .it = try formats.PostingsIterator.init(a, sparse_bytes.items, sparse_positions_bytes.items, sparse_off, false) };
    dense.it.doc_limit = 1024;
    sparse.it.doc_limit = 1024;
    const Sink = struct {
        count: usize = 0,
        fn consume(context: *anyopaque, block: transport.Block) !transport.Outcome {
            const self: *@This() = @ptrCast(@alignCast(context));
            for (block.docs, 0..) |doc, i| {
                try std.testing.expectEqual(@as(u32, 900), doc);
                try std.testing.expectEqual(@as(f32, 2), try block.score(i));
                self.count += 1;
            }
            return .{};
        }
    };
    var sink = Sink{};
    var consumer = transport.Consumer{ .context = &sink, .consume_fn = Sink.consume };
    try run(Probe, .{ .next = Probe.next, .advance = Probe.advance, .bound = Probe.bound, .deleted = Probe.deleted, .score_frequency = Probe.scoreFrequency }, a, &.{ &dense, &sparse }, 2, &consumer);
    try std.testing.expectEqual(@as(usize, 1), sink.count);
    try std.testing.expectEqual(@as(usize, 0), dense.initial_nexts);
    try std.testing.expectEqual(@as(usize, 1), sparse.initial_nexts);
}

// Independent arithmetic oracle; exercises the production owned kernel with
// actual encoded postings rather than a mock navigation implementation.
const OwnedProgressTest = struct {
    const Probe = struct {
        it: formats.PostingsIterator,
        factor: f32,
        scored: usize = 0,
        advances: usize = 0,
        competitive: bool = false,
        bound_checkpoint: ?*usize = null,
        initial_checkpoint: ?*usize = null,
        after_initial_limit: ?usize = null,
        expected_bound_delta: ?usize = null,
        skip_checkpoint: ?*const usize = null,
        fn next(self: *@This()) !bool {
            return self.it.nextDoc();
        }
        fn advance(self: *@This(), target: u32) !bool {
            if (self.skip_checkpoint) |checkpoint| if (self.it.block_loaded >= 0 and target > self.it.docs_buf[self.it.block_n - 1]) {
                // Publication and operator movement, with no skipped-span bill.
                try std.testing.expectEqual(checkpoint.* + 2, execution.current().?.work.load(.monotonic));
            };
            self.advances += 1;
            var wanted = target;
            const alive = while (try self.it.advance(wanted)) {
                if (deleted(self, self.it.doc())) {
                    wanted = self.it.doc() + 1;
                    continue;
                }
                break true;
            } else false;
            if (self.initial_checkpoint) |checkpoint| {
                const scope = execution.current().?;
                checkpoint.* = scope.work.load(.monotonic);
                if (self.after_initial_limit) |limit| scope.max_work = checkpoint.* + limit;
            }
            return alive;
        }
        fn bound(self: *@This()) !?scorer_api.ScoreBound {
            if (self.bound_checkpoint) |checkpoint| {
                const scope = execution.current().?;
                if (self.expected_bound_delta) |delta| try std.testing.expectEqual(self.initial_checkpoint.?.* + delta, scope.work.load(.monotonic));
                checkpoint.* = scope.work.load(.monotonic);
            }
            const block_maximum: f32 = if (self.competitive and self.it.block_loaded != 1) 32 else 5;
            return .{ .score = self.factor * block_maximum, .end_doc = self.it.blockLastDoc().? };
        }
        fn shallowBound(self: *@This(), target: u32) !scorer_api.ScoreBound {
            return switch (try self.it.shallowBlock(target)) {
                .exhausted => .{ .score = 0, .end_doc = std.math.maxInt(u32) },
                .unknown => unreachable, // Initial positioning already decoded compact lists.
                .block => |block| .{
                    .score = self.factor * @as(f32, if (self.competitive and block.index != 1) 32 else 5),
                    .end_doc = block.bounds.last_doc,
                },
            };
        }
        fn maximum(self: *@This()) f32 {
            return self.factor * @as(f32, if (self.competitive) 32 else 5);
        }
        fn deleted(_: *@This(), doc_id: u32) bool {
            return doc_id % 17 == 0;
        }
        fn scoreFrequency(self: *@This(), _: u32, frequency: u32) f32 {
            self.scored += 1;
            return self.factor * @as(f32, @floatFromInt(frequency));
        }
    };
    const ops = .{ .next = Probe.next, .advance = Probe.advance, .bound = Probe.bound, .shallowBound = Probe.shallowBound, .maximum = Probe.maximum, .deleted = Probe.deleted, .score_frequency = Probe.scoreFrequency };
    fn term(a: std.mem.Allocator, docs: []const u32, factor: f32) !*Probe {
        const freqs = try a.alloc(u32, docs.len);
        for (docs, freqs) |d, *f| f.* = d % 5 + 1;
        var bytes: std.ArrayList(u8) = .empty;
        var positions: std.ArrayList(u8) = .empty;
        const off = try @import("../../testing/postings.zig").appendPostings(&bytes, &positions, a, docs, freqs, &.{}, false);
        const p = try a.create(Probe);
        p.* = .{ .it = try formats.PostingsIterator.init(a, bytes.items, positions.items, off, false), .factor = factor };
        p.it.doc_limit = 100000;
        return p;
    }
    const Sink = struct {
        expected: []const u32,
        terms: []const *Probe,
        selected: bool,
        seen: usize = 0,
        scored: usize = 0,
        calls: usize = 0,
        cancel: ?*std.atomic.Value(bool) = null,
        fail: bool = false,
        threshold: f32 = -std.math.inf(f32),
        fn consume(context: *anyopaque, block: transport.Block) !transport.Outcome {
            const self: *@This() = @ptrCast(@alignCast(context));
            for (block.docs, 0..) |d, slot| {
                if (block.live & (@as(transport.Mask, 1) << @as(u7, @intCast(slot))) == 0) continue;
                try std.testing.expect(self.seen < self.expected.len);
                try std.testing.expectEqual(self.expected[self.seen], d);
                // Select only alternate survivors. A discarded slot must never
                // invoke scoreFrequency, and later slots must retain old freqs.
                if (!self.selected or self.seen % 2 == 0) {
                    var expected: f32 = 0;
                    for (self.terms) |term_ptr| expected += term_ptr.factor * @as(f32, @floatFromInt(d % 5 + 1));
                    try std.testing.expectEqual(expected, try block.score(slot));
                    self.scored += 1;
                }
                self.seen += 1;
            }
            self.calls += 1;
            if (self.fail) return error.TestConsumerFailure;
            if (self.cancel) |flag| flag.store(true, .release);
            return .{ .threshold = self.threshold };
        }
    };
};

test "competitive required driver retains optional slots logical windows and consumer contracts" {
    const Mode = enum { measure, exact, one_less, cancel, fail };
    for ([_]bool{ false, true }) |selected| {
        for (0..3) |rotation| {
            var measured: usize = 0;
            for ([_]Mode{ .measure, .exact, .one_less, .cancel, .fail }) |mode| {
                var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena.deinit();
                const a = arena.allocator();
                var driver_docs: [257]u32 = undefined;
                var other_docs: [387]u32 = undefined;
                var optional_docs: [129]u32 = undefined;
                for (&driver_docs, 0..) |*d, i| d.* = @intCast(i * 3);
                for (&other_docs, 0..) |*d, i| d.* = @intCast(i * 2);
                for (&optional_docs, 0..) |*d, i| d.* = @intCast(i * 5);
                const inputs = [_][]const u32{ &driver_docs, &other_docs, &optional_docs };
                const factors = [_]f32{ 5, 5, 0.5 };
                var terms: [3]*OwnedProgressTest.Probe = undefined;
                var ordered_inputs: [3][]const u32 = undefined;
                for (&terms, &ordered_inputs, 0..) |*term_ptr, *input, i| {
                    const index = (i + rotation) % 3;
                    input.* = inputs[index];
                    term_ptr.* = try OwnedProgressTest.term(a, input.*, factors[index]);
                }
                var flag = std.atomic.Value(bool).init(false);
                const Sink = struct {
                    terms: []const *OwnedProgressTest.Probe,
                    inputs: []const []const u32,
                    selected: bool,
                    seen: usize = 0,
                    calls: usize = 0,
                    loaded: [3]i64 = undefined,
                    cancel: ?*std.atomic.Value(bool),
                    fail: bool,
                    fn consume(context: *anyopaque, block: transport.Block) !transport.Outcome {
                        const self: *@This() = @ptrCast(@alignCast(context));
                        for (block.docs, 0..) |doc_id, slot| {
                            if (block.live & (@as(transport.Mask, 1) << @as(u7, @intCast(slot))) == 0) continue;
                            // Count only non-deleted intersections, independently
                            // of the kernel's masks and iterator positions.
                            var remaining = self.seen;
                            var expected_doc: u32 = 0;
                            while (remaining != 0 or expected_doc % 17 == 0) : (expected_doc += 6) {
                                if (expected_doc % 17 != 0) remaining -= 1;
                            }
                            try std.testing.expectEqual(expected_doc, doc_id);
                            if (!self.selected or self.seen % 2 == 0) {
                                var expected: f32 = 0;
                                for (self.terms, self.inputs) |term_ptr, input| {
                                    if (std.mem.indexOfScalar(u32, input, doc_id) != null)
                                        expected += term_ptr.factor * @as(f32, @floatFromInt(doc_id % 5 + 1));
                                }
                                try std.testing.expectEqual(expected, try block.score(slot));
                            }
                            self.seen += 1;
                        }
                        self.calls += 1;
                        for (self.terms, &self.loaded) |term_ptr, *loaded| loaded.* = term_ptr.it.block_loaded;
                        if (self.fail) return error.TestConsumerFailure;
                        if (self.cancel) |cancelled| cancelled.store(true, .release);
                        return .{ .threshold = 28 };
                    }
                };
                var sink = Sink{ .terms = &terms, .inputs = &ordered_inputs, .selected = selected, .cancel = if (mode == .cancel) &flag else null, .fail = mode == .fail };
                var consumer = transport.Consumer{ .context = &sink, .score_demand = if (selected) .selected else .all, .threshold = 28, .consume_fn = Sink.consume };
                var scope = execution.Scope{ .cancelled = &flag, .max_work = switch (mode) {
                    .exact => measured,
                    .one_less => measured - 1,
                    else => std.math.maxInt(usize),
                } };
                scope.enter();
                defer scope.leave();
                switch (mode) {
                    .one_less => try std.testing.expectError(error.QueryTooComplex, run(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, 1, &consumer)),
                    .cancel => try std.testing.expectError(error.SearchCancelled, run(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, 1, &consumer)),
                    .fail => try std.testing.expectError(error.TestConsumerFailure, run(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, 1, &consumer)),
                    else => try run(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, 1, &consumer),
                }
                if (mode == .measure) measured = scope.work.load(.monotonic);
                if (mode == .measure or mode == .exact) try std.testing.expectEqual(@as(usize, 121), sink.seen);
                if (mode == .cancel or mode == .fail) {
                    try std.testing.expectEqual(@as(usize, 1), sink.calls);
                    for (terms, sink.loaded) |term_ptr, loaded| try std.testing.expectEqual(loaded, term_ptr.it.block_loaded);
                }
            }
        }
    }
}

test "owned scored progress retains full frequency borrows across windows tails gaps and selected emission" {
    for ([_]bool{ false, true }) |selected| {
        for ([_]usize{ 1, 2, 3, 5 }) |arity| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const terms = try a.alloc(*OwnedProgressTest.Probe, arity);
            const sets = try a.alloc([]const u32, arity);
            for (terms, sets, 0..) |*term_ptr, *set, i| {
                var docs: std.ArrayList(u32) = .empty;
                for (0..1031) |d| {
                    // Unequal physical endpoints, partial tails, independent
                    // duplicate sets, and a sparse gap spanning full blocks.
                    if (i % 3 == 1 and (d % 3 != 0 or (d > 300 and d < 800))) continue;
                    if (i % 3 == 2 and d % 7 == 1) continue;
                    try docs.append(a, @intCast(d));
                }
                set.* = docs.items;
                const factor: f32 = if (i == 0) 16777216 else 1;
                term_ptr.* = try OwnedProgressTest.term(a, docs.items, factor);
            }
            var expected: std.ArrayList(u32) = .empty;
            for (sets[0]) |d| {
                if (d % 17 == 0) continue;
                var present = true;
                for (sets[1..]) |set| present = present and std.mem.indexOfScalar(u32, set, d) != null;
                if (present) try expected.append(a, d);
            }
            var sink = OwnedProgressTest.Sink{ .expected = expected.items, .terms = terms, .selected = selected };
            var consumer = transport.Consumer{ .context = &sink, .complete = true, .score_demand = if (selected) .selected else .all, .consume_fn = OwnedProgressTest.Sink.consume };
            try runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, terms, &consumer);
            try std.testing.expectEqual(expected.items.len, sink.seen);
            for (terms) |term_ptr| {
                if (selected) {
                    try std.testing.expectEqual(sink.scored, term_ptr.scored);
                } else {
                    // Pure eager scores can precede rejection by a later term.
                    try std.testing.expect(term_ptr.scored >= sink.scored);
                }
            }
        }
    }
}

test "owned scored progress real bound skips and failure publication" {
    var measured: usize = 0;
    const Mode = enum { measure, exact, one_less, prune, cancelled, callback_cancel, callback_fail };
    for ([_]Mode{ .measure, .exact, .one_less, .prune, .cancelled, .callback_cancel, .callback_fail }) |mode| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var docs: [259]u32 = undefined;
        for (&docs, 0..) |*d, i| d.* = @intCast(i * 2 + 1);
        const left = try OwnedProgressTest.term(a, &docs, 1);
        const right = try OwnedProgressTest.term(a, &docs, 2);
        const terms = [_]*OwnedProgressTest.Probe{ left, right };
        var expected: std.ArrayList(u32) = .empty;
        for (docs) |d| if (d % 17 != 0) {
            try expected.append(a, d);
        };
        var flag = std.atomic.Value(bool).init(mode == .cancelled);
        var sink = OwnedProgressTest.Sink{ .expected = expected.items, .terms = &terms, .selected = true, .cancel = if (mode == .callback_cancel) &flag else null, .fail = mode == .callback_fail };
        var consumer = transport.Consumer{ .context = &sink, .score_demand = .selected, .threshold = if (mode == .prune) 100 else -std.math.inf(f32), .consume_fn = OwnedProgressTest.Sink.consume };
        var scope = execution.Scope{ .cancelled = &flag, .max_work = switch (mode) {
            .exact => measured,
            .one_less => measured - 1,
            else => std.math.maxInt(usize),
        } };
        scope.enter();
        defer scope.leave();
        switch (mode) {
            .one_less => try std.testing.expectError(error.QueryTooComplex, runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, &consumer)),
            .cancelled, .callback_cancel => try std.testing.expectError(error.SearchCancelled, runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, &consumer)),
            .callback_fail => try std.testing.expectError(error.TestConsumerFailure, runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, &consumer)),
            else => try runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, &consumer),
        }
        if (mode == .measure) measured = scope.work.load(.monotonic);
        if (mode == .measure or mode == .exact) try std.testing.expectEqual(expected.items.len, sink.seen);
        if (mode == .prune) {
            try std.testing.expectEqual(@as(usize, 0), sink.seen);
            try std.testing.expectEqual(@as(usize, 0), left.scored);
            try std.testing.expect(left.advances + right.advances > 2);
        }
        if (mode == .cancelled) try std.testing.expectEqual(@as(usize, 0), sink.calls);
        if (mode == .callback_cancel or mode == .callback_fail) try std.testing.expectEqual(@as(usize, 1), sink.calls);
        if (mode == .one_less or mode == .cancelled or mode == .callback_cancel or mode == .callback_fail) {
            for (terms) |term_ptr| try std.testing.expect(term_ptr.it.failed);
        }
    }
}

test "owned scored progress reborrows consumer scope and scores under the consumer child scope" {
    // A deleted row ends a partial output at the window boundary; stride 17
    // emits a full transport batch before the same physical window exits.
    for ([_]u32{ 2, 17 }) |stride| {
        for ([_]bool{ false, true }) |selected| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var docs: [259]u32 = undefined;
            for (&docs, 0..) |*doc_id, i| doc_id.* = @as(u32, @intCast(i)) * stride + 1;
            const terms = [_]*OwnedProgressTest.Probe{
                try OwnedProgressTest.term(a, &docs, 1),
                try OwnedProgressTest.term(a, &docs, 2),
            };
            const Sink = struct {
                child: execution.Scope = .{ .cancelled = null, .max_work = 0, .local_only = true },
                cancelled: std.atomic.Value(bool) = .init(true),
                selected: bool,
                entered: bool = false,
                calls: usize = 0,
                fn consume(context: *anyopaque, block: transport.Block) !transport.Outcome {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.calls += 1;
                    self.child.cancelled = &self.cancelled;
                    self.child.enter();
                    self.entered = true;
                    // Deferred scoring belongs to the consumer's current child,
                    // never the scope borrowed earlier by the posting producer.
                    if (self.selected) try std.testing.expectError(error.SearchCancelled, block.score(0));
                    self.cancelled.store(false, .release);
                    const expected: f32 = 3 * @as(f32, @floatFromInt(block.docs[0] % 5 + 1));
                    try std.testing.expectEqual(expected, try block.score(0));
                    // Keep the child active after this callback. Its owner lives
                    // outside the producer, and further work must see its limit.
                    return .{};
                }
            };
            var parent = execution.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize), .local_only = true };
            parent.enter();
            defer parent.leave();
            var sink = Sink{ .selected = selected };
            defer if (sink.entered) sink.child.leave();
            var consumer = transport.Consumer{ .context = &sink, .score_demand = if (selected) .selected else .all, .consume_fn = Sink.consume };
            try std.testing.expectError(error.QueryTooComplex, runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, &consumer));
            try std.testing.expectEqual(@as(usize, 1), sink.calls);
            try std.testing.expectEqual(@as(usize, 0), sink.child.work.load(.monotonic));
            try std.testing.expect(parent.work.load(.monotonic) > 0);
            for (terms) |term_ptr| try std.testing.expect(term_ptr.it.failed);
        }
    }
}

test "owned scored progress positioned entry advances lead once and retains follower first unread" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const docs = [_]u32{ 1, 3, 5, 7, 9 };
    const left = try OwnedProgressTest.term(a, &docs, 1);
    const right = try OwnedProgressTest.term(a, &docs, 2);
    try std.testing.expect(try left.it.nextDoc());
    try std.testing.expect(try right.it.nextDoc());
    const terms = [_]*OwnedProgressTest.Probe{ left, right };
    var sink = OwnedProgressTest.Sink{ .expected = docs[1..], .terms = &terms, .selected = true };
    var consumer = transport.Consumer{ .context = &sink, .complete = true, .consume_fn = OwnedProgressTest.Sink.consume };
    try runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, &consumer);
    try std.testing.expectEqual(@as(usize, 4), sink.seen);
    try std.testing.expect(!try left.it.nextDoc());
}

test "owned scored progress threshold feedback preserves selected skips and eager global bounds" {
    for ([_]bool{ false, true }) |selected| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var docs: [259]u32 = undefined;
        for (&docs, 0..) |*d, i| d.* = @intCast(i * 2 + 1);
        const left = try OwnedProgressTest.term(a, &docs, 1);
        const right = try OwnedProgressTest.term(a, &docs, 2);
        left.competitive = true;
        right.competitive = true;
        const terms = [_]*OwnedProgressTest.Probe{ left, right };
        var expected: std.ArrayList(u32) = .empty;
        for (docs, 0..) |d, i| {
            // Selected keeps the next physical proof: bound15 loses to30.
            // Eager retains one lead block and uses the follower global64
            // plus lead bound5. Extra visits are legal; scores stay exact.
            if (selected and i >= 128 and i < 256) continue;
            if (d % 17 != 0) try expected.append(a, d);
        }
        var sink = OwnedProgressTest.Sink{ .expected = expected.items, .terms = &terms, .selected = selected, .threshold = 30 };
        var consumer = transport.Consumer{ .context = &sink, .score_demand = if (selected) .selected else .all, .consume_fn = OwnedProgressTest.Sink.consume };
        try runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, &consumer);
        try std.testing.expectEqual(expected.items.len, sink.seen);
        try std.testing.expectEqual(@as(usize, if (selected) 2 else 3), sink.calls);
        for (terms) |term_ptr| {
            try std.testing.expectEqual(sink.scored, term_ptr.scored);
            try std.testing.expectEqual(@as(i32, 2), term_ptr.it.block_loaded);
        }
        try std.testing.expect(left.advances + right.advances >= 3);
    }
}

test "owned scored progress discovery short circuits rare medium mismatch before dense refill" {
    for ([_]bool{ false, true }) |selected| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var rare_docs: [129]u32 = undefined;
        var medium_docs: [129]u32 = undefined;
        var dense_docs: [3000]u32 = undefined;
        for (rare_docs[0..128], medium_docs[0..128], 0..) |*rare, *medium, i| {
            rare.* = @intCast(i);
            medium.* = @intCast(i);
        }
        rare_docs[128] = 1000;
        medium_docs[128] = 2000;
        for (&dense_docs, 0..) |*d, i| d.* = @intCast(i);
        const rare = try OwnedProgressTest.term(a, &rare_docs, 1);
        const medium = try OwnedProgressTest.term(a, &medium_docs, 2);
        const dense = try OwnedProgressTest.term(a, &dense_docs, 3);
        const terms = [_]*OwnedProgressTest.Probe{ rare, medium, dense };
        var expected: std.ArrayList(u32) = .empty;
        for (0..128) |i| if (i % 17 != 0) {
            try expected.append(a, @intCast(i));
        };
        var sink = OwnedProgressTest.Sink{ .expected = expected.items, .terms = &terms, .selected = selected };
        var consumer = transport.Consumer{ .context = &sink, .complete = true, .score_demand = if (selected) .selected else .all, .consume_fn = OwnedProgressTest.Sink.consume };
        try runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, &consumer);
        try std.testing.expectEqual(expected.items.len, sink.seen);
        // The common first window is delivered before refill. Metadata fixes
        // the tail window, but medium rejects its only candidate before dense
        // is moved. Earlier terms may score candidates later rejected by AND.
        try std.testing.expectEqual(@as(usize, 1), sink.calls);
        try std.testing.expectEqual(@as(usize, 1), dense.advances);
        try std.testing.expectEqual(@as(i32, 0), dense.it.block_loaded);
        try std.testing.expect(rare.it.exhausted);
        try std.testing.expectEqual(sink.scored, dense.scored);
        try std.testing.expect(rare.scored >= sink.scored and medium.scored >= sink.scored);
    }
}

test "owned scored progress physical preparation charges only performed movement" {
    for ([_]u32{ 5, 1000 }) |last| {
        for ([_]bool{ false, true }) |one_less_preparation| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const rare_docs = [_]u32{ 1, last };
            var medium_docs: std.ArrayList(u32) = .empty;
            var dense_docs: std.ArrayList(u32) = .empty;
            for (2..@min(last, 32)) |d| try medium_docs.append(a, @intCast(d));
            try medium_docs.append(a, last);
            for (1..@min(last, 64)) |d| try dense_docs.append(a, @intCast(d));
            try dense_docs.append(a, last);
            // These initial physical blocks already overlap. Membership is
            // intentionally not discovered before the bound check, so there
            // are no synthetic charges for the removed exact-alignment seeks.
            const rare = try OwnedProgressTest.term(a, &rare_docs, 1);
            const medium = try OwnedProgressTest.term(a, medium_docs.items, 2);
            const dense = try OwnedProgressTest.term(a, dense_docs.items, 3);
            const terms = [_]*OwnedProgressTest.Probe{ rare, medium, dense };
            var initial: usize = 0;
            var bound: usize = 0;
            dense.initial_checkpoint = &initial;
            dense.after_initial_limit = if (one_less_preparation) terms.len - 1 else null;
            dense.expected_bound_delta = terms.len;
            dense.bound_checkpoint = &bound;
            rare.skip_checkpoint = &bound;
            var sink = OwnedProgressTest.Sink{ .expected = &.{}, .terms = &terms, .selected = true };
            var consumer = transport.Consumer{ .context = &sink, .threshold = 100, .consume_fn = OwnedProgressTest.Sink.consume };
            var scope = execution.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize) };
            scope.enter();
            defer scope.leave();
            if (one_less_preparation) {
                try std.testing.expectError(error.QueryTooComplex, runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, &consumer));
                try std.testing.expectEqual(@as(usize, 0), rare.advances);
                for (terms) |term_ptr| try std.testing.expect(term_ptr.it.failed);
            } else {
                try runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, &consumer);
                try std.testing.expectEqual(@as(usize, 1), rare.advances);
                try std.testing.expect(rare.it.exhausted);
                // First physical skip reaches EOF: publication1 + owner1 +
                // actual posting advance1, and no later skipped-prefix charge.
                try std.testing.expectEqual(bound + 3, scope.work.load(.monotonic));
            }
            try std.testing.expectEqual(@as(usize, 0), sink.calls);
        }
    }
}

test "owned scored progress deleted follower tail stops before another lead decode" {
    for ([_]bool{ false, true }) |selected| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var lead_docs: [257]u32 = undefined;
        var follower_docs: [257]u32 = undefined;
        for (&lead_docs, 0..) |*doc, i| doc.* = @intCast(i);
        for (follower_docs[0..128], 0..) |*doc, i| doc.* = @intCast(i);
        for (follower_docs[128..], 0..) |*doc, i| doc.* = @intCast(136 + i * 17);
        const lead = try OwnedProgressTest.term(a, &lead_docs, 1);
        const follower = try OwnedProgressTest.term(a, &follower_docs, 2);
        const terms = [_]*OwnedProgressTest.Probe{ lead, follower };
        var expected: std.ArrayList(u32) = .empty;
        for (0..128) |i| if (i % 17 != 0) {
            try expected.append(a, @intCast(i));
        };
        var sink = OwnedProgressTest.Sink{ .expected = expected.items, .terms = &terms, .selected = selected };
        var consumer = transport.Consumer{ .context = &sink, .complete = true, .score_demand = if (selected) .selected else .all, .consume_fn = OwnedProgressTest.Sink.consume };
        try runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, &consumer);
        try std.testing.expectEqual(expected.items.len, sink.seen);
        // The second follower block has a valid bound but only deleted rows.
        // Native advance reaches global EOF; the unneeded third lead block
        // must remain unread, so its failure/budget cannot alter termination.
        try std.testing.expect(follower.it.exhausted);
        try std.testing.expectEqual(@as(i32, 1), lead.it.block_loaded);
        for (terms) |term_ptr| try std.testing.expect(!term_ptr.it.failed);
    }
}

test "owned scored progress follower EOF preserves prior survivors through later terms" {
    for ([_]bool{ false, true }) |selected| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var lead_docs: [257]u32 = undefined;
        var follower_docs: [257]u32 = undefined;
        var last_docs: [300]u32 = undefined;
        for (&lead_docs, 0..) |*doc, i| doc.* = @intCast(1 + i * 10);
        for (follower_docs[0..256], 0..) |*doc, i| doc.* = @intCast(1 + i);
        follower_docs[256] = 272; // Deleted tail after two blocks of survivors.
        for (&last_docs, 0..) |*doc, i| doc.* = @intCast(1 + i * 5);
        const terms = [_]*OwnedProgressTest.Probe{
            try OwnedProgressTest.term(a, &lead_docs, 1),
            try OwnedProgressTest.term(a, &follower_docs, 2),
            try OwnedProgressTest.term(a, &last_docs, 3),
        };
        var expected: std.ArrayList(u32) = .empty;
        for (lead_docs) |doc| if (doc <= 256 and doc % 17 != 0) {
            try expected.append(a, doc);
        };
        var sink = OwnedProgressTest.Sink{ .expected = expected.items, .terms = &terms, .selected = selected };
        var consumer = transport.Consumer{ .context = &sink, .complete = true, .score_demand = if (selected) .selected else .all, .consume_fn = OwnedProgressTest.Sink.consume };
        try runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, &consumer);
        try std.testing.expectEqual(expected.items.len, sink.seen);
        try std.testing.expect(terms[1].it.exhausted);
        try std.testing.expectEqual(@as(i32, 0), terms[0].it.block_loaded);
        for (terms) |term_ptr| try std.testing.expect(!term_ptr.it.failed);
    }
}

test "ZS-361 runIndependent shallowBound early EOF exhausts lead and follower cursors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Lead has smaller df=129 ([0..127, 1000]); follower has larger df=256 ([0..255]).
    // After consuming block 0 [0..127], lead moves to doc 1000 and follower's shallowBound(1000) returns .exhausted!
    var lead_docs: [129]u32 = undefined;
    for (lead_docs[0..128], 0..) |*d, i| d.* = @intCast(i);
    lead_docs[128] = 1000;
    var follower_docs: [256]u32 = undefined;
    for (&follower_docs, 0..) |*d, i| d.* = @intCast(i);
    const lead = try OwnedProgressTest.term(a, &lead_docs, 1);
    const follower = try OwnedProgressTest.term(a, &follower_docs, 2);
    const terms = [_]*OwnedProgressTest.Probe{ lead, follower };
    var expected: std.ArrayList(u32) = .empty;
    for (0..128) |i| if (i % 17 != 0) try expected.append(a, @intCast(i));
    var sink = OwnedProgressTest.Sink{ .expected = expected.items, .terms = &terms, .selected = true };
    var consumer = transport.Consumer{ .context = &sink, .complete = true, .score_demand = .selected, .consume_fn = OwnedProgressTest.Sink.consume };
    try runIndependent(OwnedProgressTest.Probe, OwnedProgressTest.ops, a, &terms, &consumer);
    try std.testing.expectEqual(expected.items.len, sink.seen);
    try std.testing.expect(lead.it.exhausted);
    try std.testing.expect(follower.it.exhausted);
    try std.testing.expect(!try lead.it.nextDoc());
    try std.testing.expect(!try follower.it.nextDoc());
}
