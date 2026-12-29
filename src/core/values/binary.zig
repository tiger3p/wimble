//! Direct binary docvalues: opaque bytes, ordered per-document lists, duplicates retained.
//! Empty row is missing; a row containing an empty byte string is present.
const byte_io = @import("../storage/io.zig");
const checksum_mod = @import("../storage/checksum.zig");
const spatial = @import("../spatial/tree.zig");
const strings_mod = @import("strings.zig");
const schema_mod = @import("../model/schema.zig");
const typed_mod = @import("typed.zig");

const std = @import("std");

const A = std.mem.Allocator;

const magic: u32 = 0x57424456;
const header: usize = 14;
pub const ReadOptions = strings_mod.ReadOptions;
pub const OwnedValues = strings_mod.Values;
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
    fn bytes(w: *Writer, value: []const u8) !void {
        try w.sink.bytes(value);
        w.crc.update(value);
    }
    fn integer(w: *Writer, comptime T: type, value: T) !void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, value, .little);
        try w.bytes(&buf);
    }
    pub fn field(w: *Writer, fid: u16, rows: []const []const []const u8) !void {
        return w.writeField(fid, rows, &.{});
    }
    pub fn fieldIndexed(w: *Writer, a: A, fid: u16, rows: []const []const []const u8, def: schema_mod.FieldDef) !void {
        if ((def.type == .point or def.type == .i64_point or def.type == .u64_point) and (def.dimensions == 0 or def.dimensions > 16)) return error.InvalidPoint;
        const spec = spatialSpec(def) orelse return w.field(fid, rows);
        for (rows) |row| for (row) |value| try typed_mod.validate(def, value);
        const tree = try spatial.build(a, spec, rows, .{});
        defer a.free(tree);
        try w.writeField(fid, rows, tree);
    }
    fn writeField(w: *Writer, fid: u16, rows: []const []const []const u8, tree: []const u8) !void {
        if (w.finished or w.written == w.fields or rows.len != w.docs) return error.CorruptFile;
        if (w.previous) |p| if (fid <= p) return error.CorruptFile;
        var count: u64 = 0;
        var total: u64 = 0;
        for (rows) |row| {
            count = std.math.add(u64, count, row.len) catch return error.FieldTooLong;
            for (row) |v| total = std.math.add(u64, total, v.len) catch return error.FieldTooLong;
        }
        try w.integer(u16, fid);
        try w.integer(u64, count);
        try w.integer(u64, total);
        try w.integer(u64, tree.len);
        var at: u64 = 0;
        for (rows) |row| {
            try w.integer(u64, at);
            at += row.len;
        }
        try w.integer(u64, at);
        at = 0;
        for (rows) |row| for (row) |v| {
            try w.integer(u64, at);
            at += v.len;
        };
        try w.integer(u64, at);
        for (rows) |row| for (row) |v| {
            try w.bytes(v);
        };
        try w.bytes(tree);
        w.previous = fid;
        w.written += 1;
    }
    pub fn finish(w: *Writer) !void {
        if (w.finished or w.written != w.fields) return error.CorruptFile;
        try w.sink.u32v(w.crc.final());
        w.finished = true;
    }
};
pub const Values = struct {
    addresses: []const u8,
    data: []const u8,
    pub fn len(self: Values) usize {
        return self.addresses.len / 8 - 1;
    }
    pub fn at(self: Values, index: usize) ![]const u8 {
        if (index >= self.len()) return error.InvalidValueIndex;
        const start = byte_io.getU64(self.addresses, index * 8);
        const end = byte_io.getU64(self.addresses, (index + 1) * 8);
        if (end < start or end > self.data.len) return error.CorruptFile;
        return self.data[@intCast(start)..@intCast(end)];
    }
};
pub const Field = struct {
    id: u16,
    docs: u32,
    doc_addresses: []const u8,
    value_addresses: []const u8,
    data: []const u8,
    tree: ?spatial.Reader = null,
    pub fn row(self: Field, doc: u32) !Values {
        if (doc >= self.docs) return error.InvalidDocument;
        const start = byte_io.getU64(self.doc_addresses, @as(usize, doc) * 8);
        const end = byte_io.getU64(self.doc_addresses, (@as(usize, doc) + 1) * 8);
        if (end < start or end >= self.value_addresses.len / 8) return error.CorruptFile;
        return .{ .addresses = self.value_addresses[@as(usize, @intCast(start)) * 8 .. (@as(usize, @intCast(end)) + 1) * 8], .data = self.data };
    }
};
pub fn spatialSpec(def: schema_mod.FieldDef) ?spatial.Spec {
    return switch (def.type) {
        .ip => .{ .dimensions = 1, .bytes_per_axis = 16 },
        .geo_point => .{ .dimensions = 2, .bytes_per_axis = 4 },
        .geo_shape => .{ .dimensions = 4, .bytes_per_axis = 4, .prefix = true },
        .point, .i64_point, .u64_point => if (def.dimensions > 0 and def.dimensions <= 16) .{ .dimensions = @intCast(def.dimensions), .bytes_per_axis = 8 } else null,
        else => null,
    };
}
fn take(image: []const u8, offset: *usize, count: u64) ![]const u8 {
    const limit = image.len - 4;
    if (offset.* > limit or count > limit - offset.*) return error.CorruptFile;
    const start = offset.*;
    offset.* += @intCast(count);
    return image[start..offset.*];
}
fn checkAddresses(bytes: []const u8, sentinel: u64) !void {
    if (bytes.len < 8 or byte_io.getU64(bytes, 0) != 0 or byte_io.getU64(bytes, bytes.len - 8) != sentinel) return error.CorruptFile;
    var previous: u64 = 0;
    for (0..bytes.len / 8) |i| {
        const next = byte_io.getU64(bytes, i * 8);
        if (next < previous or next > sentinel) return error.CorruptFile;
        previous = next;
    }
}
pub const Reader = struct {
    image: []const u8,
    docs: u32,
    fields: u16,
    pub fn init(image: []const u8) !Reader {
        if (image.len < header + 4) return error.CorruptFile;
        _ = byte_io.verifyHeader(image, magic) catch return error.CorruptFile;
        const version = byte_io.getU16(image, 6);
        if (version != 2 or checksum_mod.Crc32.hash(image[0 .. image.len - 4]) != byte_io.getU32(image, image.len - 4)) return error.CorruptFile;
        const r = Reader{ .image = image, .docs = byte_io.getU32(image, 8), .fields = byte_io.getU16(image, 12) };
        var offset: usize = header;
        var prev: ?u16 = null;
        for (0..r.fields) |_| {
            const col = try r.readField(&offset);
            if (prev) |p| if (col.id <= p) return error.CorruptFile;
            prev = col.id;
            try checkAddresses(col.doc_addresses, col.value_addresses.len / 8 - 1);
            try checkAddresses(col.value_addresses, col.data.len);
            if (col.tree) |tree| try tree.validate(col);
        }
        if (offset != image.len - 4) return error.CorruptFile;
        return r;
    }

    pub fn integrityReceipt(self: Reader) checksum_mod.Receipt {
        const footer = self.image[self.image.len - 4 ..];
        return .{ .size = self.image.len, .crc32 = checksum_mod.Crc32.extend(byte_io.getU32(footer, 0), footer) };
    }
    fn readField(self: Reader, offset: *usize) !Field {
        const h = try take(self.image, offset, 26);
        const count = byte_io.getU64(h, 2);
        const size = byte_io.getU64(h, 10);
        const doc_addresses = try take(self.image, offset, (@as(u64, self.docs) + 1) * 8);
        const slots = std.math.add(u64, count, 1) catch return error.CorruptFile;
        const addr_bytes = std.math.mul(u64, slots, 8) catch return error.CorruptFile;
        const value_addresses = try take(self.image, offset, addr_bytes);
        const data = try take(self.image, offset, size);
        const tree_bytes = try take(self.image, offset, byte_io.getU64(h, 18));
        return .{ .id = byte_io.getU16(h, 0), .docs = self.docs, .doc_addresses = doc_addresses, .value_addresses = value_addresses, .data = data, .tree = if (tree_bytes.len != 0) try spatial.Reader.init(tree_bytes) else null };
    }
    pub fn field(self: Reader, fid: u16) !?Field {
        var offset: usize = header;
        for (0..self.fields) |_| {
            const col = try self.readField(&offset);
            if (col.id == fid) return col;
            if (col.id > fid) return null;
        }
        return null;
    }
};

