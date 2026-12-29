//! Request-local result ownership and candidate consumption. No reader/segment access.
const allocation_test_mod = @import("../../testing/allocations.zig");
const field_order = @import("field_order.zig");
const scorer_api = @import("../execute/scorer.zig");
const selection = @import("selection.zig");
const numeric_topk_mod = @import("numeric_topk.zig");
const segment_topk_mod = @import("segment_topk.zig");
const score_gate_mod = @import("score_gate.zig");
const score_topk_mod = @import("score_topk.zig");
const execution_mod = @import("../../runtime/execution.zig");
const collection_mod = @import("../collection.zig");
const stream_mod = @import("../execute/stream.zig");

// Test-only module dependencies.
const query_memory = @import("../../runtime/memory.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

const SortedEntry = field_order.Entry;
const SortContext = field_order.Context;
const PageScoreTopK = score_topk_mod.ScoreTopK(.page);

pub const SortedHeap = struct {
    const Queue = std.PriorityQueue(SortedEntry, SortContext, SortContext.compare);
    const Numeric = numeric_topk_mod.TopK;
    const Segment = segment_topk_mod.TopK;
    context: SortContext,
    queue: Queue,
    score: PageScoreTopK,
    segment: Segment = .{},
    active_segment: ?u32 = null,
    segment_floor: ?field_order.Hit = null,
    limit: usize,
    mode: enum { relevance, numeric, fields },
    fixed_keys: bool,
    // Fixed-width descriptors and key rows share one allocation. Descriptor
    // swaps preserve each slot's unique borrowed row within that storage.
    fixed_storage: []align(@alignOf(SortedEntry)) u8 = &.{},
    numeric: ?*Numeric = null,

    pub fn initContext(context: SortContext, limit: usize, score_allocator: Allocator) SortedHeap {
        return .{ .context = context, .queue = Queue.initContext(context), .score = PageScoreTopK.init(score_allocator, limit), .limit = limit, .mode = if (context.sorts.len == 0) .relevance else if (context.sorts.len == 1 and context.sorts[0].kind == .numeric) .numeric else .fields, .fixed_keys = context.fixedWidth() };
    }
    pub inline fn numericCollector(self: *SortedHeap, allocator: Allocator) !*Numeric {
        std.debug.assert(self.mode == .numeric);
        if (self.numeric == null) {
            const collector = try allocator.create(Numeric);
            collector.* = Numeric.init(self.context.sorts[0], self.limit);
            self.numeric = collector;
        }
        return self.numeric.?;
    }
    pub fn beginSegment(self: *SortedHeap, ordinal: u32) void {
        std.debug.assert(self.mode == .relevance and self.active_segment == null);
        self.segment.reset(self.limit);
        self.active_segment = ordinal;
        self.segment_floor = self.score.thresholdHit();
    }
    pub fn abortSegment(self: *SortedHeap) void {
        self.active_segment = null;
        self.segment_floor = null;
        self.segment.reset(self.limit);
    }
    pub fn endSegment(self: *SortedHeap, _: Allocator) !void {
        const ordinal = self.active_segment.?;
        const retained = try self.segment.retained();
        self.active_segment = null;
        try self.score.mergeSegment(ordinal, retained, self.segment.threshold);
        self.segment_floor = null;
        self.segment.reset(self.limit);
    }
    fn relevanceThreshold(self: *const SortedHeap) ?field_order.Hit {
        var threshold = if (self.active_segment != null) self.segment_floor else self.score.thresholdHit();
        if (self.active_segment != null and self.segment.count() == self.limit) {
            const entry = self.segment.threshold.?;
            const local = field_order.Hit{ .score = entry.score, .doc_id = entry.doc_id, .segment_ord = self.active_segment.? };
            if (threshold == null or score_gate_mod.better(local, threshold.?)) threshold = local;
        }
        return threshold;
    }
    pub fn count(self: *const SortedHeap) usize {
        if (self.mode == .relevance) {
            const global_count = self.score.count();
            // A valid threshold requires K known global or K segment hits.
            // Merely adding two incomplete buffers cannot establish one.
            return if (self.active_segment != null) @max(global_count, self.segment.count()) else global_count;
        }
        if (self.mode == .numeric) return if (self.numeric) |n| n.count() else 0;
        return @min(self.queue.count(), self.limit);
    }
    pub fn peek(self: *const SortedHeap) ?SortedEntry {
        if (self.mode != .relevance) {
            if (self.mode == .numeric) {
                const view = (if (self.numeric) |n| n.peek() else null) orelse return null;
                return .{ .hit = view.hit, .values = view.values };
            }
            return self.queue.peek();
        }
        const threshold = if (self.active_segment != null) self.relevanceThreshold() else self.score.retainedThreshold();
        return if (threshold) |hit| .{ .hit = hit, .values = &.{} } else null;
    }
    /// Variable-width keys transfer ownership. Numeric and fixed-width keys
    /// remain borrowed until the next mutation/deinit. Release every handle.
    /// This tag exists only on the returned stack value, never per stored hit.
    pub const Taken = struct {
        entry: SortedEntry,
        owns_keys: bool = false,

        pub fn deinit(self: Taken, allocator: Allocator) void {
            if (self.owns_keys) self.entry.deinitOwned(allocator);
        }
    };

    /// Use after collection; buffered modes require finish before draining.
    pub fn take(self: *SortedHeap) ?Taken {
        if (self.mode != .relevance) {
            if (self.mode == .numeric) {
                const view = (if (self.numeric) |n| n.pop() else null) orelse return null;
                return .{ .entry = .{ .hit = view.hit, .values = view.values } };
            }
            if (self.queue.items.len == 0) return null;
            if (self.fixed_keys) {
                self.queue.items.len -= 1;
                return .{ .entry = self.queue.items.ptr[self.queue.items.len] };
            }
            const entry = self.queue.items[0];
            const last = self.queue.items[self.queue.items.len - 1];
            self.queue.items.len -= 1;
            // Admission and draining restore the same worst-first heap.
            // Reuse its comparator instead of the generic queue's copied
            // Entry arguments and out-of-line comparisons at every level.
            if (self.queue.items.len != 0) self.replaceRoot(last);
            return .{ .entry = entry, .owns_keys = true };
        }
        return if (self.score.takeWorst()) |hit| .{ .entry = .{ .hit = hit, .values = &.{} } } else null;
    }
    pub fn deinit(self: *SortedHeap, allocator: Allocator) void {
        // Generic queue entries own their keys; all other storage is bulk-owned.
        if (!self.fixed_keys) for (self.queue.items) |entry| entry.deinitOwned(allocator);
        if (self.numeric) |n| {
            n.deinit(allocator);
            allocator.destroy(n);
        }
        self.segment.deinit(allocator);
        self.score.deinit();
        if (self.mode == .fields and self.fixed_keys) allocator.free(self.fixed_storage) else self.queue.deinit(allocator);
    }
    pub fn replaceRoot(self: *SortedHeap, entry: SortedEntry) void {
        std.debug.assert(self.queue.items.len != 0);
        var parent: usize = 0;
        while (parent * 2 + 1 < self.queue.items.len) {
            var child = parent * 2 + 1;
            // Keep the shared N-key order, but avoid copying Entry descriptors
            // to an out-of-line comparator at every level of this hot sift.
            if (child + 1 < self.queue.items.len and
                @call(.always_inline, SortContext.compare, .{ self.context, self.queue.items[child], self.queue.items[child + 1] }) == .gt) child += 1;
            if (@call(.always_inline, SortContext.compare, .{ self.context, entry, self.queue.items[child] }) != .gt) break;
            self.queue.items[parent] = self.queue.items[child];
            parent = child;
        }
        self.queue.items[parent] = entry;
    }
    pub fn push(self: *SortedHeap, allocator: Allocator, entry: SortedEntry) !void {
        return self.queue.push(allocator, entry);
    }
    inline fn betterFields(context: SortContext, left: SortedEntry, right: SortedEntry) bool {
        // As in replaceRoot, keep the common N-key comparator while avoiding
        // two copied Entry arguments and an out-of-line call for each comparison.
        return @call(.always_inline, SortContext.compare, .{ context, left, right }) == .gt;
    }
    fn sortFields(context: SortContext, entries: []SortedEntry) void {
        std.mem.sort(SortedEntry, entries, context, SortContext.better);
    }
    noinline fn growFields(self: *SortedHeap, allocator: Allocator, capacity: usize) !void {
        const width = self.context.sorts.len;
        const rows = self.queue.cap;
        const grown = @min(capacity, @max(@as(usize, 8), rows *| 2));
        const cells = std.math.mul(usize, grown, width) catch return error.QueryTooComplex;
        const descriptors = std.math.mul(usize, grown, @sizeOf(SortedEntry)) catch return error.QueryTooComplex;
        const bytes = std.math.mul(usize, cells, @sizeOf(field_order.SortValue)) catch return error.QueryTooComplex;
        const total = std.math.add(usize, descriptors, bytes) catch return error.QueryTooComplex;
        comptime std.debug.assert(@alignOf(SortedEntry) >= @alignOf(field_order.SortValue));
        const owner = allocator;
        const storage = try owner.alignedAlloc(u8, .of(SortedEntry), total);
        const entries = @as([*]SortedEntry, @ptrCast(storage.ptr))[0..grown];
        const values = @as([*]field_order.SortValue, @ptrCast(@alignCast(storage.ptr + descriptors)))[0..cells];
        // Commit only after allocation succeeds. Preserve each slot's unique
        // row when descriptor positions have changed during heap maintenance.
        if (rows != 0) {
            const previous = self.fixed_storage.ptr + rows * @sizeOf(SortedEntry);
            const old_values: [*]field_order.SortValue = @ptrCast(@alignCast(previous));
            @memcpy(values[0 .. rows * width], old_values[0 .. rows * width]);
            for (self.queue.items.ptr[0..rows], entries[0..rows]) |entry, *dst| {
                const offset = (@intFromPtr(entry.values.ptr) - @intFromPtr(previous)) / @sizeOf(field_order.SortValue);
                dst.* = .{ .hit = entry.hit, .values = values[offset..][0..width] };
            }
        }
        for (rows..grown) |row| entries[row] = .{
            .hit = undefined,
            .values = values[row * width ..][0..width],
        };
        owner.free(self.fixed_storage);
        self.fixed_storage = storage;
        self.queue.items.ptr = entries.ptr;
        self.queue.cap = grown;
    }
    fn offerFields(self: *SortedHeap, allocator: Allocator, candidate: SortedEntry) !void {
        // Producer bounds depend on the current Kth key. Keep that feedback
        // immediate; bulk ordering belongs to final result emission, not admission.
        if (self.queue.items.len == self.limit) {
            try execution_mod.charge(candidate.values.len);
            // Only this owner writes fixed_storage rows. Exported entries borrow
            // const keys; heap maintenance only reorders their descriptors.
            const previous = self.queue.items[0];
            for (@constCast(previous.values), candidate.values) |*dst, value| {
                std.debug.assert(value.text.len == 0);
                dst.* = value;
            }
            self.replaceRoot(.{ .hit = candidate.hit, .values = previous.values });
            return;
        }
        if (self.queue.items.len == self.queue.cap) try self.growFields(allocator, self.limit);
        try execution_mod.charge(candidate.values.len);
        const row = &self.queue.items.ptr[self.queue.items.len];
        for (@constCast(row.values), candidate.values) |*dst, value| {
            std.debug.assert(value.text.len == 0);
            dst.* = value;
        }
        row.hit = candidate.hit;
        self.queue.items.len += 1;
        selection.siftUp(SortedEntry, self.queue.items, self.context, betterFields);
    }
    pub fn offerHit(self: *SortedHeap, allocator: Allocator, hit: field_order.Hit) !void {
        std.debug.assert(self.mode == .relevance and self.limit != 0);
        if (self.active_segment == null) return self.score.push(hit);
        std.debug.assert(hit.segment_ord == self.active_segment.?);
        if (!std.math.isFinite(hit.score)) return error.InvalidScore;
        if (self.count() >= self.limit) if (self.relevanceThreshold()) |threshold| if (!score_gate_mod.better(hit, threshold)) return;
        try self.segment.offerCompetitive(allocator, .{ .score = hit.score, .doc_id = hit.doc_id });
    }
    // The relevance sink has already checked the current threshold. Small K
    // keeps only Hits in its heap; field-sort ownership never enters this path.
    pub inline fn offerCompetitiveHit(self: *SortedHeap, allocator: Allocator, hit: field_order.Hit) !void {
        std.debug.assert(self.mode == .relevance and self.limit != 0);
        if (self.active_segment) |ordinal| {
            std.debug.assert(hit.segment_ord == ordinal);
            try self.segment.offerCompetitive(allocator, .{ .score = hit.score, .doc_id = hit.doc_id });
            return;
        }
        try self.score.offerPageCompetitive(hit);
    }
    pub fn finish(self: *SortedHeap, offset: usize) !void {
        if (self.mode == .numeric) {
            if (self.numeric) |n| try n.finish();
            return;
        }
        if (self.mode == .fields and self.fixed_keys) {
            // Collection maintained an exact Kth boundary; only return order remains.
            const entries = self.queue.items;
            try execution_mod.charge(entries.len);
            if (offset >= entries.len) return;
            if (offset != 0) try selection.retainBest(SortedEntry, entries, offset, self.context, betterFields, sortFields);
            sortFields(self.context, entries[offset..]);
            return;
        }
        if (self.mode == .relevance) try self.score.finishWindow(offset);
    }
};

pub fn offerSorted(heap: *SortedHeap, candidate: SortedEntry, allocator: Allocator) !void {
    const top_k = heap.limit;
    if (heap.mode == .relevance) return heap.offerHit(allocator, candidate.hit);
    if (heap.mode == .numeric) {
        const numeric = try heap.numericCollector(allocator);
        return numeric.offer(allocator, candidate);
    }
    if (heap.count() >= top_k and !heap.context.better(candidate, heap.peek().?)) return;
    if (heap.fixed_keys) return heap.offerFields(allocator, candidate);
    const owned = try candidate.copyOwned(allocator);
    errdefer owned.deinitOwned(allocator);
    if (heap.count() == top_k) {
        const previous = heap.peek().?;
        heap.replaceRoot(owned);
        previous.deinitOwned(allocator);
    } else try heap.push(allocator, owned);
}

/// Terminal score-only collection. A producer supplies exact visited masks
/// or bounded rows; only competitive Hits reach the compact relevance heap.
/// No borrowed sort values or speculative work reservation.
pub const RelevanceBlockSink = struct {
    heap: *SortedHeap,
    allocator: Allocator,
    control: ?*collection_mod.Control,
    after: ?field_order.Hit,
    segment_ord: u32,
    threshold: ?field_order.Hit,

    pub fn init(heap: *SortedHeap, allocator: Allocator, control: ?*collection_mod.Control, after: ?field_order.PageCursor, ord: usize) RelevanceBlockSink {
        std.debug.assert(heap.mode == .relevance);
        return .{
            .heap = heap,
            .allocator = allocator,
            .control = control,
            .after = if (after) |cursor| cursor.last else null,
            .segment_ord = @intCast(ord),
            .threshold = if (heap.count() == heap.limit) heap.relevanceThreshold() else null,
        };
    }
    pub fn streamConsumer(self: *RelevanceBlockSink) stream_mod.Consumer {
        return .{ .context = self, .complete = self.control != null and self.control.?.complete_collection, .threshold = self.producerThreshold(), .consume_fn = consumeStream, .score_demand = .all };
    }
    fn producerThreshold(self: *const RelevanceBlockSink) f32 {
        if (self.control) |control| if (control.complete_collection) return -std.math.inf(f32);
        return if (self.threshold) |hit| hit.score else -std.math.inf(f32);
    }
    pub fn consumeStream(context: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
        const self: *RelevanceBlockSink = @ptrCast(@alignCast(context));
        const visits: usize = @popCount(block.live);
        try execution_mod.charge(visits);
        if (self.control) |control| try control.matchMany(visits);
        var live = block.live;
        var storage: [128]f32 = undefined;
        const prepared = block.values orelse if (block.score_batch_fn) |score_batch| batch: {
            try score_batch(block.score_context, block.live, storage[0..block.docs.len]);
            break :batch storage[0..block.docs.len];
        } else null;
        if (prepared) |values| {
            try self.offerPrepared(block.docs, values, live);
        } else {
            while (live != 0) {
                const slot: usize = @ctz(live);
                try self.offerVisited(block.docs[slot], try block.score(slot));
                live &= live - 1;
            }
        }
        return .{ .threshold = self.producerThreshold() };
    }
    /// Scores whose visits and execution work were already reserved.
    fn offerPrepared(self: *RelevanceBlockSink, docs: []const u32, values: []const f32, mask: stream_mod.Mask) !void {
        var live = try score_gate_mod.select(docs, values, mask, self.segment_ord, self.after, self.threshold);
        if (self.heap.active_segment) |ordinal| {
            std.debug.assert(ordinal == self.segment_ord);
            // The gate already applied the cursor and global floor, which stay
            // fixed during this block. Only the local threshold can tighten.
            // Publish their combination once, including on a partial failure.
            defer {
                self.threshold = self.heap.relevanceThreshold();
            }
            return self.heap.segment.offerPrepared(self.allocator, docs, values, live);
        }
        while (live != 0) {
            const slot: usize = @ctz(live);
            try self.offerAfterCursor(.{ .score = values[slot], .segment_ord = self.segment_ord, .doc_id = docs[slot] });
            live &= live - 1;
        }
    }
    pub inline fn scorer(self: *RelevanceBlockSink, comptime source: anytype, ctx: anytype) !void {
        // Providers are allowed here. A rejected visit must not call one.
        if (self.control) |control| try control.match();
        try self.offerVisited(source.doc(ctx), source.score(ctx));
    }
    pub inline fn offerVisited(self: *RelevanceBlockSink, doc: u32, score: f32) !void {
        // Even a hit before the cursor or below the heap threshold must be
        // finite. All producers account visits before these result filters.
        if (!std.math.isFinite(score)) return error.InvalidScore;
        const hit = field_order.Hit{ .score = score, .segment_ord = self.segment_ord, .doc_id = doc };
        if (self.after) |anchor| if (!score_gate_mod.better(anchor, hit)) return;
        try self.offerAfterCursor(hit);
    }
    inline fn offerAfterCursor(self: *RelevanceBlockSink, hit: field_order.Hit) !void {
        if (self.threshold) |threshold| if (!score_gate_mod.better(hit, threshold)) return;
        try self.heap.offerCompetitiveHit(self.allocator, hit);
        self.threshold = if (self.heap.count() == self.heap.limit) self.heap.relevanceThreshold() else null;
    }
};

test "result ownership releases remaining keys and transfers only generic keys" {
    const a = std.testing.allocator;
    const generic_sorts = [_]field_order.SortSpec{.{ .kind = .string }};
    var generic = SortedHeap.initContext(.{ .sorts = &generic_sorts }, 2, a);
    var alive = true;
    defer if (alive) generic.deinit(a);
    var key = [_]field_order.SortValue{.{ .present = true, .encoded = 0, .text = "b" }};
    try offerSorted(&generic, .{ .hit = .{ .score = 0, .segment_ord = 0, .doc_id = 0 }, .values = &key }, a);
    key[0].text = "a";
    try offerSorted(&generic, .{ .hit = .{ .score = 0, .segment_ord = 0, .doc_id = 1 }, .values = &key }, a);
    const owned = generic.take().?;
    defer owned.deinit(a);
    generic.deinit(a); // Also releases the unconsumed "a" entry.
    alive = false;
    try std.testing.expect(owned.owns_keys);
    try std.testing.expectEqual(@as(u32, 0), owned.entry.hit.doc_id);
    try std.testing.expectEqualStrings("b", owned.entry.values[0].text);

    const numeric_sorts = [_]field_order.SortSpec{.{}};
    var numeric = SortedHeap.initContext(.{ .sorts = &numeric_sorts }, 2, a);
    defer numeric.deinit(a);
    key[0] = .{ .present = true, .encoded = 7 };
    try offerSorted(&numeric, .{ .hit = .{ .score = 0, .segment_ord = 0, .doc_id = 3 }, .values = &key }, a);
    try numeric.finish(0);
    const borrowed = numeric.take().?;
    defer borrowed.deinit(a); // Must not free the inline numeric key.
    try std.testing.expect(!borrowed.owns_keys);
    try std.testing.expectEqual(@as(u64, 7), borrowed.entry.values[0].encoded);

    var relevance = SortedHeap.initContext(.{ .sorts = &.{} }, 2, a);
    defer relevance.deinit(a);
    try relevance.offerHit(a, .{ .score = 2, .segment_ord = 0, .doc_id = 4 });
    const hit = relevance.take().?;
    defer hit.deinit(a);
    try std.testing.expect(!hit.owns_keys);
    try std.testing.expectEqual(@as(u32, 4), hit.entry.hit.doc_id);
    try std.testing.expectEqual(@as(usize, 0), hit.entry.values.len);
}

test "batch relevance partition retains the exact kth score and address boundary" {
    const a = std.testing.allocator;
    const Order = struct {
        fn less(_: void, left: field_order.Hit, right: field_order.Hit) bool {
            if (left.score != right.score) return left.score > right.score;
            if (left.segment_ord != right.segment_ord) return left.segment_ord < right.segment_ord;
            return left.doc_id < right.doc_id;
        }
    };
    var input: [2053]field_order.Hit = undefined;
    for (&input, 0..) |*hit, i| {
        const address = (i * 997) % input.len;
        const score: f32 = @floatFromInt(@as(i32, @intCast(address % 37)) - 18);
        hit.* = .{
            .score = if (score == 0 and address % 2 == 0) @bitCast(@as(u32, 0x80000000)) else score,
            .segment_ord = @intCast(address % 7),
            .doc_id = @intCast(address / 7),
        };
    }
    // Arbitrary input, already ordered input, then its reverse exercise both
    // sides of selection. The oracle always uses a separate complete sort.
    for (0..3) |order| {
        if (order == 1) std.mem.sort(field_order.Hit, &input, {}, Order.less);
        if (order == 2) std.mem.reverse(field_order.Hit, &input);
        for ([_]usize{ 17, 100, 1024, 2048 }) |k| for ([_]usize{ k + 1, k * 2 }) |requested| {
            const n = @min(requested, input.len);
            const oracle = try a.dupe(field_order.Hit, input[0..n]);
            defer a.free(oracle);
            std.mem.sort(field_order.Hit, oracle, {}, Order.less);
            var collector = SortedHeap.initContext(.{ .sorts = &.{} }, k, a);
            defer collector.deinit(a);
            try collector.score.heap.appendSlice(a, input[0..n]);
            collector.score.threshold = oracle[n - 1];
            try collector.score.compact();
            try std.testing.expectEqual(k, collector.score.heap.items.len);
            try std.testing.expectEqualDeep(oracle[k - 1], collector.score.threshold.?);
            try std.testing.expectEqual(@as(u32, @bitCast(oracle[k - 1].score)), @as(u32, @bitCast(collector.score.threshold.?.score)));
            // A second compact is a no-op at K, including its exact boundary.
            try collector.score.compact();
            try std.testing.expectEqualDeep(oracle[k - 1], collector.score.threshold.?);
            for ([_]usize{ 1, k / 2, k - 1, k, k + 1 }) |offset| {
                const window = try a.dupe(field_order.Hit, collector.score.heap.items);
                defer a.free(window);
                try PageScoreTopK.sortWindow(window, offset);
                try std.testing.expectEqualSlices(field_order.Hit, oracle[@min(offset, k)..k], window[@min(offset, k)..]);
                std.mem.sort(field_order.Hit, window, {}, Order.less);
                try std.testing.expectEqualSlices(field_order.Hit, oracle[0..k], window);
            }
            try collector.finish(0);
            for (oracle[0..k], collector.score.heap.items) |expected, actual| {
                try std.testing.expectEqualDeep(expected, actual);
                try std.testing.expectEqual(@as(u32, @bitCast(expected.score)), @as(u32, @bitCast(actual.score)));
            }
        };
    }
}

test "batch relevance partition cancellation and partial work failure preserve retryable candidates" {
    const a = std.testing.allocator;
    const execution = execution_mod;
    var input: [22]field_order.Hit = undefined;
    for (&input, 0..) |*hit, i| hit.* = .{
        .score = @floatFromInt(@as(i32, @intCast(i)) - 11),
        .segment_ord = @intCast(i % 3),
        .doc_id = @intCast(i / 3),
    };
    var collector = SortedHeap.initContext(.{ .sorts = &.{} }, 17, a);
    defer collector.deinit(a);
    try collector.score.heap.appendSlice(a, &input);
    collector.score.threshold = input[0];
    var cancelled = std.atomic.Value(bool).init(false);
    var scope = execution.Scope{ .cancelled = &cancelled, .max_work = 0 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.QueryTooComplex, collector.score.compact());
    try std.testing.expectEqualSlices(field_order.Hit, &input, collector.score.heap.items);
    try std.testing.expectEqual(@as(usize, 0), scope.work.load(.monotonic));
    scope.max_work = 10000;
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, collector.score.compact());
    try std.testing.expectEqualSlices(field_order.Hit, &input, collector.score.heap.items);
    try std.testing.expectEqual(@as(usize, 0), scope.work.load(.monotonic));
    cancelled.store(false, .release);
    // The first pivot has rank 10, so Kth selection needs another iteration.
    // Fail that iteration after the first partition has rearranged candidates.
    scope.max_work = input.len;
    try std.testing.expectError(error.QueryTooComplex, collector.score.compact());
    try std.testing.expectEqual(input.len, collector.score.heap.items.len);
    try std.testing.expectEqual(input.len, scope.work.load(.monotonic));
    try std.testing.expectEqualDeep(input[0], collector.score.threshold.?);
    scope.max_work = 10000;
    try collector.score.compact();
    try std.testing.expectEqual(@as(usize, 17), collector.score.heap.items.len);
    try std.testing.expectEqualDeep(input[5], collector.score.threshold.?);
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, collector.finish(0));
    try std.testing.expectEqualDeep(input[5], collector.score.threshold.?);
    cancelled.store(false, .release);
    try collector.finish(0);
    for (collector.score.heap.items, 0..) |hit, i| try std.testing.expectEqualDeep(input[input.len - 1 - i], hit);
}

