//! Immutable request collection decisions, resolved after query and sort validation.
//! Segment producers still own their stream/window/block capabilities.
const prepare_mod = @import("../prepare/context.zig");
const field_order = @import("field_order.zig");
const collection_mod = @import("../collection.zig");

// Test-only module dependencies.
const search_mod = @import("../model.zig");
const query_stats = @import("../statistics.zig");
const similarity_mod = @import("../score/similarity.zig");

const std = @import("std");

pub const RootMode = enum { scored, membership, field_membership };
pub const KeyMode = enum { numeric, plain, projected };
pub const Traversal = enum { competitive, complete, planned };

/// Borrowed by segment collectors and joined workers for one request. Owns no
/// query, sort, scorer or result state, and does not determine preparation demand.
pub const CollectionPolicy = struct {
    root_mode: RootMode,
    keys: KeyMode,
    traversal: Traversal,
    fixed_score_hint: ?f32,
    constant_score: bool,

    pub fn resolve(prepared: prepare_mod.Prepared, sorts: []const field_order.SortSpec, top_k: usize, control: ?*const collection_mod.Control) CollectionPolicy {
        var keys: KeyMode = if (sorts.len == 1 and sorts[0].kind == .numeric) .numeric else .plain;
        var needs_scores = sorts.len == 0;
        for (sorts) |spec| {
            if (spec.json != null or spec.spatial != null) keys = .projected;
            if (spec.kind == .score) needs_scores = true;
        }
        const builtin = prepared.statistics.similarity.provider == null;
        // K=0 only needs the anchor's root mode. Relevance needs its fixed hint,
        // but never the recursive field-deferral/pruning proof. A score-keyed
        // field request needs that proof only when its root can be fixed.
        const fixed_score_hint = if (top_k != 0 and (sorts.len == 0 or builtin)) prepare_mod.fixedPageScore(prepared.root) else null;
        const can_defer = sorts.len != 0 and builtin and (!needs_scores or fixed_score_hint != null) and prepare_mod.scoreCanBeDeferred(prepared.root);
        // A fixed relevance score is not sufficient proof for field pruning:
        // constant_score can wrap a phrase or an impure provider query.
        const constant_score = can_defer and fixed_score_hint != null;
        // A supplied plan owns block proofs even for complete collection.
        // Otherwise exact counts forbid competitive skipping, not windows.
        const traversal: Traversal = if (control) |c|
            resolveTraversal(c.options.sort_plan != null, c.complete_collection)
        else
            .competitive;
        return .{
            .root_mode = if (needs_scores or !can_defer) .scored else if (keys == .numeric) .field_membership else .membership,
            .keys = keys,
            .traversal = traversal,
            .fixed_score_hint = fixed_score_hint,
            .constant_score = constant_score,
        };
    }
};

fn resolveTraversal(planned: bool, complete: bool) Traversal {
    return if (planned) .planned else if (complete) .complete else .competitive;
}

test "request collection policy separates root demand fixed proof and traversal" {
    const term: search_mod.Node = .{ .term = .{ .field = 0, .term = "alpha" } };
    const phrase: search_mod.Node = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } };
    const numeric = [_]field_order.SortSpec{.{ .field = 1 }};
    const strings = [_]field_order.SortSpec{.{ .field = 2, .kind = .string }};
    const score_prefix = [_]field_order.SortSpec{ .{ .kind = .score }, .{ .field = 1 } };
    const projected = [_]field_order.SortSpec{.{ .field = 3, .json = .{ .path = &.{"n"}, .type = .u64 } }};
    const Case = struct {
        root: search_mod.Node,
        sorts: []const field_order.SortSpec,
        provider: bool = false,
        mode: RootMode,
        keys: KeyMode,
        fixed: ?f32 = null,
        constant: bool = false,
    };
    const cases = [_]Case{
        .{ .root = term, .sorts = &.{}, .mode = .scored, .keys = .plain },
        .{ .root = .match_all, .sorts = &.{}, .mode = .scored, .keys = .plain, .fixed = 1 },
        .{ .root = term, .sorts = &numeric, .mode = .field_membership, .keys = .numeric },
        .{ .root = term, .sorts = &strings, .mode = .membership, .keys = .plain },
        .{ .root = term, .sorts = &projected, .mode = .membership, .keys = .projected },
        .{ .root = term, .sorts = &score_prefix, .mode = .scored, .keys = .plain },
        .{ .root = term, .sorts = &numeric, .provider = true, .mode = .scored, .keys = .numeric },
        .{ .root = phrase, .sorts = &numeric, .mode = .scored, .keys = .numeric },
        .{ .root = .{ .constant_score = &term }, .sorts = &numeric, .mode = .field_membership, .keys = .numeric, .fixed = 1, .constant = true },
        .{ .root = .{ .constant_score = &term }, .sorts = &score_prefix, .mode = .scored, .keys = .plain, .fixed = 1, .constant = true },
        .{ .root = .{ .constant_score = &phrase }, .sorts = &numeric, .mode = .scored, .keys = .numeric, .fixed = 1 },
        .{ .root = .{ .constant_score = &term }, .sorts = &numeric, .provider = true, .mode = .scored, .keys = .numeric },
        .{ .root = .{ .constant_score = &phrase }, .sorts = &.{}, .mode = .scored, .keys = .plain, .fixed = 1 },
        .{ .root = .{ .constant_score = &term }, .sorts = &.{}, .provider = true, .mode = .scored, .keys = .plain, .fixed = 1 },
    };
    const Provider = struct {
        fn score(_: []const u8, _: similarity_mod.Inputs) f32 {
            unreachable; // Resolving request policy must never call a provider.
        }
    };
    for (cases) |case| {
        var statistics = query_stats.Statistics{ .fields = &.{} };
        if (case.provider) statistics.similarity.provider = .{ .name = "policy", .score = Provider.score };
        const prepared = prepare_mod.Prepared{ .root = case.root, .statistics = &statistics };
        const policy = CollectionPolicy.resolve(prepared, case.sorts, 10, null);
        try std.testing.expectEqual(case.mode, policy.root_mode);
        try std.testing.expectEqual(case.keys, policy.keys);
        try std.testing.expectEqual(case.fixed, policy.fixed_score_hint);
        try std.testing.expectEqual(case.constant, policy.constant_score);
        try std.testing.expectEqual(.competitive, policy.traversal);
        const anchor_only = CollectionPolicy.resolve(prepared, case.sorts, 0, null);
        try std.testing.expectEqual(case.mode, anchor_only.root_mode);
        try std.testing.expectEqual(case.keys, anchor_only.keys);
        try std.testing.expectEqual(@as(?f32, null), anchor_only.fixed_score_hint);
        try std.testing.expect(!anchor_only.constant_score);
    }
    // Test only the boolean policy input here. Real prepared plans are exercised
    // by Reader collection tests; a unit test must not fabricate pruning proof.
    const traversals = [_]struct { planned: bool, complete: bool, expected: Traversal }{
        .{ .planned = false, .complete = false, .expected = .competitive },
        .{ .planned = false, .complete = true, .expected = .complete },
        .{ .planned = true, .complete = false, .expected = .planned },
        .{ .planned = true, .complete = true, .expected = .planned },
    };
    for (traversals) |case| try std.testing.expectEqual(case.expected, resolveTraversal(case.planned, case.complete));
}
