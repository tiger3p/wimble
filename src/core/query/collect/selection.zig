//! Bounded in-place selection shared by score and fixed-key collectors.
const execution = @import("../../runtime/execution.zig");

const std = @import("std");

pub inline fn swap(comptime T: type, left: *T, right: *T) void {
    const saved = left.*;
    left.* = right.*;
    right.* = saved;
}

/// Restore a worst-first heap after replacing/removing its root.
/// Storage, thresholds and capacity remain owned by the caller.
pub inline fn siftDown(comptime T: type, items: []T, context: anytype, comptime better: anytype) void {
    var parent: usize = 0;
    while (parent * 2 + 1 < items.len) {
        var child = parent * 2 + 1;
        if (child + 1 < items.len and better(context, items[child], items[child + 1])) child += 1;
        if (!better(context, items[parent], items[child])) break;
        swap(T, &items[parent], &items[child]);
        parent = child;
    }
}

/// Restore the same heap after appending one candidate.
pub inline fn siftUp(comptime T: type, items: []T, context: anytype, comptime better: anytype) void {
    var child = items.len - 1;
    while (child != 0) {
        const parent = (child - 1) / 2;
        if (!better(context, items[parent], items[child])) break;
        swap(T, &items[parent], &items[child]);
        child = parent;
    }
}

pub fn retainBest(comptime T: type, items: []T, limit: usize, context: anytype, comptime better: anytype, comptime sort: anytype) !void {
    if (items.len <= limit) return;
    std.debug.assert(limit != 0);
    const target = limit - 1;
    var low: usize = 0;
    var high = items.len;
    var depth: usize = 2 * std.math.log2_int(usize, high) + 1;
    while (high - low > 1) {
        try execution.charge(high - low);
        if (depth == 0) {
            sort(context, items[low..high]);
            break;
        }
        depth -= 1;
        const middle = low + (high - low) / 2;
        if (better(context, items[middle], items[low])) swap(T, &items[middle], &items[low]);
        if (better(context, items[high - 1], items[low])) swap(T, &items[high - 1], &items[low]);
        if (better(context, items[high - 1], items[middle])) swap(T, &items[high - 1], &items[middle]);
        const pivot = items[middle];
        swap(T, &items[middle], &items[high - 1]);
        var split = low;
        for (low..high - 1) |i| if (better(context, items[i], pivot)) {
            swap(T, &items[i], &items[split]);
            split += 1;
        };
        swap(T, &items[split], &items[high - 1]);
        if (split == target) break;
        if (split < target) low = split + 1 else high = split;
    }
}

test "shared selection preserves every rank and permutation across input orders" {
    const Order = struct {
        fn better(_: void, a: u32, b: u32) bool {
            return a < b;
        }
        fn sort(_: void, items: []u32) void {
            std.mem.sort(u32, items, {}, better);
        }
    };
    var seed: u32 = 173;
    for ([_]usize{ 1, 2, 15, 16, 17, 20, 33, 64, 127, 200, 257 }) |len| {
        for (0..6) |pattern| {
            var source: [257]u32 = undefined;
            for (source[0..len], 0..) |*item, i| {
                seed = seed *% 1664525 +% 1013904223;
                item.* = switch (pattern) {
                    0 => @intCast(i),
                    1 => @intCast(len - i),
                    2 => 7,
                    3 => @intCast(i % 5),
                    4 => @intCast(@min(i, len - 1 - i)),
                    else => seed,
                };
            }
            var expected = source;
            Order.sort({}, expected[0..len]);
            for (1..len + 1) |limit| {
                var actual = source;
                try retainBest(u32, actual[0..len], limit, {}, Order.better, Order.sort);
                if (limit < len) try std.testing.expectEqual(expected[limit - 1], actual[limit - 1]);
                Order.sort({}, actual[0..limit]);
                try std.testing.expectEqualSlices(u32, expected[0..limit], actual[0..limit]);
                Order.sort({}, actual[0..len]);
                try std.testing.expectEqualSlices(u32, expected[0..len], actual[0..len]);
            }
        }
    }
}
