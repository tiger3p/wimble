//! 검색: 쿼리 모델, BM25 점수, top-K 컬렉터.

const allocation_test_mod = @import("../testing/allocations.zig");
const multiterm_mod = @import("multiterm.zig");
const spans_mod = @import("spans.zig");
const intervals_mod = @import("intervals.zig");
const typed_mod = @import("../values/typed.zig");
const fields_mod = @import("../json/fields.zig");
const nested_mod = @import("../json/nested.zig");
const shape_mod = @import("../spatial/shape.zig");
const geo_mod = @import("../spatial/geo.zig");
const term_selection_mod = @import("prepare/term_selection.zig");
const statistics_mod = @import("statistics.zig");
const search_mod = @import("../vector/search.zig");
const similarity_mod = @import("score/similarity.zig");
const scorer_mod = @import("execute/scorer.zig");
const field_order_mod = @import("collect/field_order.zig");
const score_topk_mod = @import("collect/score_topk.zig");

// Test-only module dependencies.
const execution_mod = @import("../runtime/execution.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Occur = enum { must, should, must_not };

/// 용어 절. field == null이면 모든 indexed 필드를 대상으로 한다.
pub const TermClause = struct {
    field: ?u16 = null,
    term: []const u8,
};

/// 구문 절. terms는 토크나이즈된 순서 그대로. 문서 내 연속 위치 정합이 필요하다.
/// field == null이면 각 text 필드별로 독립 실행 후 점수 합산.
pub const PhraseClause = struct {
    field: ?u16 = null,
    terms: []const []const u8,
    /// Explicit query positions, preserving stop-word holes; empty means 0..n-1.
    positions: []const u32 = &.{},
    /// Maximum adjusted-position window distance; adjacent transposition costs 2.
    slop: u32 = 0,
};

pub const QueryClause = union(enum) {
    term: TermClause,
    phrase: PhraseClause,
};

pub const Clause = struct {
    occur: Occur = .should,
    q: QueryClause,
};

// ---------------------------------------------------------------------------
// 쿼리 AST — 실행기(리더)가 세그먼트별로 이터레이터(Scorer) 트리로 컴파일한다.
// ---------------------------------------------------------------------------

// Preserve existing cursor tag encodings when adding query node kinds.
const NodeTag = enum(u8) { term, phrase, range, match_all, boolean, boost, constant_score, exists, multi_term, match_none, blended_terms, disjunction_max, span, interval, ip_range, point_range, i64_point_range, json_path, geo_box, geo_distance, geo_polygons, u64_point_range, constant_terms, json_nested, geo_shape, prepared_membership };
pub const Node = union(NodeTag) {
    term: TermClause,
    phrase: PhraseClause,
    range: RangeClause,
    match_all: void,
    boolean: BooleanNode,
    boost: BoostNode,
    constant_score: *const Node,
    exists: u16,
    /// Preparation expands JSON-scoped terms into owned path-qualified leaves.
    multi_term: multiterm_mod.Query,
    match_none: void,
    blended_terms: BlendedTermsNode,
    disjunction_max: DisjunctionMaxNode,
    span: spans_mod.Query,
    interval: intervals_mod.Query,
    ip_range: typed_mod.IpRange,
    point_range: typed_mod.PointRange,
    i64_point_range: typed_mod.I64PointRange,
    json_path: fields_mod.Query,
    geo_box: geo_mod.Box,
    geo_distance: geo_mod.Distance,
    geo_polygons: geo_mod.Polygons,
    u64_point_range: typed_mod.U64PointRange,
    /// Reader-prepared expansion. Input queries must use multi_term.
    constant_terms: ConstantTermsNode,
    /// Same-object correlation; independent from ordinary flattened json_path.
    json_nested: nested_mod.Query,
    geo_shape: shape_mod.Query,
    /// Internal prepared leaf; raw query preparation rejects direct input.
    prepared_membership: *const @import("membership.zig").PreparedMembership,
};

/// fast field 범위 절 (i64/f64는 순서 보존 u64 인코딩 공간).
pub const RangeClause = struct {
    field: u16,
    min: u64,
    max: u64,
};

pub const BooleanNode = struct {
    musts: []const Node = &.{},
    shoulds: []const Node = &.{},
    must_nots: []const Node = &.{},
    minimum_should_match: ?u32 = null,
};

/// Owns selected term strings and immutable segment locations in the preparation arena.
/// This replaces per-term generic AST nodes and the separate metadata hash map.
pub const ConstantTermsNode = struct {
    field: u16,
    terms: []const *const term_selection_mod.Candidate,
};

pub const WeightedTerm = statistics_mod.WeightedTerm;
/// Maximum document frequency shared by weighted terms, summed as Boolean SHOULD.
pub const BlendedTermsNode = struct {
    field: u16,
    terms: []const WeightedTerm,
    /// Reader-owned prepared statistics. Input queries must leave this null.
    prepared: ?struct { doc_freq: u64, documents: u64, total_tokens: u64 } = null,
};

pub const DisjunctionMaxNode = struct { queries: []const Node, tie_breaker: f32 = 0 };

pub const BoostNode = struct { query: *const Node, factor: f32 };

/// RRF over independently prefiltered candidate lists; ranks are one-based.
pub const HybridOptions = struct {
    lexical_candidates: usize = 100,
    vector_candidates: usize = 100,
    rrf_k: f32 = 60,
    lexical_weight: f32 = 1,
    vector_weight: f32 = 1,
    vector_search: search_mod.Options = .{ .mode = .exact },
};

pub const Query = struct {
    root: Node,
    similarity: similarity_mod.BM25 = .{},

    /// 플랫 절 목록에서 1단 불리언 트리 구성 (CLI 파서 편의).
    pub fn fromClauses(clauses: []const Clause, arena: Allocator) Allocator.Error!Query {
        var counts = @as([3]usize, @splat(0));
        for (clauses) |clause| counts[@backingInt(clause.occur)] += 1;
        // Exact allocations keep every transferred slice under an errdefer until
        // all groups succeed. Terms/phrase inputs remain borrowed from clauses.
        const musts = try arena.alloc(Node, counts[@backingInt(Occur.must)]);
        errdefer arena.free(musts);
        const shoulds = try arena.alloc(Node, counts[@backingInt(Occur.should)]);
        errdefer arena.free(shoulds);
        const must_nots = try arena.alloc(Node, counts[@backingInt(Occur.must_not)]);
        errdefer arena.free(must_nots);
        const groups = [_][]Node{ musts, shoulds, must_nots };
        var used = @as([3]usize, @splat(0));
        for (clauses) |clause| {
            const group = @backingInt(clause.occur);
            groups[group][used[group]] = switch (clause.q) {
                .term => |term| .{ .term = term },
                .phrase => |phrase| .{ .phrase = phrase },
            };
            used[group] += 1;
        }
        return .{ .root = .{ .boolean = .{ .musts = musts, .shoulds = shoulds, .must_nots = must_nots } } };
    }
};

pub const Scorer = scorer_mod.Scorer;
pub const ScoreWindow = scorer_mod.ScoreWindow;
pub const ScoreBound = scorer_mod.ScoreBound;

pub const SortSpec = field_order_mod.SortSpec;
pub const SortValue = field_order_mod.SortValue;
pub const PageCursor = field_order_mod.PageCursor;
pub const SearchPage = field_order_mod.SearchPage;
pub const Hit = field_order_mod.Hit;
pub const encodeSortScore = field_order_mod.encodeSortScore;

pub const bm25Idf = similarity_mod.bm25Idf;

/// Exact score heap retained as a compatibility name for existing callers.
pub const TopKCollector = score_topk_mod.ScoreTopK(.exact);

test "topk collector ordering" {
    const gpa = std.testing.allocator;
    var c = TopKCollector.init(gpa, 3);
    defer c.deinit();
    const hits = [_]Hit{
        .{ .score = 1.0, .segment_ord = 0, .doc_id = 0 },
        .{ .score = 5.0, .segment_ord = 0, .doc_id = 1 },
        .{ .score = 3.0, .segment_ord = 0, .doc_id = 2 },
        .{ .score = 4.0, .segment_ord = 1, .doc_id = 0 },
        .{ .score = 2.0, .segment_ord = 1, .doc_id = 1 },
        .{ .score = 9.0, .segment_ord = 2, .doc_id = 7 }, // 최고
    };
    for (hits) |h| try c.push(h);
    const res = try c.results();
    defer gpa.free(res);
    try std.testing.expectEqual(@as(usize, 3), res.len);
    try std.testing.expectEqual(@as(f32, 9.0), res[0].score);
    try std.testing.expectEqual(@as(f32, 5.0), res[1].score);
    try std.testing.expectEqual(@as(f32, 4.0), res[2].score);
}

test "full heap borrow preserves independent top k ties errors and storage" {
    const a = std.testing.allocator;
    var hits: [96]Hit = undefined;
    for (&hits, 0..) |*hit, i| hit.* = .{
        .score = if (i % 11 == 0) -0.0 else @floatFromInt(@as(i32, @intCast((i * 17) % 13)) - 6),
        .segment_ord = @intCast(i % 3),
        .doc_id = @intCast(hits.len - i),
    };
    var expected = hits;
    std.mem.sort(Hit, &expected, {}, struct {
        fn before(_: void, left: Hit, right: Hit) bool {
            if (left.score != right.score) return left.score > right.score;
            if (left.segment_ord != right.segment_ord) return left.segment_ord < right.segment_ord;
            return left.doc_id < right.doc_id;
        }
    }.before);
    for ([_]usize{ 0, 1, 2, 7, 32 }) |cap| {
        var collector = TopKCollector.init(a, cap);
        defer collector.deinit();
        try std.testing.expect(collector.borrowFull() == null);
        for (hits) |hit| {
            if (collector.borrowFull()) |heap| {
                const pointer = collector.heap.items.ptr;
                const capacity = collector.heap.capacity;
                const root = heap.items[0];
                try std.testing.expectError(error.InvalidScore, heap.push(.{ .score = std.math.nan(f32), .segment_ord = 0, .doc_id = 0 }));
                try std.testing.expectError(error.InvalidScore, heap.push(.{ .score = std.math.inf(f32), .segment_ord = 0, .doc_id = 0 }));
                try std.testing.expectEqual(root, heap.items[0]);
                try heap.push(hit);
                try std.testing.expectEqual(pointer, collector.heap.items.ptr);
                try std.testing.expectEqual(capacity, collector.heap.capacity);
                try std.testing.expectEqual(cap, collector.heap.items.len);
            } else try collector.push(hit);
        }
        const actual = try collector.results();
        defer a.free(actual);
        try std.testing.expectEqualSlices(Hit, expected[0..cap], actual);
    }
}

test "default BM25 helpers match independent fixed score values" {
    // Absolute values catch scale/normalization mistakes that monotonicity alone
    // cannot detect. These expectations do not call either product TF kernel.
    const default_bm25 = similarity_mod.BM25{};
    try std.testing.expectApproxEqAbs(@as(f32, 0.28768207245), bm25Idf(1, 1), 0.000001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.69314718056), bm25Idf(2, 1), 0.000001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), default_bm25.tf(1, 10, 10), 0.000001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.375), default_bm25.tf(2, 10, 10), 0.000001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.91304347826), default_bm25.tf(2, 0, 10), 0.000001);
}

