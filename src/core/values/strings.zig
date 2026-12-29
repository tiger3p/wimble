//! Immutable string docvalues: sorted UTF-8 dictionary and scalar or sorted-set ordinals.
//! Missing is distinct from the empty string. Ordinals are segment-local.
const allocation_test_mod = @import("../testing/allocations.zig");
const selection_mod = @import("selection.zig");
const byte_io = @import("../storage/io.zig");
const checksum_mod = @import("../storage/checksum.zig");

const std = @import("std");

const A = std.mem.Allocator;
const magic: u32 = 0x574d5643;
const header = 14;
pub const ReadOptions = struct { max_values: usize = 1_000_000, max_bytes: usize = 32 * 1024 * 1024 };
pub const Values = struct {
    allocator: A,
    items: [][]u8,
    /// Copy an already validated borrowed row without changing order or multiplicity.
    /// The caller checks its field semantics and byte/value limits before allocating.
    pub fn copyRow(allocator: A, row: anytype) !Values {
        const items = try allocator.alloc([]u8, row.len());
        errdefer allocator.free(items);
        var copied: usize = 0;
        errdefer for (items[0..copied]) |item| allocator.free(item);
        for (items, 0..) |*item, i| {
            item.* = try allocator.dupe(u8, try row.at(i));
            copied += 1;
        }
        return .{ .allocator = allocator, .items = items };
    }
    pub fn deinit(self: *Values) void {
        for (self.items) |item| self.allocator.free(item);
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
        var w = Writer{ .sink = sink, .docs = docs, .fields = fields };
        try w.integer(u32, magic);
        try w.integer(u16, byte_io.format_version);
        try w.integer(u16, 2);
        try w.integer(u32, docs);
        try w.integer(u16, fields);
        return w;
    }
    fn bytes(self: *Writer, data: []const u8) !void {
        try self.sink.bytes(data);
        self.crc.update(data);
    }
    fn integer(self: *Writer, comptime T: type, value: T) !void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, value, .little);
        try self.bytes(&b);
    }
    const Rows = union(enum) {
        scalar: []const ?[]const u8,
        sets: []const []const []const u8,
        fn len(self: Rows) usize {
            return switch (self) {
                .scalar => |v| v.len,
                .sets => |v| v.len,
            };
        }
        fn count(self: Rows, doc: usize) usize {
            return switch (self) {
                .scalar => |v| @intFromBool(v[doc] != null),
                .sets => |v| v[doc].len,
            };
        }
        fn value(self: Rows, doc: usize, index: usize) []const u8 {
            return switch (self) {
                .scalar => |v| v[doc].?,
                .sets => |v| v[doc][index],
            };
        }
    };
    pub fn field(self: *Writer, a: A, fid: u16, values: []const ?[]const u8) !void {
        try self.writeRows(a, fid, .{ .scalar = values });
    }
    /// Sorted-set semantics: duplicate values within a document count once.
    /// Input slices are borrowed for this call only; empty rows represent missing.
    pub fn setField(self: *Writer, a: A, fid: u16, rows: []const []const []const u8) !void {
        try self.writeRows(a, fid, .{ .sets = rows });
    }
    fn writeRows(self: *Writer, a: A, fid: u16, rows: Rows) !void {
        if (self.finished or self.written == self.fields or rows.len() != self.docs) return error.CorruptFile;
        if (self.previous) |prev| if (fid <= prev) return error.CorruptFile;
        var dictionary: std.StringHashMapUnmanaged(u32) = .empty;
        defer dictionary.deinit(a);
        for (0..rows.len()) |doc| {
            for (0..rows.count(doc)) |i| {
                const text = rows.value(doc, i);
                if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
                const entry = try dictionary.getOrPut(a, text);
                if (!entry.found_existing) entry.value_ptr.* = 0;
            }
        }
        const terms = try a.alloc([]const u8, dictionary.count());
        defer a.free(terms);
        var keys = dictionary.keyIterator();
        var count: usize = 0;
        while (keys.next()) |key| {
            terms[count] = key.*;
            count += 1;
        }
        std.mem.sort([]const u8, terms, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        var total: u64 = 0;
        for (terms, 0..) |term, ordinal| {
            dictionary.getPtr(term).?.* = @intCast(ordinal);
            total = std.math.add(u64, total, term.len) catch return error.CorruptFile;
        }
        try self.integer(u16, fid);
        try self.integer(u32, @intCast(terms.len));
        try self.integer(u64, total);
        var offset: u64 = 0;
        for (terms) |term| {
            try self.integer(u64, offset);
            offset += term.len;
        }
        try self.integer(u64, offset);
        for (terms) |term| try self.bytes(term);
        var ords: std.ArrayList(u32) = .empty;
        defer ords.deinit(a);
        const addresses = try a.alloc(u64, rows.len() + 1);
        defer a.free(addresses);
        for (0..rows.len()) |doc| {
            const start = ords.items.len;
            addresses[doc] = start;
            for (0..rows.count(doc)) |i| try ords.append(a, dictionary.get(rows.value(doc, i)).?);
            std.mem.sort(u32, ords.items[start..], {}, std.sort.asc(u32));
            var end = start;
            for (ords.items[start..]) |ord| {
                if (end > start and ords.items[end - 1] == ord) continue;
                ords.items[end] = ord;
                end += 1;
            }
            ords.items.len = end;
        }
        addresses[rows.len()] = ords.items.len;
        try self.integer(u64, ords.items.len);
        for (addresses) |address| try self.integer(u64, address);
        for (ords.items) |ord| try self.integer(u32, ord);
        self.previous = fid;
        self.written += 1;
    }
    pub fn finish(self: *Writer) !void {
        if (self.finished or self.written != self.fields) return error.CorruptFile;
        try self.sink.u32v(self.crc.final());
        self.finished = true;
    }
};
pub const Field = struct {
    id: u16,
    docs: u32,
    count: u32,
    addresses: []const u8,
    dictionary: []const u8,
    ordinals: []const u8,
    doc_addresses: []const u8,
    pub const Selector = selection_mod.Selector;
    pub const Ordinals = struct {
        bytes: []const u8,
        pub fn len(self: Ordinals) usize {
            return self.bytes.len / 4;
        }
        pub fn at(self: Ordinals, index: usize) !u32 {
            if (index >= self.len()) return error.InvalidOrdinal;
            return byte_io.getU32(self.bytes, index * 4);
        }
    };
    pub inline fn ordinalsFor(self: Field, doc: u32) !Ordinals {
        if (doc >= self.docs) return error.InvalidDocument;
        const start = byte_io.getU64(self.doc_addresses, @as(usize, doc) * 8);
        const end = byte_io.getU64(self.doc_addresses, (@as(usize, doc) + 1) * 8);
        if (end < start or end > self.ordinals.len / 4) return error.CorruptFile;
        return .{ .bytes = self.ordinals[@as(usize, @intCast(start)) * 4 .. @as(usize, @intCast(end)) * 4] };
    }
    pub inline fn selectOrdinal(self: Field, doc: u32, selector: Selector) !?u32 {
        const ords = try self.ordinalsFor(doc);
        const index = selector.index(ords.len()) orelse return null;
        const ord = try ords.at(index);
        if (ord >= self.count) return error.CorruptFile;
        return ord;
    }

    pub fn term(self: Field, ord: u32) ![]const u8 {
        if (ord >= self.count) return error.CorruptFile;
        const start = byte_io.getU64(self.addresses, @as(usize, ord) * 8);
        const end = byte_io.getU64(self.addresses, (@as(usize, ord) + 1) * 8);
        if (end < start or end > self.dictionary.len) return error.CorruptFile;
        return self.dictionary[@intCast(start)..@intCast(end)];
    }
    pub fn ordinal(self: Field, doc: u32) !?u32 {
        const ords = try self.ordinalsFor(doc);
        if (ords.len() > 1) return error.MultiValuedField;
        return self.selectOrdinal(doc, .min);
    }
    pub fn selectedValue(self: Field, doc: u32, selector: Selector) !?[]const u8 {
        return if (try self.selectOrdinal(doc, selector)) |ord| try self.term(ord) else null;
    }
    pub fn value(self: Field, doc: u32) !?[]const u8 {
        return if (try self.ordinal(doc)) |ord| try self.term(ord) else null;
    }
    pub fn lookup(self: Field, text: []const u8) !?u32 {
        var lo: u32 = 0;
        var hi = self.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, try self.term(mid), text)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return mid,
            }
        }
        return null;
    }
};
pub const Reader = struct {
    image: []const u8,
    docs: u32,
    fields: u16,
    pub fn init(image: []const u8) !Reader {
        const reader = try open(image);
        try reader.validateContents();
        return reader;
    }

    /// Validate the checksum and every slice boundary needed by mapped access.
    /// Full ordering and ordinal semantics belong to validateContents().
    pub fn open(image: []const u8) !Reader {
        if (image.len < header + 4) return error.CorruptFile;
        _ = byte_io.verifyHeader(image, magic) catch return error.CorruptFile;
        const version = byte_io.getU16(image, 6);
        if (version != 2 or checksum_mod.Crc32.hash(image[0 .. image.len - 4]) != byte_io.getU32(image, image.len - 4)) return error.CorruptFile;
        const r = Reader{ .image = image, .docs = byte_io.getU32(image, 8), .fields = byte_io.getU16(image, 12) };
        var offset: usize = header;
        var previous: ?u16 = null;
        for (0..r.fields) |_| {
            const f = try r.readField(&offset);
            if (previous) |prev| if (f.id <= prev) return error.CorruptFile;
            previous = f.id;
        }
        if (offset != image.len - 4) return error.CorruptFile;
        return r;
    }

    /// Offline semantic validation for sorted dictionaries and per-document
    /// ordinal sets. Search open does not repeat this complete traversal.
    pub fn validateContents(r: Reader) !void {
        var offset: usize = header;
        for (0..r.fields) |_| {
            const f = try r.readField(&offset);
            if (byte_io.getU64(f.addresses, 0) != 0 or byte_io.getU64(f.addresses, @as(usize, f.count) * 8) != f.dictionary.len) return error.CorruptFile;
            var prev: ?[]const u8 = null;
            for (0..f.count) |ord| {
                const term = try f.term(@intCast(ord));
                if (!std.unicode.utf8ValidateSlice(term)) return error.CorruptFile;
                if (prev) |p| if (!std.mem.lessThan(u8, p, term)) return error.CorruptFile;
                prev = term;
            }
            if (byte_io.getU64(f.doc_addresses, 0) != 0 or byte_io.getU64(f.doc_addresses, @as(usize, f.docs) * 8) != f.ordinals.len / 4) return error.CorruptFile;
            for (0..f.docs) |doc| {
                const ords = try f.ordinalsFor(@intCast(doc));
                var previous_ord: ?u32 = null;
                for (0..ords.len()) |i| {
                    const ord = try ords.at(i);
                    if (ord >= f.count) return error.CorruptFile;
                    if (previous_ord) |p| if (ord <= p) return error.CorruptFile;
                    previous_ord = ord;
                }
            }
        }
        if (offset != r.image.len - 4) return error.CorruptFile;
    }
    pub fn integrityReceipt(self: Reader) checksum_mod.Receipt {
        const footer = self.image[self.image.len - 4 ..];
        return .{ .size = self.image.len, .crc32 = checksum_mod.Crc32.extend(byte_io.getU32(footer, 0), footer) };
    }
    fn readField(self: Reader, offset: *usize) !Field {
        const limit = self.image.len - 4;
        if (offset.* > limit or limit - offset.* < 14) return error.CorruptFile;
        const base = offset.*;
        const count = byte_io.getU32(self.image, base + 2);
        const bytes = byte_io.getU64(self.image, base + 6);
        const addresses = (@as(u64, count) + 1) * 8;
        const remaining = limit - base - 14;
        if (addresses > remaining or bytes > remaining - addresses) return error.CorruptFile;
        const data = base + 14 + @as(usize, @intCast(addresses));
        const ord = data + @as(usize, @intCast(bytes));
        var result = Field{ .id = byte_io.getU16(self.image, base), .docs = self.docs, .count = count, .addresses = self.image[base + 14 .. data], .dictionary = self.image[data..ord], .ordinals = undefined, .doc_addresses = undefined };
        const doc_bytes = (@as(u64, self.docs) + 1) * 8;
        if (limit - ord < 8 or doc_bytes > limit - ord - 8) return error.CorruptFile;
        const count_ords = byte_io.getU64(self.image, ord);
        const start = ord + 8 + @as(usize, @intCast(doc_bytes));
        if (count_ords > (limit - start) / 4) return error.CorruptFile;
        offset.* = start + @as(usize, @intCast(count_ords)) * 4;
        result.doc_addresses = self.image[ord + 8 .. start];
        result.ordinals = self.image[start..offset.*];
        return result;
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

test "string docvalues codec missing empty sorted Unicode and corruption" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var sink = byte_io.ListSink{ .list = &bytes, .gpa = a };
    var w = try Writer.init(sink.sink(), 5, 1);
    try w.field(a, 2, &.{ "z", null, "", "검색", "z" });
    try w.finish();
    const r = try Reader.init(bytes.items);
    const f = (try r.field(2)).?;
    try std.testing.expectEqual(@as(u32, 3), f.count);
    try std.testing.expectEqual(@as(?u32, 1), try f.ordinal(0));
    try std.testing.expect(try f.value(1) == null);
    try std.testing.expectEqualStrings("", (try f.value(2)).?);
    try std.testing.expectEqualStrings("검색", (try f.value(3)).?);
    try std.testing.expectEqual(@as(?u32, 2), try f.lookup("검색"));
    try std.testing.expect(try f.lookup("missing") == null);
    try std.testing.expectError(error.InvalidDocument, f.value(5));
    for (0..bytes.items.len) |end| try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items[0..end]));
    const clean = try a.dupe(u8, bytes.items);
    defer a.free(clean);
    for ([_]usize{ 8, 12, 16, 20, 28, bytes.items.len - 8 }) |offset| {
        @memcpy(bytes.items, clean);
        bytes.items[offset] ^= 0x7f;
        std.mem.writeInt(u32, bytes.items[bytes.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(bytes.items[0 .. bytes.items.len - 4]), .little);
        try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items));
    }
}

