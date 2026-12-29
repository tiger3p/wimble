//! Compact immutable field totals written with each segment. Per-term document
//! frequency lives in the postings header; optional total-term-frequency users
//! read only the postings they requested.
const formats = @import("formats.zig");
const checksum_mod = @import("checksum.zig");

const std = @import("std");

const A = std.mem.Allocator;
const magic: u32 = 0x57545354;
const header = 14;
pub const Totals = struct { terms: u64 = 0, sum_doc_freq: u64 = 0, sum_total_term_freq: u64 = 0 };
pub const Entry = struct { field: u16, offset: u64, doc_freq: u32, total_term_freq: u64 };
fn accumulate(total: *Totals, entry: Entry) !void {
    total.terms = std.math.add(u64, total.terms, 1) catch return error.CorruptFile;
    total.sum_doc_freq = std.math.add(u64, total.sum_doc_freq, entry.doc_freq) catch return error.CorruptFile;
    total.sum_total_term_freq = std.math.add(u64, total.sum_total_term_freq, entry.total_term_freq) catch return error.CorruptFile;
}
pub const Writer = struct {
    allocator: A,
    sink: formats.Sink,
    totals: []Totals,
    num_docs: u32,
    previous: ?Entry = null,
    crc: checksum_mod.Crc32 = .init(),
    finished: bool = false,
    pub fn init(a: A, sink: formats.Sink, num_docs: u32, fields: u16) !Writer {
        if (sink.pos != 0) return error.CorruptFile;
        const totals = try a.alloc(Totals, fields);
        errdefer a.free(totals);
        @memset(totals, .{});
        var result = Writer{ .allocator = a, .sink = sink, .totals = totals, .num_docs = num_docs };
        try result.integer(u32, magic);
        try result.integer(u16, formats.format_version);
        try result.integer(u16, 2);
        try result.integer(u32, num_docs);
        try result.integer(u16, fields);
        return result;
    }
    pub fn deinit(self: *Writer) void {
        self.allocator.free(self.totals);
    }
    fn integer(self: *Writer, comptime T: type, value: T) !void {
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, value, .little);
        try self.sink.bytes(&bytes);
        self.crc.update(&bytes);
    }
    pub fn append(self: *Writer, entry: Entry) !void {
        if (self.finished or entry.field >= self.totals.len or entry.doc_freq == 0 or entry.doc_freq > self.num_docs or entry.total_term_freq < entry.doc_freq) return error.CorruptFile;
        if (self.previous) |prev| if (prev.field > entry.field or prev.offset >= entry.offset) return error.CorruptFile;
        try accumulate(&self.totals[entry.field], entry);
        self.previous = entry;
    }
    pub fn finish(self: *Writer) !void {
        if (self.finished) return error.CorruptFile;
        for (self.totals) |total| {
            try self.integer(u64, total.terms);
            try self.integer(u64, total.sum_doc_freq);
            try self.integer(u64, total.sum_total_term_freq);
        }
        try self.sink.u32v(self.crc.final());
        self.finished = true;
    }
};
pub const Reader = struct {
    image: []const u8,
    num_docs: u32,
    num_fields: u16,
    totals_offset: usize,
    pub fn init(image: []const u8) !Reader {
        if (image.len < header + 4) return error.CorruptFile;
        _ = formats.verifyHeader(image, magic) catch return error.CorruptFile;
        if (formats.getU16(image, 6) != 2 or checksum_mod.Crc32.hash(image[0 .. image.len - 4]) != formats.getU32(image, image.len - 4)) return error.CorruptFile;
        const fields = formats.getU16(image, 12);
        if (image.len != header + @as(usize, fields) * 24 + 4) return error.CorruptFile;
        return .{ .image = image, .num_docs = formats.getU32(image, 8), .num_fields = fields, .totals_offset = header };
    }

    pub fn integrityReceipt(self: Reader) checksum_mod.Receipt {
        const footer = self.image[self.image.len - 4 ..];
        return .{ .size = self.image.len, .crc32 = checksum_mod.Crc32.extend(formats.getU32(footer, 0), footer) };
    }
    pub fn field(self: Reader, fid: u16) ?Totals {
        if (fid >= self.num_fields) return null;
        const offset = self.totals_offset + @as(usize, fid) * 24;
        return .{ .terms = formats.getU64(self.image, offset), .sum_doc_freq = formats.getU64(self.image, offset + 8), .sum_total_term_freq = formats.getU64(self.image, offset + 16) };
    }
};

test "compact term statistics preserve totals and reject truncation or checksum corruption" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var output = formats.ListSink{ .list = &bytes, .gpa = a };
    var writer = try Writer.init(a, output.sink(), 4, 3);
    defer writer.deinit();
    try writer.append(.{ .field = 0, .offset = 0, .doc_freq = 2, .total_term_freq = 5 });
    try writer.append(.{ .field = 2, .offset = 100, .doc_freq = 1, .total_term_freq = 3 });
    try writer.finish();
    const reader = try Reader.init(bytes.items);
    try std.testing.expectEqualDeep(Totals{ .terms = 1, .sum_doc_freq = 2, .sum_total_term_freq = 5 }, reader.field(0).?);
    try std.testing.expectEqualDeep(Totals{}, reader.field(1).?);
    try std.testing.expectEqualDeep(Totals{ .terms = 1, .sum_doc_freq = 1, .sum_total_term_freq = 3 }, reader.field(2).?);
    try std.testing.expect(reader.field(3) == null);
    for (0..bytes.items.len) |end| try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items[0..end]));
    const clean = try a.dupe(u8, bytes.items);
    defer a.free(clean);
    for ([_]usize{ 14, 22, reader.totals_offset, bytes.items.len - 5 }) |offset| {
        @memcpy(bytes.items, clean);
        bytes.items[offset] ^= 0xff;
        try std.testing.expectError(error.CorruptFile, Reader.init(bytes.items));
    }
}
