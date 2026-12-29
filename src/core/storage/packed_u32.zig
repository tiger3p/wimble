//! Current 128-value, four-lane vertical bitpacking contract.
//! Each 16-byte word holds one little-endian u32 from each independent lane.
//! Input/output buffers are disjoint. Incomplete blocks use the shared varint
//! tail codec at the posting/position framing layer, never another packed layout.
const gaps = @import("gap_decode.zig");

const std = @import("std");

pub const Error = error{CorruptFile};
pub const block_len: usize = 128;
const V = @Vector(4, u32);
const Mode = enum { values, frequencies, validate_frequencies, documents };

pub fn encodedLen(width: u8) Error!usize {
    if (width > 32) return error.CorruptFile;
    return @as(usize, width) * 16;
}

/// Every bit pattern in an exact packed frame is a valid value block.
/// The caller supplies the complete fixed-width frame, not an unchecked span.
pub fn decodeValues(comptime width: u6, bytes: *const [@as(usize, width) * 16]u8, out: *[block_len]u32) void {
    comptime std.debug.assert(width <= 32);
    decodeBlock(width, bytes, out, null, 0, .values) catch unreachable;
}
pub fn decodeDocuments(width: u8, bytes: []const u8, out: []u32, base: ?u32) Error!void {
    return dispatch(width, bytes, out, base, 0, .documents);
}
pub fn decodeFrequencies(width: u8, bytes: []const u8, out: []u32, maximum: u32) Error!void {
    return dispatch(width, bytes, out, null, maximum, .frequencies);
}
pub fn validateFrequencies(width: u8, bytes: []const u8, maximum: u32) Error!void {
    return dispatch(width, bytes, &.{}, null, maximum, .validate_frequencies);
}
fn dispatch(width: u8, bytes: []const u8, out: []u32, base: ?u32, maximum: u32, comptime mode: Mode) Error!void {
    if (bytes.len != try encodedLen(width)) return error.CorruptFile;
    if (mode != .validate_frequencies and out.len != block_len) return error.CorruptFile;
    const destination: ?*[block_len]u32 = if (mode == .validate_frequencies) null else out[0..block_len];
    return decodeWidth(width, bytes.ptr, destination, base, maximum, mode);
}
fn decodeWidth(width: u8, bytes: [*]const u8, out: ?*[block_len]u32, base: ?u32, maximum: u32, comptime mode: Mode) Error!void {
    switch (width) {
        inline 0...32 => |bits| try decodeBlock(bits, @ptrCast(bytes), out, base, maximum, mode),
        else => unreachable,
    }
}

inline fn loadWord(bytes: *const [16]u8) V {
    // The framing owner supplies exactly one complete word. Packed payloads
    // need no alignment: load the four lanes together instead of materializing
    // a byte array and reconstructing a vector from its individual bytes.
    const lanes: *align(1) const V = @ptrCast(bytes);
    const value = lanes.*;
    return if (@import("builtin").cpu.arch.endian() == .little) value else @byteSwap(value);
}
inline fn storeWord(bytes: *[16]u8, value: V) void {
    bytes.* = @bitCast(if (@import("builtin").cpu.arch.endian() == .little) value else @byteSwap(value));
}

fn decodeBlock(comptime width: u32, noalias bytes: *const [width * 16]u8, out: ?*[block_len]u32, base: ?u32, maximum: u32, comptime mode: Mode) Error!void {
    const mask: u32 = @intCast((@as(u64, 1) << width) - 1);
    if (mode == .validate_frequencies and width >= 1 and width <= 8) {
        // At least four fields start in each packed word. Keep the existing
        // extraction kernel for wider fields and for consumers needing values.
        if (maximum >= mask) return validateFrequencyWords(width, bytes, maximum, .none);
        if (maximum < (@as(u32, 1) << (width - 1)))
            return validateFrequencyWords(width, bytes, maximum, .low);
        return validateFrequencyWords(width, bytes, maximum, .high);
    }
    const destination = if (mode == .validate_frequencies) undefined else out.?;
    var previous = base;
    var invalid: @Vector(4, bool) = @splat(false);
    var low: V = @splat(std.math.maxInt(u32));
    var high: V = @splat(0);
    inline for (0..32) |group| {
        var values: V = @splat(0);
        if (width != 0) {
            const bit = group * width;
            const word = bit / 32;
            const shift = bit % 32;
            values = loadWord(bytes[word * 16 ..][0..16]) >> @as(@Vector(4, u5), @splat(@intCast(shift)));
            if (shift + width > 32)
                values |= loadWord(bytes[(word + 1) * 16 ..][0..16]) << @as(@Vector(4, u5), @splat(@intCast(32 - shift)));
            values &= @as(V, @splat(mask));
        }
        if (mode == .frequencies or mode == .validate_frequencies) {
            low = @min(low, values);
            high = @max(high, values);
        }
        if (mode == .documents) {
            values = gaps.restoreLanes(4, values, previous, &invalid);
            previous = values[3];
        }
        if (mode != .validate_frequencies) destination[group * 4 ..][0..4].* = values;
    }
    if (mode == .documents) {
        if (width <= 25) {
            // 128 positive increments sum to at most 128 * 2^width <= 2^32.
            // With a base there is at most one wrap, exactly when final <= base.
            // Without a base the first +1 is omitted, so the total fits u32.
            if (base) |start| if (previous.? <= start) return error.CorruptFile;
        } else if (@reduce(.Or, invalid)) return error.CorruptFile;
    }
    // Validate while decoding, then check the block once. No second scalar
    // pass and no externally observable values before successful return.
    if (mode == .frequencies or mode == .validate_frequencies)
        if (@reduce(.Min, low) == 0 or @reduce(.Max, high) > maximum) return error.CorruptFile;
}

