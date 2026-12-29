//! Shared current-format byte IO and bounded sequential/patch sinks.
const varint = @import("varint.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ CorruptFile, MalformedVarint, OutOfMemory, WriteFailed };
pub const format_version: u16 = 8;

pub fn writeHeader(list: *std.ArrayList(u8), gpa: Allocator, m: u32) Error!void {
    var b: [6]u8 = undefined;
    std.mem.writeInt(u32, b[0..4], m, .little);
    std.mem.writeInt(u16, b[4..6], format_version, .little);
    try list.appendSlice(gpa, &b);
}

pub fn verifyHeader(image: []const u8, expected: u32) Error!usize {
    if (image.len < 6) return error.CorruptFile;
    const m = std.mem.readInt(u32, image[0..4], .little);
    const v = std.mem.readInt(u16, image[4..6], .little);
    if (m != expected or v != format_version) return error.CorruptFile;
    return 6;
}

pub fn putU32(list: *std.ArrayList(u8), gpa: Allocator, v: u32) Error!void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try list.appendSlice(gpa, &b);
}

pub fn putU16(list: *std.ArrayList(u8), gpa: Allocator, v: u16) Error!void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try list.appendSlice(gpa, &b);
}

pub fn putU64(list: *std.ArrayList(u8), gpa: Allocator, v: u64) Error!void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    try list.appendSlice(gpa, &b);
}

pub fn getU16(image: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, image[off..][0..2], .little);
}

pub fn getU32(image: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, image[off..][0..4], .little);
}

pub fn getU64(image: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, image[off..][0..8], .little);
}

pub const Sink = struct {
    ctx: *anyopaque,
    writeFn: *const fn (*anyopaque, []const u8) anyerror!void,
    patchFn: ?*const fn (*anyopaque, u64, []const u8) anyerror!void = null,
    pos: u64 = 0,

    pub fn bytes(self: *Sink, b: []const u8) Error!void {
        self.writeFn(self.ctx, b) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.WriteFailed;
        self.pos += b.len;
    }

    fn scratchWrite(self: *Sink, comptime T: type, v: T) Error!void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .little);
        try self.bytes(&buf);
    }

    pub fn u16v(self: *Sink, v: u16) Error!void {
        try self.scratchWrite(u16, v);
    }
    pub fn u32v(self: *Sink, v: u32) Error!void {
        try self.scratchWrite(u32, v);
    }
    pub fn u64v(self: *Sink, v: u64) Error!void {
        try self.scratchWrite(u64, v);
    }
    pub fn var32(self: *Sink, v: u32) Error!void {
        var buf: [varint.max_len_u32]u8 = undefined;
        try self.bytes(buf[0..varint.writeU32(&buf, v)]);
    }

    /// pos 위치에 bytes 덮어쓰기 (파일 싱크만 지원).
    pub fn patch(self: *Sink, pos: u64, b: []const u8) Error!void {
        const f = self.patchFn orelse return error.WriteFailed;
        f(self.ctx, pos, b) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.WriteFailed;
    }
};

pub const ListSink = struct {
    list: *std.ArrayList(u8),
    gpa: Allocator,

    pub fn sink(self: *ListSink) Sink {
        return .{ .ctx = self, .writeFn = writeImpl, .patchFn = patchImpl };
    }

    fn writeImpl(ctx: *anyopaque, b: []const u8) anyerror!void {
        const self: *ListSink = @ptrCast(@alignCast(ctx));
        try self.list.appendSlice(self.gpa, b);
    }

    fn patchImpl(ctx: *anyopaque, pos: u64, b: []const u8) anyerror!void {
        const self: *ListSink = @ptrCast(@alignCast(ctx));
        const off: usize = @intCast(pos);
        @memcpy(self.list.items[off .. off + b.len], b);
    }
};
