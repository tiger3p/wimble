//! Sorted per-document numeric lists. Duplicate values are retained.
//! Values use the engine's monotonic u64 encoding for u64/i64/finite f64.
const allocation_test_mod = @import("../testing/allocations.zig");
const byte_io = @import("../storage/io.zig");
const selection_mod = @import("selection.zig");

const std = @import("std");

const A = std.mem.Allocator;
const magic: u32 = 0x574d4e56;
const header = 14;
pub const Selector = selection_mod.Selector;

pub const ReadOptions = struct { max_values: usize = 1_000_000, max_bytes: usize = 32 * 1024 * 1024 };
pub const OwnedValues = struct {
    allocator: A,
    /// Engine monotonic u64 encoding; duplicates retained and values sorted.
    items: []u64,
    pub fn deinit(self: *OwnedValues) void {
        self.allocator.free(self.items);
        self.* = undefined;
    }
};
pub const Writer = struct {
    sink: byte_io.Sink,
    docs: u32,
    fields: u16,
    written: u16 = 0,
    previous: ?u16 = null,
    crc: std.hash.crc.@"CRC-32/ISO-HDLC" = .init(),
    finished: bool = false,
    pub fn init(sink: byte_io.Sink, docs: u32, fields: u16) !Writer {
        if (sink.pos != 0) return error.CorruptFile;
        var self = Writer{ .sink = sink, .docs = docs, .fields = fields };
        try self.integer(u32, magic);
        try self.integer(u16, byte_io.format_version);
        try self.integer(u16, 1);
        try self.integer(u32, docs);
        try self.integer(u16, fields);
        return self;
    }
    fn integer(self: *Writer, comptime T: type, value: T) !void {
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, value, .little);
        try self.sink.bytes(&bytes);
        self.crc.update(&bytes);
    }
    pub fn field(self: *Writer, a: A, fid: u16, rows: []const []const u64) !void {
        if (self.finished or self.written == self.fields or rows.len != self.docs) return error.CorruptFile;
        if (self.previous) |prev| if (fid <= prev) return error.CorruptFile;
        var count: u64 = 0;
        var largest: usize = 0;
        for (rows) |row| {
            count = std.math.add(u64, count, row.len) catch return error.CorruptFile;
            largest = @max(largest, row.len);
        }
        // Only one document is copied/sorted at a time, never the whole column.
        const scratch = try a.alloc(u64, largest);
        defer a.free(scratch);
        try self.integer(u16, fid);
        try self.integer(u64, count);
        var address: u64 = 0;
        for (rows) |row| {
            try self.integer(u64, address);
            address += row.len;
        }
        try self.integer(u64, address);
        for (rows) |row| {
            @memcpy(scratch[0..row.len], row);
            std.mem.sort(u64, scratch[0..row.len], {}, std.sort.asc(u64));
            for (scratch[0..row.len]) |value| try self.integer(u64, value);
        }
        self.previous = fid;
        self.written += 1;
    }
    pub fn finish(self: *Writer) !void {
        if (self.finished or self.written != self.fields) return error.CorruptFile;
        try self.sink.u32v(self.crc.final());
        self.finished = true;
    }
};

