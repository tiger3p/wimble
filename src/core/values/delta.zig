//! Immutable single-field row image. Delta doc IDs are sorted; full bases omit them.
const byte_io = @import("../storage/io.zig");
const checksum_mod = @import("../storage/checksum.zig");
const spatial = @import("../spatial/tree.zig");
const execution_mod = @import("../runtime/execution.zig");

const std = @import("std");

const A = std.mem.Allocator;

pub const Kind = enum(u8) { numeric, strings, binary };
const magic: u32 = 0x57434456;
const header: usize = 18;
pub const Ref = struct {
    field: u16,
    base: u64 = 0,
    delta: u64 = 0,
    pub fn ext(self: Ref, buffer: []u8, stamp: u64) ![]const u8 {
        if (stamp == 0) return error.CorruptFile;
        return std.fmt.bufPrint(buffer, "cv.{d}.{x}", .{ self.field, stamp });
    }
};
pub const Row = struct {
    bytes: []const u8 = &.{},
    paged: ?struct { file: byte_io.PagedFile, begin: u64, end: u64, count: u32 } = null,
    kind: Kind,
    pub fn len(self: Row) usize {
        if (self.paged) |p| return p.count;
        return byte_io.getU32(self.bytes, 0);
    }
    pub fn number(self: Row, index: usize) error{CorruptFile}!u64 {
        if (self.kind != .numeric or index >= self.len()) return error.CorruptFile;
        if (self.paged) |p| {
            const off = p.begin + 4 + @as(u64, index) * 8;
            if (off + 8 > p.end) return error.CorruptFile;
            var buf: [8]u8 = undefined;
            p.file.readExact(off, &buf) catch return error.CorruptFile;
            return std.mem.readInt(u64, &buf, .little);
        }
        return std.mem.readInt(u64, self.bytes[4 + index * 8 ..][0..8], .little);
    }
    fn pagedValueBounds(p: anytype, index: usize) error{CorruptFile}!struct { start: u64, finish: u64 } {
        const off = p.begin + 4 + @as(u64, index) * 4;
        if (off + 8 > p.end) return error.CorruptFile;
        var pair: [8]u8 = undefined;
        p.file.readExact(off, &pair) catch return error.CorruptFile;
        const v_begin: u64 = byte_io.getU32(&pair, 0);
        const v_end: u64 = byte_io.getU32(&pair, 4);
        const row_len = p.end - p.begin;
        if (v_end < v_begin or v_end > row_len) return error.CorruptFile;
        return .{ .start = p.begin + v_begin, .finish = p.begin + v_end };
    }
    pub fn valueSpan(self: Row, index: usize) error{CorruptFile}!struct { source: byte_io.ByteSource, offset: u64, len: u64 } {
        if (self.kind == .numeric or index >= self.len()) return error.CorruptFile;
        if (self.paged) |p| {
            const bounds = try pagedValueBounds(p, index);
            return .{ .source = .{ .file = p.file }, .offset = bounds.start, .len = bounds.finish - bounds.start };
        }
        const begin = byte_io.getU32(self.bytes, 4 + index * 4);
        const end = byte_io.getU32(self.bytes, 8 + index * 4);
        if (end < begin or end > self.bytes.len) return error.CorruptFile;
        return .{ .source = .{ .slice = self.bytes }, .offset = begin, .len = end - begin };
    }
    pub fn byteLen(self: Row, index: usize) error{CorruptFile}!usize {
        if (self.kind == .numeric or index >= self.len()) return error.CorruptFile;
        if (self.paged) |p| {
            const bounds = try pagedValueBounds(p, index);
            return std.math.cast(usize, bounds.finish - bounds.start) orelse error.CorruptFile;
        }
        const begin = byte_io.getU32(self.bytes, 4 + index * 4);
        const end = byte_io.getU32(self.bytes, 8 + index * 4);
        if (end < begin or end > self.bytes.len) return error.CorruptFile;
        return end - begin;
    }
    pub fn readInto(self: Row, index: usize, dst: []u8) error{CorruptFile}![]const u8 {
        if (self.kind == .numeric or index >= self.len()) return error.CorruptFile;
        if (self.paged) |p| {
            const bounds = try pagedValueBounds(p, index);
            const vlen = std.math.cast(usize, bounds.finish - bounds.start) orelse return error.CorruptFile;
            if (dst.len < vlen) return error.CorruptFile;
            p.file.readExact(bounds.start, dst[0..vlen]) catch return error.CorruptFile;
            return dst[0..vlen];
        }
        const begin = byte_io.getU32(self.bytes, 4 + index * 4);
        const end = byte_io.getU32(self.bytes, 8 + index * 4);
        if (end < begin or end > self.bytes.len or dst.len < end - begin) return error.CorruptFile;
        @memcpy(dst[0 .. end - begin], self.bytes[begin..end]);
        return dst[0 .. end - begin];
    }
    pub fn readCoordinates(self: Row, index: usize, spec: spatial.Spec, buf: *[128]u8) error{CorruptFile}![]const u8 {
        if (self.kind == .numeric or index >= self.len()) return error.CorruptFile;
        const width = @as(usize, spec.dimensions) * spec.bytes_per_axis;
        if (self.paged) |p| {
            const bounds = try pagedValueBounds(p, index);
            const vlen = bounds.finish - bounds.start;
            if (vlen < width or (!spec.prefix and vlen != width)) return error.CorruptFile;
            p.file.readExact(bounds.start, buf[0..width]) catch return error.CorruptFile;
            return buf[0..width];
        }
        const begin = byte_io.getU32(self.bytes, 4 + index * 4);
        const end = byte_io.getU32(self.bytes, 8 + index * 4);
        if (end < begin or end > self.bytes.len) return error.CorruptFile;
        return spec.coordinates(self.bytes[begin..end]) catch error.CorruptFile;
    }
    pub fn emitTo(self: Row, index: usize, target: anytype) !void {
        if (self.kind == .numeric or index >= self.len()) return error.CorruptFile;
        if (self.paged) |p| {
            const bounds = try pagedValueBounds(p, index);
            const vlen = std.math.cast(usize, bounds.finish - bounds.start) orelse return error.CorruptFile;
            try execution_mod.charge(vlen + 1);
            const src = byte_io.ByteSource{ .file = p.file };
            try src.emitRange(bounds.start, vlen, target);
            return;
        }
        const begin = byte_io.getU32(self.bytes, 4 + index * 4);
        const end = byte_io.getU32(self.bytes, 8 + index * 4);
        if (end < begin or end > self.bytes.len) return error.CorruptFile;
        const slice = self.bytes[begin..end];
        try execution_mod.charge(slice.len + 1);
        try target.bytes(slice);
    }
    pub fn value(self: Row, a: A, index: usize) ![]const u8 {
        if (self.kind == .numeric or index >= self.len()) return error.CorruptFile;
        if (self.paged) |p| {
            const bounds = try pagedValueBounds(p, index);
            const vlen = std.math.cast(usize, bounds.finish - bounds.start) orelse return error.CorruptFile;
            const out = try a.alloc(u8, vlen);
            errdefer a.free(out);
            p.file.readExact(bounds.start, out) catch return error.CorruptFile;
            return out;
        }
        const begin = byte_io.getU32(self.bytes, 4 + index * 4);
        const end = byte_io.getU32(self.bytes, 8 + index * 4);
        if (end < begin or end > self.bytes.len) return error.CorruptFile;
        return self.bytes[begin..end];
    }
};
pub const Reader = struct {
    source: byte_io.ByteSource = .{ .slice = &.{} },
    kind: Kind,
    field: u16,
    docs: u32,
    rows: u32,
    delta: bool,
    ids_at: usize,
    offsets_at: usize,
    tree: ?spatial.Reader = null,
    receipt: checksum_mod.Receipt = .{ .size = 0, .crc32 = 0 },
    pub fn init(image: []const u8) !Reader {
        return initSource(.fromSlice(image));
    }
    pub fn initSource(source: byte_io.ByteSource) !Reader {
        const total = std.math.cast(usize, source.len()) orelse return error.CorruptFile;
        const footer: usize = 20;
        if (total < header + footer + 8) return error.CorruptFile;
        var hdr: [header]u8 = undefined;
        try source.readExact(0, &hdr);
        if (byte_io.getU32(&hdr, 0) != magic or byte_io.getU16(&hdr, 4) != 3 or hdr[6] > @backingInt(Kind.binary) or hdr[7] > 3) return error.CorruptFile;
        const with_tree = hdr[7] & 2 != 0;
        const end = total - 4;
        var tail: [footer]u8 = undefined;
        try source.readExact(total - footer, &tail);
        const expected_crc = byte_io.getU32(&tail, footer - 4);
        const body_crc = try source.crc32Range(0, end);
        if (body_crc != expected_crc) return error.CorruptFile;
        const table = std.mem.readInt(u64, tail[8..16], .little);
        if (table < header or table > total - footer) return error.CorruptFile;
        const row_end = byte_io.getU64(&tail, 0);
        if (row_end < header or row_end > table) return error.CorruptFile;
        const rows = byte_io.getU32(&hdr, 14);
        const docs = byte_io.getU32(&hdr, 10);
        const delta = hdr[7] & 1 != 0;
        if ((!delta and rows != docs) or rows > docs) return error.CorruptFile;
        const ids_bytes: u64 = if (delta) @as(u64, rows) * 4 else 0;
        const offsets_bytes = (@as(u64, rows) + 1) * 8;
        if (ids_bytes + offsets_bytes != total - footer - table) return error.CorruptFile;
        var r = Reader{
            .source = source,
            .kind = @fromBackingInt(@intCast(hdr[6])),
            .field = byte_io.getU16(&hdr, 8),
            .docs = docs,
            .rows = rows,
            .delta = delta,
            .ids_at = @intCast(table),
            .offsets_at = @intCast(table + ids_bytes),
            .receipt = .{ .size = total, .crc32 = checksum_mod.Crc32.extend(body_crc, tail[footer - 4 .. footer]) },
        };
        if ((try r.offsetChecked(0)) != header or (try r.offsetChecked(rows)) != row_end) return error.CorruptFile;
        var previous_doc: ?u32 = null;
        for (0..rows) |i| {
            if (delta) {
                const docid = try r.doc(@intCast(i));
                if (docid >= docs or (previous_doc != null and docid <= previous_doc.?)) return error.CorruptFile;
                previous_doc = docid;
            }
            const begin = try r.offsetChecked(i);
            const finish = try r.offsetChecked(i + 1);
            if (begin > finish or finish > row_end or finish - begin < 4) return error.CorruptFile;
            const row = try r.rowAt(@intCast(i));
            if (r.kind == .numeric) {
                if (4 + @as(u64, row.len()) * 8 != finish - begin) return error.CorruptFile;
                var prev: ?u64 = null;
                for (0..row.len()) |j| {
                    const value = try row.number(j);
                    if (prev != null and value < prev.?) return error.CorruptFile;
                    prev = value;
                }
            } else {
                const row_byte_len = finish - begin;
                const table_end = 4 + (@as(u64, row.len()) + 1) * 4;
                if (table_end > row_byte_len or (try source.readU32(begin + 4)) != table_end) return error.CorruptFile;
                var previous: u64 = table_end;
                var prev_span: ?struct { off: u64, len: u64 } = null;
                for (0..row.len()) |j| {
                    const next: u64 = try source.readU32(begin + 8 + @as(u64, j) * 4);
                    if (next < previous or next > row_byte_len) return error.CorruptFile;
                    const v_off = begin + previous;
                    const v_len = next - previous;
                    if (r.kind == .strings) {
                        if (!try source.validateUtf8Range(v_off, v_len)) return error.CorruptFile;
                        if (prev_span) |ps| {
                            if ((try source.compareRanges(ps.off, ps.len, v_off, v_len)) != .lt) return error.CorruptFile;
                        }
                        prev_span = .{ .off = v_off, .len = v_len };
                    }
                    previous = next;
                }
                if (previous != row_byte_len) return error.CorruptFile;
            }
        }
        if (!with_tree and row_end != table) return error.CorruptFile;
        if (with_tree) {
            if (r.kind != .binary) return error.CorruptFile;
            const tree = try spatial.Reader.initSource(try source.subSource(row_end, table - row_end));
            if (tree.docs != docs) return error.CorruptFile;
            try tree.validateStructure();
            var point: usize = 0;
            var coord_buf: [128]u8 = undefined;
            for (0..rows) |i| {
                const row = try r.rowAt(@intCast(i));
                const row_doc = try r.doc(@intCast(i));
                for (0..row.len()) |j| {
                    try execution_mod.charge(tree.tuple_bytes + 1);
                    if (point >= tree.count) return error.CorruptFile;
                    const stored = try tree.pointOrdinalValue(point);
                    const coord = try row.readCoordinates(j, tree.spec, &coord_buf);
                    if (stored.doc != row_doc or !std.mem.eql(u8, stored.slice(), coord)) return error.CorruptFile;
                    point += 1;
                }
            }
            if (point != tree.count) return error.CorruptFile;
            r.tree = tree;
        }
        return r;
    }
    pub fn integrityReceipt(self: Reader) checksum_mod.Receipt {
        return self.receipt;
    }
    inline fn sliceBytes(self: Reader) ?[]const u8 {
        return self.source.sliceOrNull();
    }
    fn offsetChecked(self: Reader, row: usize) error{CorruptFile}!u64 {
        const off = self.offsets_at + row * 8;
        if (self.sliceBytes()) |img| {
            if (off + 8 > img.len) return error.CorruptFile;
            return std.mem.readInt(u64, img[off..][0..8], .little);
        }
        return self.source.readU64(off) catch error.CorruptFile;
    }
    pub fn doc(self: Reader, row: u32) error{CorruptFile}!u32 {
        if (!self.delta) return row;
        const off = self.ids_at + @as(usize, row) * 4;
        if (self.sliceBytes()) |img| {
            if (off + 4 > img.len) return error.CorruptFile;
            return byte_io.getU32(img, off);
        }
        return self.source.readU32(off) catch error.CorruptFile;
    }
    pub fn rowAt(self: Reader, row: u32) error{CorruptFile}!Row {
        if (row >= self.rows) return error.CorruptFile;
        const begin = try self.offsetChecked(row);
        const finish = try self.offsetChecked(@as(usize, row) + 1);
        if (begin > finish or finish - begin < 4) return error.CorruptFile;
        if (self.sliceBytes()) |img| {
            if (finish > img.len) return error.CorruptFile;
            return .{ .bytes = img[@intCast(begin)..@intCast(finish)], .kind = self.kind };
        }
        const count = self.source.readU32(begin) catch return error.CorruptFile;
        return .{ .paged = .{ .file = self.source.file, .begin = begin, .end = finish, .count = count }, .kind = self.kind };
    }
    pub fn find(self: Reader, docid: u32) error{CorruptFile}!?Row {
        return try self.rowAt((try self.findOrdinal(docid)) orelse return null);
    }
    pub fn rowPresent(self: Reader, docid: u32) error{CorruptFile}!?bool {
        const ord = (try self.findOrdinal(docid)) orelse return null;
        const row = try self.rowAt(ord);
        return row.len() != 0;
    }
    /// Select an immutable row once; consumers retaining a validated source may
    /// address its values directly by this ordinal for the call's lifetime.
    pub fn findOrdinal(self: Reader, docid: u32) error{CorruptFile}!?u32 {
        if (docid >= self.docs) return null;
        if (!self.delta) return docid;
        var low: u32 = 0;
        var high = self.rows;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if ((try self.doc(mid)) < docid) low = mid + 1 else high = mid;
        }
        return if (low < self.rows and (try self.doc(low)) == docid) low else null;
    }
};
/// The same row encoder serves immutable RAM rows and on-disk column images.
/// The caller owns the sink, allocation/work limits and input row lifetime.
pub fn encodeNumericRow(sink: *byte_io.Sink, row: anytype) !void {
    if (row.len() > std.math.maxInt(u32)) return error.FieldTooLong;
    var target = RowTarget{ .sink = sink };
    try emitNumeric(&target, row);
}
pub fn encodeBinaryRow(sink: *byte_io.Sink, row: anytype) !void {
    if (row.len() > std.math.maxInt(u32)) return error.FieldTooLong;
    var target = RowTarget{ .sink = sink };
    try emitBinary(&target, row);
}
const RowTarget = struct {
    sink: *byte_io.Sink,
    pub fn bytes(self: *@This(), value: []const u8) !void {
        try self.sink.bytes(value);
    }
    fn integer(self: *@This(), comptime T: type, value: T) !void {
        var buffer: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buffer, value, .little);
        try self.bytes(&buffer);
    }
};
fn emitNumeric(self: anytype, row: anytype) !void {
    try self.integer(u32, @intCast(row.len()));
    for (0..row.len()) |i| {
        try execution_mod.charge(1);
        try self.integer(u64, try row.at(i));
    }
}
fn emitBinary(self: anytype, row: anytype) !void {
    const RowT = @TypeOf(row);
    const can_stream = comptime (@hasDecl(RowT, "byteLen") and @hasDecl(RowT, "emitTo"));
    try self.integer(u32, @intCast(row.len()));
    var offset = std.math.mul(usize, row.len() + 1, 4) catch return error.FieldTooLong;
    offset = std.math.add(usize, offset, 4) catch return error.FieldTooLong;
    if (offset > std.math.maxInt(u32)) return error.FieldTooLong;
    try self.integer(u32, @intCast(offset));
    for (0..row.len()) |i| {
        const vlen = if (can_stream) try row.byteLen(i) else (try row.at(i)).len;
        offset = std.math.add(usize, offset, vlen) catch return error.FieldTooLong;
        if (offset > std.math.maxInt(u32)) return error.FieldTooLong;
        try self.integer(u32, @intCast(offset));
    }
    for (0..row.len()) |i| {
        if (can_stream) {
            try row.emitTo(i, self);
        } else {
            const value = try row.at(i);
            try execution_mod.charge(value.len + 1);
            try self.bytes(value);
        }
    }
}

