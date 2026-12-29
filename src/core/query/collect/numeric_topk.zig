//! Single numeric sort: owned inline keys, bounded 2K selection and exact ties.
const execution = @import("../../runtime/execution.zig");
const field = @import("field_order.zig");
const selection = @import("selection.zig");

const std = @import("std");

const Allocator = std.mem.Allocator;

const Item = struct { key: u64, hit: field.Hit, present: bool };

pub const TopK = struct {
    items: std.ArrayList(Item) = .empty,
    limit: usize,
    descending: bool,
    missing_first: bool,
    threshold: ?Item = null,
    threshold_value: [1]field.SortValue = undefined,
    popped_value: [1]field.SortValue = undefined,

    pub fn init(spec: field.SortSpec, limit: usize) TopK {
        std.debug.assert(spec.kind == .numeric);
        return .{ .limit = limit, .descending = spec.desc, .missing_first = spec.missing_first };
    }
    fn better(self: *const TopK, a: Item, b: Item) bool {
        if (a.present != b.present) return if (self.missing_first) !a.present else a.present;
        if (a.present and a.key != b.key) return a.key < b.key;
        if (a.hit.segment_ord != b.hit.segment_ord) return a.hit.segment_ord < b.hit.segment_ord;
        return a.hit.doc_id < b.hit.doc_id;
    }
    fn value(self: *const TopK, item: Item) field.SortValue {
        return .{ .present = item.present, .encoded = if (self.descending) ~item.key else item.key };
    }
    fn setThreshold(self: *TopK, item: Item) void {
        self.threshold = item;
        self.threshold_value[0] = self.value(item);
    }
    pub fn count(self: *const TopK) usize {
        return @min(self.items.items.len, self.limit);
    }
    pub fn peek(self: *const TopK) ?field.View {
        const item = self.threshold orelse return null;
        return .{ .hit = item.hit, .values = &self.threshold_value };
    }
    pub fn offer(self: *TopK, allocator: Allocator, entry: field.Entry) !void {
        std.debug.assert(self.limit != 0 and entry.values.len == 1 and entry.values[0].text.len == 0);
        const v = entry.values[0];
        _ = try self.offerValue(allocator, entry.hit, v.present, v.encoded);
    }
    /// Test a projected candidate or a conservative block envelope with the
    /// collector's own threshold and tie order. This does not adopt the value.
    pub inline fn wouldAccept(self: *const TopK, hit: field.Hit, present: bool, encoded: u64) bool {
        return self.accepts(.{ .key = if (self.descending) ~encoded else encoded, .present = present, .hit = hit });
    }
    inline fn accepts(self: *const TopK, item: Item) bool {
        if (self.items.items.len < self.limit) return true;
        const threshold = self.threshold orelse return true;
        return self.better(item, threshold);
    }
    /// Numeric projections already resolved presence and the selected encoding.
    /// Keep the same owned storage/ties without constructing a generic key row.
    pub inline fn offerValue(self: *TopK, allocator: Allocator, hit: field.Hit, present: bool, encoded: u64) !bool {
        std.debug.assert(self.limit != 0);
        const item = Item{ .key = if (self.descending) ~encoded else encoded, .present = present, .hit = hit };
        if (!self.accepts(item)) return false;
        try execution.charge(1);
        // The same amortized selection handles every K. Replacing a heap root
        // for each improving input paid repeated ordering cost at small K.
        const capacity = std.math.mul(usize, self.limit, 2) catch return error.QueryTooComplex;
        if (self.items.items.len == capacity) try self.compact();
        if (self.items.items.len == self.items.capacity) {
            try self.grow(allocator, capacity);
        }
        self.items.appendAssumeCapacity(item);
        if (self.items.items.len <= self.limit) {
            if (self.threshold == null or self.better(self.threshold.?, item)) self.setThreshold(item);
        }
        return true;
    }
    noinline fn grow(self: *TopK, allocator: Allocator, capacity: usize) !void {
        const grown = @min(capacity, @max(@as(usize, 8), self.items.capacity *| 2));
        try self.items.ensureTotalCapacityPrecise(allocator, grown);
    }
    fn sortItems(self: *const TopK, items: []Item) void {
        const Context = struct {
            owner: *const TopK,
            items: []Item,
            pub fn lessThan(c: @This(), left: usize, right: usize) bool {
                return c.owner.better(c.items[left], c.items[right]);
            }
            pub fn swap(c: @This(), left: usize, right: usize) void {
                selection.swap(Item, &c.items[left], &c.items[right]);
            }
        };
        const context = Context{ .owner = self, .items = items };
        if (items.len <= 16) std.sort.insertionContext(0, items.len, context) else std.sort.pdqContext(0, items.len, context);
    }
    noinline fn compact(self: *TopK) !void {
        if (self.items.items.len <= self.limit) return;
        try selection.retainBest(Item, self.items.items, self.limit, self, better, sortItems);
        self.setThreshold(self.items.items[self.limit - 1]);
        self.items.items.len = self.limit;
    }
    pub fn finish(self: *TopK) !void {
        try self.compact();
        try execution.charge(self.items.items.len);
        self.sortItems(self.items.items);
    }
    /// Returned key is borrowed until the next pop. Public result/cursor code
    /// copies it before advancing; cleanup must not individually free this key.
    pub fn pop(self: *TopK) ?field.View {
        if (self.items.items.len == 0) return null;
        const item = self.items.pop().?;
        self.popped_value[0] = self.value(item);
        if (self.items.items.len != 0) self.setThreshold(self.items.items[self.items.items.len - 1]) else self.threshold = null;
        return .{ .hit = item.hit, .values = &self.popped_value };
    }
    pub fn deinit(self: *TopK, allocator: Allocator) void {
        self.items.deinit(allocator);
    }
};

