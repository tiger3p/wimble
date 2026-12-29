//! Optional immutable per-document term vectors with original UTF-8 byte offsets.
//! Captured from the indexing stream; never reconstructed by re-analysis.
const formats = @import("formats.zig");

const std = @import("std");

const A = std.mem.Allocator;
const magic: u32 = 0x574f4646;
const header = 10;
pub const Entry = struct { field: u16, position: u32, start: u32, end: u32, term: []const u8 };
fn less(_: void, a: Entry, b: Entry) bool {
    if (a.field != b.field) return a.field < b.field;
    if (a.position != b.position) return a.position < b.position;
    if (a.start != b.start) return a.start < b.start;
    if (a.end != b.end) return a.end < b.end;
    return std.mem.order(u8, a.term, b.term) == .lt;
}
pub const Writer = struct {
    allocator: A,
    sink: formats.Sink,
    fields: u16,
    offsets: std.ArrayList(u64) = .empty,
    crc: std.hash.crc.@"CRC-32/ISO-HDLC" = .init(),
    finished: bool = false,
    pub fn init(a: A, sink: formats.Sink, fields: u16) !Writer {
        if (sink.pos != 0) return error.CorruptFile;
        var self = Writer{ .allocator = a, .sink = sink, .fields = fields };
        try self.integer(u32, magic);
        try self.integer(u16, formats.format_version);
        try self.integer(u16, 1);
        try self.integer(u16, fields);
        return self;
    }
    pub fn deinit(self: *Writer) void {
        self.offsets.deinit(self.allocator);
    }
    fn bytes(self: *Writer, data: []const u8) !void {
        try self.sink.bytes(data);
        self.crc.update(data);
    }
    fn integer(self: *Writer, comptime T: type, value: T) !void {
        var data: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &data, value, .little);
        try self.bytes(&data);
    }
    pub fn addDoc(self: *Writer, entries: []Entry) !void {
        if (self.finished or self.offsets.items.len >= std.math.maxInt(u32)) return error.CorruptFile;
        std.mem.sort(Entry, entries, {}, less);
        // Validate before writing any part of this document.
        for (entries) |e| if (e.field >= self.fields or e.start > e.end or e.term.len > formats.max_term_len or !std.unicode.utf8ValidateSlice(e.term)) return error.CorruptFile;
        try self.offsets.append(self.allocator, self.sink.pos);
        for (entries) |e| {
            try self.integer(u16, e.field);
            try self.integer(u32, e.position);
            try self.integer(u32, e.start);
            try self.integer(u32, e.end);
            try self.integer(u32, @intCast(e.term.len));
            try self.bytes(e.term);
        }
    }
    /// Copy validated document bytes during live-document compaction.
    pub fn copyDoc(self: *Writer, reader: Reader, doc: u32) !void {
        if (self.finished or self.fields != reader.fields or self.offsets.items.len >= std.math.maxInt(u32)) return error.CorruptFile;
        const data = try reader.document(doc);
        try self.offsets.append(self.allocator, self.sink.pos);
        try self.bytes(data);
    }
    pub fn finish(self: *Writer) !void {
        if (self.finished) return error.CorruptFile;
        const end = self.sink.pos;
        for (self.offsets.items) |offset| try self.integer(u64, offset);
        try self.integer(u64, end);
        try self.integer(u32, @intCast(self.offsets.items.len));
        try self.sink.u32v(self.crc.final());
        self.finished = true;
    }
};
pub const Iterator = struct {
    data: []const u8,
    pub fn next(self: *Iterator) !?Entry {
        if (self.data.len == 0) return null;
        if (self.data.len < 18) return error.CorruptFile;
        const size = formats.getU32(self.data, 14);
        if (size > self.data.len - 18 or size > formats.max_term_len) return error.CorruptFile;
        const e = Entry{ .field = formats.getU16(self.data, 0), .position = formats.getU32(self.data, 2), .start = formats.getU32(self.data, 6), .end = formats.getU32(self.data, 10), .term = self.data[18 .. 18 + size] };
        if (e.start > e.end or !std.unicode.utf8ValidateSlice(e.term)) return error.CorruptFile;
        self.data = self.data[18 + size ..];
        return e;
    }
};
pub const Reader = struct {
    image: []const u8,
    fields: u16,
    docs: u32,
    index: usize,
    pub fn init(image: []const u8) !Reader {
        if (image.len < header + 16) return error.CorruptFile;
        _ = formats.verifyHeader(image, magic) catch return error.CorruptFile;
        if (formats.getU16(image, 6) != 1 or std.hash.crc.@"CRC-32/ISO-HDLC".hash(image[0 .. image.len - 4]) != formats.getU32(image, image.len - 4)) return error.CorruptFile;
        const docs = formats.getU32(image, image.len - 8);
        const trailing = (@as(u64, docs) + 1) * 8 + 8;
        if (trailing > image.len - header) return error.CorruptFile;
        const self = Reader{ .image = image, .fields = formats.getU16(image, 8), .docs = docs, .index = image.len - @as(usize, @intCast(trailing)) };
        if (self.offset(0) != header or self.offset(docs) != self.index) return error.CorruptFile;
        for (0..docs) |d| {
            var it = try self.iterator(@intCast(d));
            var previous: ?Entry = null;
            while (try it.next()) |e| {
                if (e.field >= self.fields) return error.CorruptFile;
                if (previous) |p| if (less({}, e, p)) return error.CorruptFile;
                previous = e;
            }
        }
        return self;
    }
    fn offset(self: Reader, doc: usize) u64 {
        return formats.getU64(self.image, self.index + doc * 8);
    }
    pub fn document(self: Reader, doc: u32) ![]const u8 {
        if (doc >= self.docs) return error.InvalidDocument;
        const begin = self.offset(doc);
        const end = self.offset(@as(usize, doc) + 1);
        if (begin < header or end < begin or end > self.index) return error.CorruptFile;
        return self.image[@intCast(begin)..@intCast(end)];
    }
    pub fn iterator(self: Reader, doc: u32) !Iterator {
        return .{ .data = try self.document(doc) };
    }
};

