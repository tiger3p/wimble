//! Sorted per-document numeric lists. Duplicate values are retained.
//! Values use the engine's monotonic u64 encoding for u64/i64/finite f64.
const allocation_test_mod = @import("../testing/allocations.zig");
const byte_io = @import("../storage/io.zig");
const checksum_mod = @import("../storage/checksum.zig");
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
    crc: checksum_mod.Crc32 = .init(),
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
    pub const FieldStream = struct {
        writer: *Writer,
        fid: u16,
        count: u64,
        addr_written: u64 = 0,
        next_addr: u64 = 0,
        val_written: u64 = 0,

        pub fn writeDocLen(self: *FieldStream, row_len: usize) !void {
            if (self.addr_written >= self.writer.docs) return error.CorruptFile;
            try self.writer.integer(u64, self.next_addr);
            self.next_addr = std.math.add(u64, self.next_addr, row_len) catch return error.CorruptFile;
            self.addr_written += 1;
        }

        pub fn finishAddresses(self: *FieldStream) !void {
            if (self.addr_written != self.writer.docs or self.next_addr != self.count) return error.CorruptFile;
            try self.writer.integer(u64, self.next_addr);
            self.addr_written += 1;
        }

        pub fn writeSortedValue(self: *FieldStream, v: u64, prev: *?u64) !void {
            if (self.addr_written != @as(u64, self.writer.docs) + 1 or self.val_written >= self.count) return error.CorruptFile;
            if (prev.*) |p| if (v < p) return error.CorruptFile;
            prev.* = v;
            try self.writer.integer(u64, v);
            self.val_written += 1;
        }

        pub fn finish(self: *FieldStream) !void {
            if (self.addr_written != @as(u64, self.writer.docs) + 1 or self.val_written != self.count) return error.CorruptFile;
            self.writer.previous = self.fid;
            self.writer.written += 1;
        }
    };
    pub fn beginField(self: *Writer, fid: u16, count: u64) !FieldStream {
        if (self.finished or self.written == self.fields) return error.CorruptFile;
        if (self.previous) |prev| if (fid <= prev) return error.CorruptFile;
        try self.integer(u16, fid);
        try self.integer(u64, count);
        return .{ .writer = self, .fid = fid, .count = count };
    }
    pub fn field(self: *Writer, a: A, fid: u16, rows: []const []const u64) !void {
        if (rows.len != self.docs) return error.CorruptFile;
        var count: u64 = 0;
        var largest: usize = 0;
        for (rows) |row| {
            count = std.math.add(u64, count, row.len) catch return error.CorruptFile;
            largest = @max(largest, row.len);
        }
        // Only one document is copied/sorted at a time, never the whole column.
        const scratch = try a.alloc(u64, largest);
        defer a.free(scratch);
        var stream = try self.beginField(fid, count);
        for (rows) |row| try stream.writeDocLen(row.len);
        try stream.finishAddresses();
        for (rows) |row| {
            @memcpy(scratch[0..row.len], row);
            std.mem.sort(u64, scratch[0..row.len], {}, std.sort.asc(u64));
            var prev: ?u64 = null;
            for (scratch[0..row.len]) |value| try stream.writeSortedValue(value, &prev);
        }
        try stream.finish();
    }
    pub fn finish(self: *Writer) !void {
        if (self.finished or self.written != self.fields) return error.CorruptFile;
        try self.sink.u32v(self.crc.final());
        self.finished = true;
    }
};