/// Owns staging offsets and borrows the sink/ids through completion. After an
/// error that changes output, discard the sink and deinit rather than retry.
pub const Writer = struct {
    allocator: A,
    sink: byte_io.Sink,
    kind: Kind,
    rows: u32,
    written: u32 = 0,
    docs: u32,
    with_tree: bool = false,
    ids: ?[]const u32,
    offsets: std.ArrayList(u64) = .empty,
    crc: checksum_mod.Crc32 = .init(),
    finished: bool = false,
    pub fn init(a: A, sink: byte_io.Sink, kind: Kind, field: u16, docs: u32, ids: ?[]const u32) !Writer {
        return initLayout(a, sink, kind, field, docs, ids, false);
    }
    pub fn initSpatial(a: A, sink: byte_io.Sink, field: u16, docs: u32, ids: ?[]const u32) !Writer {
        return initLayout(a, sink, .binary, field, docs, ids, true);
    }
    fn initLayout(a: A, sink: byte_io.Sink, kind: Kind, field: u16, docs: u32, ids: ?[]const u32, with_tree: bool) !Writer {
        if (sink.pos != 0 or (ids != null and ids.?.len > docs)) return error.CorruptFile;
        var w = Writer{ .allocator = a, .sink = sink, .kind = kind, .docs = docs, .with_tree = with_tree, .rows = if (ids) |v| @intCast(v.len) else docs, .ids = ids };
        try w.integer(u32, magic);
        try w.integer(u16, 3);
        try w.bytes(&.{ @backingInt(kind), @as(u8, @intFromBool(ids != null)) | (if (with_tree) @as(u8, 2) else 0) });
        try w.integer(u16, field);
        try w.integer(u32, docs);
        try w.integer(u32, w.rows);
        return w;
    }
    pub fn deinit(self: *Writer) void {
        self.offsets.deinit(self.allocator);
    }
    pub fn bytes(self: *Writer, value: []const u8) !void {
        try self.sink.bytes(value);
        self.crc.update(value);
    }
    fn integer(self: *Writer, comptime T: type, value: T) !void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, value, .little);
        try self.bytes(&buf);
    }
    pub fn numeric(self: *Writer, row: anytype) !void {
        if (self.kind != .numeric or self.written >= self.rows or row.len() > std.math.maxInt(u32)) return error.CorruptFile;
        try self.offsets.append(self.allocator, self.sink.pos);
        try emitNumeric(self, row);
        self.written += 1;
    }
    pub fn binary(self: *Writer, row: anytype) !void {
        if (self.kind == .numeric or self.written >= self.rows or row.len() > std.math.maxInt(u32)) return error.CorruptFile;
        try self.offsets.append(self.allocator, self.sink.pos);
        try emitBinary(self, row);
        self.written += 1;
    }
    pub fn finish(self: *Writer) !void {
        if (self.finished or self.with_tree) return error.CorruptFile;
        try self.finishImage(&.{});
    }
    /// Point slices are borrowed only during this call; input order must equal row/value order.
    pub fn finishSpatial(self: *Writer, spec: spatial.Spec, points: []const spatial.Point) !void {
        if (self.finished or !self.with_tree or self.kind != .binary) return error.CorruptFile;
        const tree = try spatial.buildPoints(self.allocator, spec, self.docs, points, .{});
        defer self.allocator.free(tree);
        try self.finishImage(tree);
    }
    fn finishImage(self: *Writer, tree: []const u8) !void {
        if (self.written != self.rows) return error.CorruptFile;
        const row_end = self.sink.pos;
        try self.offsets.append(self.allocator, row_end);
        try self.bytes(tree);
        const at = self.sink.pos;
        if (self.ids) |ids| for (ids) |doc| try self.integer(u32, doc);
        for (self.offsets.items) |offset| try self.integer(u64, offset);
        try self.integer(u64, row_end);
        try self.integer(u64, at);
        try self.sink.u32v(self.crc.final());
        self.finished = true;
    }
};

test "delta writer completion seals base delta and spatial images" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |with_tree| for ([_]?[]const u32{ null, &.{} }) |ids| {
        var image: std.ArrayList(u8) = .empty;
        defer image.deinit(a);
        var sink = byte_io.ListSink{ .list = &image, .gpa = a };
        var writer = if (with_tree)
            try Writer.initSpatial(a, sink.sink(), 0, 0, ids)
        else
            try Writer.init(a, sink.sink(), .numeric, 0, 0, ids);
        defer writer.deinit();
        const spec = spatial.Spec{ .dimensions = 1, .bytes_per_axis = 4 };
        if (with_tree) try writer.finishSpatial(spec, &.{}) else try writer.finish();
        const sealed = try a.dupe(u8, image.items);
        defer a.free(sealed);
        try std.testing.expectError(error.CorruptFile, writer.finish());
        try std.testing.expectError(error.CorruptFile, writer.finishSpatial(spec, &.{}));
        try std.testing.expectEqualSlices(u8, sealed, image.items);
        const reader = try Reader.init(image.items);
        try std.testing.expectEqual(@as(u32, 0), reader.rows);
        try std.testing.expectEqual(with_tree, reader.tree != null);
    };
}
