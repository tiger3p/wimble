//! Direct binary docvalues: opaque bytes, ordered per-document lists, duplicates retained.
//! Empty row is missing; a row containing an empty byte string is present.
const byte_io = @import("../storage/io.zig");
const checksum_mod = @import("../storage/checksum.zig");
const execution_mod = @import("../runtime/execution.zig");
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
    pub const FieldStream = struct {
        writer: *Writer,
        fid: u16,
        count: u64,
        total: u64,
        tree_len: usize,
        doc_addrs_written: u64 = 0,
        next_doc_addr: u64 = 0,
        val_addrs_written: u64 = 0,
        next_val_addr: u64 = 0,
        bytes_written: u64 = 0,

        pub fn writeDocLen(self: *FieldStream, row_len: usize) !void {
            if (self.doc_addrs_written >= self.writer.docs) return error.CorruptFile;
            try self.writer.integer(u64, self.next_doc_addr);
            self.next_doc_addr = std.math.add(u64, self.next_doc_addr, row_len) catch return error.FieldTooLong;
            self.doc_addrs_written += 1;
        }

        pub fn finishDocAddresses(self: *FieldStream) !void {
            if (self.doc_addrs_written != self.writer.docs or self.next_doc_addr != self.count) return error.CorruptFile;
            try self.writer.integer(u64, self.next_doc_addr);
            self.doc_addrs_written += 1;
        }

        pub fn writeValueLen(self: *FieldStream, val_len: usize) !void {
            if (self.doc_addrs_written != @as(u64, self.writer.docs) + 1 or self.val_addrs_written >= self.count) return error.CorruptFile;
            try self.writer.integer(u64, self.next_val_addr);
            self.next_val_addr = std.math.add(u64, self.next_val_addr, val_len) catch return error.FieldTooLong;
            self.val_addrs_written += 1;
        }

        pub fn finishValueAddresses(self: *FieldStream) !void {
            if (self.val_addrs_written != self.count or self.next_val_addr != self.total) return error.CorruptFile;
            try self.writer.integer(u64, self.next_val_addr);
            self.val_addrs_written += 1;
        }

        pub fn bytes(self: *FieldStream, chunk: []const u8) !void {
            if (self.val_addrs_written != self.count + 1) return error.CorruptFile;
            const next = std.math.add(u64, self.bytes_written, chunk.len) catch return error.CorruptFile;
            if (next > self.total) return error.CorruptFile;
            try self.writer.bytes(chunk);
            self.bytes_written = next;
        }

        pub fn finish(self: *FieldStream, tree: []const u8) !void {
            if (self.val_addrs_written != self.count + 1 or self.bytes_written != self.total or tree.len != self.tree_len) return error.CorruptFile;
            try self.writer.bytes(tree);
            self.writer.previous = self.fid;
            self.writer.written += 1;
        }
    };

    pub fn beginField(w: *Writer, fid: u16, count: u64, total: u64, tree_len: usize) !FieldStream {
        if (w.finished or w.written == w.fields) return error.CorruptFile;
        if (w.previous) |p| if (fid <= p) return error.CorruptFile;
        try w.integer(u16, fid);
        try w.integer(u64, count);
        try w.integer(u64, total);
        try w.integer(u64, tree_len);
        return .{ .writer = w, .fid = fid, .count = count, .total = total, .tree_len = tree_len };
    }

    fn writeField(w: *Writer, fid: u16, rows: []const []const []const u8, tree: []const u8) !void {
        if (rows.len != w.docs) return error.CorruptFile;
        var count: u64 = 0;
        var total: u64 = 0;
        for (rows) |row| {
            count = std.math.add(u64, count, row.len) catch return error.FieldTooLong;
            for (row) |v| total = std.math.add(u64, total, v.len) catch return error.FieldTooLong;
        }
        var stream = try w.beginField(fid, count, total, tree.len);
        for (rows) |row| try stream.writeDocLen(row.len);
        try stream.finishDocAddresses();
        for (rows) |row| for (row) |v| try stream.writeValueLen(v.len);
        try stream.finishValueAddresses();
        for (rows) |row| for (row) |v| try stream.bytes(v);
        try stream.finish(tree);
    }
    pub fn finish(w: *Writer) !void {
        if (w.finished or w.written != w.fields) return error.CorruptFile;
        try w.sink.u32v(w.crc.final());
        w.finished = true;
    }
};
pub const ValueSpan = struct {
    source: byte_io.ByteSource,
    offset: u64,
    len: u64,
};
pub const Values = struct {
    addresses: []const u8 = &.{},
    data: []const u8 = &.{},
    paged: ?struct { file: byte_io.PagedFile, addr_off: u64, count: usize, data_off: u64, data_len: u64 } = null,
    pub fn len(self: Values) usize {
        if (self.paged) |p| return p.count;
        return self.addresses.len / 8 - 1;
    }
    fn bounds(self: Values, index: usize) !struct { start: u64, end: u64 } {
        if (index >= self.len()) return error.InvalidValueIndex;
        if (self.paged) |p| {
            var pair: [16]u8 = undefined;
            p.file.readExact(p.addr_off + @as(u64, index) * 8, &pair) catch return error.CorruptFile;
            const start = byte_io.getU64(&pair, 0);
            const end = byte_io.getU64(&pair, 8);
            if (end < start or end > p.data_len) return error.CorruptFile;
            return .{ .start = start, .end = end };
        }
        const start = byte_io.getU64(self.addresses, index * 8);
        const end = byte_io.getU64(self.addresses, (index + 1) * 8);
        if (end < start or end > self.data.len) return error.CorruptFile;
        return .{ .start = start, .end = end };
    }
    pub fn valueSpan(self: Values, index: usize) !ValueSpan {
        const b = try self.bounds(index);
        if (self.paged) |p| return .{ .source = .{ .file = p.file }, .offset = p.data_off + b.start, .len = b.end - b.start };
        return .{ .source = .{ .slice = self.data }, .offset = b.start, .len = b.end - b.start };
    }
    pub fn byteLen(self: Values, index: usize) !usize {
        const b = try self.bounds(index);
        return std.math.cast(usize, b.end - b.start) orelse error.CorruptFile;
    }
    pub fn readInto(self: Values, index: usize, dst: []u8) ![]const u8 {
        const b = try self.bounds(index);
        const vlen = std.math.cast(usize, b.end - b.start) orelse return error.CorruptFile;
        if (dst.len < vlen) return error.CorruptFile;
        if (self.paged) |p| {
            p.file.readExact(p.data_off + b.start, dst[0..vlen]) catch return error.CorruptFile;
            return dst[0..vlen];
        }
        @memcpy(dst[0..vlen], self.data[@intCast(b.start)..@intCast(b.end)]);
        return dst[0..vlen];
    }
    pub fn readCoordinates(self: Values, index: usize, spec: spatial.Spec, buf: *[128]u8) ![]const u8 {
        const b = try self.bounds(index);
        const vlen = b.end - b.start;
        const width = @as(usize, spec.dimensions) * spec.bytes_per_axis;
        if (self.paged) |p| {
            if (vlen < width or (!spec.prefix and vlen != width)) return error.CorruptFile;
            p.file.readExact(p.data_off + b.start, buf[0..width]) catch return error.CorruptFile;
            return buf[0..width];
        }
        return spec.coordinates(self.data[@intCast(b.start)..@intCast(b.end)]) catch error.CorruptFile;
    }
    pub fn emitTo(self: Values, index: usize, target: anytype) !void {
        const b = try self.bounds(index);
        const vlen = std.math.cast(usize, b.end - b.start) orelse return error.CorruptFile;
        try execution_mod.charge(vlen + 1);
        if (self.paged) |p| {
            const src = byte_io.ByteSource{ .file = p.file };
            try src.emitRange(p.data_off + b.start, vlen, target);
            return;
        }
        try target.bytes(self.data[@intCast(b.start)..@intCast(b.end)]);
    }
    pub fn at(self: Values, a: A, index: usize) ![]const u8 {
        const b = try self.bounds(index);
        if (self.paged) |p| {
            const vlen = std.math.cast(usize, b.end - b.start) orelse return error.CorruptFile;
            const out = try a.alloc(u8, vlen);
            errdefer a.free(out);
            p.file.readExact(p.data_off + b.start, out) catch return error.CorruptFile;
            return out;
        }
        return self.data[@intCast(b.start)..@intCast(b.end)];
    }
};
pub const Field = struct {
    id: u16,
    docs: u32,
    doc_addresses: []const u8 = &.{},
    value_addresses: []const u8 = &.{},
    data: []const u8 = &.{},
    paged: ?struct { file: byte_io.PagedFile, doc_addr_off: u64, val_addr_off: u64, count: u64, data_off: u64, data_len: u64 } = null,
    tree: ?spatial.Reader = null,
    pub fn valueCount(self: Field) u64 {
        if (self.paged) |p| return p.count;
        return self.value_addresses.len / 8 - 1;
    }
    pub fn docRange(self: Field, doc: u32) !struct { start: u64, end: u64 } {
        if (doc >= self.docs) return error.InvalidDocument;
        if (self.paged) |p| {
            var pair: [16]u8 = undefined;
            p.file.readExact(p.doc_addr_off + @as(u64, doc) * 8, &pair) catch return error.CorruptFile;
            const start = byte_io.getU64(&pair, 0);
            const end = byte_io.getU64(&pair, 8);
            if (end < start or end > p.count) return error.CorruptFile;
            return .{ .start = start, .end = end };
        }
        const start = byte_io.getU64(self.doc_addresses, @as(usize, doc) * 8);
        const end = byte_io.getU64(self.doc_addresses, (@as(usize, doc) + 1) * 8);
        if (end < start or end >= self.value_addresses.len / 8) return error.CorruptFile;
        return .{ .start = start, .end = end };
    }
    pub fn row(self: Field, doc: u32) !Values {
        const range = try self.docRange(doc);
        if (self.paged) |p| {
            const n = std.math.cast(usize, range.end - range.start) orelse return error.CorruptFile;
            return .{ .paged = .{ .file = p.file, .addr_off = p.val_addr_off + range.start * 8, .count = n, .data_off = p.data_off, .data_len = p.data_len } };
        }
        return .{ .addresses = self.value_addresses[@as(usize, @intCast(range.start)) * 8 .. (@as(usize, @intCast(range.end)) + 1) * 8], .data = self.data };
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
fn takeSpan(limit: usize, offset: *usize, count: u64) !struct { off: usize, len: usize } {
    if (offset.* > limit or count > limit - offset.*) return error.CorruptFile;
    const start = offset.*;
    const n: usize = @intCast(count);
    offset.* += n;
    return .{ .off = start, .len = n };
}
fn checkAddressesSource(source: byte_io.ByteSource, addr_off: u64, addr_bytes: u64, sentinel: u64) !void {
    if (addr_bytes < 8 or addr_bytes % 8 != 0) return error.CorruptFile;
    if (source.sliceOrNull()) |img| {
        const start: usize = @intCast(addr_off);
        const end: usize = @intCast(addr_off + addr_bytes);
        const bytes = img[start..end];
        if (byte_io.getU64(bytes, 0) != 0 or byte_io.getU64(bytes, bytes.len - 8) != sentinel) return error.CorruptFile;
        var previous: u64 = 0;
        for (0..bytes.len / 8) |i| {
            const next = byte_io.getU64(bytes, i * 8);
            if (next < previous or next > sentinel) return error.CorruptFile;
            previous = next;
        }
        return;
    }
    const entries = addr_bytes / 8;
    if ((try source.readU64(addr_off)) != 0 or (try source.readU64(addr_off + addr_bytes - 8)) != sentinel) return error.CorruptFile;
    var previous: u64 = 0;
    var idx: u64 = 0;
    var buf: [256 * 8]u8 = undefined;
    while (idx < entries) {
        const batch: usize = @intCast(@min(@as(u64, 256), entries - idx));
        try source.readExact(addr_off + idx * 8, buf[0 .. batch * 8]);
        for (0..batch) |i| {
            const next = byte_io.getU64(&buf, i * 8);
            if (next < previous or next > sentinel) return error.CorruptFile;
            previous = next;
        }
        idx += batch;
    }
}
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
        const version = byte_io.getU16(&hdr, 6);
        var footer: [4]u8 = undefined;
        try source.readExact(total - 4, &footer);
        const body_crc = try source.crc32Range(0, total - 4);
        if (version != 2 or body_crc != byte_io.getU32(&footer, 0)) return error.CorruptFile;
        const r = Reader{
            .source = source,
            .docs = byte_io.getU32(&hdr, 8),
            .fields = byte_io.getU16(&hdr, 12),
            .receipt = .{ .size = total, .crc32 = checksum_mod.Crc32.extend(body_crc, &footer) },
        };
        var offset: usize = header;
        var prev: ?u16 = null;
        for (0..r.fields) |_| {
            const parsed = try r.readFieldWithSpans(&offset);
            const col = parsed.field;
            if (prev) |p| if (col.id <= p) return error.CorruptFile;
            prev = col.id;
            try checkAddressesSource(source, parsed.doc_addr_off, parsed.doc_addr_bytes, parsed.val_count);
            try checkAddressesSource(source, parsed.val_addr_off, parsed.val_addr_bytes, parsed.data_len);
            if (col.tree) |tree| try tree.validate(col);
        }
        if (offset != total - 4) return error.CorruptFile;
        return r;
    }

    pub fn integrityReceipt(self: Reader) checksum_mod.Receipt {
        return self.receipt;
    }
    const ParsedField = struct {
        field: Field,
        doc_addr_off: u64,
        doc_addr_bytes: u64,
        val_addr_off: u64,
        val_addr_bytes: u64,
        val_count: u64,
        data_len: u64,
    };
    fn readFieldWithSpans(self: Reader, offset: *usize) !ParsedField {
        const total = std.math.cast(usize, self.source.len()) orelse return error.CorruptFile;
        const limit = total - 4;
        const hspan = try takeSpan(limit, offset, 26);
        var h: [26]u8 = undefined;
        try self.source.readExact(hspan.off, &h);
        const count = byte_io.getU64(&h, 2);
        const size = byte_io.getU64(&h, 10);
        const doc_addr_span = try takeSpan(limit, offset, (@as(u64, self.docs) + 1) * 8);
        const slots = std.math.add(u64, count, 1) catch return error.CorruptFile;
        const addr_bytes = std.math.mul(u64, slots, 8) catch return error.CorruptFile;
        const val_addr_span = try takeSpan(limit, offset, addr_bytes);
        const data_span = try takeSpan(limit, offset, size);
        const tree_span = try takeSpan(limit, offset, byte_io.getU64(&h, 18));
        const tree = if (tree_span.len != 0) try spatial.Reader.initSource(try self.source.subSource(tree_span.off, tree_span.len)) else null;
        const fld: Field = if (self.source.sliceOrNull()) |img| .{
            .id = byte_io.getU16(&h, 0),
            .docs = self.docs,
            .doc_addresses = img[doc_addr_span.off .. doc_addr_span.off + doc_addr_span.len],
            .value_addresses = img[val_addr_span.off .. val_addr_span.off + val_addr_span.len],
            .data = img[data_span.off .. data_span.off + data_span.len],
            .tree = tree,
        } else .{
            .id = byte_io.getU16(&h, 0),
            .docs = self.docs,
            .paged = .{
                .file = self.source.file,
                .doc_addr_off = doc_addr_span.off,
                .val_addr_off = val_addr_span.off,
                .count = count,
                .data_off = data_span.off,
                .data_len = data_span.len,
            },
            .tree = tree,
        };
        return .{
            .field = fld,
            .doc_addr_off = doc_addr_span.off,
            .doc_addr_bytes = doc_addr_span.len,
            .val_addr_off = val_addr_span.off,
            .val_addr_bytes = val_addr_span.len,
            .val_count = count,
            .data_len = data_span.len,
        };
    }
    fn readField(self: Reader, offset: *usize) !Field {
        return (try self.readFieldWithSpans(offset)).field;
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
    try std.testing.expectEqualStrings("\xff\x00", try first.at(a, 0));
    try std.testing.expectEqualStrings("", try first.at(a, 1));
    try std.testing.expectEqualStrings("\xff\x00", try first.at(a, 2));
    try std.testing.expectEqual(@as(usize, 0), (try col.row(1)).len());
    try std.testing.expectEqual(@as(usize, 1), (try col.row(2)).len());
    for (0..out.items.len) |i| try std.testing.expectError(error.CorruptFile, Reader.init(out.items[0..i]));
    // A correct CRC does not excuse a nonmonotone doc-address table.
    std.mem.writeInt(u64, out.items[40..48], 100, .little);
    std.mem.writeInt(u32, out.items[out.items.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(out.items[0 .. out.items.len - 4]), .little);
    try std.testing.expectError(error.CorruptFile, Reader.init(out.items));
}
