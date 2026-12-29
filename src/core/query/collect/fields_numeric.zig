//! Plain numeric key consumption. Borrows one column cursor and the caller's
//! result heap/control; owns only the current bound frontier during collection.
const std = @import("std");
const Allocator = std.mem.Allocator;
const column_view_mod = @import("../../values/view.zig");
const search_mod = @import("field_order.zig");
const collection_mod = @import("../collection.zig");
const scorer_mod = @import("../execute/scorer.zig");
const stream_mod = @import("../execute/stream.zig");
const block_search_mod = @import("../../storage/block_search.zig");
const results = @import("results.zig");
const policy_mod = @import("policy.zig");
const bounds = @import("field_bounds.zig");
const SortedHeap = results.SortedHeap;
const SortedEntry = search_mod.Entry;
const Traversal = policy_mod.Traversal;

// Numeric value consumption and block proofs share the result ordering contract.
pub const Sink = struct {
    column: *column_view_mod.NumericCursor,
    spec: search_mod.SortSpec,
    top_k: usize,
    after: ?search_mod.PageCursor,
    control: ?*collection_mod.Control,
    allocator: Allocator,
    heap: *SortedHeap,
    ordinal: u32,
    next_bound_doc: u32 = 0,
    documents: u32 = 0,
    use_bounds: bool = false,

    pub fn prepare(context: *anyopaque, doc: u32) anyerror!?u32 {
        const self: *Sink = @ptrCast(@alignCast(context));
        if (!self.use_bounds or doc < self.next_bound_doc) return null;
        if (self.after == null) {
            const numeric = self.heap.numeric orelse return null;
            if (numeric.count() != self.top_k) return null;
        }
        const bound = (try self.column.sortBounds(doc, self.spec.missing_first or self.after != null)) orelse {
            self.next_bound_doc = self.documents;
            return null;
        };
        self.next_bound_doc = bound.next_doc;
        return if (bounds.skipNumericBlock(bound, self.spec, self.ordinal, doc, self.after, self.heap, self.top_k)) bound.next_doc else null;
    }

    pub fn consume(context: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
        const self: *Sink = @ptrCast(@alignCast(context));
        var first: usize = 0;
        // Retry at every new borrow. A locally unselective range can postpone
        // further proofs only until this bounded candidate batch is consumed.
        var try_bounds = self.use_bounds;
        while (first < block.docs.len) {
            if (try_bounds) if (try prepare(self, block.docs[first])) |target| return .{ .action = .{ .seek = target } };
            // Filling ends at the actual Kth adoption. No remaining match, value,
            // deletion or score is visited before its new bound is checked.
            if (self.use_bounds and self.next_bound_doc == 0) {
                while (first < block.docs.len) {
                    const slot = first;
                    first += 1;
                    if (try block.visit(slot, first) == 0) continue;
                    try self.offer(block.docs[slot], try block.score(slot));
                    if (self.heap.count() == self.top_k) break;
                }
                continue;
            }
            const end = if (try_bounds and self.next_bound_doc > block.docs[first])
                first + block_search_mod.lowerBound(block.docs[first..], self.next_bound_doc)
            else
                block.docs.len;
            const live = try block.visit(first, end);
            if (self.control) |control| try control.matchMany(@popCount(live));
            var rejected = false;
            if (live == stream_mod.fullMask(end - first) and block.values != null) {
                // A prefix slice proves both ends once. The common dense loop has
                // no candidate/column boundary branch or separate row-live test.
                for (block.docs[first..end], block.values.?[first..end], 0..) |doc, score, offset| {
                    if (!try self.offerMatched(doc, score)) {
                        if (!rejected and self.use_bounds and !try_bounds) {
                            if (try self.pruneRemainder(block.docs[first + offset + 1 .. end])) |target| return .{ .action = .{ .seek = target } };
                        }
                        rejected = true;
                    }
                }
            } else {
                var remaining = live;
                while (remaining != 0) {
                    const slot = first + @as(usize, @ctz(remaining));
                    if (!try self.offerMatched(block.docs[slot], try block.score(slot))) {
                        if (!rejected and self.use_bounds and !try_bounds) {
                            if (try self.pruneRemainder(block.docs[slot + 1 .. end])) |target| return .{ .action = .{ .seek = target } };
                        }
                        rejected = true;
                    }
                    remaining &= remaining - 1;
                }
            }
            // The failed envelope and entirely admitted range give no local
            // evidence of useful pruning. Consume the rest without splitting.
            // Rejections (including the page boundary) keep proofs immediate.
            if (live != 0 and !rejected) try_bounds = false;
            first = end;
        }
        return .{};
    }

    /// A first rejection ends the local evidence for postponing proofs. The
    /// current range is already visited and charged, so seek only after proving
    /// its entire remaining suffix. A partial proof must keep consuming it.
    /// Probe only blocks containing candidates, even across sparse doc gaps.
    inline fn pruneRemainder(self: *Sink, docs: []const u32) !?u32 {
        if (docs.len == 0) return null;
        var first: usize = 0;
        var target: u32 = undefined;
        while (first < docs.len) {
            target = (try prepare(self, docs[first])) orelse return null;
            first += block_search_mod.lowerBound(docs[first..], target);
        }
        return target;
    }

    pub inline fn offer(self: *Sink, doc: u32, score: f32) !void {
        if (self.control) |control| try control.match();
        _ = try self.offerMatched(doc, score);
    }
    inline fn offerMatched(self: *Sink, doc: u32, score: f32) !bool {
        if (!std.math.isFinite(score)) return error.InvalidScore;
        const hit = search_mod.Hit{ .score = score, .segment_ord = self.ordinal, .doc_id = doc };
        // This loop projects the primary numeric key for every visited candidate.
        // General suffix-key projection keeps select out of its string hot loop.
        const selected = try @call(.always_inline, column_view_mod.NumericCursor.select, .{ self.column, doc, self.spec.selector });
        if (self.after) |cursor| {
            var key = search_mod.SortValue{ .present = selected != null, .encoded = selected orelse 0 };
            const candidate = SortedEntry{ .hit = hit, .values = @as(*[1]search_mod.SortValue, &key)[0..] };
            const boundary = SortedEntry{ .hit = cursor.last, .values = cursor.values };
            if (!self.heap.context.better(boundary, candidate)) return false;
        }
        const numeric = try self.heap.numericCollector(self.allocator);
        return numeric.offerValue(self.allocator, hit, selected != null, selected orelse 0);
    }
    pub inline fn offerWindow(self: *Sink, window: scorer_mod.ScoreWindow, end: u32, comptime filling: bool) !u32 {
        std.debug.assert(end >= window.first and end <= window.end_doc);
        const width: u7 = @intCast(@as(u64, end) - window.first + 1);
        const mask = if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(width))) - 1;
        var bits = window.bits & mask;
        // Reserve only the exact bounded set this call will consume.
        // While K is filling, pruning can start before the window ends.
        if (!filling) if (self.control) |control| try control.matchMany(@popCount(bits));
        while (bits != 0) {
            const bit = @ctz(bits);
            const candidate = window.first + @as(u32, bit);
            if (filling) if (self.control) |control| try control.match();
            _ = try self.offerMatched(candidate, window.scores[bit]);
            bits &= bits - 1;
            if (filling and self.heap.count() == self.top_k) return candidate;
        }
        return end;
    }
};

