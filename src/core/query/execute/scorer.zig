//! Low-level monotonic scorer, borrowed window and conservative bound contracts.
//! Independent of query syntax, field bindings, reader and result ownership.
const stream_mod = @import("stream.zig");
const context_mod = @import("../../runtime/execution.zig");

const std = @import("std");

pub const Specialization = enum(u8) { generic, term, membership_term, constant_term, constant_score, provider_term, term_union, sum, flat_union, scored_term_union, membership_union, conjunction, required_optional, exclusion, membership_sum, all_documents };

// One registration replaces the caller-written kind. It records the concrete
// type and semantic mode chosen together by the producer's handle constructor;
// callbacks/capabilities stay in the handle, without a second dispatch table.
const Native = opaque {};
const Registration = struct { type_key: *const u8, kind: Specialization };
fn TypeKey(comptime T: type) type {
    return struct {
        const Cursor = T;
        // Distinct mutable storage gives each type an address identity. Never
        // written: equal constant objects may otherwise be merged by codegen.
        var identity: u8 = 0;
    };
}
fn registration(comptime T: type, comptime kind: Specialization) *const Native {
    const Value = struct {
        const value: Registration = .{ .type_key = &TypeKey(T).identity, .kind = kind };
    };
    return @ptrCast(&Value.value);
}

/// Shared callback for score-free membership cursors.
pub fn zeroScore(_: *anyopaque) f32 {
    return 0;
}
/// Bound for cursors whose every match has the constant score one.
pub fn unitScoreBound(_: *anyopaque) anyerror!?ScoreBound {
    return .{ .score = 1, .end_doc = std.math.maxInt(u32) - 1 };
}

/// Borrowed score-bearing view at the current document. The producer remains
/// at that document; consumers advance explicitly past end_doc after use.
/// Only bits at/after the current document are present. The view is invalidated
/// by movement outside its interval, never retained in a public result.
pub const ScoreWindow = struct {
    first: u32,
    end_doc: u32,
    bits: u64,
    scores: []const f32,
    upper: f32,

    pub fn suffix(self: ScoreWindow, current: u32) ScoreWindow {
        std.debug.assert(current >= self.first and current <= self.end_doc);
        var result = self;
        result.bits &= @as(u64, std.math.maxInt(u64)) << @as(u6, @intCast(current - self.first));
        return result;
    }
    pub fn maximum(scores: []const f32, bits: u64) f32 {
        var remaining = bits;
        var upper: f32 = 0;
        while (remaining != 0) {
            const value = scores[@ctz(remaining)];
            if (!std.math.isFinite(value) or value < 0) return std.math.inf(f32);
            upper = @max(upper, value);
            remaining &= remaining - 1;
        }
        return upper;
    }
};

const MembershipCache = struct {
    bits: u64 = 0,
    first: u32 = 0,
    length: u8 = 0,

    fn clear(self: *MembershipCache) void {
        self.length = 0;
    }
    fn set(self: *MembershipCache, window: ScoreWindow) void {
        std.debug.assert(window.end_doc >= window.first);
        const length = @as(u64, window.end_doc) - window.first + 1;
        std.debug.assert(length <= 64);
        self.* = .{ .bits = window.bits, .first = window.first, .length = @intCast(length) };
    }
    fn covers(self: MembershipCache, target: u32) bool {
        return self.length != 0 and target >= self.first and target - self.first < self.length;
    }
    fn end(self: MembershipCache) u32 {
        std.debug.assert(self.length != 0);
        return self.first + self.length - 1;
    }
    fn contains(self: MembershipCache, target: u32) bool {
        std.debug.assert(self.covers(target));
        return self.bits & (@as(u64, 1) << @as(u6, @intCast(target - self.first))) != 0;
    }
};