test "fixed field collection owns reusable rows across selection growth and failure" {
    const Case = struct {
        fn run(a: Allocator, width: usize, k: usize, reverse: bool, offset: usize) !void {
            var specs: [5]field_order.SortSpec = undefined;
            for (&specs, 0..) |*spec, j| spec.* = .{ .desc = j % 2 == 0, .missing_first = j % 3 == 0 };
            const context = SortContext{ .sorts = specs[0..width] };
            var keys: [257][5]field_order.SortValue = undefined;
            var input: [257]SortedEntry = undefined;
            for (&input, &keys, 0..) |*entry, *values, i| {
                for (values, 0..) |*value, j| value.* = .{ .present = (i + j) % 11 != 0, .encoded = (i * (j * 2 + 17)) % 31 };
                entry.* = .{ .hit = .{ .score = @floatFromInt(i % 7), .segment_ord = @intCast(i % 3), .doc_id = @intCast(i / 3) }, .values = values[0..width] };
            }
            var expected = input;
            std.mem.sort(SortedEntry, &expected, context, SortContext.better);
            if (reverse) std.mem.reverse(SortedEntry, &input);
            var heap = SortedHeap.initContext(context, k, a);
            defer heap.deinit(a);
            var scratch: [5]field_order.SortValue = undefined;
            for (input) |entry| {
                @memcpy(scratch[0..width], entry.values);
                try offerSorted(&heap, .{ .hit = entry.hit, .values = scratch[0..width] }, a);
                @memset(scratch[0..width], .{ .present = false, .encoded = 0 });
            }
            try std.testing.expect(heap.queue.cap <= k);
            try std.testing.expectEqual(heap.queue.cap * (@sizeOf(SortedEntry) + width * @sizeOf(field_order.SortValue)), heap.fixed_storage.len);
            try heap.finish(offset);
            var n = @min(k, input.len);
            while (heap.take()) |taken| {
                defer taken.deinit(a);
                try std.testing.expect(!taken.owns_keys);
                n -= 1;
                if (n >= offset) {
                    try std.testing.expectEqualDeep(expected[n].hit, taken.entry.hit);
                    try std.testing.expectEqualSlices(field_order.SortValue, expected[n].values, taken.entry.values);
                }
            }
            try std.testing.expectEqual(@as(usize, 0), n);
        }
    };
    for ([_]usize{ 2, 3, 5 }) |width| for ([_]usize{ 1, 7, 17, 100, 300 }) |k| for ([_]bool{ false, true }) |reverse| {
        try Case.run(std.testing.allocator, width, k, reverse, 0);
        try Case.run(std.testing.allocator, width, k, reverse, k / 2);
    };
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Case.run, .{ 3, 17, true, 7 });
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Case.run, .{ 3, 17, false, 7 });
}

