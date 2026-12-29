//! Reader-independent Boolean composition. State and capability handles live together.
//! Child scorers and windows are borrowed within the owning request arena.
const scorer_api = @import("scorer.zig");
const stream_mod = @import("stream.zig");
const execution_mod = @import("../../runtime/execution.zig");
const term_mod = @import("term.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const RequiredOptionalScorer = struct {
    const OptionalPhase = enum { initial, positioned, exhausted };
    required: scorer_api.Scorer,
    optional: scorer_api.Scorer,
    optional_phase: OptionalPhase = .initial,
    current_doc: u32 = std.math.maxInt(u32),
    optional_doc: u32 = std.math.maxInt(u32),
    current_score: f32 = 0,
    score_ready: bool = false,
    window_scores: [64]f32 = undefined,
    window_cache: ?scorer_api.ScoreWindow = null,

    inline fn positionOptional(owner: *RequiredOptionalScorer, target: u32) !void {
        if (owner.optional_phase != .exhausted and (owner.optional_phase == .initial or owner.optional_doc < target)) {
            // Preserve the previous started-before-advance error transition.
            owner.optional_phase = .positioned;
            if (!try owner.optional.advance(target)) owner.optional_phase = .exhausted;
            owner.optional_doc = if (owner.optional_phase != .exhausted) owner.optional.doc() else std.math.maxInt(u32);
        }
    }

    pub fn create(arena: Allocator, required: scorer_api.Scorer, optional: scorer_api.Scorer) !scorer_api.Scorer {
        const s = try arena.create(RequiredOptionalScorer);
        s.* = .{ .required = required, .optional = optional };
        const pure_score = required.pure_score and optional.pure_score;
        return scorer_api.Scorer.initNative(s, .required_optional, .{ .approx_df = required.approx_df, .nextFn = next, .advanceFn = advance, .docFn = doc, .scoreFn = score, .boundFn = bound, .pure_score = pure_score, .streamFn = if (pure_score and (required.streamFn != null or required.windowFn != null)) stream else null, .block_stream = pure_score and required.block_stream, .windowFn = if (pure_score and required.windowFn != null) window else null });
    }
    pub fn stream(ctx: *anyopaque, downstream: *stream_mod.Consumer) anyerror!void {
        const self: *RequiredOptionalScorer = @ptrCast(@alignCast(ctx));
        const transport = stream_mod;
        const Join = struct {
            const Parent = @This();
            owner: *RequiredOptionalScorer,
            output: *transport.Consumer,
            fn optionalScore(owner: *RequiredOptionalScorer, target: u32) !?f32 {
                try owner.positionOptional(target);
                return if (owner.optional_phase != .exhausted and owner.optional_doc == target) owner.optional.score() else null;
            }
            const Scores = struct {
                owner: *RequiredOptionalScorer,
                required: transport.Block,
                fn one(context: *anyopaque, slot: usize) anyerror!f32 {
                    const scores: *@This() = @ptrCast(@alignCast(context));
                    var value = try scores.required.score(slot);
                    if (try Parent.optionalScore(scores.owner, scores.required.docs[slot])) |extra| value += extra;
                    return value;
                }
                fn batch(context: *anyopaque, live: transport.Mask, out: []f32) anyerror!void {
                    const scores: *@This() = @ptrCast(@alignCast(context));
                    if (scores.required.values) |values| {
                        var mask = live;
                        while (mask != 0) {
                            const slot: usize = @ctz(mask);
                            out[slot] = values[slot];
                            mask &= mask - 1;
                        }
                    } else if (scores.required.score_batch_fn) |score_batch| {
                        try score_batch(scores.required.score_context, live, out);
                    } else {
                        var mask = live;
                        while (mask != 0) {
                            const slot: usize = @ctz(mask);
                            out[slot] = try scores.required.score(slot);
                            mask &= mask - 1;
                        }
                    }
                    var cached: ?scorer_api.ScoreWindow = null;
                    var mask = live;
                    while (mask != 0) {
                        const slot: usize = @ctz(mask);
                        const target = scores.required.docs[slot];
                        mask &= mask - 1;
                        if (cached == null or target > cached.?.end_doc) {
                            // Moving the child invalidates its borrowed window.
                            cached = null;
                            try scores.owner.positionOptional(target);
                            if (scores.owner.optional_phase != .exhausted) {
                                if (scores.owner.optional.windowFn) |get_window|
                                    cached = try get_window(scores.owner.optional.ctx);
                            }
                        }
                        if (cached) |borrowed| {
                            if (target < borrowed.first) continue;
                            if (target > borrowed.end_doc) return error.CorruptFile;
                            try execution_mod.charge(1);
                            const offset: u6 = @intCast(target - borrowed.first);
                            if (borrowed.bits & (@as(u64, 1) << offset) != 0) out[slot] += borrowed.scores[offset];
                        } else if (scores.owner.optional_phase != .exhausted and scores.owner.optional_doc == target) {
                            out[slot] += scores.owner.optional.score();
                        }
                    }
                }
            };
            fn consume(context: *anyopaque, source: transport.Block) anyerror!transport.Outcome {
                const join: *@This() = @ptrCast(@alignCast(context));
                var scores = Scores{ .owner = join.owner, .required = source };
                try join.output.consume(.{ .docs = source.docs, .live = source.live, .score_context = &scores, .score_fn = Scores.one, .score_batch_fn = Scores.batch });
                // A required-only bound cannot reject an optional contribution.
                return .{};
            }
        };
        var join = Join{ .owner = self, .output = downstream };
        var input = transport.Consumer{ .context = &join, .complete = downstream.complete, .threshold = -std.math.inf(f32), .consume_fn = Join.consume, .score_demand = downstream.score_demand };
        try self.required.stream(&input);
    }
    fn window(ctx: *anyopaque) anyerror!?scorer_api.ScoreWindow {
        const self: *RequiredOptionalScorer = @ptrCast(@alignCast(ctx));
        if (self.current_doc == std.math.maxInt(u32)) return null;
        if (self.window_cache) |cached| return cached.suffix(self.current_doc);
        const source = (try self.required.windowFn.?(self.required.ctx)) orelse return null;
        try execution_mod.charge(source.scores.len + 2 * @as(usize, @popCount(source.bits)));
        @memcpy(self.window_scores[0..source.scores.len], source.scores);
        var bits = source.bits;
        while (bits != 0) {
            const bit = @ctz(bits);
            const target = source.first + @as(u32, bit);
            try self.positionOptional(target);
            if (self.optional_phase != .exhausted and self.optional_doc == target) self.window_scores[bit] += self.optional.score();
            bits &= bits - 1;
        }
        var result = source;
        result.scores = self.window_scores[0..source.scores.len];
        result.upper = scorer_api.ScoreWindow.maximum(result.scores, result.bits);
        self.window_cache = result;
        self.current_score = result.scores[self.current_doc - result.first];
        self.score_ready = true;
        return result;
    }
    fn bound(ctx: *anyopaque) anyerror!?scorer_api.ScoreBound {
        const self: *RequiredOptionalScorer = @ptrCast(@alignCast(ctx));
        if (self.window_cache) |cached| return .{ .score = cached.upper, .end_doc = cached.end_doc };
        var result = (try self.required.bound()) orelse return null;
        if (self.optional_phase != .exhausted) {
            if (self.optional_doc > self.current_doc) {
                result.end_doc = @min(result.end_doc, self.optional_doc - 1);
            } else {
                const optional = (try self.optional.bound()) orelse return null;
                result.score = scorer_api.ScoreBound.add(result.score, optional.score);
                result.end_doc = @min(result.end_doc, optional.end_doc);
                // This match's optional upper bound remains a valid proof for
                // skipping the interval. At the next candidate, however, the
                // optional input may be absent and provide a much tighter cap.
                result.refresh_after = @min(result.refresh_after, self.current_doc);
            }
        }
        return result;
    }
    fn gather(self: *RequiredOptionalScorer) !void {
        self.score_ready = false;
        self.current_doc = self.required.doc();
        if (self.window_cache) |cached| {
            if (self.current_doc <= cached.end_doc) {
                std.debug.assert(self.current_doc >= cached.first);
                self.current_score = cached.scores[self.current_doc - cached.first];
                self.score_ready = true;
                return;
            }
            self.window_cache = null;
        }
        // A child already positioned beyond this candidate proves absence.
        // Keep that position instead of dispatching an advance that cannot move.
        try self.positionOptional(self.current_doc);
    }
    pub fn next(ctx: *anyopaque) anyerror!bool {
        const s: *RequiredOptionalScorer = @ptrCast(@alignCast(ctx));
        if (!try s.required.next()) {
            s.window_cache = null;
            s.current_doc = std.math.maxInt(u32);
            s.score_ready = false;
            return false;
        }
        try s.gather();
        return true;
    }
    pub fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
        const s: *RequiredOptionalScorer = @ptrCast(@alignCast(ctx));
        if (!try s.required.advance(target)) {
            s.window_cache = null;
            s.current_doc = std.math.maxInt(u32);
            s.score_ready = false;
            return false;
        }
        try s.gather();
        return true;
    }
    pub fn doc(ctx: *anyopaque) u32 {
        const s: *RequiredOptionalScorer = @ptrCast(@alignCast(ctx));
        return s.current_doc;
    }
    pub fn score(ctx: *anyopaque) f32 {
        const s: *RequiredOptionalScorer = @ptrCast(@alignCast(ctx));
        if (!s.score_ready) {
            s.current_score = s.required.score();
            if (s.optionalMatchesCurrent()) s.current_score += s.optional.score();
            s.score_ready = true;
        }
        return s.current_score;
    }
    pub fn visitCurrent(self: *RequiredOptionalScorer, visitor: anytype) !void {
        try visitor.child(&self.required);
        if (self.optionalMatchesCurrent()) try visitor.child(&self.optional);
    }
    fn optionalMatchesCurrent(self: *const RequiredOptionalScorer) bool {
        return self.optional_phase != .exhausted and self.optional_doc == self.current_doc;
    }
};

