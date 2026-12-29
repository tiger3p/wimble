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
    bytes: []const u8,
    kind: Kind,
    pub fn len(self: Row) usize {
        return byte_io.getU32(self.bytes, 0);
    }
    pub fn number(self: Row, index: usize) error{CorruptFile}!u64 {
        if (self.kind != .numeric or index >= self.len()) return error.CorruptFile;
        return std.mem.readInt(u64, self.bytes[4 + index * 8 ..][0..8], .little);
    }
    pub fn value(self: Row, index: usize) error{CorruptFile}![]const u8 {
        if (self.kind == .numeric or index >= self.len()) return error.CorruptFile;
        const begin = byte_io.getU32(self.bytes, 4 + index * 4);
        const end = byte_io.getU32(self.bytes, 8 + index * 4);
        return self.bytes[begin..end];
    }
};
pub const Reader = struct {
    image: []const u8,
    kind: Kind,
    field: u16,
    docs: u32,
    rows: u32,
    delta: bool,
    ids_at: usize,
    offsets_at: usize,
    tree: ?spatial.Reader = null,
    pub fn init(image: []const u8) !Reader {
        if (image.len < header + 20 or byte_io.getU32(image, 0) != magic or byte_io.getU16(image, 4) != 3 or image[6] > @backingInt(Kind.binary) or image[7] > 3) return error.CorruptFile;
        const with_tree = image[7] & 2 != 0;
        const footer: usize = 20;
        if (image.len < header + footer + 8) return error.CorruptFile;
        const end = image.len - 4;

        if (checksum_mod.Crc32.hash(image[0..end]) != byte_io.getU32(image, end)) return error.CorruptFile;
        const table = std.mem.readInt(u64, image[image.len - 12 ..][0..8], .little);
        if (table < header or table > image.len - footer) return error.CorruptFile;
        const row_end = byte_io.getU64(image, image.len - 20);
        if (row_end < header or row_end > table) return error.CorruptFile;
        const rows = byte_io.getU32(image, 14);

        const docs = byte_io.getU32(image, 10);
        const delta = image[7] & 1 != 0;
        if ((!delta and rows != docs) or rows > docs) return error.CorruptFile;
        const ids_bytes: u64 = if (delta) @as(u64, rows) * 4 else 0;
        const offsets_bytes = (@as(u64, rows) + 1) * 8;
        if (ids_bytes + offsets_bytes != image.len - footer - table) return error.CorruptFile;
        var r = Reader{ .image = image, .kind = @fromBackingInt(@intCast(image[6])), .field = byte_io.getU16(image, 8), .docs = docs, .rows = rows, .delta = delta, .ids_at = @intCast(table), .offsets_at = @intCast(table + ids_bytes) };
        if (r.offset(0) != header or r.offset(rows) != row_end) return error.CorruptFile;
        var previous_doc: ?u32 = null;
        for (0..rows) |i| {
            if (delta) {
                const docid = r.doc(@intCast(i));
                if (docid >= docs or (previous_doc != null and docid <= previous_doc.?)) return error.CorruptFile;
                previous_doc = docid;
            }
            const begin = r.offset(i);
            const finish = r.offset(i + 1);
            if (begin > finish or finish > row_end or finish - begin < 4) return error.CorruptFile;
            const row = Row{ .bytes = image[@intCast(begin)..@intCast(finish)], .kind = r.kind };
            if (r.kind == .numeric) {
                if (4 + @as(u64, row.len()) * 8 != row.bytes.len) return error.CorruptFile;
                var prev: ?u64 = null;
                for (0..row.len()) |j| {
                    const value = try row.number(j);
                    if (prev != null and value < prev.?) return error.CorruptFile;
                    prev = value;
                }
            } else {
                const table_end = 4 + (@as(u64, row.len()) + 1) * 4;
                if (table_end > row.bytes.len or byte_io.getU32(row.bytes, 4) != table_end) return error.CorruptFile;
                var previous: usize = @intCast(table_end);
                var prev: ?[]const u8 = null;
                for (0..row.len()) |j| {
                    const next = byte_io.getU32(row.bytes, 8 + j * 4);
                    if (next < previous or next > row.bytes.len) return error.CorruptFile;
                    const value = row.bytes[previous..next];
                    if (r.kind == .strings) {
                        if (!std.unicode.utf8ValidateSlice(value) or (prev != null and std.mem.order(u8, prev.?, value) != .lt)) return error.CorruptFile;
                        prev = value;
                    }
                    previous = next;
                }
                if (previous != row.bytes.len) return error.CorruptFile;
            }
        }
        if (!with_tree and row_end != table) return error.CorruptFile;
        if (with_tree) {
            if (r.kind != .binary) return error.CorruptFile;
            const tree = try spatial.Reader.init(image[@intCast(row_end)..@intCast(table)]);
            if (tree.docs != docs) return error.CorruptFile;
            try tree.validateStructure();
            var point: usize = 0;
            for (0..rows) |i| {
                const row = r.rowAt(@intCast(i));
                for (0..row.len()) |j| {
                    try execution_mod.charge(tree.tuple_bytes + 1);
                    if (point >= tree.count) return error.CorruptFile;
                    const stored = tree.pointOrdinal(point);
                    const source = tree.spec.coordinates(try row.value(j)) catch return error.CorruptFile;
                    if (stored.doc != r.doc(@intCast(i)) or !std.mem.eql(u8, stored.value, source)) return error.CorruptFile;
                    point += 1;
                }
            }
            if (point != tree.count) return error.CorruptFile;
            r.tree = tree;
        }
        return r;
    }
    fn offset(self: Reader, row: usize) u64 {
        return std.mem.readInt(u64, self.image[self.offsets_at + row * 8 ..][0..8], .little);
    }
    pub fn doc(self: Reader, row: u32) u32 {
        return if (self.delta) byte_io.getU32(self.image, self.ids_at + @as(usize, row) * 4) else row;
    }
    pub fn rowAt(self: Reader, row: u32) Row {
        return .{ .bytes = self.image[@intCast(self.offset(row))..@intCast(self.offset(@as(usize, row) + 1))], .kind = self.kind };
    }
    pub fn find(self: Reader, docid: u32) ?Row {
        return self.rowAt(self.findOrdinal(docid) orelse return null);
    }
    /// Select an immutable row once; consumers retaining a validated source may
    /// address its values directly by this ordinal for the call's lifetime.
    pub fn findOrdinal(self: Reader, docid: u32) ?u32 {
        if (docid >= self.docs) return null;
        if (!self.delta) return docid;
        var low: u32 = 0;
        var high = self.rows;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.doc(mid) < docid) low = mid + 1 else high = mid;
        }
        return if (low < self.rows and self.doc(low) == docid) low else null;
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
    fn bytes(self: *@This(), value: []const u8) !void {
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
    try self.integer(u32, @intCast(row.len()));
    var offset = std.math.mul(usize, row.len() + 1, 4) catch return error.FieldTooLong;
    offset = std.math.add(usize, offset, 4) catch return error.FieldTooLong;
    if (offset > std.math.maxInt(u32)) return error.FieldTooLong;
    try self.integer(u32, @intCast(offset));
    for (0..row.len()) |i| {
        const value = try row.at(i);
        offset = std.math.add(usize, offset, value.len) catch return error.FieldTooLong;
        if (offset > std.math.maxInt(u32)) return error.FieldTooLong;
        try self.integer(u32, @intCast(offset));
    }
    for (0..row.len()) |i| {
        const value = try row.at(i);
        try execution_mod.charge(value.len + 1);
        try self.bytes(value);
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
    fn bytes(self: *Writer, value: []const u8) !void {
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
