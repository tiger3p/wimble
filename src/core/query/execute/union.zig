//! Arbitrary-N ordered union with persistent competitive pivot state.
const allocation_test_mod = @import("../../testing/allocations.zig");
const scorer_api = @import("scorer.zig");
const transport = @import("stream.zig");
const block_union_mod = @import("block_union.zig");
const execution_mod = @import("../../runtime/execution.zig");

// Test-only module dependencies.
const test_bitmap = @import("bitmap_cursor.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

const ScoreAccumulator = struct {
    sum: f32 = 0,
    maximum: f32 = 0,
    fn add(self: *@This(), contribution: f32) void {
        self.sum += contribution;
        self.maximum = @max(self.maximum, contribution);
    }
    fn finish(self: @This(), tie: ?f32) f32 {
        return if (tie) |value| self.maximum + value * (self.sum - self.maximum) else self.sum;
    }
};

pub fn Operator(comptime Term: type, comptime functions: anytype, comptime direct_terms: bool) type {
    return OperatorWithBufferedScores(Term, functions, direct_terms, true);
}

/// Compile-time membership demand covers terminal and borrowed buffers;
/// scalar scoring remains available for impure/provider fallbacks.
pub fn OperatorWithBufferedScores(comptime Term: type, comptime functions: anytype, comptime direct_terms: bool, comptime buffered_scores: bool) type {
    comptime std.debug.assert(buffered_scores or !direct_terms);
    return struct {
        const Self = @This();
        const Child = if (direct_terms) *Term else scorer_api.Scorer;
        const ChildState = enum { needs_advance, positioned, exhausted };
        fn BufferFor(comptime scoring: bool) type {
            return struct {
                first: u32,
                end: u64,
                bits: transport.Mask,
                accumulators: if (scoring) [transport.capacity]ScoreAccumulator else void,
                counts: [transport.capacity]u32,
                values: if (scoring) [transport.capacity]f32 else void,
                bounds: if (scoring) [transport.capacity / 64]f32 else void,
            };
        }
        const Buffer = BufferFor(buffered_scores);
        const no_scores: [transport.capacity]f32 = @splat(0);
        allocator: Allocator,
        global_maxima: []f32,
        scorers: []Child,
        /// A consumed match needs another advance; exhausted never advances.
        states: []ChildState,
        pivot_order: []usize,
        pivot_bounds: []scorer_api.ScoreBound,
        // Preserve ordering across pull-style competitive calls. Ordinary cursor
        // movement invalidates it; only consumed children need repair otherwise.
        pivot_active: ?usize = null,
        cur_doc: u32 = std.math.maxInt(u32),
        cur_score: f32 = 0,
        score_ready: bool = false,
        exhausted: bool = false,
        cur_matches: u32 = 0,
        minimum_matches: u32 = 1,
        tie_breaker: ?f32 = null,
        buffer: ?*Buffer = null,
        buffer_active: bool = false,

        pub fn create(arena: Allocator, scorers: []const scorer_api.Scorer) !scorer_api.Scorer {
            return createWithCompetition(arena, scorers, true);
        }
        pub fn createWithCompetition(arena: Allocator, scorers: []const scorer_api.Scorer, comptime competition: bool) !scorer_api.Scorer {
            return createWithPolicy(arena, scorers, competition, competition);
        }
        pub fn createWithPolicy(arena: Allocator, scorers: []const scorer_api.Scorer, comptime competition: bool, comptime streaming: bool) !scorer_api.Scorer {
            comptime std.debug.assert(buffered_scores or !competition);
            const ds = try arena.create(Self);
            const children = try arena.alloc(Child, scorers.len);
            for (scorers, children) |sc, *child| {
                if (direct_terms) child.* = sc.native(Term).? else child.* = sc;
            }
            ds.* = .{
                .allocator = arena,
                .global_maxima = if (competition and direct_terms) try arena.alloc(f32, scorers.len) else &.{},
                .scorers = children,
                .states = try arena.alloc(ChildState, scorers.len),
                .pivot_order = if (competition) try arena.alloc(usize, scorers.len) else &.{},
                .pivot_bounds = if (competition) try arena.alloc(scorer_api.ScoreBound, scorers.len) else &.{},
            };
            @memset(ds.states, .needs_advance);
            if (comptime competition and direct_terms) {
                for (ds.scorers, ds.global_maxima) |term, *maximum| maximum.* = functions.maximum(term);
            }
            var df_sum: u64 = 0;
            var pure_score = true;
            for (scorers) |*sc| {
                df_sum += sc.approx_df;
                pure_score = pure_score and sc.pure_score;
            }
            return scorer_api.Scorer.initNative(ds, if (direct_terms) .term_union else if (buffered_scores) .sum else .membership_sum, .{
                .approx_df = @intCast(@min(df_sum, std.math.maxInt(u32))),
                .nextFn = Self.next,
                .advanceFn = Self.advance,
                .docFn = Self.doc,
                .scoreFn = Self.score,
                .boundFn = Self.bound,
                .competitiveFn = if (competition) Self.competitive else null,
                .streamFn = if (streaming and pure_score) (if (competition) Self.stream else Self.streamAll) else null,
                .block_stream = streaming and pure_score,
                .windowFn = if (!streaming and pure_score) Self.bufferWindow else null,
                .pure_score = pure_score,
            });
        }

        fn streamScore(context: *anyopaque, _: usize) anyerror!f32 {
            return Self.score(context);
        }
        fn streamAll(context: *anyopaque, consumer: *transport.Consumer) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.exhausted) return;
            // Noncompetitive consumers use the existing bounded accumulation
            // kernel without rebuilding a pivot or emitting singleton blocks.
            return self.streamBuffered(consumer);
        }
        pub fn stream(context: *anyopaque, consumer: *transport.Consumer) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.exhausted) return;
            if (consumer.complete and consumer.score_demand == .all) return self.streamBuffered(consumer);
            if (comptime direct_terms) {
                if (self.tie_breaker == null) return block_union_mod.run(Term, functions, self.allocator, self.scorers, self.minimum_matches, consumer);
            }
            // Pure terminal consumers need every candidate's score. Accumulate
            // child contributions once per bounded document window, in original
            // child order, instead of rebuilding a WAND pivot for each document.
            // Filtering consumers keep demand-driven scoring below.
            if (consumer.score_demand == .all) return self.streamBuffered(consumer);
            while (try Self.competitive(self, consumer.threshold)) {
                const docs = [_]u32{self.cur_doc};
                try consumer.consume(.{ .docs = &docs, .live = 1, .score_context = self, .score_fn = streamScore });
            }
        }

        /// The same accumulation kernel serves a terminal stream and a borrowed
        /// cursor window. Only the latter retains its workspace in the arena.
        fn fillBuffer(self: *Self, comptime scoring: bool, buffer: *BufferFor(scoring), first: u32, comptime with_bounds: bool) !void {
            if (comptime !scoring) {
                if (self.minimum_matches <= 1) return self.fillBufferKernel(scoring, true, buffer, first, with_bounds);
            } else {
                if (self.minimum_matches <= 1 and self.tie_breaker == null) return self.fillBufferKernel(scoring, true, buffer, first, with_bounds);
            }
            return self.fillBufferKernel(scoring, false, buffer, first, with_bounds);
        }

        fn fillBufferKernel(self: *Self, comptime scoring: bool, comptime any_match: bool, buffer: *BufferFor(scoring), first: u32, comptime with_bounds: bool) !void {
            comptime std.debug.assert(!with_bounds or scoring);
            try execution_mod.charge(self.scorers.len);
            buffer.first = first;
            buffer.end = @min(@as(u64, first) + transport.capacity, std.math.maxInt(u32));
            buffer.bits = 0;
            // Plain OR needs only presence and a sum. The existing output
            // array owns that sum; count and dismax state stay untouched.
            if (scoring and any_match) @memset(&buffer.values, 0);
            if (with_bounds) buffer.bounds = @splat(0);
            for (self.scorers, 0..) |*child, index| {
                while (self.states[index] != .exhausted) {
                    const doc_id = childDoc(child);
                    if (doc_id >= buffer.end) break;
                    if (doc_id < buffer.first) return error.CorruptFile;
                    if (comptime direct_terms) {
                        const batch = try child.*.it.currentBlockBefore(buffer.end);
                        try execution_mod.charge(batch.docs.len - 1);
                        for (batch.docs, batch.freqs) |candidate_id, frequency| {
                            if (functions.deleted(child.*, candidate_id)) continue;
                            recordScore(scoring, any_match, buffer, @intCast(candidate_id - buffer.first), functions.score_frequency(child.*, candidate_id, frequency));
                        }
                        self.states[index] = if (try childNext(child)) .positioned else .exhausted;
                        continue;
                    }
                    if (comptime !direct_terms) {
                        if (child.windowFn) |get_window| if (try get_window(child.ctx)) |window| {
                            if (window.first > doc_id or window.end_doc < doc_id or
                                @as(u64, window.end_doc) - window.first >= 64 or
                                window.scores.len <= window.end_doc - window.first) return error.CorruptFile;
                            const stop = @min(buffer.end, @as(u64, window.end_doc) + 1);
                            const width: u32 = @intCast(stop - window.first);
                            var bits = window.bits & (@as(u64, std.math.maxInt(u64)) << @as(u6, @intCast(doc_id - window.first)));
                            if (width < 64) bits &= (@as(u64, 1) << @as(u6, @intCast(width))) - 1;
                            if (any_match and !scoring) {
                                // The exact child mask already proves membership.
                                // Rebase through doc_id, which lies in both views;
                                // window.first may precede the parent's first.
                                buffer.bits |= @as(transport.Mask, bits >> @as(u6, @intCast(doc_id - window.first))) << @as(u7, @intCast(doc_id - buffer.first));
                            } else {
                                while (bits != 0) {
                                    const bit: usize = @ctz(bits);
                                    bits &= bits - 1;
                                    const slot: usize = @intCast(window.first + bit - buffer.first);
                                    recordScore(scoring, any_match, buffer, slot, if (scoring) window.scores[bit] else 0);
                                }
                            }
                            self.states[index] = if (try childAdvance(child, @intCast(stop))) .positioned else .exhausted;
                            continue;
                        };
                    }
                    recordScore(scoring, any_match, buffer, @intCast(doc_id - buffer.first), if (scoring) childScore(child) else 0);
                    self.states[index] = if (try childNext(child)) .positioned else .exhausted;
                }
            }
            // Presence proves plain OR's minimum. Scored borrowed windows
            // still prepare the bound from their finished output values.
            if (any_match and !with_bounds) return;
            var present = buffer.bits;
            while (present != 0) {
                const slot: usize = @ctz(present);
                present &= present - 1;
                if (!any_match) {
                    if (buffer.counts[slot] < self.minimum_matches) {
                        buffer.bits &= ~(@as(transport.Mask, 1) << @as(u7, @intCast(slot)));
                        continue;
                    }
                    if (scoring) buffer.values[slot] = buffer.accumulators[slot].finish(self.tie_breaker);
                }
                if (scoring and with_bounds) {
                    const value = buffer.values[slot];
                    buffer.bounds[slot / 64] = if (std.math.isFinite(value) and value >= 0)
                        @max(buffer.bounds[slot / 64], value)
                    else
                        std.math.inf(f32);
                }
            }
        }

        fn streamBuffered(self: *Self, consumer: *transport.Consumer) !void {
            var buffer: Buffer = undefined;
            var docs: [transport.capacity]u32 = undefined;
            while (try self.minDoc()) |first| {
                // Window-scoped competitive gate: only children with a
                // document inside this window can contribute, so the
                // disjunction upper bound over those children bounds every
                // score the window can produce. Skip the whole window when
                // that bound stays strictly below the collector threshold:
                // equality survives exactly like the demand-driven WAND.
                // Bounds that do not cover the window, a non-positive
                // threshold, or a missing bound fail open to full streaming.
                const window_end: u32 = @intCast(@min(@as(u64, first) + transport.capacity, std.math.maxInt(u32)));
                if (consumer.threshold != -std.math.inf(f32) and consumer.threshold > 0) {
                    try execution_mod.charge(self.scorers.len);
                    var upper: f32 = 0;
                    var boundable = true;
                    for (self.scorers, 0..) |*child, index| {
                        if (self.states[index] == .exhausted) continue;
                        if (childDoc(child) >= window_end) continue;
                        var part: f32 = 0;
                        if (comptime direct_terms) {
                            // A child contributes once per document, so its
                            // window ceiling is the max block bound covering
                            // the window. Walk the skip directory without
                            // moving the cursor; a long walk fails open.
                            var step = try functions.shallowBound(child.*, childDoc(child));
                            part = step.score;
                            var walks: usize = 0;
                            while (step.end_doc < window_end - 1 and step.end_doc != std.math.maxInt(u32)) {
                                walks += 1;
                                if (walks > 16) {
                                    boundable = false;
                                    break;
                                }
                                step = try functions.shallowBound(child.*, step.end_doc + 1);
                                part = @max(part, step.score);
                            }
                            if (!boundable) break;
                        } else {
                            const child_bound = (try childBound(child)) orelse {
                                boundable = false;
                                break;
                            };
                            if (child_bound.end_doc < window_end - 1) {
                                boundable = false;
                                break;
                            }
                            part = child_bound.score;
                        }
                        // The scorer combines child scores in f32 and in this
                        // order. Round every bound addition upward so this
                        // ceiling cannot fall below a score that ties the
                        // collector threshold after f32 rounding.
                        upper = scorer_api.ScoreBound.add(upper, part);
                    }
                    if (boundable and upper < consumer.threshold) {
                        for (self.scorers, 0..) |*child, index| {
                            if (self.states[index] == .exhausted or childDoc(child) >= window_end) continue;
                            self.states[index] = if (try childAdvance(child, window_end)) .positioned else .exhausted;
                        }
                        continue;
                    }
                }
                try self.fillBuffer(buffered_scores, &buffer, first, false);
                if (!buffered_scores and try consumer.consumeMembership(first, buffer.bits)) continue;
                var present = buffer.bits;
                var length: usize = 0;
                while (present != 0) {
                    const slot: usize = @ctz(present);
                    present &= present - 1;
                    docs[length] = first + @as(u32, @intCast(slot));
                    // Ascending slots make in-place compaction safe: no future
                    // live source is overwritten by an earlier destination.
                    if (buffered_scores) buffer.values[length] = buffer.values[slot];
                    length += 1;
                }
                try consumer.consume(transport.Block.scored(docs[0..length], if (buffered_scores) buffer.values[0..length] else no_scores[0..length]));
            }
            self.exhausted = true;
            self.cur_doc = std.math.maxInt(u32);
        }

        fn takeBuffered(self: *Self, target: u32) bool {
            if (!self.buffer_active) return false;
            const buffer = self.buffer.?;
            if (@as(u64, target) >= buffer.end) {
                self.buffer_active = false;
                return false;
            }
            std.debug.assert(target >= buffer.first);
            buffer.bits &= @as(transport.Mask, std.math.maxInt(transport.Mask)) << @as(u7, @intCast(target - buffer.first));
            if (buffer.bits == 0) {
                self.buffer_active = false;
                return false;
            }
            const slot: usize = @ctz(buffer.bits);
            self.cur_doc = buffer.first + @as(u32, @intCast(slot));
            // The plain policy never initializes counts: presence itself
            // proves the immutable minimum, for membership and simple sums.
            self.cur_matches = if (self.minimum_matches <= 1 and (!buffered_scores or self.tie_breaker == null)) 1 else buffer.counts[slot];
            self.cur_score = if (buffered_scores) buffer.values[slot] else 0;
            self.score_ready = true;
            return true;
        }

        pub fn bufferWindow(context: *anyopaque) anyerror!?scorer_api.ScoreWindow {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.exhausted or self.cur_doc == std.math.maxInt(u32)) return null;
            if (!self.buffer_active) {
                if (self.buffer == null) self.buffer = try self.allocator.create(Buffer);
                // gather consumed the current match logically, but every live
                // child is already physically positioned at/after cur_doc.
                // Restore that state without an inclusive no-op seek. The fill
                // keeps its work/cancellation charge and owns actual movement.
                for (self.states) |*state| {
                    if (state.* == .needs_advance) state.* = .positioned;
                }
                try self.fillBuffer(buffered_scores, self.buffer.?, self.cur_doc, buffered_scores);
                self.buffer_active = true;
                if (!self.takeBuffered(self.cur_doc)) return error.CorruptFile;
            }
            const buffer = self.buffer.?;
            const word: usize = (self.cur_doc - buffer.first) / 64;
            const offset = word * 64;
            const first = buffer.first + @as(u32, @intCast(offset));
            const end = @min(@as(u64, first) + 64, buffer.end);
            return .{ .first = first, .end_doc = @intCast(end - 1), .bits = @truncate(buffer.bits >> @as(u7, @intCast(offset))), .scores = if (buffered_scores) buffer.values[offset..][0..@intCast(end - first)] else no_scores[0..@intCast(end - first)], .upper = if (buffered_scores) buffer.bounds[word] else 0 };
        }

        inline fn recordScore(comptime scoring: bool, comptime any_match: bool, buffer: *BufferFor(scoring), slot: usize, value: f32) void {
            const bit = @as(transport.Mask, 1) << @as(u7, @intCast(slot));
            if (any_match) {
                buffer.bits |= bit;
                if (scoring) buffer.values[slot] += value;
                return;
            }
            if (buffer.bits & bit == 0) {
                if (scoring) buffer.accumulators[slot] = .{};
                buffer.counts[slot] = 0;
                buffer.bits |= bit;
            }
            if (scoring) buffer.accumulators[slot].add(value);
            buffer.counts[slot] += 1;
        }

        fn childDoc(child: *const Child) u32 {
            if (direct_terms) return child.*.it.doc();
            return child.doc();
        }
        fn childScore(child: *const Child) f32 {
            if (direct_terms) return functions.score(child.*);
            return child.score();
        }
        fn childNext(child: *Child) anyerror!bool {
            if (direct_terms) {
                try execution_mod.charge(1);
                return functions.next(child.*);
            }
            return child.next();
        }
        fn childAdvance(child: *Child, target: u32) anyerror!bool {
            if (direct_terms) {
                try execution_mod.charge(1);
                return functions.advance(child.*, target);
            }
            return child.advance(target);
        }
        fn childBound(child: *Child) anyerror!?scorer_api.ScoreBound {
            if (direct_terms) {
                const value = (try functions.bound(child.*)) orelse return null;
                if (value.end_doc < childDoc(child) or !std.math.isFinite(value.score) or value.score < 0) return null;
                return value;
            }
            return child.bound();
        }

        pub fn bound(ctx: *anyopaque) anyerror!?scorer_api.ScoreBound {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.buffer_active) {
                const buffer = self.buffer.?;
                const word: usize = (self.cur_doc - buffer.first) / 64;
                return .{ .score = if (buffered_scores) buffer.bounds[word] else 0, .end_doc = @intCast(@min(buffer.end, @as(u64, buffer.first) + (word + 1) * 64) - 1) };
            }
            var result = scorer_api.ScoreBound{ .score = 0, .end_doc = std.math.maxInt(u32) - 1 };
            for (self.scorers, 0..) |*child, i| {
                if (self.states[i] == .exhausted) continue;
                if (childDoc(child) > self.cur_doc) {
                    // This child contributes zero until its next posting. Its later
                    // block must not shorten another child's bound incorrectly.
                    result.end_doc = @min(result.end_doc, childDoc(child) - 1);
                    continue;
                }
                const window = (try childBound(child)) orelse return null;
                result.end_doc = @min(result.end_doc, window.end_doc);
                result.refresh_after = @min(result.refresh_after, window.refresh_after);
                result.score = scorer_api.ScoreBound.add(result.score, window.score);
            }
            // dismax(tie in 0..1) is bounded by the nonnegative sum. Reserve another
            // upward step for max + tie * (sum - max), without changing score order.
            if (self.tie_breaker != null) result.score = scorer_api.ScoreBound.add(result.score, 0);
            return result;
        }

        fn pivotLess(self: *Self, left: usize, right: usize) bool {
            const a = childDoc(&self.scorers[left]);
            const b = childDoc(&self.scorers[right]);
            return a < b or (a == b and left < right);
        }

        fn restorePivot(self: *Self, active: *usize, ordinal: usize) void {
            const index = self.pivot_order[ordinal];
            if (self.states[index] == .exhausted) {
                std.mem.copyForwards(usize, self.pivot_order[ordinal .. active.* - 1], self.pivot_order[ordinal + 1 .. active.*]);
                active.* -= 1;
                return;
            }
            var at = ordinal;
            while (at + 1 < active.* and self.pivotLess(self.pivot_order[at + 1], index)) : (at += 1)
                self.pivot_order[at] = self.pivot_order[at + 1];
            self.pivot_order[at] = index;
        }

        /// N-way term competition follows global maximum -> pivot -> shallow
        /// block maximum -> actual alignment. Metadata may advance independently
        /// of decoded postings. Indices move; query-order score summation does not.
        fn competitiveTerms(self: *Self, threshold: f32) !bool {
            var active: usize = 0;
            if (self.pivot_active) |cached| {
                active = cached;
                var ordinal: usize = 0;
                while (ordinal < active) {
                    const index = self.pivot_order[ordinal];
                    if (self.states[index] == .positioned) {
                        ordinal += 1;
                        continue;
                    }
                    self.states[index] = if (try childNext(&self.scorers[index])) .positioned else .exhausted;
                    self.restorePivot(&active, ordinal);
                }
            } else {
                if (try self.minDoc() == null) {
                    self.exhausted = true;
                    self.cur_doc = std.math.maxInt(u32);
                    return false;
                }
                for (self.states, 0..) |state, index| if (state != .exhausted) {
                    self.pivot_order[active] = index;
                    active += 1;
                };
                try execution_mod.charge(active);
                std.mem.sortUnstable(usize, self.pivot_order[0..active], self, pivotLess);
            }
            while (active != 0) {
                try execution_mod.charge(active);
                var global_upper: f64 = 0;
                var pivot_ordinal: ?usize = null;
                for (self.pivot_order[0..active], 0..) |index, ordinal| {
                    global_upper += self.global_maxima[index];
                    if (scorer_api.ScoreBound.unorderedSum(global_upper, self.scorers.len) >= threshold) {
                        pivot_ordinal = ordinal;
                        break;
                    }
                }
                const before = pivot_ordinal orelse break;
                const pivot_doc = childDoc(&self.scorers[self.pivot_order[before]]);
                var pivot_len = before + 1;
                while (pivot_len < active and childDoc(&self.scorers[self.pivot_order[pivot_len]]) == pivot_doc) : (pivot_len += 1) {}

                var block_upper: f64 = 0;
                var block_end: u32 = std.math.maxInt(u32);
                var selected: usize = 0;
                var largest: f32 = -1;
                for (self.pivot_order[0..pivot_len], 0..) |index, ordinal| {
                    const term = self.scorers[index];
                    const window = try functions.shallowBound(term, pivot_doc);
                    block_upper += window.score;
                    block_end = @min(block_end, window.end_doc);
                    const maximum = self.global_maxima[index];
                    if (maximum > largest) {
                        largest = maximum;
                        selected = ordinal;
                    }
                }
                if (scorer_api.ScoreBound.unorderedSum(block_upper, self.scorers.len) < threshold) {
                    var target = if (block_end == std.math.maxInt(u32)) block_end else block_end + 1;
                    if (pivot_len < active) target = @min(target, childDoc(&self.scorers[self.pivot_order[pivot_len]]));
                    const index = self.pivot_order[selected];
                    self.states[index] = if (try childAdvance(&self.scorers[index], target)) .positioned else .exhausted;
                    self.restorePivot(&active, selected);
                    continue;
                }

                var aligned = true;
                var ordinal = before;
                while (ordinal != 0) {
                    ordinal -= 1;
                    const index = self.pivot_order[ordinal];
                    if (childDoc(&self.scorers[index]) == pivot_doc) continue;
                    self.states[index] = if (try childAdvance(&self.scorers[index], pivot_doc)) .positioned else .exhausted;
                    if (self.states[index] == .exhausted or childDoc(&self.scorers[index]) != pivot_doc) {
                        self.restorePivot(&active, ordinal);
                        aligned = false;
                        break;
                    }
                }
                if (!aligned) continue;
                self.pivot_active = active;
                self.gather(pivot_doc);
                return true;
            }
            self.exhausted = true;
            self.cur_doc = std.math.maxInt(u32);
            return false;
        }

        /// Block-max WAND: pivot ordering only selects advances. gather() retains
        /// query child order, so scores are identical to exhaustive evaluation.
        pub fn competitive(ctx: *anyopaque, threshold: f32) anyerror!bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.exhausted) return false;
            if (comptime direct_terms) {
                if (self.minimum_matches <= 1 and self.tie_breaker == null) return self.competitiveTerms(threshold);
            }
            while (true) {
                try execution_mod.charge(self.scorers.len);
                const first = (try self.minDoc()) orelse {
                    self.exhausted = true;
                    self.cur_doc = std.math.maxInt(u32);
                    return false;
                };
                var active: usize = 0;
                var end_doc: u32 = std.math.maxInt(u32) - 1;
                var known = true;
                for (self.scorers, 0..) |*child, index| {
                    if (self.states[index] == .exhausted) continue;
                    const window = (try childBound(child)) orelse {
                        known = false;
                        break;
                    };
                    self.pivot_bounds[index] = window;
                    self.pivot_order[active] = index;
                    active += 1;
                    end_doc = @min(end_doc, window.end_doc);
                }
                if (!known or threshold <= 0) {
                    self.gather(first);
                    if (self.cur_matches >= self.minimum_matches) return true;
                    continue;
                }
                // Small Boolean queries dominate this path. Stable block sort
                // initializes a 512-element buffer even for two pivot indices.
                if (active <= 16) {
                    std.sort.insertion(usize, self.pivot_order[0..active], self, pivotLess);
                } else {
                    std.mem.sortUnstable(usize, self.pivot_order[0..active], self, pivotLess);
                }
                var upper: f64 = 0;
                var pivot: ?u32 = null;
                for (self.pivot_order[0..active]) |index| {
                    const candidate = childDoc(&self.scorers[index]);
                    if (candidate > end_doc) break;
                    upper += self.pivot_bounds[index].score;
                    // Equal scores remain candidates because document address breaks ties.
                    if (scorer_api.ScoreBound.unorderedSum(upper, self.scorers.len) >= threshold) {
                        pivot = candidate;
                        break;
                    }
                }
                const target = pivot orelse end_doc + 1;
                if (target > first) {
                    for (self.scorers, 0..) |*child, index| {
                        if (self.states[index] == .exhausted or childDoc(child) >= target) continue;
                        self.states[index] = if (try childAdvance(child, target)) .positioned else .exhausted;
                    }
                    continue;
                }
                self.gather(first);
                if (self.cur_matches >= self.minimum_matches) return true;
            }
        }

        /// 아직 소진 안 된 스코어러 중 최소 doc 반환. 없으면 null.
        fn minDoc(self: *Self) anyerror!?u32 {
            var m: ?u32 = null;
            for (self.scorers, 0..) |*sc, i| {
                if (self.states[i] == .exhausted) continue;
                if (self.states[i] != .positioned) {
                    const advanced = try childNext(sc);
                    if (!advanced) {
                        self.states[i] = .exhausted;
                        continue;
                    }
                    self.states[i] = .positioned;
                }
                if (m == null or childDoc(sc) < m.?) m = childDoc(sc);
            }
            return m;
        }

        fn gather(self: *Self, d: u32) void {
            self.cur_doc = d;
            self.score_ready = false;
            self.cur_matches = 0;
            for (self.scorers, 0..) |*sc, i| {
                if (self.states[i] == .positioned and childDoc(sc) == d) {
                    self.cur_matches += 1;
                    self.states[i] = .needs_advance; // 소비 — 다음 minDoc에서 전진
                }
            }
        }

        pub fn next(ctx: *anyopaque) anyerror!bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.exhausted) return false;
            if (self.buffer_active and self.takeBuffered(self.cur_doc + 1)) return true;
            self.pivot_active = null;
            while (true) {
                const d = (try self.minDoc()) orelse {
                    self.exhausted = true;
                    self.cur_doc = std.math.maxInt(u32);
                    return false;
                };
                self.gather(d);
                if (self.cur_matches >= self.minimum_matches) return true;
            }
        }

        /// 계약: 반환 문서는 항상 target 이상. 소비 표시(직전 방출로 needs_advance가 된)
        /// 스코어러도 next()가 아니라 advance(target)로 점프한다 — next()는 1보씩
        /// 밀어 target 이하를 반환하게 되어 Conjunction의 정렬 루프를 무한왕복시킨다.
        pub fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.exhausted) return false;
            if (self.cur_doc != std.math.maxInt(u32) and self.cur_doc >= target) return true;
            if (self.buffer_active and self.takeBuffered(target)) return true;
            self.pivot_active = null;
            for (self.scorers, 0..) |*sc, i| {
                self.states[i] = if (self.states[i] != .exhausted and try childAdvance(sc, target)) .positioned else .exhausted;
            }
            var d: ?u32 = null;
            for (self.scorers, 0..) |*sc, i| {
                if (self.states[i] == .positioned) {
                    if (d == null or childDoc(sc) < d.?) d = childDoc(sc);
                }
            }
            const dd = d orelse {
                self.exhausted = true;
                self.cur_doc = std.math.maxInt(u32);
                return false;
            };
            self.gather(dd);
            if (self.cur_matches < self.minimum_matches) return try Self.next(ctx);
            return true;
        }

        pub fn doc(ctx: *anyopaque) u32 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.cur_doc;
        }

        pub fn score(ctx: *anyopaque) f32 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.score_ready) {
                // gather marks matching children as needing advance, but child cursors remain on this
                // document until next/advance. Preserve query order when summing.
                var accumulator: ScoreAccumulator = .{};
                for (self.scorers, 0..) |*sc, i| {
                    if (!self.matchesCurrent(i)) continue;
                    accumulator.add(childScore(sc));
                }
                self.cur_score = accumulator.finish(self.tie_breaker);
                self.score_ready = true;
            }
            return self.cur_score;
        }
        fn matchesCurrent(self: *const Self, index: usize) bool {
            return self.states[index] != .exhausted and childDoc(&self.scorers[index]) == self.cur_doc;
        }
        /// Read-only projection of a successful scalar cursor, before movement.
        /// Uses the same state proof as score; doc equality alone is insufficient.
        pub fn visitCurrent(self: *Self, visitor: anytype) !void {
            std.debug.assert(!self.buffer_active);
            for (self.scorers, 0..) |*child, index| {
                if (!self.matchesCurrent(index)) continue;
                if (direct_terms) try visitor.term(child.*) else try visitor.child(child);
            }
        }
    };
}