pub const BoostScorer = struct {
    pub fn visitCurrent(self: *BoostScorer, visitor: anytype) !void {
        try visitor.child(&self.child);
    }
    // The transport represents scores as slices. A constant score needs no
    // request workspace or child score evaluation for either view size.
    const constant_scores = stream_mod.unit_scores;
    const zero_scores: [stream_mod.capacity]f32 = @splat(0);
    child: scorer_api.Scorer,
    factor: f32,
    constant: bool = false,
    pub fn create(arena: Allocator, child: scorer_api.Scorer, factor: f32) !scorer_api.Scorer {
        return createImpl(arena, child, factor, false);
    }
    pub fn createConstant(arena: Allocator, child: scorer_api.Scorer) !scorer_api.Scorer {
        // The constructor-owned identity proves the native iterator type.
        // Its producer owns fixed scores without another movement wrapper.
        if (child.specialization() == .membership_term) {
            if (child.native(term_mod.Scorer)) |term| {
                var result = term.constantHandle(child.approx_df);
                result.positioned = child.positioned;
                result.membership_cache = child.membership_cache;
                return result;
            }
        }
        return createImpl(arena, child, 1, true);
    }
    fn createImpl(arena: Allocator, child: scorer_api.Scorer, factor: f32, comptime constant: bool) !scorer_api.Scorer {
        const s = try arena.create(BoostScorer);
        s.* = .{ .child = child, .factor = factor, .constant = constant };
        const streaming = constant and child.pure_score and child.block_stream and child.streamFn != null;
        const fixed_window = (constant or factor == 0) and child.pure_score and child.windowFn != null;
        const fixed_val: f32 = if (constant)
            1
        else if (factor == 0)
            0
        else if (child.fixedScore()) |c| blk: {
            const v = c * factor;
            break :blk if (std.math.isFinite(v) and v >= 0) v else std.math.nan(f32);
        } else std.math.nan(f32);
        return scorer_api.Scorer.initNative(s, if (constant) .constant_score else .generic, .{
            .approx_df = child.approx_df,
            .nextFn = next,
            .advanceFn = advance,
            .docFn = doc,
            .scoreFn = if (!constant and factor == 0) scorer_api.zeroScore else score,
            .fixed_score = fixed_val,
            .boundFn = bound,
            .retainFn = if (factor == 0 and child.retainFn != null) retain else null,
            .probeFn = if (child.probeFn != null) probe else null,
            .retainDocsFn = if (child.retainDocsFn != null) retainDocs else null,
            .pure_score = constant or child.pure_score or factor == 0,
            .streamFn = if (streaming) streamConstant else null,
            .block_stream = streaming,
            .range_stream = streaming and child.range_stream,
            .windowFn = if (fixed_window) (if (constant) windowConstant else windowZero) else null,
        });
    }
    fn streamConstant(ctx: *anyopaque, downstream: *stream_mod.Consumer) anyerror!void {
        const self: *BoostScorer = @ptrCast(@alignCast(ctx));
        const Forward = struct {
            output: *stream_mod.Consumer,
            fn prepare(context: *anyopaque, doc_id: u32) anyerror!?u32 {
                const forward: *@This() = @ptrCast(@alignCast(context));
                return forward.output.prepare_fn.?(forward.output.context, doc_id);
            }
            fn consume(context: *anyopaque, source: stream_mod.Block) anyerror!stream_mod.Outcome {
                const forward: *@This() = @ptrCast(@alignCast(context));
                var block = source;
                // Keep the producer's lazy visit callback and its context.
                // Only the score values change; no borrowed rows are copied.
                block.values = constant_scores[0..source.docs.len];
                try forward.output.consume(block);
                // Child membership scores are zero, independently of the
                // wrapper's constant score. Preserve movement, not score pruning.
                return .{ .action = forward.output.action };
            }
        };
        var forward = Forward{ .output = downstream };
        var input = stream_mod.Consumer{
            .context = &forward,
            .complete = downstream.complete,
            .score_demand = .selected,
            .prepare_fn = if (downstream.prepare_fn != null) Forward.prepare else null,
            .consume_fn = Forward.consume,
        };
        try self.child.stream(&input);
    }
    fn windowConstant(ctx: *anyopaque) anyerror!?scorer_api.ScoreWindow {
        const self: *BoostScorer = @ptrCast(@alignCast(ctx));
        var window = (try self.child.windowFn.?(self.child.ctx)) orelse return null;
        window.scores = constant_scores[0..64];
        window.upper = 1;
        return window;
    }
    fn windowZero(ctx: *anyopaque) anyerror!?scorer_api.ScoreWindow {
        const self: *BoostScorer = @ptrCast(@alignCast(ctx));
        var window = (try self.child.windowFn.?(self.child.ctx)) orelse return null;
        window.scores = zero_scores[0..window.scores.len];
        window.upper = 0;
        return window;
    }
    fn bound(ctx: *anyopaque) anyerror!?scorer_api.ScoreBound {
        const self: *BoostScorer = @ptrCast(@alignCast(ctx));
        if (self.constant or self.factor == 0) return .{ .score = if (self.constant) 1 else 0, .end_doc = std.math.maxInt(u32) - 1 };
        var result = (try self.child.bound()) orelse return null;
        result.score = scorer_api.ScoreBound.multiply(result.score, self.factor);
        return result;
    }
    fn retain(ctx: *anyopaque, first: u32, source: u64) anyerror!u64 {
        const self: *BoostScorer = @ptrCast(@alignCast(ctx));
        try execution_mod.charge(@popCount(source));
        return self.child.retainFn.?(self.child.ctx, first, source);
    }
    fn probe(ctx: *anyopaque, target: u32) anyerror!bool {
        const self: *BoostScorer = @ptrCast(@alignCast(ctx));
        try execution_mod.charge(1);
        return self.child.probeFn.?(self.child.ctx, target);
    }
    fn retainDocs(ctx: *anyopaque, docs: []const u32, live: *u128) anyerror!void {
        const self: *BoostScorer = @ptrCast(@alignCast(ctx));
        return self.child.retainDocsFn.?(self.child.ctx, docs, live);
    }
    pub fn next(ctx: *anyopaque) anyerror!bool {
        const s: *BoostScorer = @ptrCast(@alignCast(ctx));
        return s.child.next();
    }
    pub fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
        const s: *BoostScorer = @ptrCast(@alignCast(ctx));
        return s.child.advance(target);
    }
    pub fn doc(ctx: *anyopaque) u32 {
        const s: *BoostScorer = @ptrCast(@alignCast(ctx));
        return s.child.doc();
    }
    pub fn score(ctx: *anyopaque) f32 {
        const s: *BoostScorer = @ptrCast(@alignCast(ctx));
        if (s.constant) return 1;
        if (s.factor == 0) return 0;
        return s.child.score() * s.factor;
    }
};

