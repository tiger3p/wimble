//! Lower bound inside a validated sorted decoded block. Like Tantivy's block
//! search, the narrowing schedule depends on length, not query/document values.
//! Unlike its padded 128-value API this accepts arbitrary bounded tails and
//! returns docs.len when there is no successor, without sentinel storage.
pub fn lowerBound(docs: []const u32, target: u32) usize {
    if (docs.len == 0 or docs[0] >= target) return 0;
    if (docs[docs.len - 1] < target) return docs.len;
    // A full physical block has a fixed narrowing schedule, as in Tantivy.
    // Endpoint checks above keep this total for absent targets and duplicates.
    // Tails retain the bounded slice implementation without padding storage.
    if (docs.len == 128) {
        return lowerBoundFull(docs[0..128], target);
    }
    var base: usize = 0;
    var width = docs.len;
    while (width > 1) {
        const half = width / 2;
        base += if (docs[base + half] < target) half else @as(usize, 0);
        width -= half;
    }
    return base + @intFromBool(docs[base] < target);
}

/// Fixed physical-block kernel. The owner supplies a validated sorted block
/// whose last row is >= target. The total slice API establishes that endpoint
/// above; a borrowed candidate consumer already establishes it before searching.
/// Previous steps set only bits above the current step. The probe and result
/// therefore stay below 128, without rechecking a dynamic slice extent.
pub inline fn lowerBoundFull(block: *const [128]u32, target: u32) usize {
    var index: usize = 0;
    inline for ([_]usize{ 64, 32, 16, 8, 4, 2, 1 }) |step| {
        index |= if (block[index | (step - 1)] < target) step else @as(usize, 0);
    }
    return index;
}

test "decoded block lower bound handles every tail duplicates and absent targets" {
    const std = @import("std");
    var values: [128]u32 = undefined;
    for (&values, 0..) |*value, i| value.* = @intCast(i / 3 * 7);
    for (0..129) |n| {
        const docs = values[0..n];
        for (0..305) |target| {
            var expected: usize = 0;
            while (expected < docs.len and docs[expected] < target) : (expected += 1) {}
            try std.testing.expectEqual(expected, lowerBound(docs, @intCast(target)));
        }
        try std.testing.expectEqual(n, lowerBound(docs, std.math.maxInt(u32)));
    }
    try std.testing.expectEqual(@as(usize, 1), lowerBound(&.{ 0, std.math.maxInt(u32) }, std.math.maxInt(u32)));
}

test "physical lower bound preserves duplicate quarters and maximum endpoints" {
    const std = @import("std");
    var values: [128]u32 = undefined;
    for (0..5) |pattern| {
        for (&values, 0..) |*value, i| value.* = switch (pattern) {
            0 => @intCast(i * 3),
            1 => 42,
            2 => @intCast(i / 32 * 17),
            3 => std.math.maxInt(u32) - @as(u32, @intCast(127 - i)),
            else => if (i < 64) 0 else std.math.maxInt(u32),
        };
        for (values) |value| {
            for ([_]u32{ 0, value -| 1, value, value +| 1, std.math.maxInt(u32) }) |target| {
                if (target > values[127]) continue;
                var expected: usize = 0;
                while (values[expected] < target) : (expected += 1) {}
                try std.testing.expectEqual(expected, lowerBoundFull(&values, target));
            }
        }
    }
}
