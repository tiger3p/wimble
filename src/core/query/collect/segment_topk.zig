//! Segment-local relevance collection. Segment identity belongs to the caller,
//! so every hot candidate carries only its score and local document ID.
const selection = @import("selection.zig");
const execution = @import("../../runtime/execution.zig");
const transport = @import("../execute/stream.zig");

const std = @import("std");

pub const Entry = struct { score: f32, doc_id: u32 };
pub const TopK = struct {
    entries: std.ArrayList(Entry) = .empty,
    limit: usize = 0,
    /// Allocation hint only; it never limits accepted candidates or changes K.
    reserve_hint: usize = 0,
    threshold: ?Entry = null,

    pub fn reset(self: *TopK, limit: usize) void {
        std.debug.assert(limit != 0);
        // Entry owns no resources; length excludes all previous values.
        // Poisoning discarded primitive rows is not needed for their lifetime.
        self.entries.items.len = 0;
        self.reserve_hint = 0;
        self.limit = limit;
        self.threshold = null;
    }
    pub fn deinit(self: *TopK, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
        self.* = .{};
    }
    pub fn count(self: *const TopK) usize {
        return @min(self.entries.items.len, self.limit);
    }
    pub fn better(_: void, a: Entry, b: Entry) bool {
        return a.score > b.score or (a.score == b.score and a.doc_id < b.doc_id);
    }
    pub fn offer(self: *TopK, allocator: std.mem.Allocator, entry: Entry) !void {
        if (!std.math.isFinite(entry.score)) return error.InvalidScore;
        if (self.count() == self.limit) if (self.threshold) |threshold| {
            if (!better({}, entry, threshold)) return;
        };
        return self.offerCompetitive(allocator, entry);
    }
    /// The caller has checked finite scores, cursor and its combined local /
    /// global threshold. No segment comparison or field-key handling occurs here.
    pub inline fn offerCompetitive(self: *TopK, allocator: std.mem.Allocator, entry: Entry) !void {
        std.debug.assert(self.limit != 0);
        if (self.limit <= 16) return self.offerCompetitiveMode(allocator, entry, self.limit, true);
        const capacity = std.math.mul(usize, self.limit, 2) catch return error.QueryTooComplex;
        return self.offerCompetitiveMode(allocator, entry, capacity, false);
    }
    /// The caller validated live scores and applied the cursor/global floor.
    /// Only this segment's threshold changes while the block is consumed.
    pub fn offerPrepared(self: *TopK, allocator: std.mem.Allocator, docs: []const u32, scores: []const f32, mask: transport.Mask) !void {
        if (mask == 0) return;
        std.debug.assert(self.limit != 0 and docs.len == scores.len and docs.len <= transport.capacity);
        if (self.limit <= 16) return self.offerPreparedMode(allocator, docs, scores, mask, self.limit, true);
        const capacity = std.math.mul(usize, self.limit, 2) catch return error.QueryTooComplex;
        return self.offerPreparedMode(allocator, docs, scores, mask, capacity, false);
    }
    fn offerPreparedMode(self: *TopK, allocator: std.mem.Allocator, docs: []const u32, scores: []const f32, mask: transport.Mask, capacity: usize, comptime heap_mode: bool) !void {
        // Drain native words in ascending order. A u128 ctz/subtract on every
        // row otherwise needs cross-word selection and carry propagation.
        const words = [_]u64{ @truncate(mask), @truncate(mask >> 64) };
        for (words, 0..) |word, index| {
            var live = word;
            while (live != 0) {
                const slot = index * 64 + @as(usize, @ctz(live));
                live &= live - 1;
                const entry = Entry{ .score = scores[slot], .doc_id = docs[slot] };
                if (self.entries.items.len >= self.limit) if (self.threshold) |threshold| {
                    if (!better({}, entry, threshold)) continue;
                };
                try self.offerCompetitiveMode(allocator, entry, capacity, heap_mode);
            }
        }
    }
    inline fn offerCompetitiveMode(self: *TopK, allocator: std.mem.Allocator, entry: Entry, capacity: usize, comptime heap_mode: bool) !void {
        if (heap_mode and self.entries.items.len == self.limit) {
            self.entries.items[0] = entry;
            selection.siftDown(Entry, self.entries.items, {}, better);
            self.threshold = self.entries.items[0];
            return;
        }
        if (self.entries.items.len == capacity) try self.compact();
        if (self.entries.items.len == self.entries.capacity) try self.grow(allocator, capacity);
        self.entries.appendAssumeCapacity(entry);
        if (heap_mode) {
            selection.siftUp(Entry, self.entries.items, {}, better);
            self.threshold = self.entries.items[0];
        } else if (self.entries.items.len <= self.limit) {
            if (self.threshold == null or better({}, self.threshold.?, entry)) self.threshold = entry;
        }
    }
    noinline fn grow(self: *TopK, allocator: std.mem.Allocator, maximum: usize) !void {
        const doubled = std.math.mul(usize, self.entries.capacity, 2) catch maximum;
        const initial = if (self.reserve_hint == 0) @as(usize, 8) else self.reserve_hint;
        const capacity = @min(maximum, @max(initial, doubled));
        try self.entries.ensureTotalCapacityPrecise(allocator, capacity);
    }
    fn sort(_: void, entries: []Entry) void {
        std.mem.sort(Entry, entries, {}, better);
    }
    pub noinline fn compact(self: *TopK) !void {
        if (self.entries.items.len <= self.limit) return;
        try selection.retainBest(Entry, self.entries.items, self.limit, {}, better, sort);
        self.entries.items.len = self.limit;
        self.threshold = self.entries.items[self.limit - 1];
    }
    pub fn retained(self: *TopK) ![]const Entry {
        try self.compact();
        try execution.charge(self.entries.items.len);
        return self.entries.items;
    }
};

