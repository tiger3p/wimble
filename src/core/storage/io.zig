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
    base: u64 = 0,
    size: u64,

    pub inline fn readExact(self: PagedFile, offset: u64, dst: []u8) Error!void {
        if (offset > self.size or dst.len > self.size - offset) return error.CorruptFile;
        if (dst.len == 0) return;
        const phys = std.math.add(u64, self.base, offset) catch return error.CorruptFile;
        if ((self.file.readPositionalAll(self.io, dst, phys) catch return error.CorruptFile) != dst.len) return error.CorruptFile;
    }

    pub inline fn readUpTo(self: PagedFile, offset: u64, dst: []u8) Error!usize {
        if (offset > self.size) return error.CorruptFile;
        const want: usize = @intCast(@min(@as(u64, dst.len), self.size - offset));
        if (want == 0) return 0;
        const phys = std.math.add(u64, self.base, offset) catch return error.CorruptFile;
        if ((self.file.readPositionalAll(self.io, dst[0..want], phys) catch return error.CorruptFile) != want) return error.CorruptFile;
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

    pub inline fn subSource(self: ByteSource, offset: u64, length: u64) Error!ByteSource {
        switch (self) {
            .slice => |s| {
                const start = std.math.cast(usize, offset) orelse return error.CorruptFile;
                const count = std.math.cast(usize, length) orelse return error.CorruptFile;
                if (start > s.len or count > s.len - start) return error.CorruptFile;
                return .{ .slice = s[start .. start + count] };
            },
            .file => |f| {
                if (offset > f.size or length > f.size - offset) return error.CorruptFile;
                const next_base = std.math.add(u64, f.base, offset) catch return error.CorruptFile;
                return .{ .file = .{ .io = f.io, .file = f.file, .base = next_base, .size = length } };
            },
        }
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

    pub inline fn readU16(self: ByteSource, offset: u64) Error!u16 {
        switch (self) {
            .slice => |s| {
                const start = std.math.cast(usize, offset) orelse return error.CorruptFile;
                if (start > s.len or s.len - start < 2) return error.CorruptFile;
                return getU16(s, start);
            },
            .file => |f| {
                var buf: [2]u8 = undefined;
                try f.readExact(offset, &buf);
                return std.mem.readInt(u16, &buf, .little);
            },
        }
    }

    pub inline fn readU32(self: ByteSource, offset: u64) Error!u32 {
        switch (self) {
            .slice => |s| {
                const start = std.math.cast(usize, offset) orelse return error.CorruptFile;
                if (start > s.len or s.len - start < 4) return error.CorruptFile;
                return getU32(s, start);
            },
            .file => |f| {
                var buf: [4]u8 = undefined;
                try f.readExact(offset, &buf);
                return std.mem.readInt(u32, &buf, .little);
            },
        }
    }

    pub inline fn readU64(self: ByteSource, offset: u64) Error!u64 {
        switch (self) {
            .slice => |s| {
                const start = std.math.cast(usize, offset) orelse return error.CorruptFile;
                if (start > s.len or s.len - start < 8) return error.CorruptFile;
                return getU64(s, start);
            },
            .file => |f| {
                var buf: [8]u8 = undefined;
                try f.readExact(offset, &buf);
                return std.mem.readInt(u64, &buf, .little);
            },
        }
    }

    pub fn crc32Range(self: ByteSource, offset: u64, length: u64) Error!u32 {
        const checksum = @import("checksum.zig");
        switch (self) {
            .slice => |s| {
                const start = std.math.cast(usize, offset) orelse return error.CorruptFile;
                const count = std.math.cast(usize, length) orelse return error.CorruptFile;
                if (start > s.len or count > s.len - start) return error.CorruptFile;
                return checksum.Crc32.hash(s[start .. start + count]);
            },
            .file => |f| {
                if (offset > f.size or length > f.size - offset) return error.CorruptFile;
                var crc = checksum.Crc32.init();
                var chunk: [64 * 1024]u8 = undefined;
                var done: u64 = 0;
                while (done < length) {
                    const want: usize = @intCast(@min(@as(u64, chunk.len), length - done));
                    try f.readExact(offset + done, chunk[0..want]);
                    crc.update(chunk[0..want]);
                    done += want;
                }
                return crc.final();
            },
        }
    }

    pub fn compareRange(self: ByteSource, offset: u64, length: u64, rhs: []const u8) Error!std.math.Order {
        switch (self) {
            .slice => |s| {
                const start = std.math.cast(usize, offset) orelse return error.CorruptFile;
                const count = std.math.cast(usize, length) orelse return error.CorruptFile;
                if (start > s.len or count > s.len - start) return error.CorruptFile;
                return std.mem.order(u8, s[start .. start + count], rhs);
            },
            .file => |f| {
                if (offset > f.size or length > f.size - offset) return error.CorruptFile;
                const common = @min(length, rhs.len);
                var buf: [256]u8 = undefined;
                var done: u64 = 0;
                while (done < common) {
                    const want: usize = @intCast(@min(@as(u64, buf.len), common - done));
                    try f.readExact(offset + done, buf[0..want]);
                    const rhs_off: usize = @intCast(done);
                    const ord = std.mem.order(u8, buf[0..want], rhs[rhs_off .. rhs_off + want]);
                    if (ord != .eq) return ord;
                    done += want;
                }
                return std.math.order(length, rhs.len);
            },
        }
    }

    pub fn compareRanges(self: ByteSource, left_off: u64, left_len: u64, right_off: u64, right_len: u64) Error!std.math.Order {
        switch (self) {
            .slice => |s| {
                const ls = std.math.cast(usize, left_off) orelse return error.CorruptFile;
                const ll = std.math.cast(usize, left_len) orelse return error.CorruptFile;
                const rs = std.math.cast(usize, right_off) orelse return error.CorruptFile;
                const rl = std.math.cast(usize, right_len) orelse return error.CorruptFile;
                if (ls > s.len or ll > s.len - ls or rs > s.len or rl > s.len - rs) return error.CorruptFile;
                return std.mem.order(u8, s[ls .. ls + ll], s[rs .. rs + rl]);
            },
            .file => |f| {
                if (left_off > f.size or left_len > f.size - left_off or right_off > f.size or right_len > f.size - right_off) return error.CorruptFile;
                const common = @min(left_len, right_len);
                var lbuf: [256]u8 = undefined;
                var rbuf: [256]u8 = undefined;
                var done: u64 = 0;
                while (done < common) {
                    const want: usize = @intCast(@min(@as(u64, lbuf.len), common - done));
                    try f.readExact(left_off + done, lbuf[0..want]);
                    try f.readExact(right_off + done, rbuf[0..want]);
                    const ord = std.mem.order(u8, lbuf[0..want], rbuf[0..want]);
                    if (ord != .eq) return ord;
                    done += want;
                }
                return std.math.order(left_len, right_len);
            },
        }
    }

    /// Validate UTF-8 across an arbitrary range without heap allocation.
    pub fn validateUtf8Range(self: ByteSource, offset: u64, length: u64) Error!bool {
        switch (self) {
            .slice => |s| {
                const start = std.math.cast(usize, offset) orelse return error.CorruptFile;
                const count = std.math.cast(usize, length) orelse return error.CorruptFile;
                if (start > s.len or count > s.len - start) return error.CorruptFile;
                return std.unicode.utf8ValidateSlice(s[start .. start + count]);
            },
            .file => |f| {
                if (offset > f.size or length > f.size - offset) return error.CorruptFile;
                var buf: [1024]u8 = undefined;
                var carry: usize = 0;
                var done: u64 = 0;
                while (done < length) {
                    const want: usize = @intCast(@min(@as(u64, buf.len - carry), length - done));
                    try f.readExact(offset + done, buf[carry .. carry + want]);
                    const total = carry + want;
                    done += want;
                    if (done == length) return std.unicode.utf8ValidateSlice(buf[0..total]);
                    // Keep up to 3 trailing bytes if they begin an incomplete multi-byte sequence,
                    // while allowing a complete 4-byte sequence aligned at `buf[total - 4 .. total]`.
                    var cut = total;
                    var back: usize = 0;
                    var found_boundary = false;
                    while (back < 4 and cut > 0) : (back += 1) {
                        const b = buf[cut - 1];
                        if (b < 0x80) {
                            if (back != 0) return false;
                            found_boundary = true;
                            break;
                        }
                        cut -= 1;
                        if ((b & 0xC0) != 0x80) {
                            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return false;
                            if (cut + seq_len < total) return false;
                            if (cut + seq_len == total) cut = total;
                            found_boundary = true;
                            break;
                        }
                    }
                    if (!found_boundary or cut == 0) return false;
                    if (!std.unicode.utf8ValidateSlice(buf[0..cut])) return false;
                    carry = total - cut;
                    if (carry != 0) @memmove(buf[0..carry], buf[cut..total]);
                }
                return carry == 0;
            },
        }
    }

    pub fn emitRange(self: ByteSource, offset: u64, length: u64, target: anytype) !void {
        switch (self) {
            .slice => |s| {
                const start = std.math.cast(usize, offset) orelse return error.CorruptFile;
                const count = std.math.cast(usize, length) orelse return error.CorruptFile;
                if (start > s.len or count > s.len - start) return error.CorruptFile;
                try target.bytes(s[start .. start + count]);
            },
            .file => |f| {
                if (offset > f.size or length > f.size - offset) return error.CorruptFile;
                var buf: [4096]u8 = undefined;
                var done: u64 = 0;
                while (done < length) {
                    const want: usize = @intCast(@min(@as(u64, buf.len), length - done));
                    try f.readExact(offset + done, buf[0..want]);
                    try target.bytes(buf[0..want]);
                    done += want;
                }
            },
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

test "ByteSource.validateUtf8Range validates 1..4 byte UTF-8 and rejects invalid sequences across all 1024-byte chunk alignments" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const valid_seqs = [_][]const u8{
        "z", // 1-byte ASCII
        "\xC3\xA9", // 2-byte 'é'
        "\xED\x95\x9C", // 3-byte '한'
        "\xF0\x9F\x98\x80", // 4-byte '😀'
    };
    const invalid_seqs = [_][]const u8{
        "\x80\x80\x80\x80", // 4 continuation bytes
        "a\x80\x80\x80", // ASCII followed by continuation bytes
        "\xF0\x9F\x98a", // truncated 4-byte followed by ASCII
        "\xF0\x80\x80\x80", // overlong 4-byte
        "\xED\xA0\x80", // UTF-16 surrogate
        "\xF4\x90\x80\x80", // > U+10FFFF
    };

    var buf = try a.alloc(u8, 2300);
    defer a.free(buf);

    for (valid_seqs) |seq| {
        for (1018..1027) |pos| {
            @memset(buf, 'a');
            @memcpy(buf[pos .. pos + seq.len], seq);
            // Also place a second 4-byte emoji near the second 1024-byte boundary.
            @memcpy(buf[2044..2048], "\xF0\x9F\x9A\x80");
            try tmp.dir.writeFile(io, .{ .sub_path = "utf8.bin", .data = buf });
            const f = try tmp.dir.openFile(io, "utf8.bin", .{});
            defer f.close(io);
            const src = ByteSource{ .file = .{ .io = io, .file = f, .size = buf.len } };
            try std.testing.expect(try src.validateUtf8Range(0, buf.len));
        }
    }

    for (invalid_seqs) |seq| {
        for (1018..1027) |pos| {
            @memset(buf, 'a');
            @memcpy(buf[pos .. pos + seq.len], seq);
            try tmp.dir.writeFile(io, .{ .sub_path = "utf8_bad.bin", .data = buf });
            const f = try tmp.dir.openFile(io, "utf8_bad.bin", .{});
            defer f.close(io);
            const src = ByteSource{ .file = .{ .io = io, .file = f, .size = buf.len } };
            try std.testing.expect(!(try src.validateUtf8Range(0, buf.len)));
        }
    }
}
