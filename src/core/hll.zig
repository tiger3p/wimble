//! Pure-Zig HyperLogLog register kernel shared by local aggregation collectors
//! and distributed frame sketches. Zero C dependencies.
const std = @import("std");

pub const min_precision: u8 = 4;
pub const max_precision: u8 = 14;
pub const default_precision: u8 = 12;

pub fn registerCount(precision: u8) !usize {
    if (precision < min_precision or precision > max_precision) return error.InvalidQuery;
    return @as(usize, 1) << @intCast(precision);
}

pub fn maxRank(precision: u8) u8 {
    return @intCast(65 - @as(u16, precision));
}

pub fn validateRegisters(precision: u8, registers: []const u8) !void {
    const expected = try registerCount(precision);
    if (registers.len == 0) return;
    if (registers.len != expected) return error.InvalidQuery;
    const limit = maxRank(precision);
    for (registers) |rank| {
        if (rank > limit) return error.InvalidQuery;
    }
}

pub inline fn addHash(registers: []u8, precision: u8, hash: u64) void {
    const shift: u6 = @intCast(precision);
    const index = hash & (registers.len - 1);
    const rank: u8 = @intCast(@clz(hash >> shift) - @as(u16, precision) + 1);
    registers[index] = @max(registers[index], rank);
}

pub fn mergeRegisters(dst: []u8, src: []const u8) !void {
    if (dst.len != src.len) return error.InvalidQuery;
    for (dst, src) |*d, s| d.* = @max(d.*, s);
}

pub fn estimateFloat(registers: []const u8) f64 {
    if (registers.len == 0) return 0;
    const m: f64 = @floatFromInt(registers.len);
    var sum: f64 = 0;
    var zero: usize = 0;
    for (registers) |rank| {
        sum += std.math.pow(f64, 2.0, -@as(f64, @floatFromInt(rank)));
        if (rank == 0) zero += 1;
    }
    const alpha: f64 = switch (registers.len) {
        16 => 0.673,
        32 => 0.697,
        64 => 0.709,
        else => 0.7213 / (1.0 + 1.079 / m),
    };
    var est = alpha * m * m / sum;
    if (est <= 2.5 * m and zero > 0) {
        est = m * @log(m / @as(f64, @floatFromInt(zero)));
    }
    return est;
}

pub fn estimateRegisters(registers: []const u8) u64 {
    if (registers.len == 0) return 0;
    const est = estimateFloat(registers);
    if (!std.math.isFinite(est) or est < 0) return 0;
    if (est >= 18446744073709551616.0) return std.math.maxInt(u64);
    return @intFromFloat(@round(est));
}

pub fn estimateRegistersChecked(registers: []const u8) error{NumericOverflow}!u64 {
    if (registers.len == 0) return 0;
    const est = estimateFloat(registers);
    if (!std.math.isFinite(est) or est < 0 or est >= 18446744073709551616.0) return error.NumericOverflow;
    return @intFromFloat(@round(est));
}