const FrequencyBound = enum { none, low, high };

inline fn validateFrequencyWords(comptime width: u32, bytes: *const [width * 16]u8, maximum: u32, comptime bound: FrequencyBound) Error!void {
    const W = @Vector(4, u64);
    const half = @as(u32, 1) << (width - 1);
    const threshold: u64 = @as(u64, maximum & (half - 1)) + 1;
    var invalid: W = @splat(0);
    inline for (0..width) |word| {
        const starts: u64 = comptime blk: {
            var bits: u64 = 0;
            for (0..32) |field| {
                const bit = field * width;
                if (bit / 32 == word) bits |= @as(u64, 1) << @intCast(bit % 32);
            }
            break :blk bits;
        };
        const highs: W = @splat(starts << (width - 1));
        // Widen each independent lane before joining its following word;
        // adjacent u32 lanes are not adjacent words of the same bit stream.
        var x: W = @intCast(loadWord(bytes[word * 16 ..][0..16]));
        if (word + 1 < width)
            x |= @as(W, @intCast(loadWord(bytes[(word + 1) * 16 ..][0..16]))) << @as(@Vector(4, u6), @splat(32));
        // Borrow propagation can mark a later field too, but the existence
        // of a zero is exact. No individual invalid-field index is exposed.
        invalid |= ((x -% @as(W, @splat(starts))) & ~x & highs);
        if (bound != .none) {
            // Disjoint width-bit fields make this product fit u64 exactly.
            // Modular subtraction expresses the packed bit predicate.
            const y = ((x | highs) -% @as(W, @splat(starts * threshold))) & highs;
            invalid |= if (bound == .low) (x & highs) | y else (x & highs) & y;
        }
    }
    if (@reduce(.Or, invalid) != 0) return error.CorruptFile;
}

pub fn encode(width: u6, values: []const u32, out: []u8) void {
    std.debug.assert(width <= 32 and values.len == block_len);
    std.debug.assert(out.len == @as(usize, width) * 16);
    @memset(out, 0);
    switch (width) {
        inline 1...32 => |bits| encodeBlock(bits, values[0..block_len], out[0 .. @as(usize, bits) * 16]),
        0 => for (values) |value| std.debug.assert(value == 0),
        else => unreachable,
    }
}
fn encodeBlock(comptime width: u32, noalias values: *const [block_len]u32, out: *[width * 16]u8) void {
    const mask: u32 = @intCast((@as(u64, 1) << width) - 1);
    inline for (0..32) |group| {
        const value: V = values[group * 4 ..][0..4].*;
        std.debug.assert(@reduce(.Max, value) <= mask);
        const bit = group * width;
        const word = bit / 32;
        const shift = bit % 32;
        const at = out[word * 16 ..][0..16];
        storeWord(at, loadWord(at) | (value << @as(@Vector(4, u5), @splat(@intCast(shift)))));
        if (shift + width > 32) {
            const next = out[(word + 1) * 16 ..][0..16];
            storeWord(next, loadWord(next) | (value >> @as(@Vector(4, u5), @splat(@intCast(32 - shift)))));
        }
    }
}

