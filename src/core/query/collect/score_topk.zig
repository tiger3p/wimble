//! Request-global score ordering and retained hit ownership.
const execution = @import("../../runtime/execution.zig");
const field_order = @import("field_order.zig");
const score_gate = @import("score_gate.zig");
const segment_topk = @import("segment_topk.zig");
const selection = @import("selection.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;
const Hit = field_order.Hit;

/// Borrowed canonical key source, used only by explicit ordered collectors.
pub const KeyOrder = struct {
    context: *const anyopaque,
    key_fn: *const fn (*const anyopaque, Hit) anyerror![]const u8,
    /// True when the underlying tie order is snapshot-complete (e.g. native
    /// `PreparedTieOrder`), guaranteeing every live snapshot doc has a key so
    /// strictly-losing hits can be rejected without looking up their tie key.
    complete_for_snapshot: bool = false,
    pub fn key(self: KeyOrder, hit: Hit) ![]const u8 {
        return self.key_fn(self.context, hit);
    }
    pub fn better(self: KeyOrder, left: Hit, right: Hit) !bool {
        if (left.score != right.score) return left.score > right.score;
        const l = try self.key(left);
        const r = try self.key(right);
        try execution.charge(@min(l.len, r.len));
        return std.mem.order(u8, l, r) == .lt;
    }
};

pub const Strategy = enum { exact, page };

/// One score/address ordering core. The exact instantiation keeps the vector
/// full-heap path free of page-mode branches; the page instantiation adds the
/// bounded 2K buffer used when merging segment-local reducers.
pub fn ScoreTopK(comptime strategy: Strategy) type {
    return struct {
        const Self = @This();

        gpa: Allocator,
        heap: std.ArrayList(Hit) = .empty,
        cap: usize,
        min_score: ?f32 = null,
        key_order: ?KeyOrder = null,
        use_batch: if (strategy == .page) bool else void,
        threshold: if (strategy == .page) ?Hit else void,

        pub fn init(gpa: Allocator, top_k: usize) Self {
            return .{
                .gpa = gpa,
                .cap = top_k,
                .use_batch = if (strategy == .page) top_k > 16 else {},
                .threshold = if (strategy == .page) null else {},
            };
        }

        pub fn deinit(self: *Self) void {
            self.heap.deinit(self.gpa);
        }

        pub fn count(self: *const Self) usize {
            return @min(self.heap.items.len, self.cap);
        }

        pub fn thresholdHit(self: *const Self) ?Hit {
            return if (self.count() == self.cap and self.cap != 0) self.threshold else null;
        }

        pub fn retainedThreshold(self: *const Self) ?Hit {
            return if (self.heap.items.len == 0) null else self.threshold;
        }

        /// Exact collectors expose their full heap without allocation or growth.
        pub const FullHeap = struct {
            items: []Hit,
            min_score: ?f32 = null,
            key_order: ?KeyOrder = null,

            pub inline fn push(self: FullHeap, hit: Hit) !void {
                return self.pushWithWork(hit, null);
            }

            pub inline fn pushWithWork(self: FullHeap, hit: Hit, work: ?*execution.LocalWork) !void {
                if (!std.math.isFinite(hit.score)) return error.InvalidScore;
                if (self.min_score) |ms| if (hit.score < ms) return;
                if (self.key_order) |keys| {
                    // Fast reject strictly-losing hits without touching keys or flushing LocalWork.
                    if (hit.score < self.items[0].score) return;
                    if (work) |w| w.flush();
                    defer if (work) |w| w.refresh();
                    if (try keys.better(hit, self.items[0])) {
                        self.items[0] = hit;
                        var parent: usize = 0;
                        while (parent * 2 + 1 < self.items.len) {
                            var child = parent * 2 + 1;
                            if (child + 1 < self.items.len and try keys.better(self.items[child], self.items[child + 1])) child += 1;
                            if (!try keys.better(self.items[parent], self.items[child])) break;
                            std.mem.swap(Hit, &self.items[parent], &self.items[child]);
                            parent = child;
                        }
                    }
                    return;
                }
                replaceIfBetter(self.items, hit);
            }
        };

        pub fn borrowFull(self: *Self) ?FullHeap {
            if (self.cap == 0 or self.heap.items.len != self.cap) return null;
            if (self.key_order) |keys| {
                if (!keys.complete_for_snapshot) return null;
                return .{ .items = self.heap.items, .min_score = self.min_score, .key_order = keys };
            }
            return .{ .items = self.heap.items, .min_score = self.min_score };
        }

        pub fn minScore(self: *const Self) f32 {
            if (self.cap == 0) return std.math.inf(f32);
            const floor = self.min_score orelse -std.math.inf(f32);
            if (self.heap.items.len < self.cap) return floor;
            return @max(self.heap.items[0].score, floor);
        }

        pub fn isFull(self: *const Self) bool {
            return self.heap.items.len >= self.cap;
        }

        pub fn push(self: *Self, hit: Hit) !void {
            if (!std.math.isFinite(hit.score)) return error.InvalidScore;
            if (self.min_score) |ms| if (hit.score < ms) return;
            if (self.cap == 0) return;
            if (comptime strategy == .exact) {
                if (self.key_order) |keys| return self.pushOrdered(keys, hit);
                if (self.heap.items.len < self.cap) {
                    try self.heap.append(self.gpa, hit);
                    siftUpExact(self.heap.items, self.heap.items.len - 1);
                } else replaceIfBetter(self.heap.items, hit);
                return;
            }
            if (self.count() >= self.cap) if (self.threshold) |boundary| {
                if (!score_gate.better(hit, boundary)) return;
            };
            try self.offerPageCompetitive(hit);
        }

        fn pushOrdered(self: *Self, keys: KeyOrder, hit: Hit) !void {
            if (keys.complete_for_snapshot and self.heap.items.len >= self.cap and hit.score < self.heap.items[0].score) {
                return;
            }
            if (!keys.complete_for_snapshot) _ = try keys.key(hit);
            if (self.heap.items.len < self.cap) {
                try self.heap.append(self.gpa, hit);
                var child = self.heap.items.len - 1;
                while (child != 0) {
                    const parent = (child - 1) / 2;
                    if (!try keys.better(self.heap.items[parent], self.heap.items[child])) break;
                    std.mem.swap(Hit, &self.heap.items[parent], &self.heap.items[child]);
                    child = parent;
                }
            } else if (try keys.better(hit, self.heap.items[0])) {
                self.heap.items[0] = hit;
                var parent: usize = 0;
                while (parent * 2 + 1 < self.heap.items.len) {
                    var child = parent * 2 + 1;
                    if (child + 1 < self.heap.items.len and try keys.better(self.heap.items[child], self.heap.items[child + 1])) child += 1;
                    if (!try keys.better(self.heap.items[parent], self.heap.items[child])) break;
                    std.mem.swap(Hit, &self.heap.items[parent], &self.heap.items[child]);
                    parent = child;
                }
            }
        }

        /// The caller already checked score finiteness and the current boundary.
        pub inline fn offerPageCompetitive(self: *Self, hit: Hit) !void {
            comptime std.debug.assert(strategy == .page);
            std.debug.assert(std.math.isFinite(hit.score) and self.cap != 0);
            if (!self.use_batch and self.heap.items.len == self.cap) {
                self.heap.items[0] = hit;
                selection.siftDown(Hit, self.heap.items, {}, better);
                self.threshold = self.heap.items[0];
                return;
            }
            const capacity = if (self.use_batch) std.math.mul(usize, self.cap, 2) catch return error.QueryTooComplex else self.cap;
            if (self.heap.items.len == capacity) try self.compact();
            if (self.heap.items.len == self.heap.capacity) try self.grow(capacity);
            self.heap.appendAssumeCapacity(hit);
            if (!self.use_batch) {
                selection.siftUp(Hit, self.heap.items, {}, better);
                self.threshold = self.heap.items[0];
            } else if (self.heap.items.len <= self.cap and (self.threshold == null or score_gate.better(self.threshold.?, hit))) {
                self.threshold = hit;
            }
        }

        /// Merge one already validated segment reducer into the request-global K.
        pub fn mergeSegment(self: *Self, ordinal: u32, retained: []const segment_topk.Entry, local_threshold: ?segment_topk.Entry) !void {
            comptime std.debug.assert(strategy == .page);
            if (self.heap.items.len == 0) {
                try self.heap.ensureTotalCapacityPrecise(self.gpa, retained.len);
                for (retained) |entry| self.heap.appendAssumeCapacity(.{ .score = entry.score, .doc_id = entry.doc_id, .segment_ord = ordinal });
                self.threshold = if (local_threshold) |entry| .{ .score = entry.score, .doc_id = entry.doc_id, .segment_ord = ordinal } else null;
                return;
            }
            if (self.use_batch) {
                try self.compact();
                const total = std.math.add(usize, self.heap.items.len, retained.len) catch return error.QueryTooComplex;
                try self.heap.ensureTotalCapacityPrecise(self.gpa, total);
                for (retained) |entry| {
                    const hit = Hit{ .score = entry.score, .doc_id = entry.doc_id, .segment_ord = ordinal };
                    if (self.heap.items.len >= self.cap) if (self.threshold) |boundary| {
                        if (!score_gate.better(hit, boundary)) continue;
                    };
                    self.heap.appendAssumeCapacity(hit);
                    if (self.heap.items.len <= self.cap and (self.threshold == null or score_gate.better(self.threshold.?, hit))) self.threshold = hit;
                }
                try self.compact();
                return;
            }
            for (retained) |entry| try self.push(.{ .score = entry.score, .doc_id = entry.doc_id, .segment_ord = ordinal });
        }

        /// Only the returned suffix needs full ordering; the skipped prefix
        /// remains the exact best offset hits without paying for its order.
        pub fn finishWindow(self: *Self, offset: usize) !void {
            comptime std.debug.assert(strategy == .page);
            if (!self.use_batch) return;
            try self.compact();
            try execution.charge(self.heap.items.len);
            try sortWindow(self.heap.items, offset);
        }

        pub fn takeWorst(self: *Self) ?Hit {
            comptime std.debug.assert(strategy == .page);
            if (self.use_batch) return self.heap.pop();
            if (self.heap.items.len == 0) return null;
            const worst = self.heap.items[0];
            const last = self.heap.pop().?;
            if (self.heap.items.len != 0) {
                self.heap.items[0] = last;
                selection.siftDown(Hit, self.heap.items, {}, better);
                self.threshold = self.heap.items[0];
            } else self.threshold = null;
            return worst;
        }

        /// Score-descending exact results; consumes the exact heap allocation.
        pub fn results(self: *Self) ![]Hit {
            comptime std.debug.assert(strategy == .exact);
            if (self.key_order) |keys| {
                try @import("../../values/selection.zig").sortBy(Hit, self.heap.items, keys, KeyOrder.better);
                return self.heap.toOwnedSlice(self.gpa);
            }
            var remaining = self.heap.items.len;
            while (remaining > 1) : (remaining -= 1) {
                std.mem.swap(Hit, &self.heap.items[0], &self.heap.items[remaining - 1]);
                siftDownExact(self.heap.items[0 .. remaining - 1]);
            }
            return self.heap.toOwnedSlice(self.gpa);
        }

        pub fn detachWindow(self: *Self, offset: usize) ![]Hit {
            comptime std.debug.assert(strategy == .page);
            const retained = try self.heap.toOwnedSlice(self.gpa);
            if (!self.use_batch) try sortWindow(retained, offset);
            return retained;
        }

        noinline fn grow(self: *Self, maximum: usize) !void {
            const grown = @min(maximum, @max(@as(usize, 8), self.heap.capacity *| 2));
            try self.heap.ensureTotalCapacityPrecise(self.gpa, grown);
        }

        pub noinline fn compact(self: *Self) !void {
            if (self.heap.items.len <= self.cap) return;
            std.debug.assert(self.cap != 0);
            try selection.retainBest(Hit, self.heap.items, self.cap, {}, better, sortHits);
            self.threshold = self.heap.items[self.cap - 1];
            self.heap.items.len = self.cap;
        }

        pub fn sortWindow(items: []Hit, offset: usize) !void {
            if (offset >= items.len) return;
            if (offset != 0) {
                if (isOrdered(items)) return;
                try selection.retainBest(Hit, items, offset, {}, better, sortHits);
            }
            sortHits({}, items[offset..]);
        }

        fn isOrdered(items: []const Hit) bool {
            if (items.len < 2) return true;
            for (items[1..], items[0 .. items.len - 1]) |item, previous| {
                if (score_gate.better(item, previous)) return false;
            }
            return true;
        }

        fn sortHits(_: void, items: []Hit) void {
            const Context = struct {
                values: []Hit,
                pub fn lessThan(ctx: @This(), left: usize, right: usize) bool {
                    return score_gate.better(ctx.values[left], ctx.values[right]);
                }
                pub fn swap(ctx: @This(), left: usize, right: usize) void {
                    selection.swap(Hit, &ctx.values[left], &ctx.values[right]);
                }
            };
            if (items.len <= 16) std.sort.insertionContext(0, items.len, Context{ .values = items }) else std.sort.pdqContext(0, items.len, Context{ .values = items });
        }

        fn better(_: void, left: Hit, right: Hit) bool {
            return score_gate.better(left, right);
        }

        inline fn replaceIfBetter(items: []Hit, hit: Hit) void {
            if (score_gate.better(hit, items[0])) {
                items[0] = hit;
                siftDownExact(items);
            }
        }

        fn siftUpExact(items: []Hit, start: usize) void {
            var child = start;
            while (child != 0) {
                const parent = (child - 1) / 2;
                if (!score_gate.better(items[parent], items[child])) break;
                std.mem.swap(Hit, &items[parent], &items[child]);
                child = parent;
            }
        }

        fn siftDownExact(items: []Hit) void {
            var parent: usize = 0;
            while (parent * 2 + 1 < items.len) {
                var child = parent * 2 + 1;
                if (child + 1 < items.len and score_gate.better(items[child], items[child + 1])) child += 1;
                if (!score_gate.better(items[parent], items[child])) break;
                std.mem.swap(Hit, &items[parent], &items[child]);
                parent = child;
            }
        }
    };
}

test "ZS-389 ScoreTopK minScore handles cap == 0 without OOB panic" {
    var col = ScoreTopK(.exact).init(std.testing.allocator, 0);
    defer col.deinit();
    try std.testing.expectEqual(std.math.inf(f32), col.minScore());
    col.min_score = 1.5;
    try std.testing.expectEqual(std.math.inf(f32), col.minScore());
    try col.push(.{ .segment_ord = 0, .doc_id = 0, .score = 10.0 });
    try std.testing.expectEqual(@as(usize, 0), col.count());
}