pub const Values = struct {
    bytes: []const u8 = &.{},
    paged: ?struct { file: byte_io.PagedFile, off: u64, count: usize } = null,
    pub fn len(self: Values) usize {
        if (self.paged) |p| return p.count;
        return self.bytes.len / 8;
    }
    pub fn at(self: Values, index: usize) !u64 {
        if (index >= self.len()) return error.InvalidValueIndex;
        if (self.paged) |p| {
            var buf: [8]u8 = undefined;
            p.file.readExact(p.off + @as(u64, index) * 8, &buf) catch return error.CorruptFile;
            return std.mem.readInt(u64, &buf, .little);
        }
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
    addresses: []const u8 = &.{},
    values: []const u8 = &.{},
    paged: ?struct { file: byte_io.PagedFile, addr_off: u64, val_off: u64, count: u64 } = null,
    pub fn valueCount(self: Field) usize {
        if (self.paged) |p| return @intCast(p.count);
        return self.values.len / 8;
    }
    pub fn row(self: Field, doc: u32) !Values {
        if (doc >= self.docs) return error.InvalidDocument;
        if (self.paged) |p| {
            var pair: [16]u8 = undefined;
            p.file.readExact(p.addr_off + @as(u64, doc) * 8, &pair) catch return error.CorruptFile;
            const start = byte_io.getU64(&pair, 0);
            const end = byte_io.getU64(&pair, 8);
            if (end < start or end > p.count) return error.CorruptFile;
            const n = std.math.cast(usize, end - start) orelse return error.CorruptFile;
            return .{ .paged = .{ .file = p.file, .off = p.val_off + start * 8, .count = n } };
        }
        const start = byte_io.getU64(self.addresses, @as(usize, doc) * 8);
        const end = byte_io.getU64(self.addresses, (@as(usize, doc) + 1) * 8);
        if (end < start or end > self.values.len / 8) return error.CorruptFile;
        return .{ .bytes = self.values[@as(usize, @intCast(start)) * 8 .. @as(usize, @intCast(end)) * 8] };
    }
};
pub const Reader = struct {
    source: byte_io.ByteSource = .{ .slice = &.{} },
    docs: u32,
    fields: u16,
    receipt: checksum_mod.Receipt = .{ .size = 0, .crc32 = 0 },
    pub fn init(image: []const u8) !Reader {
        return initSource(.fromSlice(image));
    }
    pub fn initSource(source: byte_io.ByteSource) !Reader {
        const total = std.math.cast(usize, source.len()) orelse return error.CorruptFile;
        if (total < header + 4) return error.CorruptFile;
        var hdr: [header]u8 = undefined;
        try source.readExact(0, &hdr);
        _ = byte_io.verifyHeader(&hdr, magic) catch return error.CorruptFile;
        var footer: [4]u8 = undefined;
        try source.readExact(total - 4, &footer);
        const body_crc = try source.crc32Range(0, total - 4);
        if (byte_io.getU16(&hdr, 6) != 1 or body_crc != byte_io.getU32(&footer, 0)) return error.CorruptFile;
        const reader = Reader{
            .source = source,
            .docs = byte_io.getU32(&hdr, 8),
            .fields = byte_io.getU16(&hdr, 12),
            .receipt = .{ .size = total, .crc32 = checksum_mod.Crc32.extend(body_crc, &footer) },
        };
        var offset: usize = header;
        var previous: ?u16 = null;
        for (0..reader.fields) |_| {
            const f = try reader.readField(&offset);
            if (previous) |prev| if (f.id <= prev) return error.CorruptFile;
            previous = f.id;
            try validateFieldOrder(source, f);
        }
        if (offset != total - 4) return error.CorruptFile;
        return reader;
    }
    fn validateFieldOrder(source: byte_io.ByteSource, f: Field) !void {
        if (f.paged) |p| {
            if ((try source.readU64(p.addr_off)) != 0 or (try source.readU64(p.addr_off + @as(u64, f.docs) * 8)) != p.count) return error.CorruptFile;
            var addr_buf: [257 * 8]u8 = undefined;
            var doc: usize = 0;
            while (doc < f.docs) {
                const batch: usize = @min(@as(usize, 256), @as(usize, f.docs) - doc);
                try source.readExact(p.addr_off + @as(u64, doc) * 8, addr_buf[0 .. (batch + 1) * 8]);
                for (0..batch) |b| {
                    const start = byte_io.getU64(&addr_buf, b * 8);
                    const end = byte_io.getU64(&addr_buf, (b + 1) * 8);
                    if (end < start or end > p.count) return error.CorruptFile;
                    var prev: ?u64 = null;
                    var idx = start;
                    var val_buf: [256 * 8]u8 = undefined;
                    while (idx < end) {
                        const vbatch: usize = @intCast(@min(@as(u64, 256), end - idx));
                        try source.readExact(p.val_off + idx * 8, val_buf[0 .. vbatch * 8]);
                        for (0..vbatch) |vi| {
                            const v = byte_io.getU64(&val_buf, vi * 8);
                            if (prev) |pv| if (v < pv) return error.CorruptFile;
                            prev = v;
                        }
                        idx += vbatch;
                    }
                }
                doc += batch;
            }
            return;
        }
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
    pub fn integrityReceipt(self: Reader) checksum_mod.Receipt {
        return self.receipt;
    }
    fn readField(self: Reader, offset: *usize) !Field {
        const total = std.math.cast(usize, self.source.len()) orelse return error.CorruptFile;
        const limit = total - 4;
        if (offset.* > limit or limit - offset.* < 10) return error.CorruptFile;
        const base = offset.*;
        var fhdr: [10]u8 = undefined;
        try self.source.readExact(base, &fhdr);
        const count = byte_io.getU64(&fhdr, 2);
        const addresses = (@as(u64, self.docs) + 1) * 8;
        if (addresses > limit - base - 10) return error.CorruptFile;
        const start = base + 10 + @as(usize, @intCast(addresses));
        if (count > (limit - start) / 8) return error.CorruptFile;
        offset.* = start + @as(usize, @intCast(count)) * 8;
        if (self.source.sliceOrNull()) |img| {
            return .{ .id = byte_io.getU16(&fhdr, 0), .docs = self.docs, .addresses = img[base + 10 .. start], .values = img[start..offset.*] };
        }
        return .{ .id = byte_io.getU16(&fhdr, 0), .docs = self.docs, .paged = .{ .file = self.source.file, .addr_off = base + 10, .val_off = start, .count = count } };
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