/// must_not 제외 — 메인 스코어러에서 제외 집합에 속한 문서 제거.
pub const ExclusionScorer = struct {
    pub fn visitCurrent(self: *ExclusionScorer, visitor: anytype) !void {
        try visitor.child(&self.main);
    }
    pub fn handle(self: *ExclusionScorer) scorer_api.Scorer {
        return scorer_api.Scorer.initNative(self, .exclusion, .{
            .approx_df = self.main.approx_df,
            .nextFn = ExclusionScorer.next,
            .advanceFn = ExclusionScorer.advance,
            .docFn = ExclusionScorer.doc,
            .scoreFn = ExclusionScorer.score,
            .boundFn = if (self.main.boundFn != null) ExclusionScorer.bound else null,
            .competitiveFn = if (self.main.canSkip()) ExclusionScorer.competitive else null,
            .pure_score = self.main.pure_score,
            .streamFn = if (self.main.pure_score) ExclusionScorer.stream else null,
            .block_stream = self.main.pure_score and self.main.block_stream,
            .windowFn = if (self.main.windowFn != null) ExclusionScorer.window else null,
        });
    }
    pub fn stream(context: *anyopaque, consumer: *stream_mod.Consumer) anyerror!void {
        const self: *ExclusionScorer = @ptrCast(@alignCast(context));
        const transport = stream_mod;
        const Filter = struct {
            owner: *ExclusionScorer,
            downstream: *transport.Consumer,
            fn consume(ctx: *anyopaque, source: transport.Block) anyerror!transport.Outcome {
                const filter: *@This() = @ptrCast(@alignCast(ctx));
                var block = source;
                for (filter.owner.nots) |*negative| {
                    try negative.removeMatches(source.docs, &block.live);
                    if (block.live == 0) break;
                }
                try filter.downstream.consume(block);
                return .{ .threshold = filter.downstream.threshold };
            }
        };
        var filter = Filter{ .owner = self, .downstream = consumer };
        var not_df: u64 = 0;
        for (self.nots) |neg| not_df +|= neg.approx_df;
        // When exclusion is weak (most matches survive), allow eager block
        // scoring so downstream block_union avoids halving lead posting blocks.
        const demand: @FieldType(transport.Consumer, "score_demand") = if (consumer.score_demand == .all and not_df * 2 <= self.main.approx_df) .all else .selected;
        var filtered = transport.Consumer{ .context = &filter, .complete = consumer.complete, .threshold = consumer.threshold, .consume_fn = Filter.consume, .score_demand = demand };
        try self.main.stream(&filtered);
    }
    main: scorer_api.Scorer,
    nots: []scorer_api.Scorer,
    current_doc: u32 = std.math.maxInt(u32),
    window_cache: ?scorer_api.ScoreWindow = null,

    fn window(ctx: *anyopaque) anyerror!?scorer_api.ScoreWindow {
        const self: *ExclusionScorer = @ptrCast(@alignCast(ctx));
        const current = self.current_doc;
        if (current == std.math.maxInt(u32)) return null;
        if (self.window_cache) |cached| return cached.suffix(current);
        var result = (try self.main.windowFn.?(self.main.ctx)) orelse return null;
        for (self.nots) |*negative| {
            if (!try negative.advance(current)) continue;
            while (negative.doc() <= result.end_doc) {
                const bit: u6 = @intCast(negative.doc() - result.first);
                result.bits &= ~(@as(u64, 1) << bit);
                if (!try negative.next()) break;
            }
        }
        self.window_cache = result;
        return result;
    }

    fn bound(ctx: *anyopaque) anyerror!?scorer_api.ScoreBound {
        const self: *ExclusionScorer = @ptrCast(@alignCast(ctx));
        return self.main.bound();
    }

    fn excluded(self: *ExclusionScorer, d: u32) anyerror!bool {
        if (self.window_cache) |cached| {
            if (d <= cached.end_doc) {
                try execution_mod.charge(1);
                return cached.bits & (@as(u64, 1) << @as(u6, @intCast(d - cached.first))) == 0;
            }
            self.window_cache = null;
        }
        for (self.nots) |*n| {
            if (try n.contains(d)) return true;
        }
        return false;
    }

    /// A score-neutral exclusion forwards the parent's threshold unchanged.
    /// Reject score-ineligible main candidates before touching negative inputs;
    /// this composes with any main scorer, not a recognized terminal query shape.
    pub fn competitive(ctx: *anyopaque, threshold: f32) anyerror!bool {
        const self: *ExclusionScorer = @ptrCast(@alignCast(ctx));
        while (try self.main.skipBelow(threshold)) {
            const candidate = self.main.doc();
            if (!try self.excluded(candidate)) {
                self.current_doc = candidate;
                return true;
            }
        }
        self.window_cache = null;
        self.current_doc = std.math.maxInt(u32);
        return false;
    }

    pub fn next(ctx: *anyopaque) anyerror!bool {
        const self: *ExclusionScorer = @ptrCast(@alignCast(ctx));
        while (try self.main.next()) {
            const candidate = self.main.doc();
            if (try self.excluded(candidate)) continue;
            self.current_doc = candidate;
            return true;
        }
        self.window_cache = null;
        self.current_doc = std.math.maxInt(u32);
        return false;
    }

    pub fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
        const self: *ExclusionScorer = @ptrCast(@alignCast(ctx));
        if (!try self.main.advance(target)) {
            self.window_cache = null;
            self.current_doc = std.math.maxInt(u32);
            return false;
        }
        while (try self.excluded(self.main.doc())) {
            if (!try self.main.next()) {
                self.window_cache = null;
                self.current_doc = std.math.maxInt(u32);
                return false;
            }
        }
        self.current_doc = self.main.doc();
        return true;
    }

    pub fn doc(ctx: *anyopaque) u32 {
        const self: *ExclusionScorer = @ptrCast(@alignCast(ctx));
        return self.current_doc;
    }

    pub fn score(ctx: *anyopaque) f32 {
        const self: *ExclusionScorer = @ptrCast(@alignCast(ctx));
        return self.main.score();
    }
};