pub const Values = struct {
    bytes: []const u8,
    pub fn len(self: Values) usize {
        return self.bytes.len / 8;
    }
    pub fn at(self: Values, index: usize) !u64 {
        if (index >= self.len()) return error.InvalidValueIndex;
        return byte_io.getU64(self.bytes, index * 8);
    }
    pub fn select(self: Values, selector: Selector) !?u64 {
        return try self.at(selector.index(self.len()) orelse return null);
    }
    /// Inclusive range, matching any value. Binary search avoids a full row scan.
    pub fn containsRange(self: Values, min: u64, max: u64) !bool {
        if (min > max) return false;
        var lo: usize = 0;
        var hi = self.len();
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (try self.at(mid) < min) lo = mid + 1 else hi = mid;
        }
        return lo < self.len() and try self.at(lo) <= max;
    }
};
pub const Field = struct {
    id: u16,
    docs: u32,
    addresses: []const u8,
    values: []const u8,
    pub fn row(self: Field, doc: u32) !Values {
        if (doc >= self.docs) return error.InvalidDocument;
        const start = byte_io.getU64(self.addresses, @as(usize, doc) * 8);
        const end = byte_io.getU64(self.addresses, (@as(usize, doc) + 1) * 8);
        if (end < start or end > self.values.len / 8) return error.CorruptFile;
        return .{ .bytes = self.values[@as(usize, @intCast(start)) * 8 .. @as(usize, @intCast(end)) * 8] };
    }
};
pub const Reader = struct {
    image: []const u8,
    docs: u32,
    fields: u16,
    pub fn init(image: []const u8) !Reader {
        if (image.len < header + 4) return error.CorruptFile;
        _ = byte_io.verifyHeader(image, magic) catch return error.CorruptFile;
        if (byte_io.getU16(image, 6) != 1 or std.hash.crc.@"CRC-32/ISO-HDLC".hash(image[0 .. image.len - 4]) != byte_io.getU32(image, image.len - 4)) return error.CorruptFile;
        const reader = Reader{ .image = image, .docs = byte_io.getU32(image, 8), .fields = byte_io.getU16(image, 12) };
        var offset: usize = header;
        var previous: ?u16 = null;
        for (0..reader.fields) |_| {
            const f = try reader.readField(&offset);
            if (previous) |prev| if (f.id <= prev) return error.CorruptFile;
            previous = f.id;
            if (byte_io.getU64(f.addresses, 0) != 0 or byte_io.getU64(f.addresses, @as(usize, f.docs) * 8) != f.values.len / 8) return error.CorruptFile;
            for (0..f.docs) |doc| {
                const values = try f.row(@intCast(doc));
                var prev: ?u64 = null;
                for (0..values.len()) |i| {
                    const value = try values.at(i);
                    if (prev) |p| if (value < p) return error.CorruptFile;
                    prev = value;
                }
            }
        }
        if (offset != image.len - 4) return error.CorruptFile;
        return reader;
    }
    fn readField(self: Reader, offset: *usize) !Field {
        const limit = self.image.len - 4;
        if (offset.* > limit or limit - offset.* < 10) return error.CorruptFile;
        const base = offset.*;
        const count = byte_io.getU64(self.image, base + 2);
        const addresses = (@as(u64, self.docs) + 1) * 8;
        if (addresses > limit - base - 10) return error.CorruptFile;
        const start = base + 10 + @as(usize, @intCast(addresses));
        if (count > (limit - start) / 8) return error.CorruptFile;
        offset.* = start + @as(usize, @intCast(count)) * 8;
        return .{ .id = byte_io.getU16(self.image, base), .docs = self.docs, .addresses = self.image[base + 10 .. start], .values = self.image[start..offset.*] };
    }
    pub fn field(self: Reader, fid: u16) !?Field {
        var offset: usize = header;
        for (0..self.fields) |_| {
            const f = try self.readField(&offset);
            if (f.id == fid) return f;
            if (f.id > fid) return null;
        }
        return null;
    }
};

test "numeric docvalues sorted duplicates missing selectors ranges and corruption" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var sink = byte_io.ListSink{ .list = &bytes, .gpa = a };
    var writer = try Writer.init(sink.sink(), 4, 1);
    try writer.field(a, 2, &.{ &.{ 9, 1, 9, 5 }, &.{}, &.{0}, &.{std.math.maxInt(u64)} });
    try writer.finish();
    const reader = try Reader.init(bytes.items);
    const f = (try reader.field(2)).?;
    const row = try f.row(0);
    try std.testing.expectEqual(@as(usize, 4), row.len());
    for ([_]u64{ 1, 5, 9, 9 }, 0..) |wanted, i| try std.testing.expectEqual(wanted, try row.at(i));
    try std.testing.expectEqual(@as(?u64, 5), try row.select(.middle_min));
    try std.testing.expectEqual(@as(?u64, 9), try row.select(.middle_max));
    try std.testing.expect(try (try f.row(1)).select(.min) == null);
    try std.testing.expectEqual(@as(?u64, 0), try (try f.row(2)).select(.max));
    for (0..12) |lower| for (0..12) |upper| {
        var expected = false;
        for ([_]u64{ 1, 5, 9, 9 }) |v| if (v >= lower and v <= upper) {
            expected = true;
        };
        try std.testing.expectEqual(expected, try row.containsRange(lower, upper));
    };
    try std.testing.expect(try (try f.row(3)).containsRange(std.math.maxInt(u64), std.math.maxInt(u64)));
    for (0..bytes.items.len) |end| try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items[0..end]));
    const clean = try a.dupe(u8, bytes.items);
    defer a.free(clean);
    const addresses = @intFromPtr(f.addresses.ptr) - @intFromPtr(bytes.items.ptr);
    const values = @intFromPtr(f.values.ptr) - @intFromPtr(bytes.items.ptr);
    for ([_]struct { offset: usize, value: u64 }{
        .{ .offset = header + 2, .value = std.math.maxInt(u64) },
        .{ .offset = addresses, .value = 1 },
        .{ .offset = addresses + 16, .value = 3 },
        .{ .offset = addresses + 32, .value = 1000 },
        .{ .offset = values + 8, .value = 0 },
    }) |change| {
        @memcpy(bytes.items, clean);
        std.mem.writeInt(u64, bytes.items[change.offset..][0..8], change.value, .little);
        std.mem.writeInt(u32, bytes.items[bytes.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(bytes.items[0 .. bytes.items.len - 4]), .little);
        try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items));
    }
}

test "numeric docvalues writer allocation failure cleanup" {
    const Failure = struct {
        fn run(a: A) !void {
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(a);
            var sink = byte_io.ListSink{ .list = &bytes, .gpa = a };
            var writer = try Writer.init(sink.sink(), 3, 1);
            try writer.field(a, 0, &.{ &.{ 99, 0, 99 }, &.{}, &.{std.math.maxInt(u64)} });
            try writer.finish();
            _ = try Reader.init(bytes.items);
        }
    };
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Failure.run, .{});
}
