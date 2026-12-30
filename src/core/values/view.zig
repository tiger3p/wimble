//! Snapshot-owned field bases and one accumulated delta. Borrowed rows never outlive the reader.

const presence_mod = @import("presence.zig");
const execution_mod = @import("../runtime/execution.zig");
const schema_mod = @import("../model/schema.zig");
const typed_mod = @import("typed.zig");
const spatial_tree_mod = @import("../spatial/tree.zig");
const column_codec = @import("../storage/columns.zig");
const delta = @import("delta.zig");
const image_mod = @import("image.zig");
const PreparedRow = @import("prepared_row.zig").PreparedRow;
const numeric = @import("numeric.zig");
const strings = @import("strings.zig");
const binary = @import("binary.zig");
const directory = @import("../index/catalog/directory.zig");
const byte_io = @import("../storage/io.zig");
const checksum_mod = @import("../storage/checksum.zig");
const json_codec = @import("../json/codec.zig");
const json_options = @import("../json/options.zig");

// Test-only module dependencies.
const formats_mod = @import("../storage/formats.zig");
const test_index_mod = @import("../testing/index.zig");

const std = @import("std");
const A = std.mem.Allocator;

/// Shared borrowed row policy for snapshot and merge input owners.
/// Owner supplies metadata, base readers, presence, column and vector overlays.
/// Ownership/deinitialization remains with Owner; no view allocation or copying.
pub fn Access(comptime Owner: type) type {
    return struct {
        pub fn present(self: *const Owner, field: u16, doc: u32) error{CorruptFile}!bool {
            if (doc >= self.meta.num_docs) return false;
            if (comptime @hasField(Owner, "live_image")) if (self.live_image != null and self.isDeleted(doc)) return false;
            if (try self.columns.rowPresent(field, doc)) |p| return p;
            return presence_mod.contains(self.presence_reader.column(field), doc);
        }
        pub fn numericRow(self: *const Owner, field: u16, doc: u32) !NumericRow {
            if (doc >= self.meta.num_docs) return error.CorruptFile;
            if (comptime @hasField(Owner, "live_image")) if (self.live_image != null and self.isDeleted(doc)) return .empty;
            if (try self.columns.row(field, doc)) |row| {
                if (row.kind != .numeric) return error.CorruptFile;
                return .{ .overlay = row };
            }
            if (!try self.present(field, doc)) return .empty;
            if (self.numeric_reader) |r| if (try r.field(field)) |column| return .{ .stored = try column.row(doc) };
            const r = self.column_reader orelse return error.CorruptFile;
            const column = (try r.columnForField(field)) orelse return error.CorruptFile;
            return .{ .scalar = try r.getValue(column, doc) };
        }
        pub fn stringRow(self: *const Owner, field: u16, doc: u32) !BytesRow {
            if (doc >= self.meta.num_docs) return error.CorruptFile;
            if (comptime @hasField(Owner, "live_image")) if (self.live_image != null and self.isDeleted(doc)) return .empty;
            if (try self.columns.row(field, doc)) |row| {
                if (row.kind != .strings) return error.CorruptFile;
                return .{ .overlay = row };
            }
            const r = self.strings_reader orelse return error.CorruptFile;
            const column = (try r.field(field)) orelse return error.CorruptFile;
            return .{ .strings = .{ .field = column, .ordinals = try column.ordinalsFor(doc) } };
        }
        pub fn binaryRow(self: *const Owner, field: u16, doc: u32) !BytesRow {
            if (doc >= self.meta.num_docs) return error.CorruptFile;
            if (comptime @hasField(Owner, "live_image")) if (self.live_image != null and self.isDeleted(doc)) return .empty;
            if (try self.columns.row(field, doc)) |row| {
                if (row.kind != .binary) return error.CorruptFile;
                return .{ .overlay = row };
            }
            const r = self.binary_reader orelse return error.CorruptFile;
            const column = (try r.field(field)) orelse return error.CorruptFile;
            return .{ .stored = try column.row(doc) };
        }
    };
}

