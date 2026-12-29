//! Restore posting/position gaps with a checked SIMD prefix scan.
//! Validate every positive transition so modular SIMD cannot hide corruption.
const std = @import("std");

/// Restore directly from a borrowed immutable gap block. `carry` continues
/// the same document across encoded block boundaries; null starts a document.
/// Exact input/output aliasing is supported, for the in-place API.
pub fn restoreFrom(values: []u32, gaps: []const u32, carry: ?u32) error{CorruptFile}!u32 {
    std.debug.assert(values.len == gaps.len);
    var previous: u32 = carry orelse 0;
    var i: usize = 0;
    // Retain the wide scan, then reuse the same checked kernel for a narrow
    // vector tail. Short position lists need not become wholly scalar.
    inline for (.{ 8, 4 }) |lanes| {
        var invalid: @Vector(lanes, bool) = @splat(false);
        while (i + lanes <= values.len) : (i += lanes) {
            const restored = restoreLanes(lanes, gaps[i..][0..lanes].*, if (i == 0) carry else previous, &invalid);
            values[i..][0..lanes].* = restored;
            previous = restored[lanes - 1];
        }
        if (@reduce(.Or, invalid)) return error.CorruptFile;
    }
    for (values[i..], gaps[i..], i..) |*value, gap, index| {
        const sum: u64 = if (index == 0 and carry == null) gap else @as(u64, previous) + gap + 1;
        if (sum > std.math.maxInt(u32)) return error.CorruptFile;
        value.* = @intCast(sum);
        previous = value.*;
    }
    return previous;
}

/// Shared register-level integration for packed document blocks and borrowed
/// position blocks. Every overflow lane is retained in invalid; callers must
/// reject it before publishing the completed block. This avoids a scalar mask
/// reduction and error branch for every register, without losing multiple wraps.
pub inline fn restoreLanes(comptime count: usize, gaps: @Vector(count, u32), carry: ?u32, invalid: *@Vector(count, bool)) @Vector(count, u32) {
    const V = @Vector(count, u32);
    const zero: V = @splat(0);
    var scan = gaps +% @as(V, @splat(1));
    if (carry == null) scan[0] -%= 1;
    comptime var step: usize = 1;
    inline while (step < count) : (step *= 2) {
        const indices = comptime blk: {
            var result: [count]i32 = undefined;
            for (&result, 0..) |*index, lane| index.* = if (lane < step) ~@as(i32, 0) else @intCast(lane - step);
            break :blk result;
        };
        scan +%= @shuffle(u32, scan, zero, indices);
    }
    scan +%= @as(V, @splat(carry orelse 0));
    // Each delta is in 1..2^32. Modular addition is strictly increasing iff
    // that transition did not overflow; a delta of 2^32 produces equality.
    // Checking all transitions also detects multiple wraps within one vector.
    const prior_indices = comptime blk: {
        var result: [count]i32 = undefined;
        for (&result, 0..) |*index, lane| index.* = if (lane == 0) ~@as(i32, 0) else @intCast(lane - 1);
        break :blk result;
    };
    const previous = @shuffle(u32, scan, @as(V, @splat(carry orelse 0)), prior_indices);
    var failed = scan <= previous;
    if (carry == null) failed[0] = false;
    invalid.* |= failed;
    return scan;
}

test "posting gap vector scan matches independent sums at every tail length" {
    for (0..129) |length| {
        var values: [128]u32 = undefined;
        var expected: [128]u32 = undefined;
        var total: u64 = 0;
        for (values[0..length], expected[0..length], 0..) |*value, *want, i| {
            value.* = @intCast(i * 37 % 251);
            total += value.*;
            if (i != 0) total += 1;
            want.* = @intCast(total);
        }
        _ = try restoreFrom(values[0..length], values[0..length], null);
        try std.testing.expectEqualSlices(u32, expected[0..length], values[0..length]);
    }
}

test "posting gap vector scan rejects overflow in first group later group and tail" {
    for ([_]usize{ 2, 4, 5, 8, 9, 12, 13, 16, 17 }) |length| {
        var values: [17]u32 = @splat(0);
        values[0] = std.math.maxInt(u32) - @as(u32, @intCast(length - 2));
        try std.testing.expectError(error.CorruptFile, restoreFrom(values[0..length], values[0..length], null));
        values = @splat(0);
        values[0] = std.math.maxInt(u32) - @as(u32, @intCast(length - 1));
        _ = try restoreFrom(values[0..length], values[0..length], null);
        try std.testing.expectEqual(std.math.maxInt(u32), values[length - 1]);
    }
}

test "posting gap narrow scan matches wide oracle for every overflow lane and carry" {
    var random: u32 = 0x17c953ab;
    for (0..512) |sample| {
        var gaps: [8]u32 = undefined;
        for (&gaps) |*gap| {
            random = random *% 1664525 +% 1013904223;
            gap.* = switch (sample % 4) {
                0 => random,
                1 => random & 0xffff,
                2 => 0,
                else => std.math.maxInt(u32),
            };
        }
        for ([_]?u32{ null, 0, std.math.maxInt(u32) - 8, std.math.maxInt(u32) - 7, random }) |carry| {
            var expected: [8]u32 = undefined;
            var wide: u64 = carry orelse 0;
            var overflow = false;
            for (gaps, &expected, 0..) |gap, *value, lane| {
                wide += @as(u64, gap) + @intFromBool(lane != 0 or carry != null);
                overflow = overflow or wide > std.math.maxInt(u32);
                value.* = @truncate(wide);
            }
            var actual: [8]u32 = undefined;
            if (overflow) {
                try std.testing.expectError(error.CorruptFile, restoreFrom(&actual, &gaps, carry));
            } else {
                _ = try restoreFrom(&actual, &gaps, carry);
                try std.testing.expectEqualSlices(u32, &expected, &actual);
            }
        }
    }
    for (0..128) |lane| {
        var gaps: [128]u32 = @splat(0);
        var output: [128]u32 = undefined;
        gaps[lane] = std.math.maxInt(u32);
        try std.testing.expectError(error.CorruptFile, restoreFrom(&output, &gaps, 0));
    }
}