pub noinline fn collect(comptime C: type, scorer: *C, sink: *Sink, traversal: Traversal) !void {
    const control = sink.control;
    const top_k = sink.top_k;
    const after = sink.after;
    const heap = sink.heap;
    const ord = sink.ordinal;
    const use_windows = traversal != .planned;
    const use_bounds = traversal == .competitive;
    var alive = try scorer.next();
    collect: while (alive) {
        var doc = scorer.doc();
        while (try Sink.prepare(sink, doc)) |target| {
            if (!try scorer.advance(target)) break :collect;
            doc = scorer.doc();
        }
        if (control) |c| if (c.options.sort_plan) |plan| {
            while (try bounds.skipSortBlock(plan, ord, doc, after, heap, top_k)) |target| {
                if (!try scorer.advance(target)) break :collect;
                doc = scorer.doc();
            }
        };
        // Borrow the operator's existing bounded window. Capability-based,
        // independent of query type, term count, word or input dataset.
        // Keep scalar execution for stateful scoring/external sort plans.
        if (comptime C == scorer_mod.Scorer) {
            if (use_windows and scorer.pure_score and scorer.windowFn != null) {
                if (try scorer.windowFn.?(scorer.ctx)) |window| {
                    const window_end = if (use_bounds and sink.next_bound_doc > doc) @min(window.end_doc, sink.next_bound_doc - 1) else window.end_doc;
                    const end = if (use_bounds and sink.next_bound_doc == 0)
                        try sink.offerWindow(window, window_end, true)
                    else
                        try sink.offerWindow(window, window_end, false);
                    if (end == std.math.maxInt(u32)) return;
                    alive = try scorer.advance(end + 1);
                    continue;
                }
            }
        }
        try sink.offer(doc, try materializeCursorScore(C, scorer));
        alive = try scorer.next();
    }
}

/// Concrete decoded cursors can fail; the public scorer score is infallible.
/// Coercion into this error union keeps both static cursor paths well typed.
fn materializeCursorScore(comptime C: type, scorer: *C) !f32 {
    return scorer.score();
}