pub const Ref = delta.Ref;
pub const NumericRow = union(enum) {
    empty,
    scalar: u64,
    stored: numeric.Values,
    overlay: delta.Row,
    slice: []const u64,
    pub fn len(self: NumericRow) usize {
        return switch (self) {
            .empty => 0,
            .scalar => 1,
            .stored => |v| v.len(),
            .overlay => |v| v.len(),
            .slice => |v| v.len,
        };
    }
    pub fn at(self: NumericRow, i: usize) !u64 {
        if (i >= self.len()) return error.CorruptFile;
        return switch (self) {
            .empty => unreachable,
            .scalar => |v| v,
            .stored => |v| v.at(i) catch return error.CorruptFile,
            .overlay => |v| try v.number(i),
            .slice => |v| v[i],
        };
    }
    pub fn select(self: NumericRow, selector: numeric.Selector) !?u64 {
        return try self.at(selector.index(self.len()) orelse return null);
    }
    pub fn containsRange(self: NumericRow, low: u64, high: u64) !bool {
        if (self == .scalar) return self.scalar >= low and self.scalar <= high;
        if (self == .empty) return false;
        var begin: usize = 0;
        var end = self.len();
        while (begin < end) {
            try execution_mod.charge(1);
            const mid = begin + (end - begin) / 2;
            if (try self.at(mid) < low) begin = mid + 1 else end = mid;
        }
        return begin < self.len() and try self.at(begin) <= high;
    }
};
pub const BytesRow = union(enum) {
    empty,
    stored: binary.Values,
    strings: struct { field: strings.Field, ordinals: strings.Field.Ordinals },
    overlay: delta.Row,
    slice: []const []const u8,
    pub fn len(self: BytesRow) usize {
        return switch (self) {
            .empty => 0,
            .stored => |v| v.len(),
            .strings => |v| v.ordinals.len(),
            .overlay => |v| v.len(),
            .slice => |v| v.len,
        };
    }
    pub fn byteLen(self: BytesRow, i: usize) error{CorruptFile}!usize {
        if (i >= self.len()) return error.CorruptFile;
        return switch (self) {
            .empty => unreachable,
            .stored => |v| v.byteLen(i) catch error.CorruptFile,
            .strings => |v| v.field.termLen(v.ordinals.at(i) catch return error.CorruptFile),
            .overlay => |v| v.byteLen(i),
            .slice => |v| v[i].len,
        };
    }
    pub fn readInto(self: BytesRow, i: usize, dst: []u8) error{CorruptFile}![]const u8 {
        if (i >= self.len()) return error.CorruptFile;
        return switch (self) {
            .empty => unreachable,
            .stored => |v| v.readInto(i, dst) catch error.CorruptFile,
            .strings => |v| v.field.readTermInto(v.ordinals.at(i) catch return error.CorruptFile, dst),
            .overlay => |v| v.readInto(i, dst),
            .slice => |v| blk: {
                if (dst.len < v[i].len) return error.CorruptFile;
                @memcpy(dst[0..v[i].len], v[i]);
                break :blk dst[0..v[i].len];
            },
        };
    }
    pub fn emitTo(self: BytesRow, i: usize, target: anytype) !void {
        if (i >= self.len()) return error.CorruptFile;
        switch (self) {
            .empty => unreachable,
            .stored => |v| try v.emitTo(i, target),
            .strings => |v| try v.field.emitTermTo(v.ordinals.at(i) catch return error.CorruptFile, target),
            .overlay => |v| try v.emitTo(i, target),
            .slice => |v| {
                try execution_mod.charge(v[i].len + 1);
                try target.bytes(v[i]);
            },
        }
    }
    pub fn at(self: BytesRow, a: A, i: usize) ![]const u8 {
        if (i >= self.len()) return error.CorruptFile;
        return switch (self) {
            .empty => unreachable,
            .stored => |v| v.at(a, i) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.CorruptFile,
            },
            .strings => |v| try v.field.term(a, v.ordinals.at(i) catch return error.CorruptFile),
            .overlay => |v| try v.value(a, i),
            .slice => |v| v[i],
        };
    }
    /// Validate a typed/spatial binary row entry in place (0 heap allocations) and extract its spatial coordinates.
    pub fn readSpatialCoordinatesChecked(self: BytesRow, i: usize, def: schema_mod.FieldDef, spec: spatial_tree_mod.Spec, buf: *[128]u8) ![]const u8 {
        if (i >= self.len()) return error.CorruptFile;
        return switch (self) {
            .empty => unreachable,
            .slice => |v| blk: {
                try typed_mod.validate(def, v[i]);
                const c = try spec.coordinates(v[i]);
                @memcpy(buf[0..c.len], c);
                break :blk buf[0..c.len];
            },
            .stored => |v| blk: {
                const sp = try v.valueSpan(i);
                try typed_mod.validateSpan(def, sp.source, sp.offset, sp.len);
                break :blk try v.readCoordinates(i, spec, buf);
            },
            .overlay => |v| blk: {
                const sp = try v.valueSpan(i);
                try typed_mod.validateSpan(def, sp.source, sp.offset, sp.len);
                break :blk try v.readCoordinates(i, spec, buf);
            },
            .strings => error.CorruptFile,
        };
    }
    /// String rows are already sorted and unique. Binary callers preserve source order.
    pub fn select(self: BytesRow, a: A, selector: strings.Field.Selector) !?[]const u8 {
        return try self.at(a, selector.index(self.len()) orelse return null);
    }
};
pub fn kind(def: schema_mod.FieldDef) delta.Kind {
    if (def.type.isNumeric()) return .numeric;
    if (def.type == .text or def.type == .string) return .strings;
    return .binary;
}
/// Only the row-address layout is retained; JSON never needs a spatial tree.
/// An absent immutable source has present == false, without another allocation.
const JsonSource = struct {
    source: byte_io.ByteSource = .{ .slice = &.{} },
    present: bool = false,
    docs: u32 = 0,
    rows: u32 = 0,
    delta: bool = false,
    ids_at: usize = 0,
    offsets_at: usize = 0,
    fn from(input: ?delta.Reader) JsonSource {
        const r = input orelse return .{};
        return .{ .source = r.source, .present = true, .docs = r.docs, .rows = r.rows, .delta = r.delta, .ids_at = r.ids_at, .offsets_at = r.offsets_at };
    }
    fn reader(self: JsonSource) delta.Reader {
        return .{ .source = self.source, .kind = .binary, .field = 0, .docs = self.docs, .rows = self.rows, .delta = self.delta, .ids_at = self.ids_at, .offsets_at = self.offsets_at };
    }
};
const JsonProofData = struct { base: JsonSource, changes: JsonSource };
/// Created only by Set.open after event decoding validation. A copied handle
/// still addresses these same validated images, never caller-supplied readers.
const JsonProof = opaque {
    fn data(self: *const JsonProof) *const JsonProofData {
        return @ptrCast(@alignCast(self));
    }
    fn row(self: *const JsonProof, doc: u32) !?JsonRow {
        const proof = self.data();
        for ([_]JsonSource{ proof.changes, proof.base }, [_]u1{ 1, 0 }) |source, which| {
            if (!source.present) continue;
            const r = source.reader();
            if (try r.findOrdinal(doc)) |ordinal| return .{ .overlay = .{ .proof = self, .source = which, .ordinal = ordinal, .values = (try r.rowAt(ordinal)).len() } };
        }
        return null;
    }
    fn events(self: *const JsonProof, a: A, source: u1, ordinal: u32, index: usize) !json_codec.RowEvents {
        const proof = self.data();
        const image = if (source == 0) proof.base else proof.changes;
        if (!image.present or ordinal >= image.rows) return error.CorruptFile;
        const r = try image.reader().rowAt(ordinal);
        return .{ .mapped = try json_codec.MappedEvents.init(try r.value(a, index), .{}) };
    }
    fn sourceIterator(self: *const JsonProof, a: A, source: u1, ordinal: u32, index: usize) !json_codec.RowIterator {
        return .{ .events = try self.events(a, source, ordinal, index) };
    }
};
pub const Field = struct {
    ref: Ref,
    base_file: ?directory.BlockReader = null,
    delta_file: ?directory.BlockReader = null,
    base: ?delta.Reader = null,
    changes: ?delta.Reader = null,
    /// Present only after Set.open validates every immutable JSON overlay row.
    json: ?*const JsonProof = null,
    pub fn isMapped(self: *const Field) bool {
        if (self.base_file) |*f| if (f.isMapped()) return true;
        if (self.delta_file) |*f| if (f.isMapped()) return true;
        return false;
    }
    pub fn row(self: *const Field, doc: u32) error{CorruptFile}!?delta.Row {
        if (self.changes) |d| if (try d.find(doc)) |value| return value;
        return if (self.base) |b| try b.find(doc) else null;
    }
    pub fn rowPresent(self: *const Field, doc: u32) error{CorruptFile}!?bool {
        if (self.changes) |d| if (try d.rowPresent(doc)) |p| return p;
        return if (self.base) |b| try b.rowPresent(doc) else null;
    }
    fn deinit(self: *Field, a: A) void {
        if (self.json) |proof| a.destroy(@constCast(proof.data()));
        if (self.base_file) |*f| f.close();
        if (self.delta_file) |*f| f.close();
    }
    pub fn jsonRow(self: *const Field, doc: u32) !?JsonRow {
        return (self.json orelse return error.CorruptFile).row(doc);
    }
    /// Integrity comparison reads each immutable source, including overwritten
    /// rows, through this same owner rather than revalidating its JSON bytes.
    pub fn jsonSourceIterator(self: *const Field, a: A, source: u1, ordinal: u32, index: usize) !json_codec.RowIterator {
        return (self.json orelse return error.CorruptFile).sourceIterator(a, source, ordinal, index);
    }
};