/// 세그먼트별 스코어러 인터페이스 — D계층 이터레이터 계약의 실행 표현.
/// 문서 id 오름차순으로만 이동한다.
pub const Scorer = struct {
    ctx: *anyopaque,
    /// 교집합 리드 선택용 근사 문서빈도 (작을수록 리드 적임).
    approx_df: u32 = std.math.maxInt(u32),
    /// Only typed producer constructors issue a native registration. Generic
    /// callback literals do not claim a concrete type. As with ctx/vtables in
    /// Zig, deliberately replacing ctx or forging pointers violates the API.
    native_registration: ?*const Native = null,
    nextFn: *const fn (*anyopaque) anyerror!bool,
    advanceFn: *const fn (*anyopaque, u32) anyerror!bool,
    docFn: *const fn (*anyopaque) u32,
    scoreFn: *const fn (*anyopaque) f32,
    /// Bound applies from doc() through end_doc, inclusive. Unknown/custom scoring
    /// returns null. Intersect child windows before adding nonnegative bounds.
    boundFn: ?*const fn (*anyopaque) anyerror!?ScoreBound = null,
    competitiveFn: ?*const fn (*anyopaque, f32) anyerror!bool = null,
    streamFn: ?*const fn (*anyopaque, *stream_mod.Consumer) anyerror!void = null,
    /// With score_demand=all, the native stream amortizes traversal over blocks.
    /// A streamFn alone may instead wrap scalar competitive iteration. Consumers
    /// that already have a cheap cursor should not add a block adapter to that.
    block_stream: bool = false,
    /// Synchronous borrowed batches, with lazy prefix visits and consumer seeks.
    /// The producer alone moves after normal exhaustion or an explicit seek.
    range_stream: bool = false,
    positioned: bool = false,
    membership_cache: MembershipCache = .{},
    /// Exact membership for one bounded address mask. The result is a subset;
    /// bulk producers amortize the same checks as repeated probes.
    retainFn: ?*const fn (*anyopaque, u32, u64) anyerror!u64 = null,
    /// Optional exact check of a monotonically increasing candidate address.
    /// Success positions doc()/score()/bound() at target; rejection must not
    /// search for a later matching document. Used only behind an AND lead.
    probeFn: ?*const fn (*anyopaque, u32) anyerror!bool = null,
    /// Optional block filter over a sorted slice of document IDs. Retains only
    /// matching bits in `live.*` without partially mutating on error.
    retainDocsFn: ?*const fn (*anyopaque, []const u32, *u128) anyerror!void = null,
    /// Non-NaN finite nonnegative score when every matching document has the
    /// same constant score (e.g. 0.0 for filters, 1.0 for unit constant_score).
    fixed_score: f32 = std.math.nan(f32),
    /// Pure scores may be prepared in a bounded window before visit accounting.
    /// User providers default to false and stay on demand-driven scalar paths.
    pure_score: bool = false,
    windowFn: ?*const fn (*anyopaque) anyerror!?ScoreWindow = null,

    /// A proven upper bound stays valid as this monotonic cursor moves inside
    /// its interval. Reuse it in competitive traversal instead of rebuilding
    /// every composite child's bound for every returned document.
    competitive_bound: ?ScoreBound = null,

    /// Construction inputs only. Progress and ctx belong to the handle/typed
    /// owner, so the callback literal cannot supply another native binding.
    pub const Callbacks = struct {
        approx_df: @FieldType(Scorer, "approx_df") = std.math.maxInt(u32),
        nextFn: @FieldType(Scorer, "nextFn"),
        advanceFn: @FieldType(Scorer, "advanceFn"),
        docFn: @FieldType(Scorer, "docFn"),
        scoreFn: @FieldType(Scorer, "scoreFn"),
        boundFn: @FieldType(Scorer, "boundFn") = null,
        competitiveFn: @FieldType(Scorer, "competitiveFn") = null,
        streamFn: @FieldType(Scorer, "streamFn") = null,
        block_stream: bool = false,
        range_stream: bool = false,
        retainFn: @FieldType(Scorer, "retainFn") = null,
        probeFn: @FieldType(Scorer, "probeFn") = null,
        retainDocsFn: @FieldType(Scorer, "retainDocsFn") = null,
        fixed_score: f32 = std.math.nan(f32),
        pure_score: bool = false,
        windowFn: @FieldType(Scorer, "windowFn") = null,
    };

    /// The producer chooses its semantic mode, callbacks and capabilities in
    /// one construction. This does not allocate or duplicate execution state.
    pub fn initNative(context: anytype, comptime kind: Specialization, callbacks: Callbacks) Scorer {
        const pointer = @typeInfo(@TypeOf(context)).pointer;
        comptime std.debug.assert(pointer.size == .one and !pointer.attrs.@"const" and @typeInfo(pointer.child) != .@"opaque");
        var result = Scorer{ .ctx = context, .nextFn = callbacks.nextFn, .advanceFn = callbacks.advanceFn, .docFn = callbacks.docFn, .scoreFn = callbacks.scoreFn };
        inline for (@typeInfo(Callbacks).@"struct".field_names) |name| {
            @field(result, name) = @field(callbacks, name);
        }
        result.native_registration = registration(pointer.child, kind);
        return result;
    }

    pub fn specialization(self: Scorer) Specialization {
        const value = self.native_registration orelse return .generic;
        const record: *const Registration = @ptrCast(@alignCast(value));
        return record.kind;
    }

    /// Resolve concrete kernels once at preparation/selection boundaries.
    /// Type identity alone does not prove scored, zero or constant semantics.
    pub fn native(self: Scorer, comptime T: type) ?*T {
        const value = self.native_registration orelse return null;
        const record: *const Registration = @ptrCast(@alignCast(value));
        if (record.type_key != &TypeKey(T).identity) return null;
        return @ptrCast(@alignCast(self.ctx));
    }

    pub fn asGeneric(self: Scorer) Scorer {
        var result = self;
        result.native_registration = null;
        return result;
    }

    pub fn next(self: *Scorer) anyerror!bool {
        try context_mod.charge(1);
        const alive = try self.nextFn(self.ctx);
        self.positioned = true;
        self.membership_cache.clear();
        return alive;
    }
    pub fn advance(self: *Scorer, target: u32) anyerror!bool {
        try context_mod.charge(1);
        const alive = try self.advanceFn(self.ctx, target);
        self.positioned = true;
        self.membership_cache.clear();
        return alive;
    }
    pub fn contains(self: *Scorer, target: u32) anyerror!bool {
        try context_mod.charge(1);
        if (self.probeFn) |probe| return probe(self.ctx, target);
        if (self.membership_cache.covers(target)) return self.membership_cache.contains(target);
        if (self.positioned and self.doc() > target) return false;
        if (!self.positioned or self.doc() < target) if (!try self.advance(target)) return false;
        if (self.windowFn) |get_window| if (try get_window(self.ctx)) |window| {
            self.membership_cache.set(window);
            if (self.membership_cache.covers(target)) return self.membership_cache.contains(target);
        };
        return self.doc() == target;
    }
    pub inline fn fixedScore(self: Scorer) ?f32 {
        if (!std.math.isNan(self.fixed_score)) return self.fixed_score;
        if (self.scoreFn == zeroScore) return 0;
        return null;
    }

    pub fn retainDocs(self: *Scorer, docs: []const u32, live: *u128) anyerror!void {
        if (live.* == 0) return;
        if (self.retainDocsFn) |retain_docs| {
            self.membership_cache.clear();
            self.positioned = true;
            return retain_docs(self.ctx, docs, live);
        }
        var pending = live.*;
        var kept = pending;
        while (pending != 0) {
            const slot: usize = @ctz(pending);
            pending &= pending - 1;
            try context_mod.charge(1);
            if (!try self.probeFn.?(self.ctx, docs[slot]))
                kept &= ~(@as(u128, 1) << @as(u7, @intCast(slot)));
        }
        live.* = kept;
    }

    pub fn removeMatches(self: *Scorer, docs: []const u32, live: *u128) anyerror!void {
        if (live.* == 0) return;
        if (self.retainDocsFn) |retain_docs| {
            self.membership_cache.clear();
            self.positioned = true;
            var matched = live.*;
            try retain_docs(self.ctx, docs, &matched);
            live.* &= ~matched;
            return;
        }
        var pending = live.*;
        while (pending != 0) {
            const slot: usize = @ctz(pending);
            const target = docs[slot];
            if (self.windowFn != null and self.probeFn == null and self.pure_score) {
                if (!self.membership_cache.covers(target)) {
                    if (!self.positioned or self.doc() < target) if (!try self.advance(target)) return;
                    const next_doc = self.doc();
                    if (next_doc > target) {
                        var visits: usize = 0;
                        while (pending != 0 and docs[@ctz(pending)] < next_doc) {
                            pending &= pending - 1;
                            visits += 1;
                        }
                        try context_mod.charge(visits);
                        continue;
                    }
                    if (try self.windowFn.?(self.ctx)) |window| self.membership_cache.set(window);
                }
                if (self.membership_cache.covers(target)) {
                    const cached = self.membership_cache;
                    // Restore prepayment of this bounded membership window.
                    // On cancellation/budget failure do not partially alter the
                    // caller's live mask before reporting the failed visit.
                    var remaining = pending;
                    while (remaining != 0) {
                        const index: usize = @ctz(remaining);
                        if (docs[index] > cached.end()) break;
                        remaining &= remaining - 1;
                    }
                    var visits = pending & ~remaining;
                    try context_mod.charge(@popCount(visits));
                    pending = remaining;
                    while (visits != 0) {
                        const index: usize = @ctz(visits);
                        if (cached.bits & (@as(u64, 1) << @as(u6, @intCast(docs[index] - cached.first))) != 0) live.* &= ~(@as(u128, 1) << @as(u7, @intCast(index)));
                        visits &= visits - 1;
                    }
                    continue;
                }
            }
            if (try self.contains(target)) live.* &= ~(@as(u128, 1) << @as(u7, @intCast(slot)));
            pending &= pending - 1;
        }
    }
    pub fn stream(self: *Scorer, consumer: *stream_mod.Consumer) anyerror!void {
        std.debug.assert(consumer.prepare_fn == null or self.range_stream);
        if (self.streamFn) |run| return run(self.ctx, consumer);
        if (self.pure_score and self.windowFn != null) return stream_mod.windows(self, consumer);
        return stream_mod.scalar(self, consumer);
    }
    pub fn doc(self: *const Scorer) u32 {
        return self.docFn(self.ctx);
    }
    pub fn score(self: *const Scorer) f32 {
        return self.scoreFn(self.ctx);
    }

    pub fn canSkip(self: *const Scorer) bool {
        return self.boundFn != null or self.competitiveFn != null;
    }

    pub fn bound(self: *const Scorer) anyerror!?ScoreBound {
        const callback = self.boundFn orelse return null;
        const value = (try callback(self.ctx)) orelse return null;
        if (value.end_doc < self.doc() or !std.math.isFinite(value.score) or value.score < 0) return null;
        return value;
    }

    /// Strict comparison preserves equal-score address ties. Always advance the
    /// complete scorer to the first document outside the proven common window.
    pub fn skipBelow(self: *Scorer, threshold: f32) anyerror!bool {
        if (self.competitiveFn) |competitive| {
            try context_mod.charge(1);
            self.membership_cache.clear();
            self.positioned = true;
            return competitive(self.ctx, threshold);
        }
        if (!try self.next()) return false;
        while (true) {
            const current = self.doc();
            const window = if (self.competitive_bound) |cached|
                (if (current <= @min(cached.end_doc, cached.refresh_after)) cached else (try self.bound()) orelse {
                    self.competitive_bound = null;
                    return true;
                })
            else
                (try self.bound()) orelse return true;
            self.competitive_bound = window;
            if (window.score >= threshold) return true;
            if (window.end_doc == std.math.maxInt(u32)) return false;
            if (!try self.advance(window.end_doc + 1)) return false;
        }
    }
};