pub const VectorSearchResult = struct { hits: []Hit, stats: search_mod.Stats };
pub const HybridSearchResult = struct { hits: []Hit, vector_stats: search_mod.Stats };

test "flat Boolean clauses retain grouping and release partial allocations" {
    try allocation_test_mod.checkAllFailures(std.testing.allocator, struct {
        fn run(a: Allocator) !void {
            const clauses = [_]Clause{
                .{ .occur = .should, .q = .{ .term = .{ .term = "first" } } },
                .{ .occur = .must, .q = .{ .phrase = .{ .field = 1, .terms = &.{ "a", "b" }, .positions = &.{ 0, 2 }, .slop = 1 } } },
                .{ .occur = .must_not, .q = .{ .term = .{ .term = "excluded" } } },
                .{ .occur = .must, .q = .{ .term = .{ .field = 2, .term = "required" } } },
                .{ .occur = .should, .q = .{ .term = .{ .term = "second" } } },
                .{ .occur = .must_not, .q = .{ .phrase = .{ .terms = &.{ "x", "y" } } } },
            };
            const query = try Query.fromClauses(&clauses, a);
            const boolean = query.root.boolean;
            defer a.free(boolean.musts);
            defer a.free(boolean.shoulds);
            defer a.free(boolean.must_nots);
            try std.testing.expectEqual(@as(usize, 2), boolean.musts.len);
            try std.testing.expectEqual(@as(usize, 2), boolean.shoulds.len);
            try std.testing.expectEqual(@as(usize, 2), boolean.must_nots.len);
            try std.testing.expectEqual(@as(?u16, 1), boolean.musts[0].phrase.field);
            try std.testing.expectEqualSlices(u32, &.{ 0, 2 }, boolean.musts[0].phrase.positions);
            try std.testing.expectEqual(@as(u32, 1), boolean.musts[0].phrase.slop);
            try std.testing.expectEqualStrings("required", boolean.musts[1].term.term);
            try std.testing.expectEqualStrings("first", boolean.shoulds[0].term.term);
            try std.testing.expectEqualStrings("second", boolean.shoulds[1].term.term);
            try std.testing.expectEqualStrings("excluded", boolean.must_nots[0].term.term);
            try std.testing.expectEqualStrings("y", boolean.must_nots[1].phrase.terms[1]);
        }
    }.run, .{});
}

