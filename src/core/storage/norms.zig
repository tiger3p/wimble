const io = @import("io.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

const Error = io.Error;
const writeHeader = io.writeHeader;
const verifyHeader = io.verifyHeader;
const putU32 = io.putU32;
const getU32 = io.getU32;
pub const magic_fieldnorm: u32 = 0x57464e4d;

pub fn imageBytes(num_cols: usize, num_docs: u32) Error!usize {
    const column_bytes = std.math.add(usize, 4, num_docs) catch return error.CorruptFile;
    const columns_bytes = std.math.mul(usize, num_cols, column_bytes) catch return error.CorruptFile;
    return std.math.add(usize, 6 + 4, columns_bytes) catch return error.CorruptFile;
}

// Field length quantization shared with Tantivy's BM25 contract. The first 24
// ids are literal; the remaining ids add an exponent-coded value to 24. This
// keeps 0...40 exact while retaining a one-byte stored norm.
const identity_part: u8 = 24;

pub fn quantizeLen(n: u32) u8 {
    var low: u16 = 0;
    var high: u16 = 256;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (dequantizeLen(@intCast(middle)) <= n)
            low = middle + 1
        else
            high = middle;
    }
    return @intCast(low - 1);
}

pub fn dequantizeLen(b: u8) u32 {
    if (b < identity_part) return b;
    const compact = b - identity_part;
    const bits: u32 = compact & 7;
    const shift = compact >> 3;
    const decoded = if (shift == 0) bits else (bits | 8) << @intCast(shift - 1);
    return identity_part + decoded;
}

/// .fieldnorm 파일: [header][num_cols u32] 컬럼당 [num_docs u32][u8 × num_docs]
/// 컬럼 순서 = schema의 norm 컬럼 순 (indexed text 필드 오름차순).
pub fn writeFieldNorms(
    list: *std.ArrayList(u8),
    gpa: Allocator,
    columns: []const []const u8,
) Error!void {
    try writeHeader(list, gpa, magic_fieldnorm);
    try putU32(list, gpa, @intCast(columns.len));
    for (columns) |col| {
        try putU32(list, gpa, @intCast(col.len));
        try list.appendSlice(gpa, col);
    }
}

/// 컬럼별 바이트 슬라이스(이미지 내부 참조)를 columns_out에 채운다.
pub fn parseFieldNorms(gpa: Allocator, image: []const u8, columns_out: *std.ArrayList([]const u8)) Error!void {
    var off = try verifyHeader(image, magic_fieldnorm);
    if (off > image.len or image.len - off < 4) return error.CorruptFile;
    const num_cols = getU32(image, off);
    off += 4;
    var i: u32 = 0;
    while (i < num_cols) : (i += 1) {
        if (off + 4 > image.len) return error.CorruptFile;
        const n = getU32(image, off);
        off += 4;
        if (off + n > image.len) return error.CorruptFile;
        try columns_out.append(gpa, image[off .. off + n]);
        off += n;
    }
    if (off != image.len) return error.CorruptFile;
}

test "fieldnorm quantization roundtrip quality" {
    // Common short fields retain their exact length.
    for (0..41) |n| {
        try std.testing.expectEqual(@as(u32, @intCast(n)), dequantizeLen(quantizeLen(@intCast(n))));
    }
    try std.testing.expectEqual(@as(u8, 40), quantizeLen(41));
    try std.testing.expectEqual(@as(u8, 41), quantizeLen(42));
    try std.testing.expectEqual(@as(u32, 44), dequantizeLen(42));

    // Larger values remain monotonic and round down by less than one eighth.
    var prev_dec: u32 = 40;
    for (41..70000) |n| {
        const dec = dequantizeLen(quantizeLen(@intCast(n)));
        try std.testing.expect(dec >= prev_dec);
        try std.testing.expect(dec <= n);
        const rel_err = @as(f64, @floatFromInt(n - dec)) / @as(f64, @floatFromInt(n));
        try std.testing.expect(rel_err < 0.13);
        prev_dec = dec;
    }
    try std.testing.expectEqual(@as(u32, 2_013_265_944), dequantizeLen(255));
    try std.testing.expectEqual(@as(u8, 255), quantizeLen(0xFFFF_FFFF));
}

test "fieldnorm file roundtrip" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const col0 = [_]u8{ 1, 2, 3, 240, 255 };
    const col1 = [_]u8{9};
    try writeFieldNorms(&out, gpa, &.{ &col0, &col1 });
    try std.testing.expectEqual(6 + 4 + 4 + col0.len + 4 + col1.len, out.items.len);
    var cols: std.ArrayList([]const u8) = .empty;
    defer cols.deinit(gpa);
    try parseFieldNorms(gpa, out.items, &cols);
    try std.testing.expectEqual(@as(usize, 2), cols.items.len);
    try std.testing.expectEqualSlices(u8, &col0, cols.items[0]);
    try std.testing.expectEqualSlices(u8, &col1, cols.items[1]);
}
