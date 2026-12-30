//! Field-sort key projection and candidate consumption over one borrowed segment.
//! The caller owns snapshot validation, scorer construction, heap and both allocators.
const schema_mod = @import("../../model/schema.zig");
const segment_reader_mod = @import("../../index/read/segment_reader.zig");
const search_mod = @import("field_order.zig");
const collection_mod = @import("../collection.zig");
const execution_mod = @import("../../runtime/execution.zig");
const column_view_mod = @import("../../values/view.zig");
const source_plan = @import("../../values/source_plan.zig");
const json_source_mod = @import("../../json/source.zig");
const result_collection = @import("results.zig");
const stream_mod = @import("../execute/stream.zig");
const scorer_mod = @import("../execute/scorer.zig");
const term_mod = @import("../execute/term.zig");
const union_plan = @import("../execute/union_plan.zig");
const term_union_mod = @import("../execute/term_union.zig");
const column_codec = @import("../../storage/columns.zig");
const posting_codec = @import("../../storage/postings.zig");
const score_gate = @import("score_gate.zig");
const numeric_collection = @import("fields_numeric.zig");
const field_bounds = @import("field_bounds.zig");
const strings_mod = @import("../../values/strings.zig");
const policy_mod = @import("policy.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;
const Schema = schema_mod.Schema;
const SegmentReader = segment_reader_mod.SegmentReader;

const SortedHeap = result_collection.SortedHeap;
const SortedEntry = search_mod.Entry;
const offerSorted = result_collection.offerSorted;
// Preserve the public sink name; numerical execution has one implementation.
pub const NumericSink = numeric_collection.Sink;

// Borrows the term slice for the duration of synchronous segment collection.
pub const DecodedFieldCursor = term_union_mod.Operator(term_mod.Scorer, .{
    .next = term_mod.Scorer.next,
    .advance = term_mod.Scorer.advance,
    .score = term_mod.Scorer.scoreFrequency,
    .bound = term_mod.Scorer.bound,
    .deleted = term_mod.Scorer.deleted,
}, .lazy_scored);

/// Dictionary ordinals are comparable only within this immutable segment.
/// Restore text before transferring retained keys to the caller's global heap.
const LocalStringKeys = struct {
    sorts: []search_mod.SortSpec,
    columns: []?strings_mod.Field,

    fn init(seg: *SegmentReader, sorts: []const search_mod.SortSpec, arena: Allocator) !?LocalStringKeys {
        var has_strings = false;
        for (sorts) |spec| {
            if (spec.json != null or spec.spatial != null) return null;
            if (spec.kind == .string) {
                if (seg.columns.has(spec.field)) return null;
                has_strings = true;
            }
        }
        if (!has_strings) return null;
        const local_sorts = try arena.dupe(search_mod.SortSpec, sorts);
        const columns = try arena.alloc(?strings_mod.Field, sorts.len);
        @memset(columns, null);
        for (sorts, local_sorts, columns) |spec, *local, *column| if (spec.kind == .string) {
            const reader = seg.strings_reader orelse return error.CorruptFile;
            column.* = (try reader.field(spec.field)) orelse return error.CorruptFile;
            local.kind = .numeric;
        };
        return .{ .sorts = local_sorts, .columns = columns };
    }

    fn restore(self: LocalStringKeys, a: Allocator, source: SortedEntry, values: []search_mod.SortValue) !SortedEntry {
        @memcpy(values, source.values);
        for (self.columns, values) |column, *value| if (column) |field| {
            if (value.present) {
                value.text = try field.term(a, @intCast(value.encoded));
                try execution_mod.charge(value.text.len);
            }
            value.encoded = 0;
        };
        return .{ .hit = source.hit, .values = values };
    }
};

/// Borrows immutable request policy and the caller's heap/control. Segment
/// scratch is supplied separately and never escapes collect.
/// The heap owns the ordering and K, including offset expansion and worker limits.
pub const Collector = struct {
    heap: *SortedHeap,
    after: ?search_mod.PageCursor,
    control: ?*collection_mod.Control,
    allocator: Allocator,
    policy: *const policy_mod.CollectionPolicy,
    sources: []const ?*const source_plan.Prepared,

    /// Native blocks avoid rebuilding decoded postings as document-address windows.
    /// Constant-score requests retain numeric prefix pruning in the cursor path.
    fn canStreamScores(self: *const Collector, scorer: *const scorer_mod.Scorer) bool {
        if (self.policy.constant_score or self.policy.traversal == .planned or self.policy.keys == .projected) return false;
        const sorts = self.heap.context.sorts;
        if (sorts.len == 0 or sorts[0].kind != .score) return false;
        return supportsBlockStream(scorer);
    }

    fn numericBoundIndex(self: *const Collector) ?usize {
        if (self.policy.keys == .projected or self.policy.traversal == .planned) return null;
        for (self.heap.context.sorts, 0..) |spec, index| switch (spec.kind) {
            .score => {
                if (!self.policy.constant_score) return null;
                continue; // Proven equal for every match in this request.
            },
            .numeric => return index,
            .string => return null,
        };
        return null;
    }

    /// The collector owns cursor selection; callers supply the compiled scorer.
    /// Membership/provider handles have distinct specializations and cannot enter
    /// the decoded scoring path, including when scoring was deferred by lowering.
    pub fn collect(self: *const Collector, schema: *const Schema, seg: *SegmentReader, scorer: *scorer_mod.Scorer, ord: usize, segment_arena: Allocator) !void {
        if (!self.canStreamScores(scorer) and scorer.approx_df >= posting_codec.postings_block_len) {
            var one: [1]*term_mod.Scorer = undefined;
            const terms: ?[]const *term_mod.Scorer = candidate: {
                switch (scorer.specialization()) {
                    .term => {
                        const term = scorer.native(term_mod.Scorer) orelse break :candidate null;
                        if (term.scoring.similarity.provider != null) break :candidate null;
                        one[0] = term;
                        break :candidate &one;
                    },
                    .term_union => {
                        const group = scorer.native(union_plan.TermDisjunctionScorer) orelse break :candidate null;
                        if (group.minimum_matches <= 1 and group.tie_breaker == null and group.scorers.len != 0) break :candidate group.scorers;
                    },
                    else => {},
                }
                break :candidate null;
            };
            if (terms) |rows| {
                var cursor = DecodedFieldCursor.init(segment_arena, rows, column_codec.column_block_len);
                return self.collectCursor(schema, seg, DecodedFieldCursor, &cursor, ord, segment_arena);
            }
        }
        return self.collectCursor(schema, seg, scorer_mod.Scorer, scorer, ord, segment_arena);
    }

    noinline fn collectCursor(self: *const Collector, schema: *const Schema, seg: *SegmentReader, comptime C: type, scorer: *C, ord: usize, segment_arena: Allocator) !void {
        const heap = self.heap;
        const sorts = heap.context.sorts;
        const top_k = heap.limit;
        const after = self.after;
        std.debug.assert(sorts.len != 0);
        if (self.policy.keys == .numeric) {
            std.debug.assert(heap.mode == .numeric);
            const column = try segment_arena.create(column_view_mod.NumericCursor);
            column.* = try seg.numericCursor(sorts[0].field);
            var sink = NumericSink{ .column = column, .spec = sorts[0], .top_k = top_k, .after = after, .control = self.control, .allocator = self.allocator, .heap = heap, .ordinal = @intCast(ord), .documents = seg.meta.num_docs, .use_bounds = self.policy.traversal == .competitive };
            if (comptime C == scorer_mod.Scorer) {
                // Select transport before entering the cursor's large frame.
                // Both paths share the sink's numeric proof and offer policy.
                if (self.policy.traversal != .planned and scorer.pure_score and scorer.range_stream) {
                    var consumer = stream_mod.Consumer{ .context = &sink, .complete = self.policy.traversal == .complete, .prepare_fn = NumericSink.prepare, .consume_fn = NumericSink.consume };
                    return scorer.stream(&consumer);
                }
            }
            return numeric_collection.collect(C, scorer, &sink, self.policy.traversal);
        }
        return self.collectCompositeKeys(schema, seg, C, scorer, ord, segment_arena);
    }

    /// Scratch key rows stay segment-local. Ordinal keys enter the global heap
    /// only after restoration to text; exact match counting precedes key rejection.
    noinline fn collectCompositeKeys(self: *const Collector, schema: *const Schema, seg: *SegmentReader, comptime C: type, scorer: *C, ord: usize, segment_arena: Allocator) !void {
        const heap = self.heap;
        const sorts = heap.context.sorts;
        const top_k = heap.limit;
        const after = self.after;
        const control = self.control;
        const transient = self.allocator;
        // Allocate only the requested field-sort width.
        const values = try segment_arena.alloc(search_mod.SortValue, sorts.len);
        const local_keys = if (after == null and self.policy.traversal != .planned) try LocalStringKeys.init(seg, sorts, segment_arena) else null;
        var local_heap = SortedHeap.initContext(.{ .sorts = if (local_keys) |keys| keys.sorts else sorts }, top_k, transient);
        defer local_heap.deinit(transient);
        const destination = if (local_keys != null) &local_heap else heap;
        const lazy_keys = self.policy.keys != .projected;
        const numeric_cursors = try segment_arena.alloc(?*column_view_mod.NumericCursor, sorts.len);
        @memset(numeric_cursors, null);
        for (sorts, 0..) |spec, index| {
            if (spec.kind != .numeric or spec.json != null or spec.spatial != null) continue;
            const cursor = try segment_arena.create(column_view_mod.NumericCursor);
            cursor.* = try seg.numericCursor(spec.field);
            numeric_cursors[index] = cursor;
        }

        const has_projected = self.policy.keys == .projected;
        var sink = Sink{ .schema = schema, .seg = seg, .sorts = sorts, .sources = self.sources, .values = values, .local_keys = local_keys, .numeric_cursors = numeric_cursors, .lazy_keys = lazy_keys, .has_projected = has_projected, .destination = destination, .heap = heap, .top_k = top_k, .after = after, .control = control, .transient = transient, .ord = ord };
        if (comptime C == scorer_mod.Scorer) {
            const ordinal_stream = sorts[0].kind == .string and local_keys != null and supportsBlockStream(scorer);
            const numeric_stream = sorts[0].kind == .numeric and numeric_cursors[0] != null and after == null and self.policy.keys != .projected and self.policy.traversal != .planned and supportsBlockStream(scorer);
            if (ordinal_stream or numeric_stream or self.canStreamScores(scorer)) {
                var consumer = stream_mod.Consumer{ .context = &sink, .complete = control != null and control.?.complete_collection, .threshold = sink.producerThreshold(), .consume_fn = Sink.consume, .score_demand = .all };
                try scorer.stream(&consumer);
                return sink.finish();
            }
        }

        // Existing scalar codec metadata provides bounds without a new sort
        // plan or a column scan. Check once per encountered document block.
        const prefix_bound_index = self.numericBoundIndex();
        const numeric_bound_index = if (self.policy.traversal == .competitive) prefix_bound_index else null;
        const complete_bound_index = if (self.policy.traversal == .complete) prefix_bound_index else null;
        var next_numeric_block: u32 = 0;
        var next_complete_bound: u32 = 0;
        var reject_keys_until: u32 = 0;
        var alive = try scorer.next();
        collect: while (alive) {
            var doc_id = scorer.doc();
            if (comptime C == scorer_mod.Scorer) {
                if (complete_bound_index) |index| if (scorer.pure_score and scorer.windowFn != null) {
                    if (try scorer.windowFn.?(scorer.ctx)) |window| {
                        // Complete collection owns every live match, even in a
                        // key interval that cannot improve TopK. Borrow the
                        // producer's existing membership window and count it
                        // before applying the independent key-prefix proof.
                        if (control) |c| try c.matchMany(@popCount(window.bits));
                        var bits = window.bits;
                        while (bits != 0) {
                            const bit = @ctz(bits);
                            const candidate = window.first + @as(u32, bit);
                            const score = window.scores[bit];
                            // A losing key must not hide an invalid score.
                            if (!std.math.isFinite(score)) return error.InvalidScore;
                            if (candidate >= next_complete_bound and destination.count() == top_k) {
                                if (try numeric_cursors[index].?.sortBounds(candidate, sorts[index].missing_first)) |bound| {
                                    next_complete_bound = bound.next_doc;
                                    const best = field_bounds.bestNumericValue(bound, sorts[index]);
                                    // Equal prefixes still need suffix keys and
                                    // the ordinary segment/document tie order.
                                    if (search_mod.Context.compareValue(sorts[index], best, destination.peek().?.values[index]) == .lt)
                                        reject_keys_until = bound.next_doc;
                                } else next_complete_bound = seg.meta.num_docs;
                            }
                            if (candidate >= reject_keys_until) try sink.offer(candidate, score, false);
                            bits &= bits - 1;
                        }
                        // Never seek over uncounted membership. Only this
                        // fully consumed window may be released and advanced.
                        if (window.end_doc == std.math.maxInt(u32)) break;
                        alive = try scorer.advance(window.end_doc + 1);
                        continue;
                    }
                };
            }
            if (numeric_bound_index) |index| {
                const cursor = numeric_cursors[index].?;
                while (doc_id >= next_numeric_block and destination.count() == top_k) {
                    const bound = (try cursor.sortBounds(doc_id, sorts[index].missing_first)) orelse {
                        next_numeric_block = seg.meta.num_docs;
                        break;
                    };
                    next_numeric_block = bound.next_doc;
                    // Strict loss at this prefix makes every later key irrelevant.
                    // Equal prefixes must still inspect suffix keys and address ties.
                    const best = field_bounds.bestNumericValue(bound, sorts[index]);
                    if (search_mod.Context.compareValue(sorts[index], best, destination.peek().?.values[index]) != .lt) break;
                    if (!try scorer.advance(bound.next_doc)) break :collect;
                    doc_id = scorer.doc();
                }
            }
            if (control) |c| if (c.options.sort_plan) |plan| {
                while (try field_bounds.skipSortBlock(plan, ord, doc_id, after, heap, top_k)) |target| {
                    if (!try scorer.advance(target)) break :collect;
                    doc_id = scorer.doc();
                }
            };
            if (control) |c| try c.match();
            const score = try materializeCursorScore(C, scorer);
            if (!std.math.isFinite(score)) return error.InvalidScore;
            try sink.offer(doc_id, score, false);
            alive = try scorer.next();
        }
        try sink.finish();
    }
};

fn supportsBlockStream(scorer: *const scorer_mod.Scorer) bool {
    return scorer.pure_score and scorer.block_stream and scorer.streamFn != null;
}

const Sink = struct {
    schema: *const Schema,
    seg: *SegmentReader,
    sorts: []const search_mod.SortSpec,
    sources: []const ?*const source_plan.Prepared,
    values: []search_mod.SortValue,
    local_keys: ?LocalStringKeys,
    numeric_cursors: []?*column_view_mod.NumericCursor,
    lazy_keys: bool,
    has_projected: bool,
    destination: *SortedHeap,
    heap: *SortedHeap,
    top_k: usize,
    after: ?search_mod.PageCursor,
    control: ?*collection_mod.Control,
    transient: Allocator,
    ord: usize,

    fn producerThreshold(self: *const Sink) f32 {
        if (self.sorts[0].kind != .score or !self.sorts[0].desc or (self.control != null and self.control.?.complete_collection)) return -std.math.inf(f32);
        return if (self.destination.count() == self.top_k) self.destination.peek().?.hit.score else -std.math.inf(f32);
    }
    fn consume(context: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
        const self: *Sink = @ptrCast(@alignCast(context));
        const visits: usize = @popCount(block.live);
        try execution_mod.charge(visits);
        if (self.control) |control| try control.matchMany(visits);
        var storage: [stream_mod.capacity]f32 = undefined;
        const scores = block.values orelse batch: {
            if (block.score_batch_fn) |score_batch| {
                try score_batch(block.score_context, block.live, storage[0..block.docs.len]);
            } else {
                var live = block.live;
                while (live != 0) {
                    const slot: usize = @ctz(live);
                    storage[slot] = try block.score(slot);
                    live &= live - 1;
                }
            }
            break :batch storage[0..block.docs.len];
        };
        if (self.sorts[0].kind == .string) {
            // Segment ordinals preserve text order. Resolve the primary column
            // once per block and only project suffix keys for contenders.
            // Validate every live score even when its primary key will lose.
            var live = try score_gate.selectPrefix(scores, block.live, false, null);
            try execution_mod.charge(visits);
            const column = self.local_keys.?.columns[0].?;
            var spec = self.destination.context.sorts[0];
            spec.kind = .numeric;
            var threshold: ?search_mod.SortValue = if (self.destination.count() == self.top_k) self.destination.peek().?.values[0] else null;
            while (live != 0) {
                const slot: usize = @ctz(live);
                live &= live - 1;
                const selected = try column.selectOrdinal(block.docs[slot], spec.selector);
                const value = search_mod.SortValue{ .present = selected != null, .encoded = selected orelse 0 };
                if (threshold) |worst| if (search_mod.Context.compareValue(spec, value, worst) == .lt) continue;
                self.values[0] = value;
                try self.offer(block.docs[slot], scores[slot], true);
                // Only offer can mutate the heap. Copy its primary threshold;
                // do not retain a borrow across a later replacement/reallocation.
                threshold = if (self.destination.count() == self.top_k) self.destination.peek().?.values[0] else null;
            }
            return .{};
        }
        if (self.sorts[0].kind == .numeric) {
            var live = try score_gate.selectPrefix(scores, block.live, false, null);
            const cursor = self.numeric_cursors[0].?;
            const spec = self.destination.context.sorts[0];
            var threshold: ?search_mod.SortValue = if (self.destination.count() == self.top_k) self.destination.peek().?.values[0] else null;
            while (live != 0) {
                const slot: usize = @ctz(live);
                live &= live - 1;
                const selected = try cursor.select(block.docs[slot], spec.selector);
                const value = search_mod.SortValue{ .present = selected != null, .encoded = selected orelse 0 };
                if (threshold) |worst| if (search_mod.Context.compareValue(spec, value, worst) == .lt) continue;
                self.values[0] = value;
                try self.offer(block.docs[slot], scores[slot], true);
                threshold = if (self.destination.count() == self.top_k) self.destination.peek().?.values[0] else null;
            }
            return .{};
        }
        const cutoff: ?f32 = if (self.destination.count() == self.top_k) self.destination.peek().?.hit.score else null;
        var live = try score_gate.selectPrefix(scores, block.live, self.sorts[0].desc, cutoff);
        while (live != 0) {
            const slot: usize = @ctz(live);
            try self.offer(block.docs[slot], scores[slot], false);
            live &= live - 1;
        }
        return .{ .threshold = self.producerThreshold() };
    }
    fn offer(self: *Sink, doc_id: u32, score: f32, comptime primary_ready: bool) !void {
        var scratch: ?std.heap.ArenaAllocator = if (self.has_projected) std.heap.ArenaAllocator.init(self.transient) else null;
        defer if (scratch) |*arena| arena.deinit();
        // Once the prefix loses, later keys cannot make the candidate win.
        // Visit accounting and score validation above still cover every match.
        const threshold = if (self.lazy_keys and self.destination.count() == self.top_k) self.destination.peek() else null;
        var prefix_order: std.math.Order = if (primary_ready and threshold != null)
            search_mod.Context.compareValue(self.destination.context.sorts[0], self.values[0], threshold.?.values[0])
        else
            .eq;
        const start = if (primary_ready) 1 else 0;
        for (self.sorts[start..], self.values[start..], start..) |spec, *value, index| {
            if (spec.json != null or spec.spatial != null) {
                value.* = try self.sources[index].?.sortValue(scratch.?.allocator(), self.seg, doc_id, spec, json_source_mod.ExecutionBudget{});
            } else if (spec.kind == .string) {
                if (self.local_keys) |keys| {
                    try execution_mod.charge(1);
                    const selected = try keys.columns[index].?.selectOrdinal(doc_id, spec.selector);
                    value.* = .{ .present = selected != null, .encoded = selected orelse 0 };
                } else {
                    if (scratch == null) scratch = std.heap.ArenaAllocator.init(self.transient);
                    const selected = try (try self.seg.stringRow(spec.field, doc_id)).select(scratch.?.allocator(), spec.selector);
                    value.* = .{ .present = selected != null, .encoded = 0, .text = selected orelse "" };
                }
            } else if (spec.kind == .score) {
                value.* = .{ .present = true, .encoded = search_mod.encodeSortScore(score) };
            } else {
                const selected = try self.numeric_cursors[index].?.select(doc_id, spec.selector);
                value.* = .{ .present = selected != null, .encoded = selected orelse 0 };
            }
            if (threshold) |worst| if (prefix_order == .eq) {
                prefix_order = search_mod.Context.compareValue(self.destination.context.sorts[index], value.*, worst.values[index]);
                if (prefix_order == .lt) return;
            };
        }
        for (self.values) |value| if (value.text.len != 0) {
            try execution_mod.charge(value.text.len);
        };
        const candidate = SortedEntry{ .hit = .{ .score = score, .segment_ord = @intCast(self.ord), .doc_id = doc_id }, .values = self.values };
        if (self.after) |cursor| {
            const boundary = SortedEntry{ .hit = cursor.last, .values = cursor.values };
            if (!self.heap.context.better(boundary, candidate)) return;
        }
        try offerSorted(self.destination, candidate, self.transient);
    }
    fn finish(self: *Sink) !void {
        if (self.local_keys) |keys| {
            try self.destination.finish(0);
            var restore_scratch = std.heap.ArenaAllocator.init(self.transient);
            defer restore_scratch.deinit();
            while (self.destination.take()) |taken| {
                defer taken.deinit(self.transient);
                _ = restore_scratch.reset(.retain_capacity);
                const entry = taken.entry;
                try offerSorted(self.heap, try keys.restore(restore_scratch.allocator(), entry, self.values), self.transient);
            }
        }
    }
};

/// Validate caller-supplied continuation values against the actual live anchor.
/// Snapshot/query identity and scorer membership are checked by the caller first.
pub fn validateAnchorValues(seg: *SegmentReader, sorts: []const search_mod.SortSpec, sources: []const ?*const source_plan.Prepared, cursor: search_mod.PageCursor, transient: Allocator) !void {
    for (sorts, cursor.values, 0..) |spec, v, index| {
        if ((spec.json != null or spec.spatial != null)) {
            var scratch = std.heap.ArenaAllocator.init(transient);
            defer scratch.deinit();
            const selected = try sources[index].?.sortValue(scratch.allocator(), seg, cursor.last.doc_id, spec, json_source_mod.ExecutionBudget{});
            if (v.present != selected.present or v.encoded != selected.encoded or !std.mem.eql(u8, v.text, selected.text)) return error.InvalidCursor;
            continue;
        }
        if (spec.kind != .string and v.text.len != 0) return error.InvalidCursor;
        if (spec.kind == .string) {
            var scratch = std.heap.ArenaAllocator.init(transient);
            defer scratch.deinit();
            const text = try (try seg.stringRow(spec.field, cursor.last.doc_id)).select(scratch.allocator(), spec.selector);
            if (v.encoded != 0 or v.present != (text != null) or !std.mem.eql(u8, v.text, text orelse "")) return error.InvalidCursor;
        } else if (spec.kind == .score) {
            if (!v.present or v.encoded != search_mod.encodeSortScore(cursor.last.score)) return error.InvalidCursor;
        } else {
            const selected = try seg.numericSortValue(spec.field, cursor.last.doc_id, spec.selector);
            if ((selected != null) != v.present or v.encoded != (selected orelse 0)) return error.InvalidCursor;
        }
    }
}

/// Adapt infallible and fallible cursor scores without runtime type dispatch.
fn materializeCursorScore(comptime C: type, scorer: *C) !f32 {
    return scorer.score();
}