test "competitive cursor reuses proven intervals and refreshes at boundaries" {
    const Fake = struct {
        current: u32 = std.math.maxInt(u32),
        bounds: usize = 0,
        fail_at: ?u32 = null,
        refine: bool = false,
        fn next(ctx: *anyopaque) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return advance(ctx, if (self.current == std.math.maxInt(u32)) 0 else self.current + 1);
        }
        fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.current = target;
            return target < 12;
        }
        fn doc(ctx: *anyopaque) u32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.current;
        }
        fn score(ctx: *anyopaque) f32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.refine and self.current % 4 != 0) return 0;
            return @floatFromInt(doc(ctx) / 4 + 1);
        }
        fn bound(ctx: *anyopaque) anyerror!?ScoreBound {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.bounds += 1;
            if (self.fail_at) |at| if (self.current >= at) return error.CorruptFile;
            return .{
                .score = score(ctx),
                .end_doc = (self.current / 4 + 1) * 4 - 1,
                .refresh_after = if (self.refine and self.current % 4 == 0) self.current else std.math.maxInt(u32),
            };
        }
        fn scorer(self: *@This()) Scorer {
            return .{ .ctx = self, .nextFn = next, .advanceFn = advance, .docFn = doc, .scoreFn = score, .boundFn = bound };
        }
    };
    var fake = Fake{};
    var cursor = fake.scorer();
    for (0..4) |i| {
        try std.testing.expect(try cursor.skipBelow(1));
        try std.testing.expectEqual(@as(u32, @intCast(i)), cursor.doc());
        try std.testing.expectEqual(@as(usize, 1), fake.bounds);
    }
    try std.testing.expect(try cursor.skipBelow(2));
    try std.testing.expectEqual(@as(u32, 4), cursor.doc());
    try std.testing.expectEqual(@as(usize, 2), fake.bounds);
    // Raising the threshold can skip the remainder of a cached interval.
    try std.testing.expect(try cursor.skipBelow(3));
    try std.testing.expectEqual(@as(u32, 8), cursor.doc());
    try std.testing.expectEqual(@as(usize, 3), fake.bounds);
    // Lowering it does not invalidate a conservative document-range proof.
    try std.testing.expect(try cursor.skipBelow(1));
    try std.testing.expectEqual(@as(u32, 9), cursor.doc());
    try std.testing.expectEqual(@as(usize, 3), fake.bounds);
    try std.testing.expect(!try cursor.skipBelow(4));

    fake = .{ .fail_at = 4 };
    cursor = fake.scorer();
    try std.testing.expect(try cursor.skipBelow(1));
    try std.testing.expect(try cursor.advance(4));
    try std.testing.expectError(error.CorruptFile, cursor.skipBelow(1));

    // A broad conservative proof must not hide a tighter bound after a sparse
    // contribution disappears. End-of-proof and refresh point are distinct.
    fake = .{ .refine = true };
    cursor = fake.scorer();
    try std.testing.expect(try cursor.skipBelow(1));
    try std.testing.expectEqual(@as(u32, 0), cursor.doc());
    try std.testing.expect(try cursor.skipBelow(1));
    try std.testing.expectEqual(@as(u32, 4), cursor.doc());
    try std.testing.expectEqual(@as(usize, 3), fake.bounds);
    try std.testing.expect(try cursor.skipBelow(3));
    try std.testing.expectEqual(@as(u32, 8), cursor.doc());
}

