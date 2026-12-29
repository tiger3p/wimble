//! Pure-Zig HyperLogLog sketch over typed Scalar values for exact-bounded
//! local cardinality and lossless distributed register-union merging.
const std = @import("std");
const hll = @import("../../hll.zig");
const values = @import("../../values/local.zig");
const execution = @import("../../runtime/execution.zig");
const A = std.mem.Allocator;
const Scalar = values.Scalar;

pub const min_precision = hll.min_precision;
pub const max_precision = hll.max_precision;
pub const default_precision = hll.default_precision;
pub const registerCount = hll.registerCount;
pub const maxRank = hll.maxRank;
pub const validateRegisters = hll.validateRegisters;
pub const mergeRegisters = hll.mergeRegisters;
pub const estimateRegisters = hll.estimateRegisters;

/// Canonical 64-bit hash of a typed Scalar. Normalizes `-0.0` to `+0.0` and
/// serializes numeric values in explicit little-endian bytes so sketches from
/// any shard or host merge identically.
pub fn hashScalar(value: Scalar) u64 {
    var h = std.hash.Wyhash.init(@backingInt(std.meta.activeTag(value)));
    switch (value) {
        .bytes => |s| h.update(s),
        .unsigned => |n| {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, n, .little);
            h.update(&buf);
        },
        .signed => |n| {
            var buf: [16]u8 = undefined;
            std.mem.writeInt(i128, &buf, n, .little);
            h.update(&buf);
        },
        .real => |n| {
            const normalized: f128 = if (n == 0) 0 else n;
            const bits: u128 = @bitCast(normalized);
            var buf: [16]u8 = undefined;
            std.mem.writeInt(u128, &buf, bits, .little);
            h.update(&buf);
        },
        .boolean => |n| h.update(&.{@intFromBool(n)}),
    }
    return h.final();
}

pub const State = struct {
    precision: u8 = default_precision,
    registers: []u8 = &.{},

    pub fn deinit(self: *State, a: A) void {
        if (self.registers.len != 0) a.free(self.registers);
        self.registers = &.{};
    }

    pub fn add(self: *State, a: A, value: Scalar) !void {
        if (self.registers.len == 0) {
            const size = try registerCount(self.precision);
            try execution.charge(size);
            self.registers = try a.alloc(u8, size);
            @memset(self.registers, 0);
        }
        hll.addHash(self.registers, self.precision, hashScalar(value));
    }

    pub fn merge(self: *State, a: A, other: []const u8) !void {
        try validateRegisters(self.precision, other);
        if (other.len == 0) return;
        try execution.charge(other.len);
        if (self.registers.len == 0) {
            self.registers = try a.dupe(u8, other);
            return;
        }
        try mergeRegisters(self.registers, other);
    }

    pub fn estimate(self: *const State) u64 {
        return estimateRegisters(self.registers);
    }

    pub fn cloneRegisters(self: *const State, a: A) ![]const u8 {
        if (self.registers.len == 0) return &.{};
        try execution.charge(self.registers.len);
        return try a.dupe(u8, self.registers);
    }
};

test "hll++ scalar hashing, accuracy, duplicates, and distributed register union" {
    const a = std.testing.allocator;
    var whole = State{ .precision = 12 };
    defer whole.deinit(a);
    var left = State{ .precision = 12 };
    defer left.deinit(a);
    var right = State{ .precision = 12 };
    defer right.deinit(a);

    try std.testing.expectEqual(@as(u64, 0), whole.estimate());

    var buf: [32]u8 = undefined;
    for (0..10_000) |i| {
        const s = try std.fmt.bufPrint(&buf, "item-{d}", .{i});
        const scalar: Scalar = .{ .bytes = s };
        try whole.add(a, scalar);
        try whole.add(a, scalar);
        if (i % 2 == 0) {
            try left.add(a, scalar);
        } else {
            try right.add(a, scalar);
        }
    }
    try left.merge(a, right.registers);
    try std.testing.expectEqualSlices(u8, whole.registers, left.registers);
    const est = whole.estimate();
    try std.testing.expect(est > 9400 and est < 10600);

    // -0.0 and +0.0 hash identically
    try std.testing.expectEqual(hashScalar(.{ .real = -0.0 }), hashScalar(.{ .real = 0.0 }));

    // Invalid register payloads are rejected
    try std.testing.expectError(error.InvalidQuery, validateRegisters(12, &.{ 1, 2, 3 }));
    const bad = try a.alloc(u8, 16);
    defer a.free(bad);
    @memset(bad, 0);
    bad[0] = maxRank(4) + 1;
    try std.testing.expectError(error.InvalidQuery, validateRegisters(4, bad));
}
