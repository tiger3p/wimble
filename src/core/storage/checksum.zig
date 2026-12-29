//! IEEE CRC-32 (reflected polynomial 0xedb88320), identical file format and
//! streaming semantics to std.hash.crc.@"CRC-32/ISO-HDLC". Portable slicing-by-eight and
//! target-feature-gated x86 PCLMUL or ARMv8 CRC paths keep validation coverage unchanged.
const crc32_aarch64_mod = @import("crc32_aarch64.zig");
const crc32_x86_mod = @import("crc32_x86.zig");

const std = @import("std");
const builtin = @import("builtin");
const accelerated_x86 = builtin.cpu.arch == .x86_64 and builtin.zig_backend != .stage2_c and
    builtin.cpu.has(.x86, .pclmul) and builtin.cpu.has(.x86, .avx);
const accelerated_aarch64 = builtin.cpu.arch == .aarch64 and builtin.zig_backend != .stage2_c and
    builtin.cpu.has(.aarch64, .crc);

const tables = blk: {
    @setEvalBranchQuota(20000);
    var result: [8][256]u32 = undefined;
    for (&result[0], 0..) |*entry, byte| {
        var crc: u32 = @intCast(byte);
        for (0..8) |_| crc = (crc >> 1) ^ ((crc & 1) * 0xedb88320);
        entry.* = crc;
    }
    for (1..8) |slice| for (&result[slice], 0..) |*entry, byte| {
        const previous = result[slice - 1][byte];
        entry.* = result[0][@as(u8, @truncate(previous))] ^ (previous >> 8);
    };
    break :blk result;
};

pub const Crc32 = struct {
    value: u32 = 0xffffffff,

    pub fn init() Crc32 {
        return .{};
    }

    pub fn update(self: *Crc32, bytes: []const u8) void {
        if (comptime accelerated_x86) {
            if (bytes.len >= 128) {
                const whole = bytes.len - bytes.len % 16;
                self.value = crc32_x86_mod.update(self.value, bytes[0..whole]);
                self.updatePortable(bytes[whole..]);
                return;
            }
        }
        if (comptime accelerated_aarch64) {
            self.value = crc32_aarch64_mod.update(self.value, bytes);
            return;
        }
        self.updatePortable(bytes);
    }

    fn updatePortable(self: *Crc32, bytes: []const u8) void {
        var crc = self.value;
        var at: usize = 0;
        while (bytes.len - at >= 8) : (at += 8) {
            const first = std.mem.readInt(u32, bytes[at..][0..4], .little) ^ crc;
            crc = tables[7][@as(u8, @truncate(first))] ^
                tables[6][@as(u8, @truncate(first >> 8))] ^
                tables[5][@as(u8, @truncate(first >> 16))] ^
                tables[4][@as(u8, @truncate(first >> 24))] ^
                tables[3][bytes[at + 4]] ^ tables[2][bytes[at + 5]] ^
                tables[1][bytes[at + 6]] ^ tables[0][bytes[at + 7]];
        }
        while (at < bytes.len) : (at += 1)
            crc = tables[0][@as(u8, @truncate(crc ^ bytes[at]))] ^ (crc >> 8);
        self.value = crc;
    }

    pub fn final(self: Crc32) u32 {
        return self.value ^ 0xffffffff;
    }

    pub fn hash(bytes: []const u8) u32 {
        var state = Crc32.init();
        state.update(bytes);
        return state.final();
    }

    /// Continue from a finalized prefix checksum without rereading the prefix.
    pub fn extend(prefix: u32, suffix: []const u8) u32 {
        var state = Crc32{ .value = ~prefix };
        state.update(suffix);
        return state.final();
    }
};

pub const Receipt = struct {
    size: u64,
    crc32: u32,
};

test "bulk CRC preserves IEEE vectors unaligned tails and streaming boundaries" {
    try std.testing.expectEqual(@as(u32, 0), Crc32.hash(""));
    try std.testing.expectEqual(@as(u32, 0xcbf43926), Crc32.hash("123456789"));
    var data: [50 * 1024 + 16]u8 = undefined;
    var random = std.Random.DefaultPrng.init(0x81e927ab);
    random.random().bytes(&data);
    for (0..16) |offset| {
        for (0..258) |len| {
            const bytes = data[offset..][0..len];
            try std.testing.expectEqual(std.hash.crc.@"CRC-32/ISO-HDLC".hash(bytes), Crc32.hash(bytes));
            var portable = Crc32.init();
            portable.updatePortable(bytes);
            try std.testing.expectEqual(std.hash.crc.@"CRC-32/ISO-HDLC".hash(bytes), portable.final());
        }
        const bytes = data[offset..][0..4096];
        const expected = std.hash.crc.@"CRC-32/ISO-HDLC".hash(bytes);
        for ([_]usize{ 1, 3, 7, 8, 15, 16, 31, 127, 1024, 4096 }) |chunk| {
            var state = Crc32.init();
            var at: usize = 0;
            while (at < bytes.len) {
                const end = @min(at + chunk, bytes.len);
                state.update(bytes[at..end]);
                state.update("");
                at = end;
            }
            try std.testing.expectEqual(expected, state.final());
        }
    }
    const large = data[3..][0 .. 49 * 1024 + 1];
    const large_expected = std.hash.crc.@"CRC-32/ISO-HDLC".hash(large);
    try std.testing.expectEqual(large_expected, Crc32.hash(large));
    for ([_]usize{ 24 * 1024 - 1, 24 * 1024, 24 * 1024 + 1, 32 * 1024 }) |chunk| {
        var state = Crc32.init();
        var at: usize = 0;
        while (at < large.len) {
            const end = @min(at + chunk, large.len);
            state.update(large[at..end]);
            at = end;
        }
        try std.testing.expectEqual(large_expected, state.final());
    }
    try std.testing.expectEqual(Crc32.hash(large), Crc32.extend(Crc32.hash(large[0..40000]), large[40000..]));
}