test "membership window prepays work before mutating live candidates" {
    const Fake = struct {
        fn next(_: *anyopaque) anyerror!bool {
            return error.UnexpectedMove;
        }
        fn advance(_: *anyopaque, _: u32) anyerror!bool {
            return error.UnexpectedMove;
        }
        fn doc(_: *anyopaque) u32 {
            return 0;
        }
        fn score(_: *anyopaque) f32 {
            return 0;
        }
        fn window(_: *anyopaque) anyerror!?ScoreWindow {
            return error.UnexpectedWindow;
        }
    };
    var marker: u8 = 0;
    var cursor = Scorer{ .ctx = &marker, .nextFn = Fake.next, .advanceFn = Fake.advance, .docFn = Fake.doc, .scoreFn = Fake.score, .windowFn = Fake.window, .pure_score = true, .positioned = true, .membership_cache = .{ .first = 0, .length = 64, .bits = 0x5555555555555555 } };
    var docs: [64]u32 = undefined;
    for (&docs, 0..) |*value, i| value.* = @intCast(i);
    const all: u128 = std.math.maxInt(u64);
    var live = all;
    var cancelled = std.atomic.Value(bool).init(false);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 0, .local_only = true };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.QueryTooComplex, cursor.removeMatches(&docs, &live));
    try std.testing.expectEqual(all, live);
    try std.testing.expectEqual(@as(usize, 0), scope.work.load(.monotonic));
    scope.max_work = 64;
    try cursor.removeMatches(&docs, &live);
    try std.testing.expectEqual(@as(u128, 0xaaaaaaaaaaaaaaaa), live);
    try std.testing.expectEqual(@as(usize, 64), scope.work.load(.monotonic));
    live = all;
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, cursor.removeMatches(&docs, &live));
    try std.testing.expectEqual(all, live);
}