test "segment compact collector preserves ties arbitrary order and reused storage" {
    const a = std.testing.allocator;
    var collector = TopK{};
    defer collector.deinit(a);
    for ([_]usize{ 1, 10, 17, 100 }) |limit| {
        collector.reset(limit);
        var expected: [257]Entry = undefined;
        for (&expected, 0..) |*entry, i| entry.* = .{ .score = @floatFromInt(i % 13), .doc_id = @intCast(256 - i) };
        for (expected) |entry| try collector.offer(a, entry);
        std.mem.sort(Entry, &expected, {}, struct {
            fn less(_: void, left: Entry, right: Entry) bool {
                return left.score > right.score or (left.score == right.score and left.doc_id < right.doc_id);
            }
        }.less);
        const retained = try collector.retained();
        var actual: [100]Entry = undefined;
        @memcpy(actual[0..retained.len], retained);
        std.mem.sort(Entry, actual[0..retained.len], {}, struct {
            fn less(_: void, left: Entry, right: Entry) bool {
                return left.score > right.score or (left.score == right.score and left.doc_id < right.doc_id);
            }
        }.less);
        try std.testing.expectEqualSlices(Entry, expected[0..limit], actual[0..retained.len]);
    }
}

test "segment reservation is lazy bounded and does not change selection" {
    const a = std.testing.allocator;
    var collector = TopK{};
    defer collector.deinit(a);
    collector.reset(100);
    collector.reserve_hint = 3;
    try std.testing.expectEqual(@as(usize, 0), collector.entries.capacity);
    try collector.offer(a, .{ .score = 1, .doc_id = 0 });
    try std.testing.expectEqual(@as(usize, 3), collector.entries.capacity);
    // A hint is not a correctness bound: more candidates may still grow it.
    for (1..101) |i| try collector.offer(a, .{ .score = @floatFromInt(i + 1), .doc_id = @intCast(i) });
    const retained = try collector.retained();
    try std.testing.expectEqual(@as(usize, 100), retained.len);
    for (retained) |entry| try std.testing.expect(entry.doc_id != 0);
    collector.reset(100);
    try std.testing.expectEqual(@as(usize, 0), collector.entries.items.len);
    collector.reserve_hint = 1000;
    try collector.offer(a, .{ .score = 2, .doc_id = 4 });
    try std.testing.expect(collector.entries.capacity <= 200);
}