/// Inclusive common document interval for competitive score pruning.
pub const ScoreBound = struct {
    score: f32,
    end_doc: u32,
    /// The proof can cover a broad interval while an operator's contribution
    /// changes sooner (for example, a sparse optional match). Refresh at that
    /// transition when visiting candidates, but retain end_doc for safe skips.
    refresh_after: u32 = std.math.maxInt(u32),

    /// Upward rounding remains conservative across compound f32 arithmetic.
    pub fn add(a: f32, b_: f32) f32 {
        return roundUp(a + b_);
    }
    pub fn multiply(a: f32, b_: f32) f32 {
        return roundUp(a * b_);
    }
    /// Pivot order differs from score addition order. Bound the rounding error of
    /// any original-order f32 sum, plus the dismax multiply/add, using gamma_n.
    pub fn unorderedSum(sum: f64, terms: usize) f32 {
        const error_factor = (@as(f64, @floatFromInt(terms)) + 4) * 0x1p-24;
        if (error_factor >= 1) return std.math.inf(f32);
        return roundUp(@floatCast(sum / (1 - error_factor)));
    }
    /// Conservative downward subtraction for passing a downstream competitive
    /// threshold to a lead scorer when `constant_count` sequential f32 constant
    /// follower scores (exact f64 sum = `constant_sum`) will be added.
    /// Guarantees: for all s < subtractConstantSum(T, sum, m),
    /// (((s + c_1) + c_2) + ... + c_m) < T even under worst-case round-up and
    /// catastrophic cancellation near T == sum.
    pub fn subtractConstantSum(threshold: f32, constant_sum: f64, constant_count: u32) f32 {
        if (!std.math.isFinite(threshold) or constant_count == 0) return threshold;
        if (!std.math.isFinite(constant_sum)) return -std.math.inf(f32);
        const t: f64 = threshold;
        const margin = (@as(f64, @floatFromInt(constant_count)) + 2.0) * 0x1p-24;
        if (margin >= 1.0) return -std.math.inf(f32);
        const lowered = (if (t >= 0) t * (1.0 - margin) else t * (1.0 + margin)) - constant_sum;
        if (!std.math.isFinite(lowered)) return -std.math.inf(f32);
        const approx: f32 = @floatCast(lowered);
        if (!std.math.isFinite(approx)) return -std.math.inf(f32);
        return if (@as(f64, approx) > lowered) std.math.nextAfter(f32, approx, -std.math.inf(f32)) else approx;
    }
    fn roundUp(value: f32) f32 {
        if (!std.math.isFinite(value) or value == 0) return value;
        return @bitCast(@as(u32, @bitCast(value)) + 1);
    }
};

