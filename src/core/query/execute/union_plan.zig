//! Concrete union selection and its flat execution state. Caller demand is compile-time.
//! Factories and capability registration share this module; no upward reader calls.

const column_codec = @import("../../storage/columns.zig");
const scorer_api = @import("scorer.zig");
const formats = @import("../../storage/formats.zig");
const posting_codec = @import("../../storage/postings.zig");
const term_mod = @import("term.zig");
const compile_mode_mod = @import("../prepare/compile_mode.zig");
const union_mod = @import("union.zig");
const term_union_mod = @import("term_union.zig");
const block_union_mod = @import("block_union.zig");
const stream_mod = @import("stream.zig");
const execution_mod = @import("../../runtime/execution.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

const TermScorer = term_mod.Scorer;
const CompileMode = compile_mode_mod.Mode;

pub fn lowerUnion(arena: Allocator, scorers: []scorer_api.Scorer, minimum: u32, tie: ?f32, comptime mode: CompileMode) !scorer_api.Scorer {
    if (!mode.isRetained() and (mode == .child_scored or !mode.needsScores()) and minimum <= 1 and tie == null and scorers.len > 1) {
        var direct = true;
        var df: u64 = 0;
        for (scorers) |sc| {
            if (sc.specialization() != (if (comptime mode.needsScores()) .term else .membership_term) or sc.native(TermScorer) == null) direct = false;
            df += sc.approx_df;
        }
        if (direct and df >= posting_codec.postings_block_len) {
            const terms = try arena.alloc(*TermScorer, scorers.len);
            for (scorers, terms) |sc, *term| term.* = sc.native(TermScorer).?;
            const Node = if (comptime mode.needsScores()) ComposableTermUnion else MembershipTermUnion;
            if (mode == .field_membership) return try Node.createWithHorizon(arena, terms, column_codec.column_block_len);
            return try Node.create(arena, terms);
        }
    }
    // Score competition and bulk transport are separate demands. Preserve
    // positional windows for scored children and streams for membership. The
    // compile-time demand also governs scores in either buffered transport.
    return try createUnionWithPolicy(arena, scorers, minimum, tie, mode.allowsCompetition(), mode.allowsStreaming(), mode.buffersScores());
}

pub const UnionTermFunctions = .{ .next = TermScorer.next, .advance = TermScorer.advance, .score = TermScorer.score, .bound = TermScorer.bound, .maximum = TermScorer.maximum, .shallowBound = TermScorer.shallowBound, .deleted = TermScorer.deleted, .score_frequency = TermScorer.scoreFrequency };
const UnionOperator = union_mod.Operator;
pub const DisjunctionScorer = UnionOperator(TermScorer, UnionTermFunctions, false);
pub const MembershipDisjunctionScorer = union_mod.OperatorWithBufferedScores(TermScorer, UnionTermFunctions, false, false);
pub const TermDisjunctionScorer = UnionOperator(TermScorer, UnionTermFunctions, true);
const TermWindowFunctions = .{
    .next = TermScorer.next,
    .advance = TermScorer.advance,
    .score = TermScorer.scoreFrequency,
    .bound = TermScorer.bound,
    .deleted = TermScorer.deleted,
};
pub const ComposableTermUnion = term_union_mod.Operator(TermScorer, TermWindowFunctions, .scored);
pub const MembershipTermUnion = term_union_mod.Operator(TermScorer, TermWindowFunctions, .membership);

pub fn createUnion(arena: Allocator, scorers: []scorer_api.Scorer, minimum: u32, tie: ?f32) !scorer_api.Scorer {
    return createUnionWithCompetition(arena, scorers, minimum, tie, true);
}
pub fn createUnionWithCompetition(arena: Allocator, scorers: []scorer_api.Scorer, minimum: u32, tie: ?f32, comptime competition: bool) !scorer_api.Scorer {
    return createUnionWithPolicy(arena, scorers, minimum, tie, competition, competition, true);
}
fn createUnionWithPolicy(arena: Allocator, scorers: []scorer_api.Scorer, minimum: u32, tie: ?f32, comptime competition: bool, comptime streaming: bool, comptime buffered_scores: bool) !scorer_api.Scorer {
    // Known sums already normalize zero; constant one is also unchanged by +0.
    // Arbitrary providers retain the sum that normalizes their signed zero.
    if (scorers.len == 1 and minimum <= 1 and tie == null) {
        const child = scorers[0];
        switch (child.specialization()) {
            .term, .membership_term, .constant_term, .constant_score, .term_union, .sum, .membership_sum, .flat_union, .scored_term_union, .membership_union => return child,
            else => {},
        }
    }
    var direct = true;
    for (scorers) |sc| {
        if (sc.specialization() != .term or sc.native(TermScorer) == null) {
            direct = false;
            break;
        }
    }
    if (direct) {
        const result = try TermDisjunctionScorer.createWithPolicy(arena, scorers, competition, streaming);
        const state: *TermDisjunctionScorer = result.native(TermDisjunctionScorer).?;
        state.minimum_matches = minimum;
        state.tie_breaker = tie;
        return result;
    }
    if (competition and tie == null and FlatTermUnion.accepts(scorers)) return FlatTermUnion.create(arena, scorers, minimum);
    const Node = if (buffered_scores) DisjunctionScorer else MembershipDisjunctionScorer;
    const result = try Node.createWithPolicy(arena, scorers, competition, streaming);
    const state: *Node = result.native(Node).?;
    state.minimum_matches = minimum;
    state.tie_breaker = tie;
    return result;
}

/// Flatten cursor navigation, not score arithmetic: postfix sums retain the
/// original group boundaries and original child order.
pub const FlatTermUnion = struct {
    const Op = union(enum) { leaf: usize, sum: usize };
    const Phase = enum { initial, unordered, ordered, exhausted };
    const Group = block_union_mod.Group;
    allocator: Allocator,
    terms: []*TermScorer,
    maxima: []f32,
    order: []usize,
    active: usize = 0,
    program: []Op,
    simple_groups: bool,
    stack: []f32,
    groups: []Group,
    minimum: u32,
    current: u32 = std.math.maxInt(u32),
    phase: Phase = .initial,
    score_ready: bool = false,
    current_score: f32 = 0,

    fn accepts(children: []scorer_api.Scorer) bool {
        for (children) |sc| {
            if (sc.specialization() == .term and sc.native(TermScorer) != null) continue;
            if (sc.specialization() == .term_union) {
                const u = sc.native(TermDisjunctionScorer) orelse return false;
                if (u.scorers.len > 0 and u.minimum_matches <= 1 and u.tie_breaker == null) continue;
            }
            if (sc.specialization() == .flat_union) {
                const u = sc.native(FlatTermUnion) orelse return false;
                if (u.terms.len > 0 and u.minimum <= 1) continue;
            }
            return false;
        }
        return children.len != 0;
    }
    pub fn create(a: Allocator, children: []scorer_api.Scorer, minimum: u32) !scorer_api.Scorer {
        var term_count: usize = 0;
        var op_count: usize = 1;
        var simple_groups = true;
        for (children) |sc| {
            if (sc.specialization() == .term) {
                term_count += 1;
                op_count += 1;
            } else if (sc.specialization() == .term_union) {
                const u: *TermDisjunctionScorer = sc.native(TermDisjunctionScorer).?;
                term_count += u.scorers.len;
                op_count += u.scorers.len + 1;
            } else {
                const u: *FlatTermUnion = sc.native(FlatTermUnion).?;
                term_count += u.terms.len;
                op_count += u.program.len;
                simple_groups = false;
            }
        }
        const terms = try a.alloc(*TermScorer, term_count);
        const program = try a.alloc(Op, op_count);
        var ti: usize = 0;
        var pi: usize = 0;
        const groups = try a.alloc(Group, children.len);
        var df: u64 = 0;
        for (children, groups) |sc, *group| {
            group.start = ti;
            if (sc.specialization() == .term) {
                program[pi] = .{ .leaf = ti };
                pi += 1;
                terms[ti] = sc.native(TermScorer).?;
                ti += 1;
            } else if (sc.specialization() == .term_union) {
                const u: *TermDisjunctionScorer = sc.native(TermDisjunctionScorer).?;
                for (u.scorers) |term| {
                    program[pi] = .{ .leaf = ti };
                    pi += 1;
                    terms[ti] = term;
                    ti += 1;
                }
                program[pi] = .{ .sum = u.scorers.len };
                pi += 1;
            } else {
                const u: *FlatTermUnion = sc.native(FlatTermUnion).?;
                const offset = ti;
                @memcpy(terms[ti..][0..u.terms.len], u.terms);
                ti += u.terms.len;
                for (u.program) |op| {
                    program[pi] = switch (op) {
                        .leaf => |i| .{ .leaf = offset + i },
                        .sum => op,
                    };
                    pi += 1;
                }
            }
            group.end = ti;
            df += sc.approx_df;
        }
        program[pi] = .{ .sum = children.len };
        const self = try a.create(FlatTermUnion);
        self.* = .{
            .allocator = a,
            .terms = terms,
            .program = program,
            .simple_groups = simple_groups,
            .maxima = undefined,
            .order = undefined,
            .stack = undefined,
            .groups = groups,
            .minimum = minimum,
        };
        self.maxima = try a.alloc(f32, self.terms.len);
        self.order = try a.alloc(usize, self.terms.len);
        self.stack = try a.alloc(f32, if (simple_groups) 0 else self.terms.len);
        for (self.terms, self.maxima) |term, *maximum| {
            // TF <= k1+1. Widen before multiplication and reserve rounding room
            // for the existing f32 TF evaluation; overflow disables pruning.
            const upper = @as(f64, term.scoring.idf) * (@as(f64, term.scoring.similarity.k1) + 1) * 1.000002;
            maximum.* = scorer_api.ScoreBound.add(@floatCast(upper), 0);
        }
        return scorer_api.Scorer.initNative(self, .flat_union, .{ .approx_df = @intCast(@min(df, std.math.maxInt(u32))), .nextFn = next, .advanceFn = advance, .docFn = doc, .scoreFn = score, .boundFn = bound, .competitiveFn = competitive, .streamFn = stream, .block_stream = simple_groups and df >= posting_codec.postings_block_len, .pure_score = true });
    }
    pub fn stream(context: *anyopaque, consumer: *stream_mod.Consumer) anyerror!void {
        const self: *FlatTermUnion = @ptrCast(@alignCast(context));
        var postings: u64 = 0;
        for (self.terms) |term| postings += term.it.df;
        if (self.simple_groups and postings >= posting_codec.postings_block_len) return streamBufferedUnion(self, self.allocator, consumer);
        return self.streamCompetitive(consumer);
    }
    pub fn streamScore(context: *anyopaque, _: usize) anyerror!f32 {
        return score(context);
    }
    pub fn streamCompetitive(self: *FlatTermUnion, consumer: *stream_mod.Consumer) !void {
        while (try competitive(self, consumer.threshold)) {
            const docs = [_]u32{self.current};
            try consumer.consume(.{ .docs = &docs, .live = 1, .score_context = self, .score_fn = streamScore });
        }
    }
    pub fn less(self: *FlatTermUnion, l: usize, r: usize) bool {
        const ld = self.terms[l].it.doc();
        const rd = self.terms[r].it.doc();
        return ld < rd or (ld == rd and l < r);
    }
    fn start(self: *FlatTermUnion, target: u32) !void {
        self.phase = .unordered;
        for (self.terms, 0..) |term, i| {
            try execution_mod.charge(1);
            if (try TermScorer.advance(term, target)) {
                self.order[self.active] = i;
                self.active += 1;
            }
        }
    }
    pub fn sortOrder(self: *FlatTermUnion) void {
        if (self.active <= 16) {
            std.sort.insertion(usize, self.order[0..self.active], self, less);
        } else std.mem.sortUnstable(usize, self.order[0..self.active], self, less);
    }
    /// Only the advanced cursor can violate order; restore its position locally.
    pub fn seekAt(self: *FlatTermUnion, position: usize, target: u32) !void {
        const index = self.order[position];
        try execution_mod.charge(1);
        if (!try TermScorer.advance(self.terms[index], target)) {
            self.active -= 1;
            std.mem.copyForwards(usize, self.order[position..self.active], self.order[position + 1 .. self.active + 1]);
            return;
        }
        var at = position;
        while (at + 1 < self.active and self.less(self.order[at + 1], index)) : (at += 1) self.order[at] = self.order[at + 1];
        self.order[at] = index;
    }
    /// Ordinary iteration consumes all cursors on a document together. Avoid
    /// shifting the remaining order once for every matching term.
    pub fn seekBefore(self: *FlatTermUnion, target: u32) !void {
        var prefix: usize = 0;
        while (prefix < self.active and self.terms[self.order[prefix]].it.doc() < target) : (prefix += 1) {}
        if (prefix == 0) return;
        if (prefix == 1) return self.seekAt(0, target);
        var retained: usize = 0;
        for (self.order[0..prefix]) |index| {
            try execution_mod.charge(1);
            if (try TermScorer.advance(self.terms[index], target)) {
                self.order[retained] = index;
                retained += 1;
            }
        }
        const tail = self.active - prefix;
        std.mem.copyForwards(usize, self.order[retained..][0..tail], self.order[prefix..self.active]);
        self.active = retained + tail;
        self.sortOrder();
    }
    pub fn matched(self: *FlatTermUnion, candidate: u32) bool {
        if (self.minimum <= 1) return true;
        var count: u32 = 0;
        for (self.groups) |group| {
            for (self.terms[group.start..group.end]) |term| {
                if (!term.it.exhausted and term.it.doc() == candidate) {
                    count += 1;
                    break;
                }
            }
        }
        return count >= self.minimum;
    }
    pub fn move(self: *FlatTermUnion, target: u32) !bool {
        if (self.phase == .exhausted) return false;
        if (self.phase == .initial) try self.start(target);
        if (self.phase != .ordered) return self.moveUnordered(target);
        while (self.active > 0) {
            const candidate = self.terms[self.order[0]].it.doc();
            if (candidate < target) {
                try self.seekBefore(target);
                continue;
            }
            if (!self.matched(candidate)) {
                try self.seekBefore(candidate + 1);
                continue;
            }
            self.current = candidate;
            self.score_ready = false;
            return true;
        }
        self.phase = .exhausted;
        self.current = std.math.maxInt(u32);
        return false;
    }
    /// Field-sorted and exhaustive collection need a union cursor, not a WAND
    /// ordering. Scan each active cursor once and avoid maintaining pivot order.
    pub fn moveUnordered(self: *FlatTermUnion, target: u32) !bool {
        var requested = target;
        while (self.active > 0) {
            try execution_mod.charge(self.active);
            var retained: usize = 0;
            var candidate: u32 = std.math.maxInt(u32);
            for (self.order[0..self.active]) |index| {
                const term = self.terms[index];
                if (term.it.doc() < requested) {
                    try execution_mod.charge(1);
                    if (!try TermScorer.advance(term, requested)) continue;
                }
                self.order[retained] = index;
                retained += 1;
                candidate = @min(candidate, term.it.doc());
            }
            self.active = retained;
            if (retained == 0) break;
            if (self.matched(candidate)) {
                self.current = candidate;
                self.score_ready = false;
                return true;
            }
            requested = candidate + 1;
        }
        self.phase = .exhausted;
        self.current = std.math.maxInt(u32);
        return false;
    }
    pub fn next(ctx: *anyopaque) anyerror!bool {
        const self: *FlatTermUnion = @ptrCast(@alignCast(ctx));
        return self.move(if (self.current == std.math.maxInt(u32)) 0 else self.current + 1);
    }
    pub fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
        const self: *FlatTermUnion = @ptrCast(@alignCast(ctx));
        if (self.phase == .exhausted) return false;
        if (self.current != std.math.maxInt(u32) and self.current >= target) return true;
        return self.move(target);
    }
    pub fn doc(ctx: *anyopaque) u32 {
        const self: *FlatTermUnion = @ptrCast(@alignCast(ctx));
        return self.current;
    }
    pub fn score(ctx: *anyopaque) f32 {
        const self: *FlatTermUnion = @ptrCast(@alignCast(ctx));
        if (self.score_ready) return self.current_score;
        if (self.simple_groups) {
            // Keep each original child sum separate and accumulate children in
            // query order. Only omit postfix dispatch, never reassociate scores.
            var total: f32 = 0;
            for (self.groups) |group| {
                var subtotal: f32 = 0;
                for (self.terms[group.start..group.end]) |term| {
                    if (!term.it.exhausted and term.it.doc() == self.current) subtotal += term.scoreFrequency(self.current, term.it.freq());
                }
                total += subtotal;
            }
            self.current_score = total;
            self.score_ready = true;
            return total;
        }
        var used: usize = 0;

        for (self.program) |op| switch (op) {
            .leaf => |i| {
                const term = self.terms[i];
                self.stack[used] = if (!term.it.exhausted and term.it.doc() == self.current) term.scoreFrequency(self.current, term.it.freq()) else 0;
                used += 1;
            },
            .sum => |n| {
                var sum: f32 = 0;
                for (self.stack[used - n .. used]) |value| sum += value;
                used -= n;
                self.stack[used] = sum;
                used += 1;
            },
        };
        self.current_score = self.stack[0];
        self.score_ready = true;
        return self.current_score;
    }
    pub fn bound(ctx: *anyopaque) anyerror!?scorer_api.ScoreBound {
        const self: *FlatTermUnion = @ptrCast(@alignCast(ctx));
        var end: u32 = std.math.maxInt(u32) - 1;
        var upper: f64 = 0;
        for (self.order[0..self.active]) |i| {
            const term = self.terms[i];
            if (term.it.doc() > self.current) {
                end = @min(end, term.it.doc() - 1);
            } else {
                const window = (try TermScorer.bound(term)) orelse return null;
                upper += window.score;
                end = @min(end, window.end_doc);
            }
        }
        return .{ .score = scorer_api.ScoreBound.unorderedSum(upper, self.program.len), .end_doc = end };
    }
    pub fn competitive(ctx: *anyopaque, threshold: f32) anyerror!bool {
        const self: *FlatTermUnion = @ptrCast(@alignCast(ctx));
        // Like next(), skipBelow consumes the previously returned document.
        if (self.phase == .exhausted) return false;
        if (self.phase == .initial) try self.start(0);
        if (self.phase != .ordered) {
            self.sortOrder();
            self.phase = .ordered;
        }
        if (self.current != std.math.maxInt(u32)) {
            try self.seekBefore(self.current + 1);
        }
        while (self.active > 0) {
            try execution_mod.charge(self.active);
            var upper: f64 = 0;
            var pivot: ?u32 = null;
            for (self.order[0..self.active]) |i| {
                upper += self.maxima[i];
                if (scorer_api.ScoreBound.unorderedSum(upper, self.program.len) >= threshold) {
                    pivot = self.terms[i].it.doc();
                    break;
                }
            }
            const target = pivot orelse {
                self.phase = .exhausted;
                self.current = std.math.maxInt(u32);
                return false;
            };
            if (self.terms[self.order[0]].it.doc() < target) {
                try self.seekAt(0, target);
                continue;
            }
            self.current = target;
            self.score_ready = false;
            // Only cursors on the pivot contribute. Future cursors constrain the
            // interval without forcing a recursive block-bound calculation.
            const window = (try bound(self)) orelse return self.move(target);
            if (window.score < threshold) {
                if (!try self.move(window.end_doc + 1)) return false;
                continue;
            }
            if (self.matched(target)) return true;
            if (!try self.move(target + 1)) return false;
        }
        self.phase = .exhausted;
        self.current = std.math.maxInt(u32);
        return false;
    }
};

