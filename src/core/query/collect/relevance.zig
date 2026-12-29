//! Score-order candidate consumption. Reader owns snapshots; this module owns no segment data.
const field_order = @import("field_order.zig");
const scorer_api = @import("../execute/scorer.zig");
const term_mod = @import("../execute/term.zig");
const results_mod = @import("results.zig");
const score_gate_mod = @import("score_gate.zig");
const collection_mod = @import("../collection.zig");
const execution_mod = @import("../../runtime/execution.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

const TermScorer = term_mod.Scorer;
const SortedHeap = results_mod.SortedHeap;
const RelevanceBlockSink = results_mod.RelevanceBlockSink;

fn collectRelevanceScorer(comptime S: type, ctx: *S, after: ?field_order.PageCursor, control: ?*collection_mod.Control, transient: Allocator, heap: *SortedHeap, ord: usize) !void {
    var sink = RelevanceBlockSink.init(heap, transient, control, after, ord);
    while (try S.next(ctx)) {
        try execution_mod.charge(1);
        try sink.scorer(.{ .doc = S.doc, .score = S.score }, ctx);
    }
}

/// Score-order collection is a consumer of the ordinary scorer contract,
/// regardless of the operator tree. No field-key or value-arena machinery
/// belongs in this loop. Specialized kernels above obey the same sink.
fn collectRelevanceCursor(scorer: *scorer_api.Scorer, fixed_score_hint: ?f32, after: ?field_order.PageCursor, control: ?*collection_mod.Control, transient: Allocator, heap: *SortedHeap, ord: usize) !void {
    var sink = RelevanceBlockSink.init(heap, transient, control, after, ord);
    const complete = control != null and control.?.complete_collection;
    const fixed_score = if (complete) null else fixed_score_hint;
    var first_target: ?u32 = null;
    if (fixed_score) |score| if (after) |cursor| {
        if (cursor.last.score == score) {
            if (ord < cursor.last.segment_ord) return;
            if (ord == cursor.last.segment_ord) {
                if (cursor.last.doc_id == std.math.maxInt(u32)) return;
                first_target = cursor.last.doc_id + 1;
            }
        }
    };
    while (if (first_target) |target| first: {
        first_target = null;
        break :first try scorer.advance(target);
    } else if (!complete and sink.threshold != null and scorer.canSkip())
        try scorer.skipBelow(sink.threshold.?.score)
    else
        try scorer.next())
    {
        const doc_id = scorer.doc();
        if (fixed_score) |score| if (sink.threshold) |threshold| {
            const hit = field_order.Hit{ .score = score, .segment_ord = @intCast(ord), .doc_id = doc_id };
            if (!score_gate_mod.better(hit, threshold)) return;
        };
        if (control) |c| try c.match();
        try sink.offerVisited(doc_id, scorer.score());
    }
}

/// Consume producer-owned windows without rebuilding the operator tree or
/// issuing doc/score callbacks for each candidate. Scalar providers retain
/// their demand-driven path; the window capability requires pure scores.
fn collectRelevanceWindows(scorer: *scorer_api.Scorer, after: ?field_order.PageCursor, control: ?*collection_mod.Control, transient: Allocator, heap: *SortedHeap, ord: usize) !void {
    std.debug.assert(scorer.pure_score);
    var sink = RelevanceBlockSink.init(heap, transient, control, after, ord);
    const complete = control != null and control.?.complete_collection;
    var alive = try scorer.next();
    while (alive) {
        try execution_mod.charge(1);
        if (try scorer.windowFn.?(scorer.ctx)) |window| {
            const competitive = if (complete) true else if (sink.threshold) |threshold|
                !std.math.isFinite(window.upper) or window.upper < 0 or window.upper >= threshold.score
            else
                true;
            if (competitive) {
                var bits = window.bits;
                try execution_mod.charge(@popCount(bits));
                if (control) |c| try c.matchMany(@popCount(bits));
                while (bits != 0) {
                    const bit = @ctz(bits);
                    try sink.offerVisited(window.first + @as(u32, bit), window.scores[bit]);
                    bits &= bits - 1;
                }
            }
            if (window.end_doc == std.math.maxInt(u32)) return;
            alive = try scorer.advance(window.end_doc + 1);
        } else {
            if (control) |c| try c.match();
            try sink.offerVisited(scorer.doc(), scorer.score());
            alive = if (!complete and sink.threshold != null and scorer.canSkip()) try scorer.skipBelow(sink.threshold.?.score) else try scorer.next();
        }
    }
}

pub fn collect(scorer: *scorer_api.Scorer, fixed_score_hint: ?f32, documents: u32, after: ?field_order.PageCursor, control: ?*collection_mod.Control, transient: Allocator, heap: *SortedHeap, ord: usize) !void {
    if (control) |c| if (c.options.sort_plan != null) return error.InvalidSortPlan;
    // Existing scorer cardinality avoids reserving a dense buffer for
    // sparse queries. This is only a hint; underestimated streams grow.
    heap.segment.reserve_hint = @min(documents, scorer.approx_df);
    if (scorer.streamFn != null) {
        var sink = RelevanceBlockSink.init(heap, transient, control, after, ord);
        var consumer = sink.streamConsumer();
        return scorer.stream(&consumer);
    }
    const complete = control != null and control.?.complete_collection;
    // A globally constant score can terminate in document order as soon
    // as K ties are settled. Keep that proof instead of scanning windows.
    if (scorer.windowFn != null and (complete or fixed_score_hint == null)) return collectRelevanceWindows(scorer, after, control, transient, heap, ord);
    if (complete) return collectRelevanceCursor(scorer, fixed_score_hint, after, control, transient, heap, ord);
    // Keep direct callbacks for custom term providers; no child-tree inspection.
    switch (scorer.specialization()) {
        .provider_term => if (scorer.native(TermScorer)) |ctx| return collectRelevanceScorer(TermScorer, ctx, after, control, transient, heap, ord),
        else => {},
    }
    return collectRelevanceCursor(scorer, fixed_score_hint, after, control, transient, heap, ord);
}