fn exerciseWindows(allocator: Allocator, children: usize, minimum: u32, tie: ?f32, jumps: bool, nested: bool, windows: bool) !void {
    const Mock = struct {
        ids: []const u32,
        values: []const f32,
        at: ?usize = null,
        advances: usize = 0,
        fn next(context: *anyopaque) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.at = if (self.at) |index| @min(index + 1, self.ids.len) else 0;
            return self.at.? < self.ids.len;
        }
        fn advance(context: *anyopaque, target: u32) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.advances += 1;
            if (self.at == null) self.at = 0;
            while (self.at.? < self.ids.len and self.ids[self.at.?] < target) self.at.? += 1;
            return self.at.? < self.ids.len;
        }
        fn doc(context: *anyopaque) u32 {
            const self: *@This() = @ptrCast(@alignCast(context));
            const index = self.at orelse return std.math.maxInt(u32);
            return if (index < self.ids.len) self.ids[index] else std.math.maxInt(u32);
        }
        fn score(context: *anyopaque) f32 {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.values[self.at.?];
        }
        fn scorer(self: *@This()) scorer_api.Scorer {
            return scorer_api.Scorer.initNative(self, .generic, .{ .nextFn = next, .advanceFn = advance, .docFn = doc, .scoreFn = score, .pure_score = true });
        }
    };
    const Union = Operator(void, .{}, false);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ids: [7][260]u32 = undefined;
    var values: [7][260]f32 = undefined;
    var cursors: [7]Mock = undefined;
    var scorers: [7]scorer_api.Scorer = undefined;
    var sums: [260]f32 = @splat(0);
    var maxima: [260]f32 = @splat(0);
    var counts: [260]u32 = @splat(0);
    for (0..children) |child| {
        var length: usize = 0;
        for (0..260) |id| {
            if (id % (child + 2) == 1) continue;
            const value = @as(f32, @floatFromInt((child + 1) * (id % 11 + 1))) / 7;
            ids[child][length] = @intCast(id);
            values[child][length] = value;
            length += 1;
            sums[id] += value;
            maxima[id] = @max(maxima[id], value);
            counts[id] += 1;
        }
        cursors[child] = .{ .ids = ids[child][0..length], .values = values[child][0..length] };
        scorers[child] = if (nested) try Union.createWithCompetition(a, &.{cursors[child].scorer()}, false) else cursors[child].scorer();
    }
    var scorer = try Union.createWithCompetition(a, scorers[0..children], false);
    const state: *Union = scorer.native(Union).?;
    state.minimum_matches = minimum;
    state.tie_breaker = tie;
    var target: usize = 0;
    var turn: usize = 0;
    while (target < counts.len) : (turn += 1) {
        var wanted = target;
        while (wanted < counts.len and counts[wanted] < minimum) wanted += 1;
        const alive = if (jumps) try scorer.advance(@intCast(target)) else try scorer.next();
        try std.testing.expectEqual(wanted < counts.len, alive);
        if (!alive) break;
        if (turn == 0) try std.testing.expect(state.buffer == null);
        try std.testing.expectEqual(@as(u32, @intCast(wanted)), scorer.doc());
        const expected = if (tie) |value| maxima[wanted] + value * (sums[wanted] - maxima[wanted]) else sums[wanted];
        // Borrow before scoring on alternating window turns, including the
        // first next()/advance(), so cached scalar scores cannot hide a loss.
        if (!windows or turn % 4 != 0) try std.testing.expectEqual(expected, scorer.score());
        if (windows and turn % 2 == 0) {
            var advances_before: usize = 0;
            for (cursors[0..children]) |cursor| advances_before += cursor.advances;
            const view = (try scorer.windowFn.?(scorer.ctx)).?;
            if (!nested) {
                // Scalar children need next() to fill, but no inclusive seek
                // to restore gather's already-positioned current matches.
                var advances_after: usize = 0;
                for (cursors[0..children]) |cursor| advances_after += cursor.advances;
                try std.testing.expectEqual(advances_before, advances_after);
            }
            try std.testing.expectEqual(@as(u32, @intCast(wanted)), scorer.doc());
            try std.testing.expectEqual(expected, scorer.score());
            try std.testing.expect(view.first <= wanted and wanted <= view.end_doc and view.end_doc - view.first < 64);
            var expected_bits: u64 = 0;
            for (wanted..@min(@as(usize, view.end_doc) + 1, counts.len)) |id| {
                if (counts[id] >= minimum) expected_bits |= @as(u64, 1) << @as(u6, @intCast(id - view.first));
            }
            try std.testing.expectEqual(expected_bits, view.bits);
            const bound = (try scorer.bound()).?;
            try std.testing.expectEqual(view.upper, bound.score);
            try std.testing.expectEqual(view.end_doc, bound.end_doc);
            var bits = view.bits;
            while (bits != 0) {
                const bit = @ctz(bits);
                const id = view.first + @as(u32, bit);
                try std.testing.expect(id >= wanted and id < counts.len and counts[id] >= minimum);
                const value = if (tie) |factor| maxima[id] + factor * (sums[id] - maxima[id]) else sums[id];
                try std.testing.expectEqual(value, view.scores[bit]);
                try std.testing.expect(view.upper >= value);
                bits &= bits - 1;
            }
            const repeated = (try scorer.windowFn.?(scorer.ctx)).?;
            try std.testing.expectEqual(view.bits, repeated.bits);
            try std.testing.expect(try scorer.advance(@intCast(wanted)));
        }
        target = wanted + (if (jumps and turn % 3 == 0) @as(usize, 37) else 1);
    }
    try std.testing.expect(!try scorer.advance(std.math.maxInt(u32)));
    try std.testing.expect(!try scorer.next());
    if (!windows) try std.testing.expect(state.buffer == null);
}

