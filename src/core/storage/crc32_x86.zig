//! IEEE CRC folding adapted from crc32fast 1.5.2's 128-bit PCLMUL path.
//! Copyright (c) 2018 Sam Rijs, Alex Crichton and contributors.
//! MIT license: licenses/crc32fast-MIT.txt.
//! No overread or partial-vector load: the caller handles the final <16 bytes.
const std = @import("std");
const V = @Vector(2, u64);

inline fn multiply(a: V, b: V, comptime selector: u8) V {
    return asm (std.fmt.comptimePrint("vpclmulqdq ${d}, %[b], %[a], %[out]", .{selector})
        : [out] "=x" (-> V),
        : [a] "x" (a),
          [b] "x" (b),
    );
}

inline fn load(bytes: *const [16]u8) V {
    return @bitCast(bytes.*);
}

inline fn fold(a: V, b: V, keys: V) V {
    return b ^ multiply(a, keys, 0x00) ^ multiply(a, keys, 0x11);
}

/// Return the unfinalized CRC state after all complete 16-byte blocks.
/// Requires x86_64 with AVX and PCLMUL and at least 128 input bytes.
pub fn update(state: u32, bytes: []const u8) u32 {
    std.debug.assert(bytes.len >= 128 and bytes.len % 16 == 0);
    const stride_keys: V = .{ 0x154442bd4, 0x1c6e41596 };
    const block_keys: V = .{ 0x1751997d0, 0x0ccaa009e };
    var a = load(bytes[0..16]) ^ V{ state, 0 };
    var b = load(bytes[16..32]);
    var c = load(bytes[32..48]);
    var d = load(bytes[48..64]);
    var at: usize = 64;
    while (bytes.len - at >= 64) : (at += 64) {
        a = fold(a, load(bytes[at..][0..16]), stride_keys);
        b = fold(b, load(bytes[at + 16 ..][0..16]), stride_keys);
        c = fold(c, load(bytes[at + 32 ..][0..16]), stride_keys);
        d = fold(d, load(bytes[at + 48 ..][0..16]), stride_keys);
    }
    var x = fold(fold(fold(a, b, block_keys), c, block_keys), d, block_keys);
    while (at < bytes.len) : (at += 16) x = fold(x, load(bytes[at..][0..16]), block_keys);

    // Fold 128->64 bits, then Barrett-reduce the reflected polynomial.
    x = multiply(x, block_keys, 0x10) ^ @as(V, @bitCast(@as(u128, @bitCast(x)) >> 64));
    const low32: V = .{ 0xffffffff, 0 };
    x = multiply(x & low32, V{ 0x163cd6124, 0 }, 0x00) ^ @as(V, @bitCast(@as(u128, @bitCast(x)) >> 32));
    const polynomial_and_reciprocal: V = .{ 0x1db710641, 0x1f7011641 };
    const quotient = multiply(x & low32, polynomial_and_reciprocal, 0x10);
    const remainder = x ^ multiply(quotient & low32, polynomial_and_reciprocal, 0x00);
    return @truncate(@as(u128, @bitCast(remainder)) >> 32);
}