/// One call-scoped JSON row. The overlay capability addresses its owner's own
/// immutable row; callers cannot supply bytes to the trusted decoder. Base rows
/// have no persisted proof and are validated only when actually consumed.
pub const JsonRow = union(enum) {
    empty,
    base: struct { values: binary.Values, options: json_options.Options },
    overlay: struct { proof: *const JsonProof, source: u1, ordinal: u32, values: usize },
    prepared: *const PreparedRow,
    pub fn len(self: @This()) usize {
        return switch (self) {
            .empty => 0,
            .base => |row| row.values.len(),
            .overlay => |row| row.values,
            .prepared => |row| row.row().len(),
        };
    }
    pub fn events(self: @This(), a: A, index: usize) !json_codec.RowEvents {
        return switch (self) {
            .empty => error.CorruptFile,
            .base => |row| blk: {
                const raw = row.values.at(a, index) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.CorruptFile,
                };
                break :blk .{ .checked = try json_codec.Events.init(raw, row.options) };
            },
            .overlay => |row| row.proof.events(a, row.source, row.ordinal, index),
            .prepared => |row| row.jsonEvents(index) catch return error.CorruptFile,
        };
    }
    pub fn jsonIterator(self: @This(), a: A, index: usize) !json_codec.RowIterator {
        return .{ .events = try self.events(a, index) };
    }
};
pub const Set = struct {
    pub fn openHeapBytes(refs: usize, json_refs: usize) !usize {
        return std.math.add(usize, try std.math.mul(usize, refs, @sizeOf(Field)), try std.math.mul(usize, json_refs, @sizeOf(JsonProofData)));
    }
    allocator: A,
    fields: []Field = &.{},
    pub fn open(a: A, dir: *directory.Directory, id: []const u8, docs: u32, refs: []const Ref, schema: *const schema_mod.Schema) !Set {
        const set = Set{ .allocator = a, .fields = try a.alloc(Field, refs.len) };
        var opened: usize = 0;
        errdefer {
            for (set.fields[0..opened]) |*f| f.deinit(a);
            a.free(set.fields);
        }
        for (refs, set.fields) |ref, *opened_field| {
            opened_field.* = .{ .ref = ref };
            opened += 1;
            var name: [64]u8 = undefined;
            if (ref.base != 0) {
                opened_field.base_file = try dir.openBlockReader(id, try ref.ext(&name, ref.base));
                opened_field.base = try delta.Reader.initSource(opened_field.base_file.?.byteSource());
            }
            if (ref.delta != 0) {
                opened_field.delta_file = try dir.openBlockReader(id, try ref.ext(&name, ref.delta));
                opened_field.changes = try delta.Reader.initSource(opened_field.delta_file.?.byteSource());
            }
            if (ref.field >= schema.numFields() or (ref.base == 0 and ref.delta == 0)) return error.CorruptFile;
            const def = schema.field(ref.field);
            for ([_]?delta.Reader{ opened_field.base, opened_field.changes }, 0..) |maybe, ordinal| if (maybe) |r| {
                if (r.docs != docs or r.field != ref.field or r.kind != kind(def) or r.delta != (ordinal == 1)) return error.CorruptFile;
                const expected_tree = binary.spatialSpec(def);
                if ((expected_tree != null) != (r.tree != null)) return error.CorruptFile;
                if (r.tree) |tree| {
                    const expected = expected_tree.?;
                    if (!std.meta.eql(tree.spec, expected)) return error.CorruptFile;
                }

                for (0..r.rows) |row_id| {
                    const value_row = try r.rowAt(@intCast(row_id));
                    if (!def.multi_valued and value_row.len() > 1) return error.CorruptFile;
                    if (def.type.isTypedColumn()) for (0..value_row.len()) |i| {
                        const span = try value_row.valueSpan(i);
                        typed_mod.validateSearchColumnSpan(def, span.source, span.offset, span.len) catch |err| return switch (err) {
                            error.SearchCancelled, error.QueryTooComplex => err,
                            else => error.CorruptFile,
                        };
                    };
                    if (def.type.isNumeric()) for (0..value_row.len()) |i| if (!typed_mod.validNumericEncoding(def.type, try value_row.number(i))) {
                        return error.CorruptFile;
                    };
                }
            };
            if (def.type == .json) {
                const proof = try a.create(JsonProofData);
                proof.* = .{ .base = JsonSource.from(opened_field.base), .changes = JsonSource.from(opened_field.changes) };
                opened_field.json = @ptrCast(proof);
            }
        }
        return set;
    }
    pub fn deinit(self: *Set) void {
        for (self.fields) |*f| f.deinit(self.allocator);
        self.allocator.free(self.fields);
        self.fields = &.{};
    }
    pub fn integrityBytes(self: *const Set, ext: []const u8) ?[]const u8 {
        var name: [64]u8 = undefined;
        for (self.fields) |*f| {
            if (f.ref.base != 0) {
                if (f.ref.ext(&name, f.ref.base)) |base_ext| {
                    if (std.mem.eql(u8, ext, base_ext)) return if (f.base_file) |*bf| bf.slice() else null;
                } else |_| {}
            }
            if (f.ref.delta != 0) {
                if (f.ref.ext(&name, f.ref.delta)) |delta_ext| {
                    if (std.mem.eql(u8, ext, delta_ext)) return if (f.delta_file) |*df| df.slice() else null;
                } else |_| {}
            }
        }
        return null;
    }
    pub fn integrityReceipt(self: *const Set, ext: []const u8) ?checksum_mod.Receipt {
        var name: [64]u8 = undefined;
        for (self.fields) |*f| {
            if (f.ref.base != 0) {
                if (f.ref.ext(&name, f.ref.base)) |base_ext| {
                    if (std.mem.eql(u8, ext, base_ext)) return if (f.base) |r| r.integrityReceipt() else null;
                } else |_| {}
            }
            if (f.ref.delta != 0) {
                if (f.ref.ext(&name, f.ref.delta)) |delta_ext| {
                    if (std.mem.eql(u8, ext, delta_ext)) return if (f.changes) |r| r.integrityReceipt() else null;
                } else |_| {}
            }
        }
        return null;
    }
    pub fn field(self: *const Set, fid: u16) ?Field {
        return if (self.fieldPtr(fid)) |found| found.* else null;
    }
    // Borrow only while this immutable snapshot owns its mapped field readers.
    pub fn fieldPtr(self: *const Set, fid: u16) ?*const Field {
        var low: usize = 0;
        var high = self.fields.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.fields[mid].ref.field < fid) low = mid + 1 else high = mid;
        }
        return if (low < self.fields.len and self.fields[low].ref.field == fid) &self.fields[low] else null;
    }
    pub fn row(self: *const Set, fid: u16, doc: u32) error{CorruptFile}!?delta.Row {
        return if (self.fieldPtr(fid)) |f| try f.row(doc) else null;
    }
    pub fn rowPresent(self: *const Set, fid: u16, doc: u32) error{CorruptFile}!?bool {
        return if (self.fieldPtr(fid)) |f| try f.rowPresent(doc) else null;
    }
    pub fn spatial(self: *const Set, fid: u16, original: ?spatial_tree_mod.Reader, docs: u32) SpatialView {
        const overlay = self.fieldPtr(fid);
        return .{ .docs = docs, .base = if (overlay != null and overlay.?.base != null) overlay.?.base.?.tree else original, .changes = if (overlay) |field_view| field_view.changes else null };
    }
    pub fn has(self: *const Set, fid: u16) bool {
        return self.fieldPtr(fid) != null;
    }
    pub fn memoryFor(_: *const Set, _: u16) ?image_mod.SegmentValues {
        return null;
    }
};

/// Borrowed current-value source. The physical Set owns its mapped fields;
/// the bound image owns RAM rows. This view never destroys either resource.
pub const View = struct {
    file: *const Set,
    fields: []Field,
    ram: ?image_mod.SegmentValues = null,

    pub fn fromSet(file: *const Set) View {
        return .{ .file = file, .fields = file.fields };
    }
    pub fn fieldPtr(self: *const View, fid: u16) ?*const Field {
        return self.file.fieldPtr(fid);
    }
    pub fn field(self: *const View, fid: u16) ?Field {
        return self.file.field(fid);
    }
    pub fn memoryFor(self: *const View, fid: u16) ?image_mod.SegmentValues {
        if (self.ram) |ram| if (ram.has(fid)) return ram;
        return null;
    }
    pub fn row(self: *const View, fid: u16, doc: u32) error{CorruptFile}!?delta.Row {
        if (self.ram) |ram| if (ram.row(fid, doc)) |value| return value.row();
        return self.file.row(fid, doc);
    }
    pub fn rowPresent(self: *const View, fid: u16, doc: u32) error{CorruptFile}!?bool {
        if (self.ram) |ram| if (ram.row(fid, doc)) |value| return value.row().len() != 0;
        return self.file.rowPresent(fid, doc);
    }
    pub fn integrityBytes(self: *const View, ext: []const u8) ?[]const u8 {
        return self.file.integrityBytes(ext);
    }
    pub fn integrityReceipt(self: *const View, ext: []const u8) ?checksum_mod.Receipt {
        return self.file.integrityReceipt(ext);
    }
    pub fn has(self: *const View, fid: u16) bool {
        return self.memoryFor(fid) != null or self.file.has(fid);
    }
    pub fn spatial(self: *const View, fid: u16, original: ?spatial_tree_mod.Reader, docs: u32) SpatialView {
        var result = self.file.spatial(fid, original, docs);
        if (self.memoryFor(fid)) |ram| result.ram = .{ .rows = ram, .field = fid };
        return result;
    }
};