test "fixed field selection budget failure preserves keys and conservative retry floor" {
    const a = std.testing.allocator;
    const specs = [_]field_order.SortSpec{ .{}, .{ .desc = true } };
    var heap = SortedHeap.initContext(.{ .sorts = &specs }, 3, a);
    defer heap.deinit(a);
    for (0..6) |i| {
        var keys = [_]field_order.SortValue{ .{ .present = true, .encoded = 10 - i }, .{ .present = true, .encoded = i } };
        try offerSorted(&heap, .{ .hit = .{ .score = 1, .segment_ord = 0, .doc_id = @intCast(i) }, .values = &keys }, a);
    }
    var cancelled = std.atomic.Value(bool).init(false);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 0 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.QueryTooComplex, heap.finish(0));
    try std.testing.expectEqual(@as(usize, 3), heap.queue.items.len);
    scope.max_work = 10000;
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, heap.finish(0));
    cancelled.store(false, .release);
    try heap.finish(0);
    for ([_]u32{ 3, 4, 5 }) |doc| try std.testing.expectEqual(doc, heap.take().?.entry.hit.doc_id);
    try std.testing.expect(heap.take() == null);
}

test "fixed field interrupted final selection preserves rows for retry" {
    const a = std.testing.allocator;
    const specs = [_]field_order.SortSpec{ .{}, .{ .desc = true } };
    var heap = SortedHeap.initContext(.{ .sorts = &specs }, 14, a);
    defer heap.deinit(a);
    const values = [_]u64{ 14, 13, 12, 11, 10, 9, 7, 8, 6, 5, 4, 3, 2, 1 };
    for (values, 0..) |value, i| {
        var keys = [_]field_order.SortValue{ .{ .present = true, .encoded = value }, .{ .present = true, .encoded = i } };
        try offerSorted(&heap, .{ .hit = .{ .score = 1, .segment_ord = 0, .doc_id = @intCast(i) }, .values = &keys }, a);
    }
    var scope = execution_mod.Scope{ .cancelled = null, .max_work = 2 * values.len };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.QueryTooComplex, heap.finish(7));
    try std.testing.expectEqual(2 * values.len, scope.work.load(.monotonic));
    try std.testing.expectEqual(values.len, heap.queue.items.len);
    scope.max_work = 1000;
    try heap.finish(7);
    for ([_]u32{ 0, 1, 2, 3, 4, 5, 7 }) |doc| try std.testing.expectEqual(doc, heap.take().?.entry.hit.doc_id);
    var skipped: usize = 0;
    while (heap.take() != null) skipped += 1;
    try std.testing.expectEqual(@as(usize, 7), skipped);
}