test "numeric top K owns inline keys and matches generic missing extreme tie order" {
    const a = std.testing.allocator;
    var values: [257][1]field.SortValue = undefined;
    var entries: [257]field.Entry = undefined;
    for (&entries, &values, 0..) |*entry, *v, i| {
        v[0] = .{ .present = i % 11 != 0, .encoded = if (i % 37 == 0) std.math.maxInt(u64) else i * 17 % 31 };
        entry.* = .{ .hit = .{ .score = @floatFromInt(i % 13), .segment_ord = @intCast(i / 67), .doc_id = @intCast(i % 67) }, .values = v };
    }
    for ([_]bool{ false, true }) |desc| for ([_]bool{ false, true }) |missing_first| {
        const spec = field.SortSpec{ .field = 0, .desc = desc, .missing_first = missing_first };
        const context = field.Context{ .sorts = &.{spec} };
        var expected = entries;
        std.mem.sort(field.Entry, &expected, context, field.Context.better);
        for ([_]usize{ 1, 10, 17, 100 }) |limit| for ([_]bool{ false, true }) |reverse| {
            var heap = TopK.init(spec, limit);
            defer heap.deinit(a);
            for (0..entries.len) |index| {
                const entry = entries[if (reverse) entries.len - 1 - index else index];
                var borrowed = [_]field.SortValue{entry.values[0]};
                // Bounds ask the same question without acquiring/copying a key.
                // Compare against the independent generic ordering, including
                // the still-filling threshold and segment/document ties.
                const expected_accept = heap.count() < limit or blk: {
                    const threshold = heap.peek().?;
                    break :blk context.better(entry, .{ .hit = threshold.hit, .values = threshold.values });
                };
                try std.testing.expectEqual(expected_accept, heap.wouldAccept(entry.hit, borrowed[0].present, borrowed[0].encoded));
                try heap.offer(a, .{ .hit = entry.hit, .values = &borrowed });
                @memset(&borrowed, .{ .present = false, .encoded = 0 });
                try std.testing.expect(heap.items.capacity <= limit * 2);
            }
            try heap.finish();
            try std.testing.expectEqual(limit, heap.count());
            for (0..limit) |i| {
                const got = heap.pop().?;
                const want = expected[limit - 1 - i];
                try std.testing.expectEqualDeep(want.hit, got.hit);
                try std.testing.expectEqualDeep(want.values[0], got.values[0]);
            }
            try std.testing.expect(heap.peek() == null);
        };
    };
}

test "numeric top K partition budget failure retains candidates for retry" {
    const a = std.testing.allocator;
    var heap = TopK.init(.{ .field = 0, .desc = true }, 17);
    defer heap.deinit(a);
    for (0..34) |i| {
        var values = [_]field.SortValue{.{ .present = true, .encoded = i }};
        try heap.offer(a, .{ .hit = .{ .score = 1, .segment_ord = 0, .doc_id = @intCast(i) }, .values = &values });
    }
    const before = heap.threshold;
    var values = [_]field.SortValue{.{ .present = true, .encoded = 1000 }};
    const candidate = field.Entry{ .hit = .{ .score = 2, .segment_ord = 0, .doc_id = 1000 }, .values = &values };
    var scope = execution.Scope{ .max_work = 1, .cancelled = null };
    scope.enter();
    const result = heap.offer(a, candidate);
    scope.leave();
    try std.testing.expectError(error.QueryTooComplex, result);
    try std.testing.expectEqual(@as(usize, 34), heap.items.items.len);
    try std.testing.expectEqualDeep(before, heap.threshold);
    try heap.offer(a, candidate);
    try heap.finish();
    var last: ?field.View = null;
    while (heap.pop()) |entry| last = entry;
    try std.testing.expectEqual(@as(u32, 1000), last.?.hit.doc_id);
}