test "packed document block overflow agrees with independent wide sums at every width and base" {
    var encoded: [block_len * 4]u8 = undefined;
    var expected: [block_len]u32 = undefined;
    var decoded: [block_len]u32 = undefined;
    for (0..33) |width| {
        const mask: u32 = @intCast((@as(u64, 1) << @as(u6, @intCast(width))) - 1);
        for (0..5) |pattern| {
            for ([_]?u32{ null, 0, std.math.maxInt(u32) - 127, std.math.maxInt(u32), 17 }) |base| {
                @memset(&encoded, 0);
                var total: u64 = base orelse 0;
                var overflow = false;
                for (&expected, 0..) |*want, i| {
                    const value: u32 = switch (pattern) {
                        0 => 0,
                        1 => mask,
                        // Wide kernels must retain lane checks: these totals
                        // wrap once/twice yet can finish strictly above base.
                        2 => if (width >= 26) @as(u32, 1) << 25 else mask >> 1,
                        3 => if (width >= 27) @as(u32, 1) << 26 else mask >> 1,
                        else => (@as(u32, @intCast(i)) *% 2654435761 ^ 0xa53c19e7) & mask,
                    };
                    total += value;
                    if (i != 0 or base != null) total += 1;
                    overflow = overflow or total > std.math.maxInt(u32);
                    want.* = @truncate(total);
                    // Construct the format bit by bit, independent of encode.
                    for (0..width) |bit| if ((value >> @as(u5, @intCast(bit))) & 1 != 0) {
                        const at = (i / 4) * width + bit;
                        const byte = ((at / 32) * 4 + i % 4) * 4 + (at % 32) / 8;
                        encoded[byte] |= @as(u8, 1) << @as(u3, @intCast(at % 8));
                    };
                }
                const bytes = encoded[0 .. width * 16];
                if (overflow) {
                    try std.testing.expectError(error.CorruptFile, decodeDocuments(@intCast(width), bytes, &decoded, base));
                } else {
                    try decodeDocuments(@intCast(width), bytes, &decoded, base);
                    try std.testing.expectEqualSlices(u32, &expected, &decoded);
                }
            }
        }
    }
}

test "packed frequency predicates match independent fields across words lanes bounds and unaligned input" {
    var storage: [block_len * 4 + 16]u8 = undefined;
    var values: [block_len]u32 = undefined;
    var decoded: [block_len]u32 = undefined;
    for (0..33) |width| {
        const mask: u32 = @intCast((@as(u64, 1) << @as(u6, @intCast(width))) - 1);
        const half = if (width == 0) 0 else (@as(u32, 1) << @as(u5, @intCast(width - 1)));
        for ([_]u32{ 0, 1, half -| 1, half, mask -| 1, mask, std.math.maxInt(u32) }) |maximum| {
            // Every row can independently be zero, at the upper boundary, or
            // just above it. All other lanes contain a valid nonzero value.
            for (0..block_len) |changed| {
                for ([_]u32{ 0, @min(mask, maximum), @min(mask, maximum +| 1) }) |value| {
                    const ceiling = @min(mask, maximum);
                    for (&values, 0..) |*v, i| v.* = if (ceiling == 0) 0 else switch (changed % 3) {
                        0 => ceiling,
                        1 => 1,
                        else => 1 + ((@as(u32, @intCast(i)) *% 2654435761 ^ @as(u32, @intCast(changed))) % ceiling),
                    };
                    values[changed] = value;
                    const offset = changed % 16;
                    const bytes = storage[offset..][0 .. width * 16];
                    @memset(bytes, 0);
                    var valid = true;
                    for (values, 0..) |v, i| {
                        valid = valid and v != 0 and v <= maximum;
                        // Build little-endian vertical words bit by bit,
                        // independently of the production packer/predicates.
                        for (0..width) |bit| if ((v >> @as(u5, @intCast(bit))) & 1 != 0) {
                            const at = (i / 4) * width + bit;
                            const byte = ((at / 32) * 4 + i % 4) * 4 + (at % 32) / 8;
                            bytes[byte] |= @as(u8, 1) << @as(u3, @intCast(at % 8));
                        };
                    }
                    if (valid) {
                        try validateFrequencies(@intCast(width), bytes, maximum);
                        try decodeFrequencies(@intCast(width), bytes, &decoded, maximum);
                        try std.testing.expectEqualSlices(u32, &values, &decoded);
                    } else {
                        try std.testing.expectError(error.CorruptFile, validateFrequencies(@intCast(width), bytes, maximum));
                        try std.testing.expectError(error.CorruptFile, decodeFrequencies(@intCast(width), bytes, &decoded, maximum));
                    }
                }
            }
        }
    }
    try std.testing.expectError(error.CorruptFile, validateFrequencies(33, &.{}, 1));
    try std.testing.expectError(error.CorruptFile, validateFrequencies(3, storage[0..47], 7));
    try std.testing.expectError(error.CorruptFile, validateFrequencies(3, storage[0..49], 7));
}
