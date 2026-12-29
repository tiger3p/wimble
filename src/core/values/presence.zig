//! Field presence is separate from the value: missing is not zero or empty.
const formats = @import("../storage/formats.zig");

const std = @import("std");

/// The caller guarantees that doc is inside the bitmap storage.
pub fn bit(bytes: []const u8, doc: u32) bool {
    return bytes[doc / 8] & (@as(u8, 1) << @as(u3, @intCast(doc % 8))) != 0;
}
pub fn maskBytes(docs: u32) usize {
    return (@as(usize, docs) + 7) / 8;
}
pub fn contains(bits: []const u8, doc: u32) bool {
    return doc / 8 < bits.len and bit(bits, doc);
}
/// Borrow an unaligned little-endian membership word. Missing tail bytes are
/// zero; callers still own document bounds, since the last byte may be padded.
pub fn word(comptime Word: type, bytes: []const u8, first: u32) Word {
    const width = @sizeOf(Word);
    const start: usize = first / 8;
    if (start >= bytes.len) return 0;
    const count = @min(width, bytes.len - start);
    var value: Word = 0;
    if (count == width) {
        value = std.mem.readInt(Word, bytes[start..][0..width], .little);
    } else {
        for (bytes[start..][0..count], 0..) |byte, i| value |= @as(Word, byte) << @intCast(i * 8);
    }
    const shift: u3 = @intCast(first % 8);
    value >>= shift;
    if (shift != 0 and bytes.len - start > width) value |= @as(Word, bytes[start + width]) << @intCast(@bitSizeOf(Word) - @as(usize, shift));
    return value;
}

/// Union a previously bounds-checked word into caller-owned bitmap storage.
/// This does not clear neighboring bits or allocate another representation.
pub fn mergeWord(comptime Word: type, bytes: []u8, first: u32, value: Word) void {
    const width = @sizeOf(Word);
    const start: usize = first / 8;
    const count = @min(width, bytes.len - start);
    const shift: u3 = @intCast(first % 8);
    const shifted = value << shift;
    if (count == width) {
        const old = std.mem.readInt(Word, bytes[start..][0..width], .little);
        std.mem.writeInt(Word, bytes[start..][0..width], old | shifted, .little);
    } else {
        for (bytes[start..][0..count], 0..) |*byte, i| byte.* |= @truncate(shifted >> @intCast(i * 8));
    }
    if (shift != 0 and bytes.len - start > width) bytes[start + width] |= @truncate(value >> @intCast(@bitSizeOf(Word) - @as(usize, shift)));
}
/// Membership in sorted decoded document IDs; no allocation or score policy.
pub fn containsSorted(ids: []const u32, doc: u32) bool {
    var low: usize = 0;
    var high = ids.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (ids[mid] < doc) low = mid + 1 else high = mid;
    }
    return low < ids.len and ids[low] == doc;
}

pub fn set(bits: []u8, doc: u32) void {
    bits[doc / 8] |= @as(u8, 1) << @as(u3, @intCast(doc % 8));
}
pub fn write(out: *std.ArrayList(u8), gpa: std.mem.Allocator, num_docs: u32, fields: []const std.ArrayList(u8)) !void {
    try formats.writeHeader(out, gpa, 0x57505253);
    try formats.putU32(out, gpa, num_docs);
    try formats.putU16(out, gpa, @intCast(fields.len));
    const stride = maskBytes(num_docs);
    for (fields) |col| {
        if (col.items.len != stride) return error.CorruptFile;
        try out.appendSlice(gpa, col.items);
    }
    try formats.putU32(out, gpa, std.hash.crc.@"CRC-32/ISO-HDLC".hash(out.items));
}
pub const Reader = struct {
    image: []const u8,
    num_docs: u32,
    fields: u16,
    stride: usize,
    pub fn init(image: []const u8, num_docs: u32, fields: u16) !Reader {
        _ = try formats.verifyHeader(image, 0x57505253);
        const stride = maskBytes(num_docs);
        if (image.len != 16 + stride * fields or formats.getU32(image, 6) != num_docs or formats.getU16(image, 10) != fields) return error.CorruptFile;
        if (std.hash.crc.@"CRC-32/ISO-HDLC".hash(image[0 .. image.len - 4]) != formats.getU32(image, image.len - 4)) return error.CorruptFile;
        return .{ .image = image, .num_docs = num_docs, .fields = fields, .stride = stride };
    }
    pub fn column(self: Reader, field: u16) []const u8 {
        return self.image[12 + @as(usize, field) * self.stride .. 12 + (@as(usize, field) + 1) * self.stride];
    }
};