/// Query-local scalar block cache with the same authoritative overlay/presence
/// rules as random-access numericRow. Never install a mutable cache on a reader.
pub const NumericCursor = NumericCursorFor(column_codec.MappedCursor);
/// Merge and raw codec fixtures do not have the mapped owner's complete proof.
pub const RawNumericCursor = NumericCursorFor(column_codec.ColumnReader.Cursor);

test "mapped numeric mask preserves raw domain failures and physical tails" {
    const a = std.testing.allocator;
    var fixture = try test_index_mod.Index.init();
    defer fixture.deinit();
    var dir = try directory.Directory.create(a, std.testing.io, fixture.path());
    defer dir.close();
    try dir.ensureLayout();
    var values: [131]u64 = undefined;
    for (&values, 0..) |*value, doc| value.* = doc % 7;
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    try column_codec.writeColumns(&image, a, values.len, &.{.{ .field_id = 0, .values = &values }});
    try dir.writeSegmentFile("mask", directory.ext_column, image.items);
    var present: [17]u8 = @splat(255);
    present[16] = 7;
    var presence_image: std.ArrayList(u8) = .empty;
    defer presence_image.deinit(a);
    try presence_mod.write(&presence_image, a, values.len, &.{.{ .items = &present, .capacity = present.len, .pointer_stability = .{} }});
    const presence_reader = try presence_mod.Reader.init(presence_image.items, values.len, 1);
    const owner = try column_codec.MappedOwner.open(a, &dir, "mask", presence_reader);
    defer owner.deinit(a);
    const Gate = struct {
        pub fn eligible(_: @This(), _: u32) error{}!bool {
            return true;
        }
        pub fn checkBoolean(_: @This()) error{}!void {}
    };
    // A value receiver remains supported by both refinement layers.
    const gate: Gate = .{};
    var cursor = NumericCursor{ .docs = values.len, .overlay = null, .presence = &present, .scalar = try owner.cursor(0) };
    const mask = (@as(u64, 1) << 51) - 1;
    var expected: u64 = 0;
    for (values[80..], 0..) |value, slot| if (value >= 3 and value <= 5) {
        expected |= @as(u64, 1) << @as(u6, @intCast(slot));
    };
    try std.testing.expectEqual(expected, try cursor.refineRangeMask(80, mask, 3, 5, .u64, gate));
    for ([_]u32{ 0, 63, 64, 127, 128, 130, 131 }) |first| {
        var expected_first: ?u32 = null;
        for (first..values.len) |doc| if (values[doc] >= 3 and values[doc] <= 5) {
            expected_first = @intCast(doc);
            break;
        };
        try std.testing.expectEqual(expected_first, try cursor.findFirstRange(first, values.len, 3, 5, .u64, gate));
    }
    try std.testing.expect((try cursor.summarizedRange(7, 9, .u64)).?.empty);
    // Invalid boolean values cannot be hidden by an otherwise disjoint range.
    try std.testing.expect(!(try cursor.summarizedRange(7, 9, .boolean)).?.empty);
    // A manually constructed narrower numeric domain must still fail on doc130
    // within the mapped physical tail; an earlier clipped block is not proof.
    cursor.docs = 130;
    try std.testing.expectError(error.CorruptFile, cursor.refineRangeMask(80, mask, 0, 7, .u64, gate));
    try std.testing.expectError(error.CorruptFile, cursor.findFirstRange(128, values.len, 10, 12, .u64, gate));
    try std.testing.expect(!cursor.scalar.?.failed);
    cursor.docs = values.len;
    try std.testing.expectError(error.CorruptFile, cursor.refineRangeMask(130, 3, 0, 7, .u64, gate));
    try std.testing.expect(!cursor.scalar.?.failed);
    try std.testing.expectEqual(expected, try cursor.refineRangeMask(80, mask, 3, 5, .u64, gate));
}

const NumericSortBounds = struct { next_doc: u32, minimum: u64, maximum: u64, has_missing: ?bool };
const NumericRangeCoverage = enum { unknown, present, all };
const NumericSummarizedRange = struct { coverage: NumericRangeCoverage, present_count: u32, empty: bool = false };