fn streamBufferedUnion(union_scorer: *FlatTermUnion, transient: Allocator, consumer: *stream_mod.Consumer) !void {
    const width = 256;
    const Window = struct {
        totals: [width]f32,
        group: [width]f32,
        counts: [width]u32,
        all: [width / 64]u64,
        touched: [width / 64]u64,
    };
    const window = try transient.create(Window);
    defer transient.destroy(window);
    for (union_scorer.terms) |term| {
        try execution_mod.charge(1);
        _ = try TermScorer.next(term);
    }
    for (union_scorer.order, 0..) |*index, i| index.* = i;
    const Cost = struct {
        fn less(state: *FlatTermUnion, left: usize, right: usize) bool {
            return state.terms[left].it.df > state.terms[right].it.df;
        }
        fn remaining(term: *const TermScorer) u64 {
            if (term.it.exhausted) return 0;
            const consumed = @as(u64, @intCast(term.it.block_loaded)) * posting_codec.postings_block_len + term.it.block_i;
            return term.it.df -| consumed;
        }
        fn useCompetitive(state: *FlatTermUnion, threshold: f32) bool {
            var total: u64 = 0;
            var active: u64 = 0;
            for (state.terms) |term| {
                total += remaining(term);
                if (!term.it.exhausted) active += 1;
            }
            var essential = total;
            var upper: f64 = 0;
            for (state.order) |index| {
                const term = state.terms[index];
                if (term.it.exhausted) continue;
                upper += state.maxima[index];
                if (scorer_api.ScoreBound.unorderedSum(upper, state.program.len) >= threshold) break;
                essential -= remaining(term);
            }
            // An execution cost estimate only: correctness still comes from
            // the ordinary competitive scorer and its conservative bounds.
            const competitive_work = std.math.mul(u64, essential, active) catch return false;
            return competitive_work < total;
        }
    };
    try execution_mod.charge(union_scorer.order.len);
    std.mem.sortUnstable(usize, union_scorer.order, union_scorer, Cost.less);
    while (true) {
        if (std.math.isFinite(consumer.threshold)) {
            try execution_mod.charge(union_scorer.terms.len * 2);
            if (Cost.useCompetitive(union_scorer, consumer.threshold)) {
                // Preserve unread cursor positions and grouped score order
                // while handing the remainder to the common block stream.
                return block_union_mod.runGrouped(TermScorer, UnionTermFunctions, transient, union_scorer.terms, union_scorer.groups, union_scorer.minimum, true, consumer);
            }
        }

        try execution_mod.charge(union_scorer.terms.len);
        var first: u32 = std.math.maxInt(u32);
        for (union_scorer.terms) |term| if (!term.it.exhausted) {
            first = @min(first, term.it.doc());
        };
        if (first == std.math.maxInt(u32)) return;
        var end: u64 = @as(u64, first) + width;
        if (std.math.isFinite(consumer.threshold) and consumer.threshold > 0) {
            // Use one common validated block interval for the whole batch.
            // Future postings contribute zero until their current document;
            // bounds are added conservatively in the original sum budget.
            try execution_mod.charge(union_scorer.terms.len);
            var bound_end = end;
            var upper: f64 = 0;
            var known = true;
            for (union_scorer.terms) |term| {
                if (term.it.exhausted or term.it.doc() >= bound_end) continue;
                const bound = (try TermScorer.bound(term)) orelse {
                    known = false;
                    break;
                };
                bound_end = @min(bound_end, @as(u64, bound.end_doc) + 1);
                upper += bound.score;
            }
            if (known and scorer_api.ScoreBound.unorderedSum(upper, union_scorer.program.len) < consumer.threshold) {
                for (union_scorer.terms) |term| {
                    if (term.it.exhausted or term.it.doc() >= bound_end) continue;
                    try execution_mod.charge(1);
                    _ = try TermScorer.advance(term, @intCast(bound_end));
                }
                continue;
            }
            if (known and bound_end > first) end = bound_end;
        }
        // Only presence bits are initialized eagerly. Sparse windows should
        // not clear three full score/count arrays for a handful of documents.
        // A first contribution still adds to zero to preserve f32 sum order.
        try execution_mod.charge(window.all.len);
        @memset(&window.all, 0);
        for (union_scorer.groups) |group| {
            try execution_mod.charge(window.touched.len);
            @memset(&window.touched, 0);
            for (union_scorer.terms[group.start..group.end]) |term| {
                while (!term.it.exhausted and term.it.doc() < end) {
                    const block = try term.it.currentBlockBefore(end);
                    // Mirror the scorer-level movement budget for consumed
                    // postings as one bounded charge (the codec charges its
                    // own cursor steps). The final next retains live filtering.
                    try execution_mod.charge(block.docs.len - 1);
                    for (block.docs, block.freqs) |doc, frequency| {
                        if (term.deleted(doc)) continue;
                        const offset = doc - first;
                        const bit = @as(u64, 1) << @intCast(offset % 64);
                        const previous: f32 = if (window.touched[offset / 64] & bit != 0) window.group[offset] else 0;
                        window.group[offset] = previous + term.scoreFrequency(doc, frequency);
                        window.touched[offset / 64] |= bit;
                    }
                    try execution_mod.charge(1);
                    _ = try TermScorer.next(term);
                }
            }
            var touched_count: usize = 0;
            for (window.touched) |bits| touched_count += @popCount(bits);
            try execution_mod.charge(window.touched.len + touched_count);
            for (window.touched, 0..) |bits, word| {
                const previous = window.all[word];
                window.all[word] |= bits;
                var remaining = bits;
                while (remaining != 0) {
                    const bit = @ctz(remaining);
                    const offset = word * 64 + bit;
                    const seen = previous & (@as(u64, 1) << @intCast(bit)) != 0;
                    window.totals[offset] = (if (seen) window.totals[offset] else @as(f32, 0)) + window.group[offset];
                    window.counts[offset] = if (seen) window.counts[offset] + 1 else 1;
                    remaining &= remaining - 1;
                }
            }
        }
        for (window.all, 0..) |bits, word| {
            if (bits == 0) continue;
            const offset = word * 64;
            var live = bits;
            if (union_scorer.minimum > 1) {
                var remaining = bits;
                while (remaining != 0) {
                    const bit = @ctz(remaining);
                    if (window.counts[offset + bit] < union_scorer.minimum) live &= ~(@as(u64, 1) << @intCast(bit));
                    remaining &= remaining - 1;
                }
            }
            if (union_scorer.minimum > 1) try execution_mod.charge(@popCount(bits & ~live));
            var docs: [64]u32 = undefined;
            var remaining = live;
            var length: usize = 0;
            while (remaining != 0) {
                const bit = @ctz(remaining);
                docs[length] = first + @as(u32, @intCast(offset + bit));
                // Ascending source slots permit compaction in this borrowed
                // score slice without overwriting any future live value.
                window.totals[offset + length] = window.totals[offset + bit];
                length += 1;
                remaining &= remaining - 1;
            }
            try consumer.consume(stream_mod.Block.scored(docs[0..length], window.totals[offset..][0..length]));
        }
    }
}
