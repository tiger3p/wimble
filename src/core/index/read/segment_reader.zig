//! Immutable physical segment ownership and borrowed query views.
//! Open takes ownership of metadata on success; callers retain it on failure.

const column_codec = @import("../../storage/columns.zig");
const checksum_mod = @import("../../storage/checksum.zig");
const deletion_codec = @import("../../storage/deletions.zig");
const norm_codec = @import("../../storage/norms.zig");
const stored_fields_codec = @import("../../storage/docstore.zig");
const term_dict_codec = @import("../../storage/terms.zig");
const vector_extra_mod = @import("../../vector/extra.zig");
const hnsw_mod = @import("../../vector/hnsw.zig");
const column_view_mod = @import("../../values/view.zig");
const payload_index_mod = @import("payload_index.zig");
const execution_mod = @import("../../runtime/execution.zig");
const binary_mod = @import("../../values/binary.zig");
const numeric_mod = @import("../../values/numeric.zig");
const strings_mod = @import("../../values/strings.zig");
const offsets_mod = @import("../../storage/token_offsets.zig");
const term_stats_mod = @import("../../storage/term_stats.zig");
const vector_contract = @import("../../vector/search.zig");
const vector_index = @import("../../vector/index.zig");
const presence_mod = @import("../../values/presence.zig");
const vectors_mod = @import("../../vector/column.zig");
const formats = @import("../../storage/formats.zig");
const directory = @import("../catalog/directory.zig");
const segment_mod = @import("../catalog/segment.zig");
const schema_mod = @import("../../model/schema.zig");
const row_mod = @import("../../vector/row.zig");
const typed_mod = @import("../../values/typed.zig");
const json_options_mod = @import("../../json/options.zig");

const native_schema_mod = @import("../catalog/native_schema.zig");
const image_mod = @import("../../values/image.zig");
const std = @import("std");

const Allocator = std.mem.Allocator;

const Directory = directory.Directory;

const Schema = schema_mod.Schema;

pub const SegmentBase = opaque {
    const Data = struct {
        references: std.atomic.Value(usize) = .init(1),
        gpa: Allocator,
        source_dir: Directory,
        schema_owner: ?*native_schema_mod.NativeSchema = null,

        meta: segment_mod.SegmentMeta,
        term_reader: directory.BlockReader,
        term_stats_map: directory.MappedFile,
        term_stats_file: ?[]u8 = null,
        term_stats: term_stats_mod.Reader,
        offsets_reader_file: ?directory.BlockReader = null,
        offsets_reader: ?offsets_mod.Reader = null,
        binary_file: ?directory.BlockReader = null,
        binary_reader: ?binary_mod.Reader = null,
        strings_file: ?directory.BlockReader = null,
        strings_reader: ?strings_mod.Reader = null,
        numeric_file: ?directory.BlockReader = null,
        numeric_reader: ?numeric_mod.Reader = null,
        idx_reader: directory.BlockReader,
        pos_reader: directory.BlockReader,
        store_map: directory.MappedFile,
        presence_map: directory.MappedFile,
        presence_file: ?[]u8 = null,
        presence_reader: presence_mod.Reader,
        norm_file: ?[]u8 = null, // 작으므로 통째로 읽는다
        column_owner: ?*column_codec.MappedOwner = null,
        vector_file: ?directory.BlockReader = null,
        vector_reader: ?vectors_mod.Reader = null,
        live_vector_counts: []u32 = &.{},
        vector_extra_file: ?directory.BlockReader = null,
        vector_extra: ?vector_extra_mod.Reader = null,
        multi_graphs: []?hnsw_mod.Reader = &.{},
        vector_backend: vector_index.Reader = .{},
        column_reader: ?column_codec.ColumnReader = null,
        columns: column_view_mod.Set = .{ .allocator = std.heap.page_allocator },
        payload: payload_index_mod.View = .{ .allocator = std.heap.page_allocator },
        term_dict: term_dict_codec.TermDictReader,
        docstore: stored_fields_codec.DocStoreReader,
        docstore_mutex: std.Io.Mutex = .init,
        norm_columns: [][]const u8,
        del: ?deletion_codec.DelBitmap = null,
    };

    fn data(self: *SegmentBase) *Data {
        return @ptrCast(@alignCast(self));
    }

    fn retain(self: *SegmentBase) error{TooManyReaders}!*SegmentBase {
        try @import("../../runtime/reference.zig").retain(&self.data().references);
        return self;
    }

    fn release(self: *SegmentBase) void {
        const owned = self.data();
        const previous = owned.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
        if (previous != 1) return;
        const gpa = owned.gpa;
        owned.payload.deinit();
        owned.columns.deinit();
        owned.term_dict.deinit();
        if (owned.offsets_reader_file) |*r| r.close();
        if (owned.numeric_file) |*r| r.close();
        if (owned.binary_file) |*r| r.close();
        if (owned.strings_file) |*r| r.close();
        if (owned.term_stats_file) |f| gpa.free(f);
        owned.term_stats_map.destroy();
        if (owned.presence_file) |f| gpa.free(f);
        owned.presence_map.destroy();
        if (owned.del) |*d| d.deinit(gpa);
        if (owned.norm_file) |f| gpa.free(f);
        gpa.free(owned.norm_columns);
        if (owned.column_owner) |owner| owner.deinit(gpa);
        if (owned.vector_file) |*vf| vf.close();
        gpa.free(owned.live_vector_counts);
        gpa.free(owned.multi_graphs);
        if (owned.vector_extra_file) |*ef| ef.close();
        owned.vector_backend.deinit();
        owned.docstore.deinit();
        owned.store_map.destroy();
        owned.pos_reader.close();
        owned.idx_reader.close();
        owned.term_reader.close();
        owned.meta.deinit(gpa);
        if (owned.schema_owner) |schema_owner| schema_owner.release();
        owned.source_dir.close();
        gpa.destroy(owned);
    }
};