fn NumericCursorFor(comptime ScalarCursor: type) type {
    return struct {
        const Self = @This();
        docs: u32,
        overlay: ?*const Field,
        memory: ?struct { rows: image_mod.SegmentValues, field: u16 } = null,
        presence: []const u8,
        list: ?numeric.Field = null,
        scalar: ?ScalarCursor = null,

        pub fn init(segment: anytype, field_id: u16) !Self {
            if (field_id >= segment.presence_reader.fields) return error.CorruptFile;
            var result = Self{ .docs = segment.meta.num_docs, .overlay = segment.columns.fieldPtr(field_id), .presence = segment.presence_reader.column(field_id) };
            if (segment.columns.memoryFor(field_id)) |rows| result.memory = .{ .rows = rows, .field = field_id };
            if (segment.numeric_reader) |reader| result.list = try reader.field(field_id);
            if (result.list == null) {
                if (comptime ScalarCursor == column_codec.MappedCursor) {
                    const owner = segment.column_owner orelse return error.CorruptFile;
                    result.scalar = try owner.cursor(field_id);
                } else {
                    const reader = segment.column_reader orelse return error.CorruptFile;
                    const column = (try reader.columnForField(field_id)) orelse return error.CorruptFile;
                    result.scalar = try reader.cursor(column);
                }
                if (result.scalar.?.num_values != segment.meta.num_docs) return error.CorruptFile;
            }
            return result;
        }
        // null means presence was not requested; it must not be read as "all present".
        pub const SortBounds = NumericSortBounds;

        pub const RangeCoverage = NumericRangeCoverage;
        pub const SummarizedRange = NumericSummarizedRange;
        pub const CompleteScalar = struct {
            cursor: *ScalarCursor,

            pub inline fn value(self: CompleteScalar, doc: u32) !u64 {
                return self.cursor.get(doc);
            }

            pub inline fn readValues(self: CompleteScalar, docs: []const u32, out: []u64) !void {
                if (comptime ScalarCursor == column_codec.MappedCursor) {
                    return self.cursor.readValues(docs, out);
                }
                for (docs, out) |doc, *dst| dst.* = try self.cursor.get(doc);
            }

            pub inline fn summary(self: CompleteScalar) ?*const column_codec.ColumnReader.Summary {
                return self.cursor.summary;
            }
        };

        /// Only the immutable original scalar owner binds presence to exact bounds.
        /// A replacement/delta or a list retains its authoritative row path.
        fn scalarSummary(self: *const Self) ?*const column_codec.ColumnReader.Summary {
            if (self.memory != null or self.overlay != null or self.list != null) return null;
            return if (self.scalar) |*cursor| cursor.summary else null;
        }

        /// A complete original scalar column needs neither overlay selection nor
        /// per-document presence lookup. The persisted summary was validated with
        /// the scalar owner and proves that every document has one value.
        pub fn completeScalar(self: *Self) !?CompleteScalar {
            const summary = self.scalarSummary() orelse return null;
            if (summary.present_count > self.docs) return error.CorruptFile;
            if (summary.present_count != self.docs) return null;
            return .{ .cursor = &self.scalar.? };
        }

        /// Cheap query-time use of facts already validated at snapshot open.
        /// Null means no summary is available, not an empty or universal field.
        pub fn summarizedRange(self: *const Self, low: u64, high: u64, kind_: schema_mod.FieldType) !?SummarizedRange {
            const summary = self.scalarSummary() orelse return null;
            try execution_mod.charge(1);
            if (summary.present_count > self.docs) return error.CorruptFile;
            const coverage: RangeCoverage = if (summary.present_count == 0)
                .present
            else if (low > high or summary.minimum < low or summary.maximum > high or (kind_ == .boolean and summary.maximum > 1))
                .unknown
            else if (summary.present_count == self.docs)
                .all
            else
                .present;
            // Native open established bounds for every present original row.
            // Disjoint bounds prove no work is needed. Boolean corruption must
            // still be consumed unless the same bounds prove valid 0/1 values.
            const empty = summary.present_count == 0 or (ScalarCursor == column_codec.MappedCursor and
                (kind_ != .boolean or summary.maximum <= 1) and
                (low > high or high < summary.minimum or low > summary.maximum));
            return .{ .coverage = coverage, .present_count = summary.present_count, .empty = empty };
        }
        /// An O(1) upper bound on coverage-proof visits: each original block,
        /// presence byte and delta row, plus one exactly inspected codec block.
        /// Use it to amortize proof over actual numeric visits, not the segment's
        /// document limit or a seek target. Zero disables an unavailable proof.
        pub fn rangeCoverageThreshold(self: *const Self, low: u64, high: u64) u32 {
            if (self.scalarSummary() != null) return 1;
            if (self.memory != null or low > high or self.list != null or self.docs == 0) return 0;
            const scalar = if (self.scalar) |*cursor| cursor else return 0;
            if (scalar.block_offsets.len == 0) return 0;
            var work = scalar.block_offsets.len + (@as(usize, self.docs) + 7) / 8 + @min(self.docs, column_codec.column_block_len);
            if (self.overlay) |field| {
                if (field.base != null) return 0;
                if (field.changes) |changes| work +|= changes.rows;
            }
            return @intCast(@min(work, std.math.maxInt(u32)));
        }

        /// Prove broad scalar ranges from the authoritative, validated codec.
        /// Payload-tree cardinality/bounds cannot replace column membership: that
        /// optional file is not cross-validated against values during normal open.
        /// One uncertain block may be checked exactly; a second keeps normal scan.
        pub fn rangeCoverage(self: *Self, low: u64, high: u64, kind_: schema_mod.FieldType) !RangeCoverage {
            if (try self.summarizedRange(low, high, kind_)) |summary| return summary.coverage;
            if (self.memory != null or low > high or self.scalar == null or self.list != null) return .unknown;
            if (self.overlay) |field| if (field.base != null) return .unknown;
            var all_present = true;
            if (self.overlay) |field| if (field.changes) |changes| {
                // This is the bounded accumulated delta, not a segment-sized map.
                // Sorted numeric rows were validated when the snapshot was opened.
                for (0..changes.rows) |i| {
                    try execution_mod.charge(1);
                    const changed = try changes.rowAt(@intCast(i));
                    if (changed.len() == 0) {
                        all_present = false;
                        continue;
                    }
                    const first = try changed.number(0);
                    const last = try changed.number(changed.len() - 1);
                    if (first < low or last > high or (kind_ == .boolean and last > 1)) return .unknown;
                }
            };
            var uncertain: ?ScalarCursor.Bounds = null;
            var doc: u32 = 0;
            while (doc < self.docs) {
                try execution_mod.charge(1);
                const bound = (try self.scalar.?.bounds(doc)) orelse return .unknown;
                if (bound.minimum < low or bound.maximum > high or (kind_ == .boolean and bound.maximum > 1)) {
                    if (uncertain != null) return .unknown;
                    uncertain = bound;
                }
                doc = bound.next_doc;
            }
            // Inspect all cheap envelopes before decoding the one uncertain block.
            // Narrow predicates often fail this proof in several blocks; they must
            // not pay a precise decode which cannot establish whole-field coverage.
            if (uncertain) |bound| {
                // This checks the physical base even for delta-shadowed rows.
                // It may decline an otherwise safe optimization, never widen it.
                try execution_mod.charge(bound.next_doc - bound.first_doc);
                for (bound.first_doc..bound.next_doc) |i| {
                    const id: u32 = @intCast(i);
                    if (!presence_mod.contains(self.presence, id)) continue;
                    const value = try self.scalar.?.get(id);
                    if (value < low or value > high or (kind_ == .boolean and value > 1)) return .unknown;
                }
            }
            // Reuse the persisted presence view; no new N-sized membership storage.
            const bytes = (@as(usize, self.docs) + 7) / 8;
            if (self.presence.len != bytes) return error.CorruptFile;
            if (!all_present) return .present;
            const remainder: u3 = @intCast(self.docs % 8);
            const tail: u8 = if (remainder == 0) 255 else (@as(u8, 1) << remainder) - 1;
            for (self.presence, 0..) |byte, i| {
                try execution_mod.charge(1);
                const mask: u8 = if (i + 1 == bytes) tail else 255;
                if (byte & mask != mask) return .present;
            }
            return .all;
        }

        /// Only original single-value scalar columns use their codec envelope.
        /// Any replacement base/delta or multi-value list keeps general collection.
        /// Presence matters only when missing values can change the caller's proof.
        /// Always validate its extent and check cancellation/work before returning.
        pub fn sortBounds(self: *Self, doc_id: u32, inspect_missing: bool) !?SortBounds {
            if (self.memory != null or self.overlay != null or self.scalar == null) return null;
            const bound = (try self.scalar.?.bounds(doc_id)) orelse return null;
            const first_byte = bound.first_doc / 8;
            const full_end = bound.next_doc / 8;
            try execution_mod.charge(1 + if (inspect_missing) full_end - first_byte else @as(u32, 0));
            if (full_end > self.presence.len) return error.CorruptFile;
            const tail: u3 = @intCast(bound.next_doc % 8);
            if (tail != 0 and full_end >= self.presence.len) return error.CorruptFile;
            var result = SortBounds{ .next_doc = bound.next_doc, .minimum = bound.minimum, .maximum = bound.maximum, .has_missing = null };
            if (!inspect_missing) return result;
            var has_missing = false;
            for (self.presence[first_byte..full_end]) |byte| if (byte != 255) {
                has_missing = true;
                break;
            };
            if (tail != 0) {
                const mask = (@as(u8, 1) << tail) - 1;
                if (self.presence[full_end] & mask != mask) has_missing = true;
            }
            result.has_missing = has_missing;
            return result;
        }

        pub fn row(self: *Self, doc_id: u32) !NumericRow {
            if (doc_id >= self.docs) return error.CorruptFile;
            if (self.memory) |memory| if (memory.rows.row(memory.field, doc_id)) |value| return .{ .overlay = value.row() };
            if (self.overlay) |field| {
                if (try field.row(doc_id)) |overlay| {
                    if (overlay.kind != .numeric) return error.CorruptFile;
                    return .{ .overlay = overlay };
                }
            }
            if (!presence_mod.contains(self.presence, doc_id)) return .empty;
            if (self.list) |column| return .{ .stored = try column.row(doc_id) };
            return .{ .scalar = try self.scalar.?.get(doc_id) };
        }

        /// Own the predicate alongside row selection: the ordinary scalar path
        /// needs no temporary tagged NumericRow. Overlays/lists keep row semantics.
        pub fn containsRange(self: *Self, doc_id: u32, low: u64, high: u64, kind_: schema_mod.FieldType) !bool {
            if (self.memory != null or self.overlay != null or self.list != null) {
                const value_row = try self.row(doc_id);
                if (kind_ == .boolean) for (0..value_row.len()) |i| {
                    try execution_mod.charge(1);
                    if (try value_row.at(i) > 1) return error.CorruptFile;
                };
                return value_row.containsRange(low, high);
            }
            if (doc_id >= self.docs) return error.CorruptFile;
            if (!presence_mod.contains(self.presence, doc_id)) return false;
            const value = try self.scalar.?.get(doc_id);
            if (kind_ == .boolean) {
                try execution_mod.charge(1);
                if (value > 1) return error.CorruptFile;
            }
            return value >= low and value <= high;
        }

        fn refineScalarRangeMask(self: *Self, scalar: *column_codec.MappedCursor, first: u32, bits: u64, low: u64, high: u64, kind_: schema_mod.FieldType, gate: anytype, comptime same_domain: bool, comptime first_only: bool) !u64 {
            const Gate = switch (@typeInfo(@TypeOf(gate))) {
                .pointer => |pointer| pointer.child,
                else => @TypeOf(gate),
            };
            const Consumer = struct {
                cursor: *Self,
                gate: @TypeOf(gate),
                low: u64,
                high: u64,
                kind: schema_mod.FieldType,

                pub fn eligible(consumer: *@This(), doc: u32) !bool {
                    if (!try consumer.gate.eligible(doc)) return false;
                    if (doc >= consumer.cursor.docs) return error.CorruptFile;
                    return presence_mod.contains(consumer.cursor.presence, doc);
                }

                pub fn eligibleInBlock(consumer: *@This(), doc: u32) !bool {
                    if (!same_domain) return consumer.eligible(doc);
                    // The dispatch checked equal numeric/mapped document
                    // counts. refineMask checked the group's first row and
                    // clipped its end before granting this callback.
                    const accepted = if (@hasDecl(Gate, "eligibleInBlock"))
                        try consumer.gate.eligibleInBlock(doc)
                    else
                        try consumer.gate.eligible(doc);
                    if (!accepted) return false;
                    return presence_mod.contains(consumer.cursor.presence, doc);
                }

                pub fn matches(consumer: *@This(), value: u64) !bool {
                    if (consumer.kind == .boolean) {
                        try consumer.gate.checkBoolean();
                        if (value > 1) return error.CorruptFile;
                    }
                    return value >= consumer.low and value <= consumer.high;
                }
            };
            var consumer = Consumer{ .cursor = self, .gate = gate, .low = low, .high = high, .kind = kind_ };
            return if (first_only) scalar.firstMatchMask(first, bits, &consumer) else scalar.refineMask(first, bits, &consumer);
        }

        /// Find the first qualifying row without visiting the rest of its word.
        /// Raw/overlay/list rows retain the checked scalar operation. Native
        /// immutable rows reuse the same framing and eligibility core as masks.
        pub fn findFirstRange(self: *Self, first: u32, end: u32, low: u64, high: u64, kind_: schema_mod.FieldType, gate: anytype) !?u32 {
            if (comptime ScalarCursor == column_codec.MappedCursor) {
                if (self.memory == null and self.overlay == null and self.list == null and end <= self.docs) {
                    if (self.scalar) |*scalar| if (self.docs == scalar.num_values) {
                        var at = first;
                        while (at < end) {
                            const length = @min(@as(u32, 64), end - at);
                            const bits = if (length == 64) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(length))) - 1;
                            const matched = try self.refineScalarRangeMask(scalar, at, bits, low, high, kind_, gate, true, true);
                            if (matched != 0) return at + @as(u32, @intCast(@ctz(matched)));
                            at += length;
                        }
                        return null;
                    };
                }
            }
            var at = first;
            while (at < end) : (at += 1) {
                if (!try gate.eligible(at)) continue;
                if (try self.containsRange(at, low, high, kind_)) return at;
            }
            return null;
        }

        /// Refine a logical candidate word through the authoritative row owner.
        /// Native scalar frames are consumed without repeating cursor lookup.
        /// Overlays, lists and raw cursors retain the same checked row path.
        pub fn refineRangeMask(self: *Self, first: u32, bits: u64, low: u64, high: u64, kind_: schema_mod.FieldType, gate: anytype) anyerror!u64 {
            if (comptime ScalarCursor == column_codec.MappedCursor) {
                if (self.memory == null and self.overlay == null and self.list == null) {
                    if (self.scalar) |*scalar| {
                        if (self.docs == scalar.num_values)
                            return self.refineScalarRangeMask(scalar, first, bits, low, high, kind_, gate, true, false);
                        // Raw/manual cursor combinations retain their original
                        // document check and failure order when domains differ.
                        return self.refineScalarRangeMask(scalar, first, bits, low, high, kind_, gate, false, false);
                    }
                }
            }
            var remaining = bits;
            var matched: u64 = 0;
            while (remaining != 0) {
                const shift: u6 = @intCast(@ctz(remaining));
                remaining &= remaining - 1;
                const doc = std.math.add(u32, first, shift) catch return error.CorruptFile;
                if (!try gate.eligible(doc)) continue;
                if (try self.containsRange(doc, low, high, kind_)) matched |= @as(u64, 1) << shift;
            }
            return matched;
        }

        /// True iff `refineRangeDocs` runs entirely inside the callback-free
        /// native scalar `MappedCursor` path (no nested `execution.charge` calls).
        pub fn isNativeScalar(self: *const Self) bool {
            if (comptime ScalarCursor != column_codec.MappedCursor) return false;
            if (self.memory != null or self.overlay != null or self.list != null) return false;
            const sc = self.scalar orelse return false;
            return self.docs == sc.num_values;
        }

        /// Filter a sorted block of candidate document IDs against `[low, high]`.
        /// Native immutable scalar columns group candidates by 128-doc physical
        /// column block and short-circuit uniform blocks without unpacking.
        pub fn refineRangeDocs(self: *Self, docs: []const u32, live: u128, low: u64, high: u64, kind_: schema_mod.FieldType, gate: anytype) anyerror!u128 {
            if (live == 0) return 0;
            if (comptime ScalarCursor == column_codec.MappedCursor) {
                if (self.memory == null and self.overlay == null and self.list == null) {
                    if (self.scalar) |*scalar| if (self.docs == scalar.num_values) {
                        const all_present = if (scalar.summary) |sum| sum.present_count == self.docs else false;
                        const Consumer = struct {
                            cursor: *Self,
                            gate: @TypeOf(gate),
                            all_present: bool,

                            pub inline fn eligibleInBlock(consumer: *@This(), doc: u32) !bool {
                                if (!try consumer.gate.eligibleInBlock(doc)) return false;
                                if (consumer.all_present) return true;
                                return presence_mod.contains(consumer.cursor.presence, doc);
                            }

                            pub inline fn checkBoolean(consumer: *@This()) !void {
                                try consumer.gate.checkBoolean();
                            }
                        };
                        var consumer = Consumer{ .cursor = self, .gate = gate, .all_present = all_present };
                        if (kind_ == .boolean) {
                            return scalar.refineDocs(docs, live, low, high, true, &consumer);
                        }
                        return scalar.refineDocs(docs, live, low, high, false, &consumer);
                    };
                }
            }
            var remaining = live;
            var matched: u128 = 0;
            while (remaining != 0) {
                const slot: usize = @ctz(remaining);
                remaining &= remaining - 1;
                const doc = docs[slot];
                if (!try gate.eligible(doc)) continue;
                if (try self.containsRange(doc, low, high, kind_)) matched |= @as(u128, 1) << @as(u7, @intCast(slot));
            }
            return matched;
        }

        /// Selected-value consumers need no temporary tagged row for an immutable
        /// scalar column. Replacements and multivalues retain the authoritative
        /// general row path, including missing values and all selector semantics.
        pub fn select(self: *Self, doc_id: u32, selector: numeric.Selector) !?u64 {
            if (self.memory != null or self.overlay != null or self.list != null) return try (try self.row(doc_id)).select(selector);
            if (doc_id >= self.docs) return error.CorruptFile;
            if (!presence_mod.contains(self.presence, doc_id)) return null;
            return try self.scalar.?.get(doc_id);
        }
    };
}

