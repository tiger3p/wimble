//! vbyte 가변 길이 정수 인코딩 + zigzag.
//! 포스팅 델타/빈도/위치, docstore 레코드 길이 등 모든 곳에 사용.

pub const max_len_u32 = 5;

/// u32를 vbyte로 인코딩해 out에 쓰고 쓴 바이트 수를 반환.
pub fn writeU32(out: []u8, value: u32) usize {
    var v = value;
    var i: usize = 0;
    while (v >= 0x80) {
        out[i] = @as(u8, @truncate(v)) | 0x80;
        v >>= 7;
        i += 1;
    }
    out[i] = @truncate(v);
    return i + 1;
}

/// u64용 (max 10바이트).
pub fn writeU64(out: []u8, value: u64) usize {
    var v = value;
    var i: usize = 0;
    while (v >= 0x80) {
        out[i] = @as(u8, @truncate(v)) | 0x80;
        v >>= 7;
        i += 1;
    }
    out[i] = @truncate(v);
    return i + 1;
}

pub const ReadError = error{MalformedVarint};

/// 버퍼에서 vbyte 하나를 디코딩. 읽은 바이트 수는 consumed에 기록.
pub fn decodeU32(buf: []const u8, consumed: *usize) ReadError!u32 {
    var result: u32 = 0;
    var i: usize = 0;
    while (i < buf.len and i < max_len_u32) : (i += 1) {
        const b = buf[i];
        if (i == 4 and b > 0x0f) return error.MalformedVarint;
        if (i > 0 and b == 0) return error.MalformedVarint;
        result |= @as(u32, b & 0x7f) << @intCast(i * 7);
        if (b & 0x80 == 0) {
            consumed.* = i + 1;
            return result;
        }
    }
    return error.MalformedVarint;
}

/// Decode exactly out.len canonical integers and return bytes consumed.
/// Trailing input is permitted; a malformed value may leave a written prefix.
/// The eight-value path proves every byte terminates before widening, so it
/// has exactly the scalar decoder's canonical single-byte representation.
pub fn decodeU32Many(buf: []const u8, out: []u32) ReadError!usize {
    var input: usize = 0;
    var output: usize = 0;
    while (output < out.len) {
        if (out.len - output >= 8 and buf.len - input >= 8) {
            const bytes: @Vector(8, u8) = buf[input..][0..8].*;
            if (@reduce(.Or, bytes) < 0x80) {
                const values: @Vector(8, u32) = bytes;
                out[output..][0..8].* = values;
                input += 8;
                output += 8;
                continue;
            }
        }
        var used: usize = undefined;
        out[output] = try @call(.always_inline, decodeU32, .{ buf[input..], &used });
        input += used;
        output += 1;
    }
    return input;
}

pub fn decodeU64(buf: []const u8, consumed: *usize) ReadError!u64 {
    var result: u64 = 0;
    var i: usize = 0;
    while (i < buf.len and i < 10) : (i += 1) {
        const b = buf[i];
        if (i == 9 and b > 1) return error.MalformedVarint;
        if (i > 0 and b == 0) return error.MalformedVarint;
        result |= @as(u64, b & 0x7f) << @intCast(i * 7);
        if (b & 0x80 == 0) {
            consumed.* = i + 1;
            return result;
        }
    }
    return error.MalformedVarint;
}

/// 스트리밍 디코더: 포스팅 리스트처럼 연속된 vbyte 열을 읽을 때 사용.
pub const Cursor = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn init(buf: []const u8) Cursor {
        return .{ .buf = buf };
    }

    pub fn readU32(self: *Cursor) ReadError!u32 {
        if (self.pos > self.buf.len) return error.MalformedVarint;
        var consumed: usize = 0;
        const v = try decodeU32(self.buf[self.pos..], &consumed);
        self.pos += consumed;
        return v;
    }

    pub fn readU64(self: *Cursor) ReadError!u64 {
        if (self.pos > self.buf.len) return error.MalformedVarint;
        var consumed: usize = 0;
        const v = try decodeU64(self.buf[self.pos..], &consumed);
        self.pos += consumed;
        return v;
    }
};

/// 스트리밍 인코더: ArrayList(u8)로 직접 append.
pub fn appendU32(list: *std.ArrayList(u8), gpa: Allocator, value: u32) Allocator.Error!void {
    var scratch: [max_len_u32]u8 = undefined;
    const n = writeU32(&scratch, value);
    try list.appendSlice(gpa, scratch[0..n]);
}

pub fn appendU64(list: *std.ArrayList(u8), gpa: Allocator, value: u64) Allocator.Error!void {
    var scratch: [10]u8 = undefined;
    const n = writeU64(&scratch, value);
    try list.appendSlice(gpa, scratch[0..n]);
}

const std = @import("std");
const Allocator = std.mem.Allocator;

test "u64 roundtrip" {
    var buf: [10]u8 = undefined;
    var consumed: usize = 0;
    const cases = [_]u64{ 0, 1, 127, 128, 1 << 40, 0xffff_ffff_ffff_ffff };
    for (cases) |v| {
        const n = writeU64(&buf, v);
        try std.testing.expectEqual(v, try decodeU64(buf[0..n], &consumed));
    }
}

test "cursor sequential" {
    var buf: [64]u8 = undefined;
    var end: usize = 0;
    end += writeU32(buf[end..], 300);
    end += writeU32(buf[end..], 1);
    end += writeU32(buf[end..], 70000);
    var cur = Cursor.init(buf[0..end]);
    try std.testing.expectEqual(@as(u32, 300), try cur.readU32());
    try std.testing.expectEqual(@as(u32, 1), try cur.readU32());
    try std.testing.expectEqual(@as(u32, 70000), try cur.readU32());
    try std.testing.expectEqual(cur.buf.len, cur.pos);
}

