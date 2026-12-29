//! Current posting value framing. The cursor owns buffers and block publication;
//! this codec only appends bytes or decodes into caller-provided storage.
const std = @import("std");
const varint = @import("varint.zig");
const storage_io = @import("io.zig");
const packed_u32 = @import("packed_u32.zig");

const Allocator = std.mem.Allocator;
const Error = storage_io.Error;
pub const block_len: usize = 128;

pub fn checkedDocumentGap(previous: u32, gap: u32) Error!u32 {
    const sum = @as(u64, previous) + gap + 1;
    if (sum > std.math.maxInt(u32)) return error.CorruptFile;
    return @intCast(sum);
}

/// A full vertical SIMD block has one width byte. Incomplete blocks use
/// canonical varints with marker 0xff; there is no older-format decoder.
pub fn pack(scratch: *std.ArrayList(u8), gpa: Allocator, values: []const u32) Error!void {
    if (values.len > block_len) return error.CorruptFile;
    if (values.len < block_len) {
        try scratch.append(gpa, 0xff);
        var value_bytes: [5]u8 = undefined;
        for (values) |value| try scratch.appendSlice(gpa, value_bytes[0..varint.writeU32(&value_bytes, value)]);
        return;
    }
    var maximum: u32 = 0;
    for (values) |value| maximum |= value;
    const width: u6 = @intCast(32 - @clz(maximum));
    try scratch.append(gpa, width);
    const start = scratch.items.len;
    try scratch.resize(gpa, start + @as(usize, width) * 16);
    packed_u32.encode(width, values, scratch.items[start..]);
}

/// Null means the first decoded gap is an absolute document ID. A preceding
/// block's final document changes every gap to previous + gap + 1.
pub fn readDocuments(image: []const u8, off: usize, n: usize, out: []u32, base: ?u32) Error!usize {
    return decode(.document_gaps, .materialize, image, off, n, out, base);
}

pub fn readFrequencies(image: []const u8, off: usize, n: usize, out: []u32, maximum: u32) Error!usize {
    return decode(.frequencies, .materialize, image, off, n, out, maximum);
}

/// Membership still validates the stored frequencies but owns no frequency
/// output. Validation never accesses the empty destination slice.
pub fn validateFrequencies(image: []const u8, off: usize, n: usize, maximum: u32) Error!usize {
    return decode(.frequencies, .validate_only, image, off, n, &.{}, maximum);
}

const Interpretation = enum { document_gaps, frequencies };
const Retention = enum { materialize, validate_only };

fn DecodeParameters(comptime interpretation: Interpretation) type {
    return switch (interpretation) {
        .document_gaps => ?u32,
        .frequencies => u32,
    };
}

// One framing and arithmetic core. Entry points fix the interpretation and
// destination demand at compile time; raw input still passes every check.
fn decode(comptime interpretation: Interpretation, comptime retention: Retention, image: []const u8, off: usize, n: usize, out: []u32, parameters: DecodeParameters(interpretation)) Error!usize {
    comptime std.debug.assert(retention == .materialize or interpretation == .frequencies);
    if (n > block_len or (retention == .materialize and n > out.len) or off >= image.len) return error.CorruptFile;
    const width = image[off];
    // Frequency width zero encodes all ones. Raw values and document gaps
    // retain the packed codec's all-zero interpretation instead.
    if (interpretation == .frequencies and width == 0) {
        if (parameters == 0) return error.CorruptFile;
        if (retention == .materialize) @memset(out[0..n], 1);
        return off + 1;
    }
    if (width == 0xff) {
        if (n == block_len) return error.CorruptFile;
        var cursor = varint.Cursor.init(image[off + 1 ..]);
        var previous: ?u32 = if (interpretation == .document_gaps) parameters else null;
        for (0..n) |i| {
            var value = cursor.readU32() catch return error.CorruptFile;
            if (interpretation == .frequencies) if (value == 0 or value > parameters) return error.CorruptFile;
            if (interpretation == .document_gaps) {
                if (previous) |last| value = try checkedDocumentGap(last, value);
                previous = value;
            }
            if (retention == .materialize) out[i] = value;
        }
        return off + 1 + cursor.pos;
    }
    if (n != block_len) return error.CorruptFile;
    const count = try packed_u32.encodedLen(width);
    if (count > image.len - off - 1) return error.CorruptFile;
    const bytes = image[off + 1 ..][0..count];
    switch (interpretation) {
        .document_gaps => try packed_u32.decodeDocuments(width, bytes, out[0..n], parameters),
        .frequencies => if (retention == .materialize)
            try packed_u32.decodeFrequencies(width, bytes, out[0..n], parameters)
        else
            try packed_u32.validateFrequencies(width, bytes, parameters),
    }
    return off + 1 + count;
}
