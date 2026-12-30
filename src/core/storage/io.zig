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

/// Borrowed positional read-only file handle for block-paged immutable segment
/// files (e.g. encrypted storage where whole-file `mmap` would pin physical RAM).
pub const PagedFile = struct {
    io: std.Io,
    file: std.Io.File,
    size: u64,

    pub inline fn readExact(self: PagedFile, offset: u64, dst: []u8) Error!void {
        if (offset > self.size or dst.len > self.size - offset) return error.CorruptFile;
        if (dst.len == 0) return;
        if ((self.file.readPositionalAll(self.io, dst, offset) catch return error.CorruptFile) != dst.len) return error.CorruptFile;
    }

    pub inline fn readUpTo(self: PagedFile, offset: u64, dst: []u8) Error!usize {
        if (offset > self.size) return error.CorruptFile;
        const want: usize = @intCast(@min(@as(u64, dst.len), self.size - offset));
        if (want == 0) return 0;
        if ((self.file.readPositionalAll(self.io, dst[0..want], offset) catch return error.CorruptFile) != want) return error.CorruptFile;
        return want;
    }
};

/// Zero-copy slice (plaintext `mmap` / `.ram`) or block-paged file source.
pub const ByteSource = union(enum) {
    slice: []const u8,
    file: PagedFile,

    pub inline fn fromSlice(bytes: []const u8) ByteSource {
        return .{ .slice = bytes };
    }

    pub inline fn len(self: ByteSource) u64 {
        return switch (self) {
            .slice => |s| s.len,
            .file => |f| f.size,
        };
    }

    pub inline fn sliceOrNull(self: ByteSource) ?[]const u8 {
        return switch (self) {
            .slice => |s| s,
            .file => null,
        };
    }

    pub inline fn readExact(self: ByteSource, offset: u64, dst: []u8) Error!void {
        switch (self) {
            .slice => |s| {
                const start = std.math.cast(usize, offset) orelse return error.CorruptFile;
                if (start > s.len or dst.len > s.len - start) return error.CorruptFile;
                @memcpy(dst, s[start .. start + dst.len]);
            },
            .file => |f| try f.readExact(offset, dst),
        }
    }
};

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