test "append roundtrip via cursor" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try appendU32(&list, gpa, 42);
    try appendU32(&list, gpa, 99999);
    var cur = Cursor.init(list.items);
    try std.testing.expectEqual(@as(u32, 42), try cur.readU32());
    try std.testing.expectEqual(@as(u32, 99999), try cur.readU32());
}

test "varints reject overflow overlong and truncated values without cursor advance" {
    var consumed: usize = 17;
    for ([_][]const u8{ &.{ 0xff, 0xff, 0xff, 0xff, 0x10 }, &.{ 0x80, 0 }, &.{ 0x81, 0 }, &.{ 0xff, 0xff, 0xff, 0xff, 0x80 } }) |bytes| {
        try std.testing.expectError(error.MalformedVarint, decodeU32(bytes, &consumed));
        try std.testing.expectEqual(@as(usize, 17), consumed);
        var cursor = Cursor.init(bytes);
        try std.testing.expectError(error.MalformedVarint, cursor.readU32());
        try std.testing.expectEqual(@as(usize, 0), cursor.pos);
    }
    try std.testing.expectError(error.MalformedVarint, decodeU64(&.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 2 }, &consumed));
    try std.testing.expectError(error.MalformedVarint, decodeU64(&.{ 0x80, 0 }, &consumed));
}

test "u32 varint bytes match independent digits and truncation oracle" {
    var bytes: [5]u8 = undefined;
    for ([_]u32{ 0, 1, 127, 128, 129, 255, 256, 16383, 16384, 16385, 123456789, 2097151, 2097152, 268435455, 268435456, 0xffffffff }) |value| {
        var remaining: u64 = value;
        var len: usize = 0;
        while (true) {
            const digit: u8 = @intCast(remaining % 128);
            remaining /= 128;
            bytes[len] = digit + @as(u8, if (remaining == 0) 0 else 128);
            len += 1;
            if (remaining == 0) break;
        }
        var written: [max_len_u32]u8 = undefined;
        const encoded_len = writeU32(&written, value);
        try std.testing.expectEqualSlices(u8, bytes[0..len], written[0..encoded_len]);
        var used: usize = 99;
        try std.testing.expectEqual(value, try decodeU32(bytes[0..len], &used));
        try std.testing.expectEqual(len, used);
        for (0..len) |cut| {
            used = 99;
            try std.testing.expectError(error.MalformedVarint, decodeU32(bytes[0..cut], &used));
            try std.testing.expectEqual(@as(usize, 99), used);
        }
    }
    // Exhaust every possible pair, including first-byte termination with a tail.
    for (0..256) |first| for (0..256) |second| {
        const pair = [_]u8{ @intCast(first), @intCast(second) };
        var used: usize = 99;
        if (first < 128) {
            try std.testing.expectEqual(@as(u32, @intCast(first)), try decodeU32(&pair, &used));
            try std.testing.expectEqual(@as(usize, 1), used);
        } else if (second > 0 and second < 128) {
            try std.testing.expectEqual(@as(u32, @intCast(first - 128 + second * 128)), try decodeU32(&pair, &used));
            try std.testing.expectEqual(@as(usize, 2), used);
        } else {
            try std.testing.expectError(error.MalformedVarint, decodeU32(&pair, &used));
            try std.testing.expectEqual(@as(usize, 99), used);
        }
    };
}

test "u32 varint batch preserves mixed lengths offsets and scalar failures" {
    const values = [_]u32{ 0, 1, 127, 128, 16383, 16384, 2097151, 2097152, 268435455, 268435456, 0xffffffff };
    var encoded: [648]u8 = undefined;
    var wanted: [128]u32 = undefined;
    var actual: [128]u32 = undefined;
    // Cover unaligned starts, vector boundaries, all-short, all-long and mixed
    // inputs. Encoded trailing bytes are not part of the requested value count.
    for (0..8) |alignment| for (0..4) |mode| {
        var end = alignment;
        for (&wanted, 0..) |*value, i| {
            value.* = switch (mode) {
                0 => @intCast(i),
                1 => 0xffffffff,
                2 => values[i % values.len],
                else => if (i % 9 == 8) 16384 else 3,
            };
            end += writeU32(encoded[end..], value.*);
        }
        for (0..wanted.len + 1) |count| {
            var scalar = Cursor.init(encoded[alignment..end]);
            for (wanted[0..count]) |value| try std.testing.expectEqual(value, try scalar.readU32());
            const consumed = try decodeU32Many(encoded[alignment..end], actual[0..count]);
            try std.testing.expectEqual(scalar.pos, consumed);
            try std.testing.expectEqualSlices(u32, wanted[0..count], actual[0..count]);
        }
        for (0..end - alignment) |cut| {
            try std.testing.expectError(error.MalformedVarint, decodeU32Many(encoded[alignment..][0..cut], &actual));
        }
    };
    // A bad value in any vector lane must reach the same checked scalar path.
    for (0..17) |prefix| {
        @memset(encoded[0..prefix], 7);
        for ([_][]const u8{ &.{0x80}, &.{ 0x80, 0 }, &.{ 0x81, 0 }, &.{ 0xff, 0xff, 0xff, 0xff, 0x10 }, &.{ 0xff, 0xff, 0xff, 0xff, 0x80 } }) |bad| {
            @memcpy(encoded[prefix..][0..bad.len], bad);
            try std.testing.expectError(error.MalformedVarint, decodeU32Many(encoded[0 .. prefix + bad.len], actual[0 .. prefix + 1]));
        }
    }
}