test "ScoreBound.subtractConstantSum never prunes competitive multi-follower f32 round-up sums" {
    // Regression: 6 small constant followers summing sequentially in f32 near T = 1.0.
    const t: f32 = 1.0;
    const c: f32 = 0x1.06p-25;
    const m: u32 = 6;
    const exact_sum: f64 = @as(f64, c) * @as(f64, @floatFromInt(m));
    const lead_t = ScoreBound.subtractConstantSum(t, exact_sum, m);
    const s: f32 = @bitCast(@as(u32, 0x3f7ffffa)); // 1.0 - 6*2^-24
    var acc = s;
    for (0..m) |_| acc += c;
    try std.testing.expect(acc >= t);
    // Soundness: because `acc >= t`, `s` must NOT be strictly below `lead_t`.
    try std.testing.expect(s >= lead_t);
}

test "borrowed stream handle preserves 64-bit footprint" {
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    // Includes retainDocsFn (+8B) and fixed_score (+4B, padded to 8B).
    // Keep its current footprint explicit to catch later state growth.
    try std.testing.expectEqual(@as(usize, 152), @sizeOf(Scorer));
}

test "native registration separates type identity semantic mode and generic callbacks" {
    const First = struct { value: u32 = 1 };
    const Second = struct { value: u32 = 1 };
    const Alias = First;
    const Callbacks = struct {
        fn next(_: *anyopaque) anyerror!bool {
            return false;
        }
        fn advance(_: *anyopaque, _: u32) anyerror!bool {
            return false;
        }
        fn doc(_: *anyopaque) u32 {
            return 0;
        }
    };
    var first: First = .{};
    var second: Second = .{};
    const callbacks: Scorer.Callbacks = .{ .nextFn = Callbacks.next, .advanceFn = Callbacks.advance, .docFn = Callbacks.doc, .scoreFn = zeroScore };
    inline for ([_]Specialization{ .term, .membership_term, .constant_term, .provider_term }) |mode| {
        const one = Scorer.initNative(&first, mode, callbacks);
        const two = Scorer.initNative(&second, mode, callbacks);
        try std.testing.expectEqual(mode, one.specialization());
        try std.testing.expect(one.native(First).? == &first);
        try std.testing.expect(one.native(Alias).? == &first);
        try std.testing.expect(one.native(Second) == null);
        try std.testing.expect(two.native(First) == null);
        try std.testing.expect(two.native(Second).? == &second);
        // Matching callbacks and semantic kind cannot authorize another cast.
        try std.testing.expectEqual(one.nextFn, two.nextFn);
        const generic = one.asGeneric();
        try std.testing.expectEqual(.generic, generic.specialization());
        try std.testing.expect(generic.native(First) == null);
        try std.testing.expectEqual(one.ctx, generic.ctx);
        try std.testing.expectEqual(one.scoreFn, generic.scoreFn);
    }
    const custom = Scorer{ .ctx = &first, .nextFn = Callbacks.next, .advanceFn = Callbacks.advance, .docFn = Callbacks.doc, .scoreFn = zeroScore };
    try std.testing.expectEqual(.generic, custom.specialization());
    try std.testing.expect(custom.native(First) == null);
}