test "string docvalues sorted sets selectors and malformed ranges" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var sink = byte_io.ListSink{ .list = &bytes, .gpa = a };
    var w = try Writer.init(sink.sink(), 5, 2);
    try w.setField(a, 1, &.{ &.{ "z", "a", "z", "검색", "" }, &.{}, &.{ "b", "a" }, &.{""}, &.{ "z", "z" } });
    try w.field(a, 3, &.{ null, "scalar", "", null, "scalar" });
    try w.finish();
    const r = try Reader.init(bytes.items);
    const f = (try r.field(1)).?;
    try std.testing.expectEqual(@as(u16, 2), byte_io.getU16(r.image, 6));
    try std.testing.expectEqual(@as(u32, 5), f.count);
    const expected = [_][]const u32{ &.{ 0, 1, 3, 4 }, &.{}, &.{ 1, 2 }, &.{0}, &.{3} };
    for (expected, 0..) |ords, doc| {
        const actual = try f.ordinalsFor(@intCast(doc));
        try std.testing.expectEqual(ords.len, actual.len());
        for (ords, 0..) |ord, i| try std.testing.expectEqual(ord, try actual.at(i));
    }
    try std.testing.expectEqual(@as(?u32, 0), try f.selectOrdinal(0, .min));
    try std.testing.expectEqual(@as(?u32, 4), try f.selectOrdinal(0, .max));
    try std.testing.expectEqual(@as(?u32, 1), try f.selectOrdinal(0, .middle_min));
    try std.testing.expectEqual(@as(?u32, 3), try f.selectOrdinal(0, .middle_max));
    try std.testing.expect(try f.selectOrdinal(1, .max) == null);
    try std.testing.expectError(error.MultiValuedField, f.value(0));
    try std.testing.expectEqualStrings("z", (try f.value(4)).?);
    try std.testing.expectError(error.InvalidDocument, f.ordinalsFor(5));
    const scalar = (try r.field(3)).?;
    try std.testing.expectEqualStrings("scalar", (try scalar.value(1)).?);
    for (0..bytes.items.len) |end| try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items[0..end]));
    const clean = try a.dupe(u8, bytes.items);
    defer a.free(clean);
    const address_offset = @intFromPtr(f.doc_addresses.ptr) - @intFromPtr(bytes.items.ptr);
    const ordinal_offset = @intFromPtr(f.ordinals.ptr) - @intFromPtr(bytes.items.ptr);
    const corruptions = [_]struct { offset: usize, width: u8, value: u64 }{
        .{ .offset = address_offset, .width = 8, .value = 1 }, // nonzero first address
        .{ .offset = address_offset + 16, .width = 8, .value = 3 }, // backwards row
        .{ .offset = address_offset + 40, .width = 8, .value = 500 }, // invalid sentinel
        .{ .offset = address_offset - 8, .width = 8, .value = std.math.maxInt(u64) },
        .{ .offset = ordinal_offset + 4, .width = 4, .value = 0 }, // duplicate within row
        .{ .offset = ordinal_offset, .width = 4, .value = 5 }, // invalid dictionary ordinal
    };
    for (corruptions) |corrupt| {
        @memcpy(bytes.items, clean);
        if (corrupt.width == 8) std.mem.writeInt(u64, bytes.items[corrupt.offset..][0..8], corrupt.value, .little) else std.mem.writeInt(u32, bytes.items[corrupt.offset..][0..4], @intCast(corrupt.value), .little);
        std.mem.writeInt(u32, bytes.items[bytes.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(bytes.items[0 .. bytes.items.len - 4]), .little);
        try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items));
    }
}

test "string docvalues sorted set writer allocation failures" {
    const Failure = struct {
        fn run(a: A) !void {
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(a);
            var sink = byte_io.ListSink{ .list = &bytes, .gpa = a };
            var w = try Writer.init(sink.sink(), 3, 1);
            try w.setField(a, 0, &.{ &.{ "same", "same", "other" }, &.{}, &.{ "검색", "" } });
            try w.finish();
            _ = try Reader.init(bytes.items);
        }
    };
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Failure.run, .{});
}
