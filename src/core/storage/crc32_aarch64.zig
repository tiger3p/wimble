//! ARMv8 IEEE CRC-32 update. The caller selects this path only when the
//! target advertises the CRC extension.
//!
//! The three-stream layout follows crc32fast's AArch64 implementation. Each
//! call splits its complete word-aligned input once, so the hardware loop has
//! three independent dependency chains without repeatedly joining short
//! fixed-size chunks.
const minimum_lane_words = 64;

const x2n_table = [32]u32{
    0x00800000, 0x00008000, 0xedb88320, 0xb1e6b092,
    0xa06a2517, 0xed627dae, 0x88d14467, 0xd7bbfe6a,
    0xec447f11, 0x8e7ea170, 0x6427800e, 0x4d47bae0,
    0x09fe548f, 0x83852d0f, 0x30362f1a, 0x7b5a9cc3,
    0x31fec169, 0x9fec022a, 0x6c8dedc4, 0x15d6874d,
    0x5fde7a4e, 0xbad90e37, 0x2e4e5eef, 0x4eaba214,
    0xa8a472c0, 0x429a969e, 0x148d302a, 0xc40ba6d0,
    0xc4e22c3c, 0x40000000, 0x20000000, 0x08000000,
};

pub fn update(initial: u32, bytes: []const u8) u32 {
    var crc = initial;
    const lane_bytes = (bytes.len / 24) * 8;
    var consumed: usize = 0;
    if (lane_bytes >= minimum_lane_words * 8) {
        var lanes: [3]u32 = undefined;
        updateThree(crc, bytes.ptr, lane_bytes, &lanes);
        const first_two = combine(~lanes[0], ~lanes[1], lane_bytes);
        crc = ~combine(first_two, ~lanes[2], lane_bytes);
        consumed = lane_bytes * 3;
    }
    return updateSequential(crc, bytes[consumed..]);
}

/// Three independent dependency chains match the CRC instruction's latency
/// while retaining its one-instruction-per-cycle throughput. The short tail
/// stays on the simpler sequential loop below.
noinline fn updateThree(initial: u32, bytes: [*]const u8, lane_bytes: usize, result: *[3]u32) void {
    var c0 = initial;
    var c1: u32 = 0xffff_ffff;
    var c2: u32 = 0xffff_ffff;
    var p0 = bytes;
    var p1 = bytes + lane_bytes;
    var p2 = bytes + lane_bytes * 2;
    const end = p1;
    var v0: u64 = undefined;
    var v1: u64 = undefined;
    var v2: u64 = undefined;
    asm volatile (
        \\1:
        \\ldr %[v0], [%[p0]], #8
        \\ldr %[v1], [%[p1]], #8
        \\ldr %[v2], [%[p2]], #8
        \\crc32x %[c0:w], %[c0:w], %[v0]
        \\crc32x %[c1:w], %[c1:w], %[v1]
        \\crc32x %[c2:w], %[c2:w], %[v2]
        \\cmp %[p0], %[end]
        \\b.ne 1b
        : [c0] "=&r" (c0),
          [c1] "=&r" (c1),
          [c2] "=&r" (c2),
          [p0] "=&r" (p0),
          [p1] "=&r" (p1),
          [p2] "=&r" (p2),
          [v0] "=&r" (v0),
          [v1] "=&r" (v1),
          [v2] "=&r" (v2),
        : [_] "0" (c0),
          [_] "1" (c1),
          [_] "2" (c2),
          [_] "3" (p0),
          [_] "4" (p1),
          [_] "5" (p2),
          [end] "r" (end),
        : .{ .nzcv = true, .memory = true }
    );
    result.* = .{ c0, c1, c2 };
}

noinline fn updateSequential(initial: u32, bytes: []const u8) u32 {
    var crc = initial;
    var ptr = bytes.ptr;
    var len = bytes.len;
    var tmp: u64 = undefined;
    asm volatile (
        \\cmp %[len], #8
        \\b.lo 2f
        \\1:
        \\ldr %[tmp], [%[ptr]], #8
        \\crc32x %[crc:w], %[crc:w], %[tmp]
        \\sub %[len], %[len], #8
        \\cmp %[len], #8
        \\b.hs 1b
        \\2:
        \\cbz %[len], 4f
        \\3:
        \\ldrb %[tmp:w], [%[ptr]], #1
        \\crc32b %[crc:w], %[crc:w], %[tmp:w]
        \\subs %[len], %[len], #1
        \\b.ne 3b
        \\4:
        : [crc] "=&r" (crc),
          [ptr] "=&r" (ptr),
          [len] "=&r" (len),
          [tmp] "=&r" (tmp),
        : [_] "0" (crc),
          [_] "1" (ptr),
          [_] "2" (len),
        : .{ .nzcv = true, .memory = true }
    );
    return crc;
}

fn combine(first: u32, second: u32, second_len: u64) u32 {
    if (second_len == 0) return first;
    var shifted = first;
    var remaining = second_len;
    var power: usize = 0;
    while (remaining != 0) : ({
        remaining >>= 1;
        power += 1;
    }) {
        if (remaining & 1 != 0) shifted = multiply(x2n_table[power & 31], shifted);
    }
    return shifted ^ second;
}

fn multiply(a: u32, b: u32) u32 {
    var value = b;
    var result: u32 = 0;
    for (0..32) |bit| {
        const selected = @as(u32, 0) -% ((a >> @intCast(31 - bit)) & 1);
        result ^= value & selected;
        value = (value >> 1) ^ ((@as(u32, 0) -% (value & 1)) & 0xedb88320);
    }
    return result;
}
