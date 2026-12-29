//! Field-order proofs read the current heap and immutable block metadata.
//! They return seek decisions; the collector owns movement and exact counting.
const std = @import("std");
const search_mod = @import("field_order.zig");
const column_view_mod = @import("../../values/view.zig");
const result_collection = @import("results.zig");
const sort_plan_mod = @import("sort_plan.zig");
const execution_mod = @import("../../runtime/execution.zig");
const SortedHeap = result_collection.SortedHeap;
const SortedEntry = search_mod.Entry;

pub fn bestNumericValue(bound: column_view_mod.NumericCursor.SortBounds, spec: search_mod.SortSpec) search_mod.SortValue {
    if (spec.missing_first and bound.has_missing.?) return .{ .present = false, .encoded = 0 };
    return .{ .present = true, .encoded = if (spec.desc) bound.maximum else bound.minimum };
}

pub fn skipNumericBlock(bound: column_view_mod.NumericCursor.SortBounds, spec: search_mod.SortSpec, ordinal: usize, doc: u32, after: ?search_mod.PageCursor, heap: *const SortedHeap, top_k: usize) bool {
    const best_value = bestNumericValue(bound, spec);
    if (after) |cursor| {
        var worst_value = search_mod.SortValue{ .present = true, .encoded = if (spec.desc) bound.minimum else bound.maximum };
        if (!spec.missing_first and bound.has_missing.?) worst_value = .{ .present = false, .encoded = 0 };
        const boundary = SortedEntry{ .hit = cursor.last, .values = cursor.values };
        const worst = SortedEntry{ .hit = .{ .score = 0, .segment_ord = @intCast(ordinal), .doc_id = bound.next_doc - 1 }, .values = @as(*[1]search_mod.SortValue, &worst_value)[0..] };
        if (!heap.context.better(boundary, worst)) return true;
    }
    // The numeric collector owns both admission and its conservative threshold.
    // Avoid rebuilding a generic key row and redispatching the same ordering.
    const numeric = heap.numeric orelse return false;
    std.debug.assert(numeric.limit == top_k);
    return !numeric.wouldAccept(.{ .score = 0, .segment_ord = @intCast(ordinal), .doc_id = doc }, best_value.present, best_value.encoded);
}

pub fn skipSortBlock(plan: *const sort_plan_mod.Plan, ordinal: usize, doc_id: u32, after: ?search_mod.PageCursor, heap: *const SortedHeap, top_k: usize) !?u32 {
    try execution_mod.charge(1);
    const blocks = plan.blocks(ordinal);
    const block_id = doc_id / sort_plan_mod.block_docs;
    if (block_id >= blocks.len) return error.InvalidSortPlan;
    const block = blocks[block_id];
    if (block.last_doc < doc_id or block.last_doc == std.math.maxInt(u32)) return error.InvalidSortPlan;
    const best = block.best orelse return block.last_doc + 1;
    const worst = block.worst orelse return error.InvalidSortPlan;
    if (after) |cursor| {
        const boundary = SortedEntry{ .hit = cursor.last, .values = cursor.values };
        if (!heap.context.better(boundary, .{ .hit = worst.hit, .values = worst.values })) return block.last_doc + 1;
    }
    if (heap.count() == top_k and !heap.context.better(.{ .hit = best.hit, .values = best.values }, heap.peek().?)) return block.last_doc + 1;
    return null;
}