test "window competitive upper preserves f32 threshold ties" {
    const first: f32 = 1.0;
    const second: f32 = 3.0 * 0x1p-25;
    const threshold = first + second;

    var upper: f32 = 0;
    upper = scorer_api.ScoreBound.add(upper, first);
    upper = scorer_api.ScoreBound.add(upper, second);

    try std.testing.expect(upper >= threshold);
    try std.testing.expect(!(upper < threshold));
}

test "composable union windows preserve arbitrary arity thresholds dismax transitions and allocation failure" {
    const a = std.testing.allocator;
    for ([_]usize{ 1, 3, 7 }) |children| for ([_]u32{ 1, @intCast(children) }) |minimum| {
        for ([_]?f32{ null, 0.35 }) |tie| for ([_]bool{ false, true }) |jumps| {
            try exerciseWindows(a, children, minimum, tie, jumps, true, true);
        };
    };
    try exerciseWindows(a, 7, 2, null, true, false, false);
    try exerciseWindows(a, 3, 2, null, false, false, true);
    try allocation_test_mod.checkAllFailures(a, exerciseWindows, .{ 3, 2, @as(?f32, 0.35), true, true, true });
}

test "generic native membership keeps fill callbacks work and arbitrary minimums" {
    const Node = OperatorWithBufferedScores(void, .{}, false, false);
    const Check = struct {
        counts: []const u32,
        minimum: u32,
        at: usize = 0,
        calls: usize = 0,
        masks: usize = 0,
        fn check(self: *@This(), doc_id: u32) !void {
            while (self.at < self.counts.len and self.counts[self.at] < self.minimum) self.at += 1;
            try std.testing.expect(self.at < self.counts.len);
            try std.testing.expectEqual(@as(u32, @intCast(self.at)), doc_id);
            self.at += 1;
        }
        fn consume(context: *anyopaque, block: transport.Block) anyerror!transport.Outcome {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            try execution_mod.charge(@popCount(block.live));
            var live = block.live;
            while (live != 0) {
                try self.check(block.docs[@ctz(live)]);
                live &= live - 1;
            }
            return .{};
        }
        fn membership(context: *anyopaque, first: u32, bits: transport.Mask) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.masks += 1;
            try execution_mod.charge(@popCount(bits));
            var live = bits;
            while (live != 0) {
                try self.check(first + @as(u32, @ctz(live)));
                live &= live - 1;
            }
        }
    };
    for ([_]usize{ 1, 3, 7 }) |children| for ([_]u32{ 1, @intCast(children) }) |minimum| {
        var before_work: usize = 0;
        var before_calls: usize = 0;
        for ([_]bool{ false, true }) |membership| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var maps: [7][49]u8 = @splat(@splat(0));
            var counts: [385]u32 = @splat(0);
            var cursors: [7]test_bitmap.Cursor = undefined;
            var children_scorers: [7]scorer_api.Scorer = undefined;
            for (0..children) |child| {
                for (5..counts.len) |doc_id| if (doc_id % (child + 2) != 1) {
                    maps[child][doc_id / 8] |= @as(u8, 1) << @as(u3, @intCast(doc_id % 8));
                    counts[doc_id] += 1;
                };
                cursors[child] = .{ .bits = &maps[child], .docs = counts.len, .del = null };
                children_scorers[child] = cursors[child].handle(counts.len);
            }
            var scorer = try Node.createWithPolicy(arena.allocator(), children_scorers[0..children], false, true);
            const state: *Node = scorer.native(Node).?;
            state.minimum_matches = minimum;
            var check = Check{ .counts = &counts, .minimum = minimum };
            var consumer = transport.Consumer{ .context = &check, .complete = true, .consume_fn = Check.consume, .consume_membership_fn = if (membership) Check.membership else null };
            var scope = execution_mod.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize), .local_only = true };
            scope.enter();
            defer scope.leave();
            try scorer.stream(&consumer);
            while (check.at < counts.len and counts[check.at] < minimum) check.at += 1;
            try std.testing.expectEqual(counts.len, check.at);
            try std.testing.expectEqual(membership, check.masks != 0);
            if (membership) {
                try std.testing.expectEqual(before_calls, check.calls);
                try std.testing.expectEqual(before_work, scope.work.load(.monotonic));
            } else {
                before_calls = check.calls;
                before_work = scope.work.load(.monotonic);
            }
        }
    };
}