/// A snapshot borrows both immutable trees. Dirty membership stays sorted and sparse.
pub const SpatialView = struct {
    docs: u32,
    base: ?spatial_tree_mod.Reader,
    changes: ?delta.Reader,
    ram: ?struct { rows: image_mod.SegmentValues, field: u16 } = null,
    pub fn intersect(self: SpatialView, low: []const u8, high: []const u8, bits: []u8) (execution_mod.Error || error{ CorruptFile, InvalidQuery, OutOfMemory })!void {
        if (bits.len != (@as(usize, self.docs) + 7) / 8) return error.CorruptFile;
        const tree = self.base orelse return error.CorruptFile;
        if (tree.docs != self.docs) return error.CorruptFile;
        const Collector = struct {
            bits: []u8,
            changes: ?delta.Reader,
            ram: @FieldType(SpatialView, "ram"),
            pub fn visit(collector: *@This(), doc: u32) error{CorruptFile}!void {
                if (collector.changes) |changed| if ((try changed.findOrdinal(doc)) != null) return;
                if (collector.ram) |memory| if (memory.rows.row(memory.field, doc) != null) return;
                presence_mod.set(collector.bits, doc);
            }
        };
        var collector = Collector{ .bits = bits, .changes = self.changes, .ram = self.ram };
        try tree.intersectDocs(low, high, &collector);
        if (self.changes) |changed| {
            const delta_tree = changed.tree orelse return error.CorruptFile;
            if (delta_tree.docs != self.docs) return error.CorruptFile;
            collector.changes = null;
            try delta_tree.intersectDocs(low, high, &collector);
        }
        if (self.ram) |memory| {
            var it = memory.rows.iterator(memory.field);
            while (it.next()) |entry| {
                try execution_mod.charge(1);
                if (entry.doc >= self.docs) return error.CorruptFile;
                if (try entry.row.spatialMatch(low, high)) presence_mod.set(bits, entry.doc);
            }
        }
    }
};

