//! 1-bit sign-quantized navigation codec. Originals remain authoritative.
const std = @import("std");
const builtin = @import("builtin");
const vectors = @import("column.zig");
const A = std.mem.Allocator;

pub fn rowBytes(dimensions: u16) usize {
    return ((@as(usize, dimensions) + 127) / 128) * 16;
}

pub fn appendRow(out: *std.ArrayList(u8), a: A, datatype: vectors.Datatype, dimensions: u16, row: anytype) !void {
    const start = out.items.len;
    try out.appendNTimes(a, 0, rowBytes(dimensions));
    for (0..dimensions) |dimension| {
        const stored = try vectors.storedValue(datatype, row.component(dimension));
        if (stored > 0) out.items[start + dimension / 8] |= @as(u8, 1) << @as(u3, @intCast(dimension % 8));
    }
}

/// Pack a validated little-endian original row buffer into zero-padded 128-bit sign blocks.
pub fn encodeStoredBytes(dst: []u8, datatype: vectors.Datatype, src_row: []const u8) void {
    @memset(dst, 0);
    switch (datatype) {
        .float32 => {
            const words = std.mem.bytesAsSlice(u32, src_row);
            for (words, 0..) |raw_word, dimension| {
                const val: f32 = @bitCast(if (builtin.cpu.arch.endian() == .big) @byteSwap(raw_word) else raw_word);
                if (val > 0) dst[dimension / 8] |= @as(u8, 1) << @as(u3, @intCast(dimension % 8));
            }
        },
        .float16 => {
            const words = std.mem.bytesAsSlice(u16, src_row);
            for (words, 0..) |raw_word, dimension| {
                const val: f16 = @bitCast(if (builtin.cpu.arch.endian() == .big) @byteSwap(raw_word) else raw_word);
                if (val > 0) dst[dimension / 8] |= @as(u8, 1) << @as(u3, @intCast(dimension % 8));
            }
        },
        .uint8 => {
            for (src_row, 0..) |val, dimension| {
                if (val > 0) dst[dimension / 8] |= @as(u8, 1) << @as(u3, @intCast(dimension % 8));
            }
        },
    }
}

pub fn prepareQuery(a: A, dimensions: u16, datatype: vectors.Datatype, query: []const f32) ![]u8 {
    const bytes = try a.alloc(u8, rowBytes(dimensions));
    errdefer a.free(bytes);
    @memset(bytes, 0);
    for (query, 0..) |value, dimension| if (try vectors.storedValue(datatype, value) > 0) {
        bytes[dimension / 8] |= @as(u8, 1) << @as(u3, @intCast(dimension % 8));
    };
    return bytes;
}

pub fn validateRow(row: []const u8, dimensions: u16) !void {
    if (row.len != rowBytes(dimensions)) return error.CorruptFile;
    const used = (@as(usize, dimensions) + 7) / 8;
    if (dimensions % 8 != 0 and row[used - 1] >> @as(u3, @intCast(dimensions % 8)) != 0) return error.CorruptFile;
    for (row[used..]) |byte| if (byte != 0) return error.CorruptFile;
}

pub fn similarity(dimensions: u16, row: []const u8, packed_query: []const u8) i16 {
    std.debug.assert(row.len == rowBytes(dimensions) and packed_query.len == row.len);
    // Reader validation and query packing both guarantee zero padding through
    // the 128-bit boundary, so every block can use the same vector kernel.
    var mismatches: u32 = 0;
    var offset: usize = 0;
    while (offset < row.len) : (offset += 16) {
        const left: @Vector(16, u8) = row[offset..][0..16].*;
        const right: @Vector(16, u8) = packed_query[offset..][0..16].*;
        const counts: @Vector(16, u16) = @intCast(@popCount(left ^ right));
        mismatches += @reduce(.Add, counts);
    }
    return @as(i16, @intCast(dimensions)) - 2 * @as(i16, @intCast(mismatches));
}

pub fn score(dimensions: u16, row: []const u8, packed_query: []const u8) f64 {
    return @floatFromInt(similarity(dimensions, row, packed_query));
}

test "binary quantization packs sign bits validates zero padding and scores Hamming similarity" {
    const a = std.testing.allocator;
    const Row = struct {
        values: []const f32,
        pub fn component(self: @This(), i: usize) f32 {
            return self.values[i];
        }
    };
    const values = [_]f32{ 1, -2, 3, 0, -0.5, 4, 5, -1, 2 };
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(a);
    try appendRow(&encoded, a, .float32, 9, Row{ .values = &values });
    try std.testing.expectEqual(@as(usize, 16), encoded.items.len);
    try validateRow(encoded.items, 9);

    const query = try prepareQuery(a, 9, .float32, &values);
    defer a.free(query);
    try std.testing.expectEqual(@as(i16, 9), similarity(9, encoded.items, query));

    encoded.items[1] |= 0x02;
    try std.testing.expectError(error.CorruptFile, validateRow(encoded.items, 9));
    encoded.items[1] &= ~@as(u8, 0x02);
    encoded.items[15] = 1;
    try std.testing.expectError(error.CorruptFile, validateRow(encoded.items, 9));
}