test "fixed field scratch is reclaimed independently of retained result storage" {
    const a = std.testing.allocator;
    for ([_]usize{ 1, 7, 500, 100000 }) |limit| {
        var result_storage = std.heap.ArenaAllocator.init(a);
        defer result_storage.deinit();
        const result = result_storage.allocator();
        var temporary = query_memory.Budget{ .backing = a, .max_bytes = 100000, .refund = true };
        const scratch = temporary.allocator();
        const specs = [_]field_order.SortSpec{ .{}, .{ .desc = true } };
        var heap = SortedHeap.initContext(.{ .sorts = &specs }, limit, scratch);
        var alive = true;
        defer if (alive) heap.deinit(scratch);
        const count = if (limit == 100000) 1 else limit;
        for (0..count) |i| {
            var keys = [_]field_order.SortValue{ .{ .present = true, .encoded = count - i }, .{ .present = true, .encoded = i } };
            try offerSorted(&heap, .{ .hit = .{ .score = 1, .segment_ord = 0, .doc_id = @intCast(i) }, .values = &keys }, scratch);
            // Replaced buffers must be gone even though result storage is alive.
            try std.testing.expectEqual(heap.fixed_storage.len, temporary.requested);
            try std.testing.expectEqual(@as(usize, 0), result_storage.queryCapacity());
        }
        try std.testing.expectEqual(@min(limit, @max(@as(usize, 8), count)) * (@sizeOf(SortedEntry) + specs.len * @sizeOf(field_order.SortValue)), heap.fixed_storage.len);
        try heap.finish(0);
        const taken = heap.take().?;
        const cursor = try result.dupe(field_order.SortValue, taken.entry.values);
        const retained_capacity = result_storage.queryCapacity();
        heap.deinit(scratch);
        alive = false;
        try std.testing.expectEqual(@as(usize, 0), temporary.requested);
        try std.testing.expectEqual(retained_capacity, result_storage.queryCapacity());
        try std.testing.expectEqual(@as(u64, count), cursor[0].encoded);
        const row_bytes = @sizeOf(SortedEntry) + specs.len * @sizeOf(field_order.SortValue);
        try std.testing.expect(temporary.peak_bytes <= (500 + 256) * row_bytes);
    }
}