pub const SegmentReader = struct {
    // Native resources are borrowed; only base owns and frees them.
    base: *SegmentBase,
    values: ?*image_mod.ValueImage = null,
    live_image: ?*image_mod.LiveImage = null,
    ordinal: u32 = 0,
    meta: *const segment_mod.SegmentMeta,
    term_reader: *const directory.BlockReader,
    term_stats_map: *const directory.MappedFile,
    term_stats: term_stats_mod.Reader,
    offsets_reader_file: ?*const directory.BlockReader,
    offsets_reader: ?offsets_mod.Reader,
    binary_file: ?*const directory.BlockReader,
    binary_reader: ?binary_mod.Reader,
    strings_file: ?*const directory.BlockReader,
    strings_reader: ?strings_mod.Reader,
    numeric_file: ?*const directory.BlockReader,
    numeric_reader: ?numeric_mod.Reader,
    idx_reader: *const directory.BlockReader,
    pos_reader: *const directory.BlockReader,
    store_map: *const directory.MappedFile,
    presence_map: *const directory.MappedFile,
    presence_reader: presence_mod.Reader,
    norm_file: ?[]u8,
    column_owner: ?*column_codec.MappedOwner,
    vector_file: ?*const directory.BlockReader,
    vector_reader: ?vectors_mod.Reader,
    live_vector_counts: []u32,
    vector_extra_file: ?*const directory.BlockReader,
    vector_extra: ?vector_extra_mod.Reader,
    multi_graphs: []?hnsw_mod.Reader,
    vector_backend: *const vector_index.Reader,
    column_reader: ?column_codec.ColumnReader,
    columns: column_view_mod.View,
    payload: payload_index_mod.QueryView,
    term_dict: *const term_dict_codec.TermDictReader,
    docstore: *stored_fields_codec.DocStoreReader,
    docstore_mutex: *std.Io.Mutex,
    norm_columns: [][]const u8,
    del: ?deletion_codec.DelBitmap,

    fn fromBase(base: *SegmentBase) SegmentReader {
        const owned = base.data();
        return .{
            .base = base,
            .meta = &owned.meta,
            .term_reader = &owned.term_reader,
            .term_stats_map = &owned.term_stats_map,
            .term_stats = owned.term_stats,
            .offsets_reader_file = if (owned.offsets_reader_file) |*value| value else null,
            .offsets_reader = owned.offsets_reader,
            .binary_file = if (owned.binary_file) |*value| value else null,
            .binary_reader = owned.binary_reader,
            .strings_file = if (owned.strings_file) |*value| value else null,
            .strings_reader = owned.strings_reader,
            .numeric_file = if (owned.numeric_file) |*value| value else null,
            .numeric_reader = owned.numeric_reader,
            .idx_reader = &owned.idx_reader,
            .pos_reader = &owned.pos_reader,
            .store_map = &owned.store_map,
            .presence_map = &owned.presence_map,
            .presence_reader = owned.presence_reader,
            .norm_file = owned.norm_file,
            .column_owner = owned.column_owner,
            .vector_file = if (owned.vector_file) |*value| value else null,
            .vector_reader = owned.vector_reader,
            .live_vector_counts = owned.live_vector_counts,
            .vector_extra_file = if (owned.vector_extra_file) |*value| value else null,
            .vector_extra = owned.vector_extra,
            .multi_graphs = owned.multi_graphs,
            .vector_backend = &owned.vector_backend,
            .column_reader = owned.column_reader,
            .columns = column_view_mod.View.fromSet(&owned.columns),
            .payload = payload_index_mod.QueryView.fromFile(&owned.payload),
            .term_dict = &owned.term_dict,
            .docstore = &owned.docstore,
            .docstore_mutex = &owned.docstore_mutex,
            .norm_columns = owned.norm_columns,
            .del = owned.del,
        };
    }

    pub fn share(self: *const SegmentReader) error{TooManyReaders}!SegmentReader {
        var view = fromBase(try self.base.retain());
        errdefer view.deinit(self.base.data().gpa);
        if (self.values) |values| {
            view.values = try values.retain();
            view.columns.ram = .{ .image = view.values.?, .segment = self.ordinal };
            view.payload.ram = view.columns.ram;
        }
        if (self.live_image) |live| view.live_image = try live.retain();
        view.ordinal = self.ordinal;
        view.del = self.del;
        return view;
    }

    /// Borrow the immutable native file namespace while this segment lease lives.
    pub fn sourceDirectory(self: *const SegmentReader) *const Directory {
        return &self.base.data().source_dir;
    }

    pub fn physicalView(self: *const SegmentReader) error{TooManyReaders}!SegmentReader {
        return fromBase(try self.base.retain());
    }

    /// Bind already address-validated immutable roots to a physical segment.
    /// Every returned view independently retains its backing and image leases.
    pub fn withImages(self: *const SegmentReader, ordinal: u32, values: *const image_mod.ValueImage, live: *const image_mod.LiveImage) !SegmentReader {
        var view = try self.physicalView();
        errdefer view.deinit(self.base.data().gpa);
        view.values = try values.retain();
        view.live_image = try live.retain();
        view.ordinal = ordinal;
        view.columns.ram = .{ .image = view.values.?, .segment = ordinal };
        view.payload.ram = view.columns.ram;
        const extra = live.extraDeletedCount(ordinal);
        // Resolve the physical view before replacing its optional payload.
        // Aggregate result locations may already overlap view.del while its
        // fields are initialized; reading view.del there aliases the output.
        const file_deleted = if (view.del) |d| d.deleted_count else @as(u32, 0);
        const file_bits: []u8 = if (view.del) |d| d.bits else &.{};
        if (extra != 0) view.del = .{
            .num_docs = view.meta.num_docs,
            .deleted_count = extra + file_deleted,
            .bits = file_bits,
            .projection = .{ .image = view.live_image.?, .segment = ordinal },
        };
        return view;
    }

    pub fn deinit(self: *SegmentReader, gpa: Allocator) void {
        // Shared segments may belong to another allocator than the view array.
        // The physical owner always frees with its own recorded allocator.
        _ = gpa;
        if (self.values) |values| values.release();
        if (self.live_image) |live| live.release();
        self.base.release();
        self.* = undefined;
    }

    pub fn openWithSchema(gpa: Allocator, dir: *Directory, meta: segment_mod.SegmentMeta, owner: *native_schema_mod.NativeSchema) !SegmentReader {
        const held = try owner.retain();
        errdefer held.release();
        const result = try open(gpa, dir, meta, owner.borrow());
        result.base.data().schema_owner = held;
        return result;
    }

    const RowAccess = column_view_mod.Access(@This());
    pub const present = RowAccess.present;
    pub const numericRow = RowAccess.numericRow;
    pub const stringRow = RowAccess.stringRow;
    pub const binaryRow = RowAccess.binaryRow;
    /// Returns the immutable column only when no snapshot overlay can replace
    /// any row. Callers may then retain the column across a document loop.
    pub fn unmodifiedStringColumn(self: *const SegmentReader, field: u16) !?strings_mod.Field {
        if (self.columns.has(field)) return null;
        const reader = self.strings_reader orelse return error.CorruptFile;
        return (try reader.field(field)) orelse return error.CorruptFile;
    }
    /// No whole-base scan or lazy cache: base JSON is checked by its consumer,
    /// while immutable overlay rows borrow Set.open's existing validation proof.
    pub fn jsonRow(self: *const SegmentReader, field: u16, doc: u32, options: json_options_mod.Options) !column_view_mod.JsonRow {
        if (doc >= self.meta.num_docs) return error.CorruptFile;
        if (self.live_image != null and self.isDeleted(doc)) return .empty;
        if (self.columns.ram) |ram| if (ram.row(field, doc)) |row| return .{ .prepared = row };
        if (self.columns.fieldPtr(field)) |owner| if (try owner.jsonRow(doc)) |row| return row;
        const reader = self.binary_reader orelse return error.CorruptFile;
        const column = (try reader.field(field)) orelse return error.CorruptFile;
        return .{ .base = .{ .values = try column.row(doc), .options = options } };
    }
    pub fn numericCursor(self: *const SegmentReader, field: u16) !column_view_mod.NumericCursor {
        return column_view_mod.NumericCursor.init(self, field);
    }
    /// Single numeric value; missing is represented as zero.
    /// Multiple values are rejected and decode errors propagate.
    /// Use numericSortValue/presence when missing must remain distinct from zero.
    pub fn columnValue(self: *const SegmentReader, field: u16, doc: u32) !u64 {
        const row = try self.numericRow(field, doc);
        if (row.len() > 1) return error.MultiValuedField;
        return (try row.select(.min)) orelse 0;
    }
    pub fn numericSortValue(self: *const SegmentReader, field: u16, doc: u32, selector: numeric_mod.Selector) !?u64 {
        if (doc >= self.meta.num_docs) return error.InvalidDocument;
        return try (try self.numericRow(field, doc)).select(selector);
    }
    pub fn isDeleted(self: *const SegmentReader, doc_id: u32) bool {
        if (self.del) |*d| return d.isDeleted(doc_id);
        return false;
    }

    pub fn hasDeletions(self: *const SegmentReader) bool {
        return self.del != null;
    }

    pub fn vectorPresence(self: *const SegmentReader, field: u16) []const u8 {
        return self.presence_reader.column(field);
    }
    /// Resolve the current immutable base once per field, before candidate
    /// scoring. Delta rows are bound by their own mapping owner.
    pub fn vectorOriginals(self: *const SegmentReader, field: u16) !vectors_mod.ImmutableReader {
        if (self.vector_reader) |reader| if (reader.field(field) != null) {
            const file = if (self.vector_file) |f| f else return error.CorruptFile;
            return vectors_mod.ImmutableReader.init(file, reader);
        };
        const supplementary = self.vector_extra orelse return error.CorruptFile;
        const f = supplementary.field(field) orelse return error.CorruptFile;
        if (f.kind != .multi_dense) return error.InvalidVector;
        const rows = f.rows();
        const file = if (self.vector_extra_file) |ef| ef else return error.CorruptFile;
        return vectors_mod.ImmutableReader.init(file, rows);
    }
    pub fn vectorRow(self: *const SegmentReader, field: u16, doc: u32) !row_mod.Row {
        if (doc >= self.meta.num_docs) return error.InvalidDocument;
        if (self.vector_reader) |vr| if (vr.field(field)) |vf| return .{ .dense = .{ .reader = vr, .field = vf, .doc = doc } };
        const supplementary = self.vector_extra orelse return error.CorruptFile;
        return .{ .extended = .{ .field = supplementary.field(field) orelse return error.CorruptFile, .doc = doc } };
    }
    pub fn vectorValue(self: *const SegmentReader, allocator: Allocator, field: u16, doc: u32) !?vector_contract.Input {
        if (doc >= self.meta.num_docs) return error.InvalidDocument;
        if (self.vector_reader) |vr| if (vr.field(field)) |vf| return if (try vr.get(allocator, vf, doc)) |values| .{ .dense = values } else null;
        const supplementary = self.vector_extra orelse return error.CorruptFile;
        return (supplementary.field(field) orelse return error.CorruptFile).get(allocator, doc);
    }
    pub fn liveVectorCount(self: *const SegmentReader, field: u16) !u32 {
        if (field >= self.live_vector_counts.len) return error.UnknownField;
        return self.live_vector_counts[field] - if (self.live_image) |live| live.extraVectorDeletedCount(self.ordinal, field) else @as(u32, 0);
    }

    pub fn fieldNorm(self: *const SegmentReader, norm_col: u16, doc_id: u32) u32 {
        const col = self.norm_columns[norm_col];
        if (doc_id >= col.len) return 1;
        return formats.dequantizeLen(col[doc_id]);
    }

    /// Borrow an already-open immutable file by its exact segment extension.
    /// Integrity checking falls back to opening files owned by nested delta
    /// views that are not exposed here.
    pub fn integrityBytes(self: *const SegmentReader, ext: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, ext, directory.ext_term)) return self.term_reader.slice();
        if (std.mem.eql(u8, ext, directory.ext_idx)) return self.idx_reader.slice();
        if (std.mem.eql(u8, ext, directory.ext_pos)) return self.pos_reader.slice();
        if (std.mem.eql(u8, ext, directory.ext_store)) return if (self.store_map.bytes().len != 0) self.store_map.bytes() else null;
        if (std.mem.eql(u8, ext, directory.ext_presence)) return if (self.presence_map.bytes().len != 0) self.presence_map.bytes() else self.base.data().presence_file;
        if (std.mem.eql(u8, ext, directory.ext_term_stats)) return if (self.term_stats_map.bytes().len != 0) self.term_stats_map.bytes() else self.base.data().term_stats_file;
        if (std.mem.eql(u8, ext, directory.ext_fieldnorm)) return self.norm_file;
        if (std.mem.eql(u8, ext, directory.ext_offsets)) return if (self.offsets_reader_file) |r| r.slice() else null;
        if (std.mem.eql(u8, ext, directory.ext_binary)) return if (self.binary_file) |r| r.slice() else null;
        if (std.mem.eql(u8, ext, directory.ext_strings)) return if (self.strings_file) |r| r.slice() else null;
        if (std.mem.eql(u8, ext, directory.ext_numeric_lists)) return if (self.numeric_file) |r| r.slice() else null;
        if (std.mem.eql(u8, ext, directory.ext_column)) return if (self.column_owner) |owner| owner.integrityBytes() else null;
        if (std.mem.eql(u8, ext, directory.ext_vector)) return if (self.vector_file) |r| r.slice() else null;
        if (std.mem.eql(u8, ext, "vextra")) return if (self.vector_extra_file) |r| r.slice() else null;
        if (std.mem.eql(u8, ext, directory.ext_graph)) return self.vector_backend.integrityBytes();
        return self.columns.integrityBytes(ext) orelse self.payload.integrityBytes(ext);
    }

    /// Receipt derived from a checksum already verified against this exact
    /// immutable mapping during open.
    pub fn integrityReceipt(self: *const SegmentReader, ext: []const u8) ?checksum_mod.Receipt {
        if (std.mem.eql(u8, ext, directory.ext_term_stats)) return self.term_stats.integrityReceipt();
        if (std.mem.eql(u8, ext, directory.ext_offsets)) return if (self.offsets_reader) |reader| reader.integrityReceipt() else null;
        if (std.mem.eql(u8, ext, directory.ext_numeric_lists)) return if (self.numeric_reader) |reader| reader.integrityReceipt() else null;
        if (std.mem.eql(u8, ext, directory.ext_strings)) return if (self.strings_reader) |reader| reader.integrityReceipt() else null;
        if (std.mem.eql(u8, ext, directory.ext_binary)) return if (self.binary_reader) |reader| reader.integrityReceipt() else null;
        if (std.mem.eql(u8, ext, directory.ext_vector)) return if (self.vector_reader) |reader| reader.integrityReceipt() else null;
        if (std.mem.eql(u8, ext, "vextra")) return if (self.vector_extra) |reader| reader.integrityReceipt() else null;
        if (std.mem.eql(u8, ext, directory.ext_graph)) return self.vector_backend.integrityReceipt();
        return self.columns.integrityReceipt(ext) orelse self.payload.integrityReceipt(ext);
    }

    pub const OpenCounts = struct { docs: u32, term_sections: usize, column_refs: usize, json_refs: usize, deletion: bool, paged_blocks: bool = false };
    /// Requested heap added by physical open. Incoming schema/meta ownership,
    /// mappings, IO backend, query caches and allocator backing are separate.
    pub fn openHeapBound(schema: *const Schema, counts: OpenCounts) !usize {
        var bytes = @sizeOf(SegmentBase.Data) + Directory.sharedHeapBytes() + stored_fields_codec.DocStoreReader.openHeapBytes(counts.docs);
        if (counts.paged_blocks) {
            bytes = try std.math.add(usize, bytes, 18 + @as(usize, schema.numFields()) * 24);
            bytes = try std.math.add(usize, bytes, 16 + try std.math.mul(usize, presence_mod.maskBytes(counts.docs), schema.numFields()));
            bytes = try std.math.add(usize, bytes, try std.math.add(usize, 16, try std.math.mul(usize, counts.docs, 12)));
        }
        bytes = try std.math.add(usize, bytes, try term_dict_codec.TermDictReader.openHeapBytes(counts.term_sections));
        const norms: usize = schema.numNormFields();
        if (norms != 0) {
            bytes = try std.math.add(usize, bytes, try norm_codec.imageBytes(norms, counts.docs));
            bytes = try std.math.add(usize, bytes, try std.math.mul(usize, 2 * std.ArrayList([]const u8).growCapacity(norms), @sizeOf([]const u8)));
        }
        var scalars: usize = 0;
        var vectors = false;
        for (schema.fields.items) |field| {
            if (field.type.isNumeric() and !field.multi_valued) scalars += 1;
            if (field.type == .vector) vectors = true;
        }
        bytes = try std.math.add(usize, bytes, try column_codec.MappedOwner.openHeapBytes(counts.docs, scalars));
        if (vector_extra_mod.expected(schema)) bytes = try std.math.add(usize, bytes, try std.math.mul(usize, schema.numFields(), @sizeOf(?hnsw_mod.Reader)));
        if (vectors) bytes = try std.math.add(usize, bytes, try std.math.mul(usize, schema.numFields(), @sizeOf(u32)));
        bytes = try std.math.add(usize, bytes, try column_view_mod.Set.openHeapBytes(counts.column_refs, counts.json_refs));
        bytes = try std.math.add(usize, bytes, try payload_index_mod.View.openHeapBytes(schema));
        if (counts.deletion) bytes = try std.math.add(usize, bytes, deletion_codec.imageBytes(counts.docs));
        return bytes;
    }

    pub fn open(gpa: Allocator, dir: *Directory, meta: segment_mod.SegmentMeta, schema: *const Schema) !SegmentReader {
        const storage = try gpa.create(SegmentBase.Data);
        errdefer gpa.destroy(storage);
        var source_dir = try dir.share(gpa);
        source_dir.resources = null;
        source_dir.fault = null;
        errdefer source_dir.close();
        const id = meta.idSlice();

        var term_reader = try dir.openBlockReader(id, directory.ext_term);
        errdefer term_reader.close();
        var idx_reader = try dir.openBlockReader(id, directory.ext_idx);
        errdefer idx_reader.close();
        var pos_reader = try dir.openBlockReader(id, directory.ext_pos);
        errdefer pos_reader.close();
        var term_stats_map: directory.MappedFile = .{ .map = null, .ram = null, .io = dir.io };
        errdefer term_stats_map.destroy();
        var term_stats_file: ?[]u8 = null;
        errdefer if (term_stats_file) |f| gpa.free(f);
        const term_stats_bytes: []const u8 = if (dir.paged_blocks and !dir.isRam()) blk_ts: {
            const want = 18 + @as(usize, schema.numFields()) * 24;
            term_stats_file = try dir.readSegmentFileAllocExact(gpa, id, directory.ext_term_stats, want);
            break :blk_ts term_stats_file.?;
        } else blk_tsm: {
            term_stats_map = try dir.mapSegmentFile(id, directory.ext_term_stats);
            break :blk_tsm term_stats_map.bytes();
        };
        const term_stats = try term_stats_mod.Reader.init(term_stats_bytes);
        if (term_stats.num_docs != meta.num_docs or term_stats.num_fields != schema.numFields()) return error.CorruptFile;
        for (meta.total_tokens, meta.doc_counts, 0..) |tokens, docs, fid| {
            const total = term_stats.field(@intCast(fid)).?;
            // The mapped snapshot owns this bound, including low-level owned
            // manifests. Query consumers may omit unused collection statistics.
            if (docs > meta.num_docs) return error.CorruptFile;
            if (total.sum_total_term_freq != tokens or total.sum_doc_freq < docs) return error.CorruptFile;
        }
        var store_map: directory.MappedFile = .{ .map = null, .ram = null, .io = dir.io };
        errdefer store_map.destroy();
        var docstore: stored_fields_codec.DocStoreReader = undefined;
        if (dir.paged_blocks and !dir.isRam()) {
            var br = try dir.openBlockReader(id, directory.ext_store);
            switch (br.backing) {
                .file => |f| {
                    var closed = false;
                    errdefer if (!closed) f.file.close(f.io);
                    docstore = try stored_fields_codec.DocStoreReader.initFromFile(gpa, f.io, f.file, f.size);
                    closed = true;
                },
                else => {
                    br.close();
                    return error.CorruptFile;
                },
            }
        } else {
            store_map = try dir.mapSegmentFile(id, directory.ext_store);
            docstore = try stored_fields_codec.DocStoreReader.init(gpa, store_map.bytes());
        }
        errdefer docstore.deinit();

        var presence_map: directory.MappedFile = .{ .map = null, .ram = null, .io = dir.io };
        errdefer presence_map.destroy();
        var presence_file: ?[]u8 = null;
        errdefer if (presence_file) |f| gpa.free(f);
        const presence_bytes: []const u8 = if (dir.paged_blocks and !dir.isRam()) blk_pr: {
            const want = 16 + presence_mod.maskBytes(meta.num_docs) * @as(usize, schema.numFields());
            presence_file = try dir.readSegmentFileAllocExact(gpa, id, directory.ext_presence, want);
            break :blk_pr presence_file.?;
        } else blk_prm: {
            presence_map = try dir.mapSegmentFile(id, directory.ext_presence);
            break :blk_prm presence_map.bytes();
        };
        const presence_reader = try presence_mod.Reader.init(presence_bytes, meta.num_docs, schema.numFields());

        var term_dict = try term_dict_codec.TermDictReader.initSource(gpa, term_reader.byteSource());
        errdefer term_dict.deinit();

        var norm_columns: std.ArrayList([]const u8) = .empty;
        errdefer norm_columns.deinit(gpa);
        var norm_file: ?[]u8 = null;
        errdefer if (norm_file) |f| gpa.free(f);
        if (schema.numNormFields() > 0) {
            norm_file = try dir.readSegmentFileAllocExact(gpa, id, directory.ext_fieldnorm, try norm_codec.imageBytes(schema.numNormFields(), meta.num_docs));
            try norm_codec.parseFieldNorms(gpa, norm_file.?, &norm_columns);
        }
        if (norm_columns.items.len != schema.numNormFields()) return error.CorruptFile;
        for (norm_columns.items) |column| if (column.len != meta.num_docs) return error.CorruptFile;
        const cols = try norm_columns.toOwnedSlice(gpa);
        errdefer gpa.free(cols);

        var numeric_fields: u16 = 0;
        for (schema.fields.items) |def| {
            if (def.type.isNumeric() and !def.multi_valued) numeric_fields += 1;
        }

        // Scalar numeric schema guarantees the base column file. Avoid probing
        // the same path immediately before opening it.
        var column_owner: ?*column_codec.MappedOwner = null;
        errdefer if (column_owner) |owner| owner.deinit(gpa);
        var column_reader: ?column_codec.ColumnReader = null;
        if (numeric_fields != 0) {
            column_owner = column_codec.MappedOwner.open(gpa, dir, id, presence_reader) catch |err| return if (err == error.FileNotFound) error.CorruptFile else err;
            column_reader = column_owner.?.borrowedReader();
        }

        for (schema.fields.items, 0..) |def, fid| {
            if (!def.type.isNumeric() or def.multi_valued) continue;
            const cr = column_reader orelse return error.CorruptFile;
            const col = (try cr.columnForField(@intCast(fid))) orelse return error.CorruptFile;
            if ((try cr.columnInfo(col)).num_values != meta.num_docs) return error.CorruptFile;
        }
        if (column_reader) |cr| if (cr.num_cols != numeric_fields) return error.CorruptFile;
        if (docstore.num_docs != meta.num_docs) return error.CorruptFile;

        var numeric_file: ?directory.BlockReader = null;
        errdefer if (numeric_file) |*r| r.close();
        var numeric_reader: ?numeric_mod.Reader = null;
        if (meta.has_numeric_lists != (schema.numNumericLists() > 0)) return error.CorruptFile;
        if (meta.has_numeric_lists) {
            numeric_file = try dir.openBlockReader(id, directory.ext_numeric_lists);
            numeric_reader = try numeric_mod.Reader.initSource(numeric_file.?.byteSource());
            if (numeric_reader.?.docs != meta.num_docs or numeric_reader.?.fields != schema.numNumericLists()) return error.CorruptFile;
            for (schema.fields.items, 0..) |def, fid| {
                if (((try numeric_reader.?.field(@intCast(fid))) != null) != (def.multi_valued and def.type.isNumeric())) return error.CorruptFile;
            }
        }
        var has_any_vector = false;
        var has_dense_vector = false;
        var all_dense_on_disk = true;
        var has_extra_on_disk = false;
        var all_extra_on_disk = true;
        for (schema.fields.items) |def| {
            if (def.type != .vector) continue;
            has_any_vector = true;
            if (def.vector_kind == .dense) {
                has_dense_vector = true;
                if (!def.vector_index.on_disk) all_dense_on_disk = false;
                if (def.vector_index.quantization != .none) all_extra_on_disk = false;
            } else {
                if (def.vector_index.on_disk) has_extra_on_disk = true else all_extra_on_disk = false;
            }
        }
        const force_vector_paged = if (has_dense_vector) all_dense_on_disk else (has_extra_on_disk and all_extra_on_disk);
        const force_extra_paged = has_extra_on_disk and all_extra_on_disk;

        var vector_file: ?directory.BlockReader = null;
        errdefer if (vector_file) |*vf| vf.close();
        var vector_reader: ?vectors_mod.Reader = null;
        if (has_any_vector) {
            vector_file = try dir.openBlockReaderMode(id, directory.ext_vector, force_vector_paged);
            vector_reader = try vectors_mod.Reader.initSource(vector_file.?.byteSource());
            if (vector_reader.?.num_docs != meta.num_docs) return error.CorruptFile;
        }
        var vector_fields: u16 = 0;
        for (schema.fields.items, 0..) |def, fid| {
            if (def.type != .vector or def.vector_kind != .dense) continue;
            vector_fields += 1;
            const field = vector_reader.?.field(@intCast(fid)) orelse return error.CorruptFile;
            if (field.dimensions != def.dimensions or field.metric != def.metric or field.datatype != def.vector_datatype) return error.CorruptFile;
        }
        if (vector_reader) |vr| if (vr.num_fields != vector_fields) return error.CorruptFile;
        var vector_extra_file: ?directory.BlockReader = null;
        errdefer if (vector_extra_file) |*ef| ef.close();
        var vector_extra: ?vector_extra_mod.Reader = null;
        var multi_graphs: []?hnsw_mod.Reader = &.{};
        errdefer gpa.free(multi_graphs);
        if (vector_extra_mod.expected(schema)) {
            vector_extra_file = try dir.openBlockReaderMode(id, "vextra", force_extra_paged);
            vector_extra = try vector_extra_mod.Reader.initSource(vector_extra_file.?.byteSource());
            if (vector_extra.?.docs != meta.num_docs) return error.CorruptFile;
            multi_graphs = try gpa.alloc(?hnsw_mod.Reader, schema.numFields());
            @memset(multi_graphs, null);
            var fields: usize = 0;
            for (schema.fields.items, 0..) |def, fid| {
                const stored = vector_extra.?.field(@intCast(fid));
                const required = def.type == .vector and (def.vector_kind != .dense or def.vector_index.quantization != .none);
                if ((stored != null) != required) return error.CorruptFile;
                if (stored) |field| {
                    fields += 1;
                    if (field.kind != def.vector_kind or field.dimensions != def.dimensions or field.metric != def.metric or field.datatype != def.vector_datatype or field.quantization != def.vector_index.quantization) return error.CorruptFile;
                    if (field.kind == .dense) {
                        const original = vector_reader orelse return error.CorruptFile;
                        const dense = original.field(@intCast(fid)) orelse return error.CorruptFile;
                        for (0..meta.num_docs) |doc| {
                            try execution_mod.charge(1);
                            if (field.present(@intCast(doc)) != original.present(dense, @intCast(doc))) return error.CorruptFile;
                        }
                    } else if (field.kind == .multi_dense) {
                        if (field.fde_index != (def.vector_index.algorithm == .muvera)) return error.CorruptFile;
                        if (field.fde_index) {
                            const hdr = try field.fdeHeader();
                            const mcfg = def.vector_index.muvera;
                            if (hdr.num_repetitions != mcfg.num_repetitions or
                                hdr.simhash_projections != mcfg.simhash_projections or
                                hdr.projection_dimensions != mcfg.projection_dimensions or
                                hdr.fde_dimensions != mcfg.fdeDimensionsFor(def.dimensions) or
                                hdr.seed != mcfg.seed) return error.CorruptFile;
                        }
                        const graph_src = field.graphSource();
                        const expects_graph = def.vector_index.algorithm == .hnsw or def.vector_index.algorithm == .muvera;
                        if ((graph_src.len() != 0) != expects_graph) return error.CorruptFile;
                        if (graph_src.len() != 0) {
                            multi_graphs[fid] = try hnsw_mod.Reader.initSource(graph_src);
                            const graph_field = multi_graphs[fid].?.field(@intCast(fid)) orelse return error.CorruptFile;
                            if (graph_field.m != def.vector_index.hnsw.m) return error.CorruptFile;
                            if (field.fde_index and graph_field.binary_shortcuts) return error.CorruptFile;
                        }
                    }
                }
            }
            if (fields != vector_extra.?.fields) return error.CorruptFile;
        }
        var binary_file: ?directory.BlockReader = null;
        errdefer if (binary_file) |*r| r.close();
        var binary_reader: ?binary_mod.Reader = null;
        if (schema.numBinaryValues() > 0) {
            binary_file = try dir.openBlockReader(id, directory.ext_binary);
            binary_reader = try binary_mod.Reader.initSource(binary_file.?.byteSource());
            if (binary_reader.?.docs != meta.num_docs or binary_reader.?.fields != schema.numBinaryValues()) return error.CorruptFile;
            for (schema.fields.items, 0..) |def, fid| {
                const col = try binary_reader.?.field(@intCast(fid));
                if ((col != null) != (def.type.isBinaryColumn())) return error.CorruptFile;
                if (col) |c| {
                    const expected = binary_mod.spatialSpec(def);
                    if (c.tree) |tree| {
                        if (expected == null or !std.meta.eql(expected.?, tree.spec)) return error.CorruptFile;
                        if (def.type == .point or def.type == .geo_shape) for (0..meta.num_docs) |doc| {
                            const values = try c.row(@intCast(doc));
                            for (0..values.len()) |i| {
                                const span_val = try values.valueSpan(i);
                                try typed_mod.validateSpan(def, span_val.source, span_val.offset, span_val.len);
                            }
                        };
                    } else if (expected != null) return error.CorruptFile;
                }
                if (col) |c| if (!def.multi_valued) {
                    for (0..meta.num_docs) |doc| if ((try c.row(@intCast(doc))).len() > 1) return error.CorruptFile;
                };
            }
        }
        var strings_file: ?directory.BlockReader = null;
        errdefer if (strings_file) |*r| r.close();
        var strings_reader: ?strings_mod.Reader = null;
        if (meta.has_string_values != (schema.numStringValues() > 0)) return error.CorruptFile;
        if (meta.has_string_values) {
            strings_file = try dir.openBlockReader(id, directory.ext_strings);
            strings_reader = try strings_mod.Reader.openSource(strings_file.?.byteSource());
            if (strings_reader.?.docs != meta.num_docs or strings_reader.?.fields != schema.numStringValues()) return error.CorruptFile;
            for (schema.fields.items, 0..) |f, fid| {
                const column = try strings_reader.?.field(@intCast(fid));
                if ((column != null) != (f.fast and (f.type == .text or f.type == .string))) return error.CorruptFile;
                if (column) |c| if (!f.multi_valued) {
                    for (0..c.docs) |doc| if ((try c.ordinalsFor(@intCast(doc))).len() > 1) return error.CorruptFile;
                };
            }
        }
        var offsets_reader_file: ?directory.BlockReader = null;
        errdefer if (offsets_reader_file) |*r| r.close();
        var offsets_reader: ?offsets_mod.Reader = null;
        if (meta.has_offsets != schema.hasOffsets()) return error.CorruptFile;
        if (meta.has_offsets) {
            offsets_reader_file = try dir.openBlockReader(id, directory.ext_offsets);
            offsets_reader = try offsets_mod.Reader.initSource(gpa, offsets_reader_file.?.byteSource());
            if (offsets_reader.?.docs != meta.num_docs or offsets_reader.?.fields != schema.numFields()) return error.CorruptFile;
        }
        var vector_backend = try vector_index.Reader.open(dir, id, meta.has_vector_graph, vector_reader, schema);
        errdefer vector_backend.deinit();
        var del: ?deletion_codec.DelBitmap = null;
        errdefer if (del) |*d| d.deinit(gpa);
        if (meta.del_gen > 0) {
            var name_buf: [32]u8 = undefined;
            const ext = std.fmt.bufPrint(&name_buf, "del.{d}", .{meta.del_gen}) catch unreachable;
            const del_bytes = try dir.readSegmentFileAllocExact(gpa, id, ext, deletion_codec.imageBytes(meta.num_docs));
            defer gpa.free(del_bytes);
            del = try deletion_codec.DelBitmap.parse(gpa, del_bytes);
            if (del.?.num_docs != meta.num_docs or del.?.deleted_count != meta.deleted) return error.CorruptFile;
        }

        // Immutable snapshot cache: query preparation never scans all vector rows.
        var live_vector_counts: []u32 = &.{};
        errdefer gpa.free(live_vector_counts);
        if (vector_reader) |vr| {
            live_vector_counts = try gpa.alloc(u32, schema.numFields());
            @memset(live_vector_counts, 0);
            for (schema.fields.items, 0..) |def, fid| {
                if (def.type != .vector) continue;
                const vf = vr.field(@intCast(fid));
                const presence_bits = presence_reader.column(@intCast(fid));
                for (0..meta.num_docs) |ordinal| {
                    try execution_mod.charge(1);
                    const doc: u32 = @intCast(ordinal);
                    const has_value = if (def.vector_kind == .dense) vr.present(vf orelse return error.CorruptFile, doc) else (vector_extra.?.field(@intCast(fid)) orelse return error.CorruptFile).present(doc);
                    if (has_value != presence_mod.contains(presence_bits, doc)) return error.CorruptFile;
                    if (has_value and !(if (del) |d| d.isDeleted(doc) else false)) {
                        live_vector_counts[fid] += 1;
                    }
                }
            }
        }

        var columns = try column_view_mod.Set.open(gpa, dir, id, meta.num_docs, meta.column_views, schema);
        errdefer columns.deinit();
        storage.* = .{
            .gpa = gpa,
            .source_dir = source_dir,
            .meta = meta,
            .columns = columns,
            .term_reader = term_reader,
            .term_stats_map = term_stats_map,
            .term_stats_file = term_stats_file,
            .term_stats = term_stats,
            .offsets_reader_file = offsets_reader_file,
            .offsets_reader = offsets_reader,
            .binary_file = binary_file,
            .binary_reader = binary_reader,
            .strings_file = strings_file,
            .numeric_file = numeric_file,
            .numeric_reader = numeric_reader,
            .strings_reader = strings_reader,
            .presence_map = presence_map,
            .presence_file = presence_file,
            .presence_reader = presence_reader,
            .idx_reader = idx_reader,
            .pos_reader = pos_reader,
            .store_map = store_map,
            .norm_file = norm_file,
            .column_owner = column_owner,
            .column_reader = column_reader,
            .vector_file = vector_file,
            .vector_reader = vector_reader,
            .live_vector_counts = live_vector_counts,
            .vector_extra_file = vector_extra_file,
            .vector_extra = vector_extra,
            .multi_graphs = multi_graphs,
            .vector_backend = vector_backend,
            .term_dict = term_dict,
            .docstore = docstore,
            .norm_columns = cols,
            .del = del,
        };
        var result = fromBase(@ptrCast(storage));
        storage.payload = try payload_index_mod.View.open(gpa, dir, id, meta.num_docs, schema, &result);
        result.payload = payload_index_mod.QueryView.fromFile(&storage.payload);
        return result;
    }
};