test "numeric range coverage proves scalar envelopes and refines at most one arbitrary block" {
    const f = formats_mod;
    const Case = struct {
        fn check(values: []const u64, bits: []const u8, low: u64, high: u64, kind_: schema_mod.FieldType, expected: RawNumericCursor.RangeCoverage) !void {
            const a = std.testing.allocator;
            var image: std.ArrayList(u8) = .empty;
            defer image.deinit(a);
            try f.writeColumns(&image, a, @intCast(values.len), &.{.{ .field_id = 0, .values = values }});
            const bits_mut = try a.dupe(u8, bits);
            defer a.free(bits_mut);
            var presence_image: std.ArrayList(u8) = .empty;
            defer presence_image.deinit(a);
            try presence_mod.write(&presence_image, a, @intCast(values.len), &.{.{ .items = bits_mut, .capacity = bits_mut.len, .pointer_stability = .{} }});
            const present = try presence_mod.Reader.init(presence_image.items, @intCast(values.len), 1);
            var indexed = try (try f.ColumnReader.init(image.items)).withBlockIndexAndPresence(a, present);
            defer indexed.deinit(a);
            var scalar = try indexed.reader.cursor(0);
            scalar.summary = null;
            var cursor = RawNumericCursor{ .docs = @intCast(values.len), .overlay = null, .presence = bits, .scalar = scalar };
            const threshold = cursor.rangeCoverageThreshold(low, high);
            var scope = execution_mod.Scope{ .cancelled = null, .max_work = 256 };
            scope.enter();
            defer scope.leave();
            try std.testing.expectEqual(expected, try cursor.rangeCoverage(low, high, kind_));
            // Any successful proof must contain every independently inspected
            // present source value. Padding bits are deliberately set as well.
            if (expected != .unknown) for (values, 0..) |value, i| {
                if (!presence_mod.contains(bits, @intCast(i))) continue;
                try std.testing.expect(value >= low and value <= high);
            };
            try std.testing.expect(scope.work.load(.monotonic) <= 256);
            if (threshold != 0) try std.testing.expect(scope.work.load(.monotonic) <= threshold);
        }
    };
    var values = @as([385]u64, @splat(0));
    var bits = @as([(values.len + 7) / 8]u8, @splat(255));
    // The uncertain min/width envelope lies in the middle, not the tail.
    // All values are <=200 but that block's envelope reaches 227.
    for (values[128..256], 0..) |*value, i| value.* = 100 + (i * 37) % 101;
    try Case.check(&values, &bits, 0, 200, .u64, .all);
    try Case.check(&values, &bits, 201, 200, .u64, .unknown);
    bits[200 / 8] &= ~(@as(u8, 1) << (200 % 8));
    values[200] = 301; // Missing physical slot does not become a matching zero.
    try Case.check(&values, &bits, 0, 200, .u64, .present);
    values[200] = 150;
    for (values[256..384], 0..) |*value, i| value.* = 100 + (i * 13) % 101;
    try Case.check(&values, &bits, 0, 200, .u64, .unknown);
    try Case.check(&.{ std.math.maxInt(u64) - 7, std.math.maxInt(u64) }, &.{255}, std.math.maxInt(u64) - 7, std.math.maxInt(u64), .u64, .all);
    try Case.check(&.{ 0, 1 }, &.{255}, 0, 1, .boolean, .all);
    try Case.check(&.{ 0, 2 }, &.{255}, 0, 3, .boolean, .unknown);
    try Case.check(&.{}, &.{}, 0, 1, .u64, .all);
}

test "numeric range coverage observes cancellation work limits and original base trust" {
    const a = std.testing.allocator;
    const f = formats_mod;
    const values = @as([257]u64, @splat(7));
    var bits = @as([(values.len + 7) / 8]u8, @splat(255));
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    try f.writeColumns(&image, a, values.len, &.{.{ .field_id = 0, .values = &values }});
    var presence_image: std.ArrayList(u8) = .empty;
    defer presence_image.deinit(a);
    try presence_mod.write(&presence_image, a, values.len, &.{.{ .items = &bits, .capacity = bits.len, .pointer_stability = .{} }});
    const present = try presence_mod.Reader.init(presence_image.items, values.len, 1);
    var indexed = try (try f.ColumnReader.init(image.items)).withBlockIndexAndPresence(a, present);
    defer indexed.deinit(a);
    var scalar = try indexed.reader.cursor(0);
    scalar.summary = null;
    var cursor = RawNumericCursor{ .docs = values.len, .overlay = null, .presence = &bits, .scalar = scalar };
    var cancelled = std.atomic.Value(bool).init(false);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 1 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.QueryTooComplex, cursor.rangeCoverage(0, 7, .u64));
    scope.max_work = 1000;
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, cursor.rangeCoverage(0, 7, .u64));
    cancelled.store(false, .release);
    try std.testing.expectEqual(RawNumericCursor.RangeCoverage.all, try cursor.rangeCoverage(0, 7, .u64));
    // A standalone cursor lacks the validated block index and cannot prove it.
    cursor.scalar = try (try f.ColumnReader.init(image.items)).cursor(0);
    try std.testing.expectEqual(@as(u32, 0), cursor.rangeCoverageThreshold(0, 7));
    try std.testing.expectEqual(RawNumericCursor.RangeCoverage.unknown, try cursor.rangeCoverage(0, 7, .u64));
}