/// Standalone owned term vectors; valid after the index reader is closed/refreshed.
pub const Document = struct {
    allocator: A,
    storage: *std.heap.ArenaAllocator,
    entries: []const Entry,
    pub fn deinit(self: *Document) void {
        self.storage.deinit();
        self.allocator.destroy(self.storage);
        self.* = undefined;
    }
};
pub const Options = struct { max_bytes: usize = 32 * 1024 * 1024, max_entries: usize = 1_000_000 };

test "token offsets codec empty docs Unicode truncation and repaired corruption" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var sink = formats.ListSink{ .list = &bytes, .gpa = a };
    var w = try Writer.init(a, sink.sink(), 2);
    defer w.deinit();
    var entries = [_]Entry{
        .{ .field = 1, .position = 4, .start = 8, .end = 14, .term = "검색" },
        .{ .field = 0, .position = 0, .start = 0, .end = 5, .term = "alpha" },
    };
    try w.addDoc(&entries);
    try w.addDoc(&.{});
    try w.finish();
    const r = try Reader.init(bytes.items);
    var it = try r.iterator(0);
    try std.testing.expectEqualDeep(Entry{ .field = 0, .position = 0, .start = 0, .end = 5, .term = "alpha" }, (try it.next()).?);
    try std.testing.expectEqualDeep(Entry{ .field = 1, .position = 4, .start = 8, .end = 14, .term = "검색" }, (try it.next()).?);
    try std.testing.expect(try it.next() == null);
    try std.testing.expectEqual(@as(usize, 0), (try r.document(1)).len);
    try std.testing.expectError(error.InvalidDocument, r.document(2));
    for (0..bytes.items.len) |end| try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items[0..end]));
    const clean = try a.dupe(u8, bytes.items);
    defer a.free(clean);
    for ([_]usize{ 10, 16, 24, r.index, bytes.items.len - 8 }) |offset| {
        @memcpy(bytes.items, clean);
        bytes.items[offset] ^= 0xff;
        std.mem.writeInt(u32, bytes.items[bytes.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(bytes.items[0 .. bytes.items.len - 4]), .little);
        try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items));
    }
}