test "binary docvalues opaque duplicate empty missing and corruption" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var target = byte_io.ListSink{ .list = &out, .gpa = a };
    var w = try Writer.init(target.sink(), 3, 1);
    try w.field(2, &.{ &.{ "\xff\x00", "", "\xff\x00" }, &.{}, &.{""} });
    try w.finish();
    const r = try Reader.init(out.items);
    const col = (try r.field(2)).?;
    const first = try col.row(0);
    try std.testing.expectEqual(@as(usize, 3), first.len());
    try std.testing.expectEqualStrings("\xff\x00", try first.at(0));
    try std.testing.expectEqualStrings("", try first.at(1));
    try std.testing.expectEqualStrings("\xff\x00", try first.at(2));
    try std.testing.expectEqual(@as(usize, 0), (try col.row(1)).len());
    try std.testing.expectEqual(@as(usize, 1), (try col.row(2)).len());
    for (0..out.items.len) |i| try std.testing.expectError(error.CorruptFile, Reader.init(out.items[0..i]));
    // A correct CRC does not excuse a nonmonotone doc-address table.
    std.mem.writeInt(u64, out.items[40..48], 100, .little);
    std.mem.writeInt(u32, out.items[out.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(out.items[0 .. out.items.len - 4]), .little);
    try std.testing.expectError(error.CorruptFile, Reader.init(out.items));
}