test "numeric scalar selections preserve values across packed block refills" {
    const a = std.testing.allocator;
    const f = formats_mod;
    var values: [257]u64 = undefined;
    for (&values, 0..) |*value, i| value.* = i * 7;
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    try f.writeColumns(&image, a, values.len, &.{.{ .field_id = 0, .values = &values }});
    var present = @as([33]u8, @splat(255));
    var presence_image: std.ArrayList(u8) = .empty;
    defer presence_image.deinit(a);
    try presence_mod.write(&presence_image, a, values.len, &.{.{ .items = &present, .capacity = present.len, .pointer_stability = .{} }});
    const presence_reader = try presence_mod.Reader.init(presence_image.items, values.len, 1);
    var indexed = try (try f.ColumnReader.init(image.items)).withBlockIndexAndPresence(a, presence_reader);
    defer indexed.deinit(a);
    var cursor = RawNumericCursor{ .docs = values.len, .overlay = null, .presence = &present, .scalar = try indexed.reader.cursor(0) };
    for ([_]u32{ 0, 17, 128, 256 }) |doc| {
        try std.testing.expectEqual(@as(?u64, values[doc]), try cursor.select(doc, .min));
        try std.testing.expectEqual(@as(?u64, values[doc]), try cursor.select(doc, .max));
    }
}

test "numeric sort bounds inspect presence on demand and retain failure checks" {
    const a = std.testing.allocator;
    const f = formats_mod;
    var values: [257]u64 = undefined;
    for (&values, 0..) |*value, i| value.* = i * 7;
    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(a);
    try f.writeColumns(&image, a, values.len, &.{.{ .field_id = 0, .values = &values }});
    var bits = @as([33]u8, @splat(255));
    bits[15] = 127; // Missing row127; row256 is missing with all padding bits set.
    bits[32] = 254;
    var presence_image: std.ArrayList(u8) = .empty;
    defer presence_image.deinit(a);
    try presence_mod.write(&presence_image, a, values.len, &.{.{ .items = &bits, .capacity = bits.len, .pointer_stability = .{} }});
    const presence_reader = try presence_mod.Reader.init(presence_image.items, values.len, 1);
    var indexed = try (try f.ColumnReader.init(image.items)).withBlockIndexAndPresence(a, presence_reader);
    defer indexed.deinit(a);
    var cursor = RawNumericCursor{ .docs = values.len, .overlay = null, .presence = &bits, .scalar = try indexed.reader.cursor(0) };
    for ([_]u32{ 0, 128, 256 }) |doc| {
        const envelope = (try cursor.sortBounds(doc, false)).?;
        const complete = (try cursor.sortBounds(doc, true)).?;
        try std.testing.expect(envelope.has_missing == null);
        try std.testing.expectEqual(doc != 128, complete.has_missing.?);
        try std.testing.expectEqual(envelope.next_doc, complete.next_doc);
        try std.testing.expectEqual(envelope.minimum, complete.minimum);
        try std.testing.expectEqual(envelope.maximum, complete.maximum);
        for (doc..complete.next_doc) |i| if (presence_mod.contains(&bits, @intCast(i))) {
            try std.testing.expect(values[i] >= complete.minimum and values[i] <= complete.maximum);
        };
    }
    var cancelled = std.atomic.Value(bool).init(false);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 1 };
    scope.enter();
    defer scope.leave();
    _ = try cursor.sortBounds(0, false);
    try std.testing.expectEqual(@as(usize, 1), scope.work.load(.monotonic));
    scope.work.store(0, .monotonic);
    try std.testing.expectError(error.QueryTooComplex, cursor.sortBounds(0, true));
    cancelled.store(true, .release);
    for ([_]bool{ false, true }) |inspect| try std.testing.expectError(error.SearchCancelled, cursor.sortBounds(0, inspect));
    cancelled.store(false, .release);
    scope.max_work = std.math.maxInt(usize);
    cursor.presence = bits[0..32];
    for ([_]bool{ false, true }) |inspect| try std.testing.expectError(error.CorruptFile, cursor.sortBounds(256, inspect));
    cursor.presence = &bits;
    try std.testing.expectError(error.CorruptFile, cursor.sortBounds(values.len, false));
}

test "numeric scalar summaries preserve empty missing boolean and unsummarized contracts" {
    const a = std.testing.allocator;
    const Case = struct {
        fn check(values: []const u64, bits: []u8, low: u64, high: u64, kind_: schema_mod.FieldType, count: u32, expected: RawNumericCursor.RangeCoverage) !void {
            var image: std.ArrayList(u8) = .empty;
            defer image.deinit(a);
            try formats_mod.writeColumns(&image, a, @intCast(values.len), &.{.{ .field_id = 0, .values = values }});
            var presence_image: std.ArrayList(u8) = .empty;
            defer presence_image.deinit(a);
            try presence_mod.write(&presence_image, a, @intCast(values.len), &.{.{ .items = bits, .capacity = bits.len, .pointer_stability = .{} }});
            const present = try presence_mod.Reader.init(presence_image.items, @intCast(values.len), 1);
            const raw = try column_codec.ColumnReader.init(image.items);
            var indexed = try raw.withBlockIndexAndPresence(a, present);
            defer indexed.deinit(a);
            var cursor = RawNumericCursor{ .docs = @intCast(values.len), .overlay = null, .presence = bits, .scalar = try indexed.reader.cursor(0) };
            const summary = (try cursor.summarizedRange(low, high, kind_)).?;
            try std.testing.expectEqual(count, summary.present_count);
            try std.testing.expectEqual(expected, summary.coverage);
            try std.testing.expectEqual(@as(u32, 1), cursor.rangeCoverageThreshold(low, high));
            try std.testing.expectEqual(expected, try cursor.rangeCoverage(low, high, kind_));
            for (values, 0..) |value, doc| {
                const has_value = presence_mod.contains(bits, @intCast(doc));
                if (has_value and kind_ == .boolean and value > 1) {
                    try std.testing.expectError(error.CorruptFile, cursor.containsRange(@intCast(doc), low, high, kind_));
                } else {
                    try std.testing.expectEqual(has_value and value >= low and value <= high, try cursor.containsRange(@intCast(doc), low, high, kind_));
                }
            }
            var cancelled = std.atomic.Value(bool).init(false);
            var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 1 };
            scope.enter();
            defer scope.leave();
            _ = try cursor.summarizedRange(low, high, kind_);
            try std.testing.expectEqual(@as(usize, 1), scope.work.load(.monotonic));
            try std.testing.expectError(error.QueryTooComplex, cursor.summarizedRange(low, high, kind_));
            cancelled.store(true, .release);
            try std.testing.expectError(error.SearchCancelled, cursor.summarizedRange(low, high, kind_));
            cursor.scalar = try raw.cursor(0);
            try std.testing.expect(try cursor.summarizedRange(low, high, kind_) == null);
        }
    };
    var both = [_]u8{255};
    var first = [_]u8{253};
    var none = [_]u8{252};
    var empty: [0]u8 = .{};
    try Case.check(&.{ 0, 1 }, &both, 0, 1, .boolean, 2, .all);
    try Case.check(&.{ 0, 2 }, &both, 0, 3, .boolean, 2, .unknown);
    try Case.check(&.{ 0, 2 }, &first, 0, 3, .boolean, 1, .present);
    try Case.check(&.{ 0, 2 }, &none, 0, 3, .boolean, 0, .present);
    try Case.check(&.{}, &empty, 0, 1, .u64, 0, .present);
    try Case.check(&.{ 7, std.math.maxInt(u64) }, &both, 7, std.math.maxInt(u64), .u64, 2, .all);
    try Case.check(&.{ 7, std.math.maxInt(u64) }, &both, 8, std.math.maxInt(u64), .u64, 2, .unknown);
    // Several min/bit-width envelopes overshoot the requested range; exact
    // owner extrema still prove it without the old one-block refinement cap.
    var values: [385]u64 = undefined;
    for (&values, 0..) |*value, doc| value.* = 100 + (doc * 13) % 101;
    var bits = @as([49]u8, @splat(255));
    try Case.check(&values, &bits, 100, 200, .u64, values.len, .all);
}
