//! 매니페스트(meta.json): 스키마 + 세그먼트 목록. 원자 교체가 커밋의 핵심.

const index_mod = @import("../../testing/index.zig");
const schema_mod = @import("../../model/schema.zig");
const segment_mod = @import("segment.zig");
const snapshot_mod = @import("snapshot.zig");
const directory = @import("directory.zig");
const analyzer_mod = @import("../../analysis/analyzer.zig");
const synonyms_mod = @import("../../analysis/synonyms.zig");
const indexing_mod = @import("../../analysis/indexing.zig");
const config_mod = @import("../../vector/config.zig");
const extra_mod = @import("../../vector/extra.zig");
const fields_mod = @import("../../json/fields.zig");
const column_mod = @import("../../vector/column.zig");
const delta_mod = @import("../../values/delta.zig");

const std = @import("std");
const TestIndex = index_mod.Index;
const Allocator = std.mem.Allocator;

const Schema = schema_mod.Schema;
const FieldDef = schema_mod.FieldDef;
const SegmentMeta = segment_mod.SegmentMeta;

// ---- JSON 매핑 구조체 (std.json static) ----

const FieldJson = struct {
    name: []const u8,
    type: []const u8,
    indexed: bool = true,
    stored: bool = true,
    positions: bool = false,
    offsets: bool = false,
    fast: bool = false,
    filter_index: bool = false,
    multi_valued: bool = false,
    position_gap: u32 = 100,
    offset_gap: u32 = 1,
    analyzer: []const u8 = "default",
    query_analyzer: ?[]const u8 = null,
    stop_words: []const []const u8 = &.{},
    analysis_chain: ?analyzer_mod.Chain = null,
    query_synonyms: []const synonyms_mod.TextRule = &.{},
    synonym_keep_original: bool = true,
    index_synonyms: []const synonyms_mod.TextRule = &.{},
    index_synonym_keep_original: bool = true,
    index_graph: indexing_mod.Options = .{},
    vector_index: config_mod.Config = .{},
    vector_kind: extra_mod.Kind = .dense,
    vector_datatype: config_mod.Datatype = .float32,
    sparse_modifier: config_mod.SparseModifier = .none,
    dimensions: u16 = 0,
    json_options: fields_mod.Options = .{},
    metric: column_mod.Metric = .cosine,
};

const SegmentJson = struct {
    id: []const u8,
    num_docs: u32,
    deleted: u32 = 0,
    del_gen: u32 = 0,
    del_stamp: u64 = 0,
    column_view_stamp: u64 = 0,
    column_views: []const delta_mod.Ref = &.{},
    updated_fields: []const u16 = &.{},
    has_vector_graph: bool = false,
    has_offsets: bool = false,
    has_string_values: bool = false,
    has_numeric_lists: bool = false,
    total_tokens: []const u64,
    doc_counts: []const u32,
};

// Positions are a required, separately owned segment stream from this version.
pub const current_version: u32 = 56;
const ManifestJson = struct {
    format_version: u32,
    snapshot_id: [32]u8,
    schema: []const FieldJson,
    analyzers: []const schema_mod.AnalyzerDefinition = &.{},
    segments: []const SegmentJson,
};

pub const Manifest = struct {
    schema: Schema,
    segments: std.ArrayList(SegmentMeta) = .empty,
    gpa: Allocator,

    pub fn deinit(self: *Manifest) void {
        self.schema.deinit();
        for (self.segments.items) |*s| s.deinit(self.gpa);
        self.segments.deinit(self.gpa);
    }

    pub fn clone(self: *const Manifest, gpa: Allocator) !Manifest {
        return self.view().clone(gpa);
    }

    pub fn view(self: *const Manifest) View {
        return .{ .schema = &self.schema, .segments = self.segments.items };
    }

    pub fn totalDocs(self: *const Manifest) u64 {
        var n: u64 = 0;
        for (self.segments.items) |s| n += s.liveDocs();
        return n;
    }
};

/// One canonical search-root image prepared before any publication authority
/// makes it visible. The allocator owns bytes until deinit.
pub const OwnedImage = struct {
    allocator: Allocator,
    bytes: []u8,
    snapshot: [32]u8,

    pub fn deinit(self: *OwnedImage) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }

    fn takeBytes(self: *OwnedImage) []u8 {
        const bytes = self.bytes;
        self.* = undefined;
        return bytes;
    }
};

/// Read-only metadata borrow. It cannot deinitialize or publish its owner's
/// schema and segment storage; clone is the explicit ownership boundary.
pub const View = struct {
    schema: *const Schema,
    segments: []const SegmentMeta,

    pub fn range(self: View, begin: usize, end: usize) View {
        std.debug.assert(begin <= end and end <= self.segments.len);
        return .{ .schema = self.schema, .segments = self.segments[begin..end] };
    }

    pub fn clone(self: View, gpa: Allocator) !Manifest {
        var result = Manifest{ .schema = try self.schema.clone(gpa), .gpa = gpa };
        errdefer result.deinit();
        result.segments = try SegmentMeta.cloneList(gpa, self.segments);
        return result;
    }
};

pub const Resources = struct { clone_heap_bound: usize, encode_heap_bound: usize, encoded_bytes: usize, encode_request_calls: usize, encode_padding_bytes: usize, decode_heap_bound: usize };
/// Fixed immutable metadata: execute only clone/encoding with allocation growth
/// forced to allocate/copy. No files, providers' analysis, or document rows.
pub fn resourceBound(a: Allocator, view: View) !Resources {
    var clone_trace = @import("../../storage/allocation_trace.zig").Trace{ .backing = a };
    var cloned = try view.clone(clone_trace.allocator());
    defer cloned.deinit();
    var encode_trace = @import("../../storage/allocation_trace.zig").Trace{ .backing = a };
    const bytes = try encodeView(encode_trace.allocator(), view);
    defer encode_trace.allocator().free(bytes);
    var decode_trace = @import("../../storage/allocation_trace.zig").Trace{ .backing = a };
    var decoded = try decode(decode_trace.allocator(), bytes, view.schema.providers.items);
    defer decoded.deinit();
    return .{ .clone_heap_bound = clone_trace.requested_bytes, .encode_heap_bound = encode_trace.requested_bytes, .encoded_bytes = bytes.len, .encode_request_calls = encode_trace.allocation_calls, .encode_padding_bytes = encode_trace.alignment_padding_bytes, .decode_heap_bound = decode_trace.requested_bytes };
}

/// Encode one complete immutable metadata view. Callers may publish it through
/// meta.json or retain it as a recovery checkpoint without duplicating values.
pub fn encode(gpa: Allocator, mn: *const Manifest) ![]u8 {
    return encodeView(gpa, mn.view());
}

pub fn encodeView(gpa: Allocator, mn: View) ![]u8 {
    var image = try prepareView(gpa, mn);
    return image.takeBytes();
}

pub fn prepareView(gpa: Allocator, mn: View) !OwnedImage {
    const snapshot = snapshot_mod.snapshot(mn.schema, mn.segments);
    return .{ .allocator = gpa, .bytes = try encodeViewWithSnapshot(gpa, mn, snapshot), .snapshot = snapshot };
}

fn encodeViewWithSnapshot(gpa: Allocator, mn: View, snapshot: [32]u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fields = try arena.alloc(FieldJson, mn.schema.numFields());
    for (mn.schema.fields.items, 0..) |resolved, i| {
        const f = mn.schema.fieldDefinition(resolved);
        fields[i] = .{
            .name = f.name,
            .type = f.type.name(),
            .indexed = f.indexed,
            .stored = f.stored,
            .positions = f.positions,
            .offsets = f.offsets,
            .fast = f.fast,
            .filter_index = f.filter_index,
            .multi_valued = f.multi_valued,
            .position_gap = f.position_gap,
            .offset_gap = f.offset_gap,
            .analyzer = f.analyzer,
            .query_analyzer = f.query_analyzer,
            .stop_words = f.stop_words,
            .analysis_chain = f.analysis_chain,
            .query_synonyms = f.query_synonyms,
            .synonym_keep_original = f.synonym_keep_original,
            .index_synonyms = f.index_synonyms,
            .index_synonym_keep_original = f.index_synonym_keep_original,
            .index_graph = f.index_graph,
            .dimensions = f.dimensions,
            .json_options = f.json_options,
            .metric = f.metric,
            .vector_index = f.vector_index,
            .vector_kind = f.vector_kind,
            .vector_datatype = f.vector_datatype,
            .sparse_modifier = f.sparse_modifier,
        };
    }
    const segs = try arena.alloc(SegmentJson, mn.segments.len);
    // 주의: 포인터 순회 — 값 복사로 idSlice()를 얻으면 모든 슬라이스가
    // 같은 스택 슬롯을 가리켜 직렬화 시 마지막 id로 덮어써진다.
    for (mn.segments, 0..) |*s, i| {
        segs[i] = .{
            .id = s.idSlice(),
            .num_docs = s.num_docs,
            .deleted = s.deleted,
            .del_gen = s.del_gen,
            .del_stamp = s.del_stamp,
            .column_view_stamp = s.column_view_stamp,
            .column_views = s.column_views,
            .updated_fields = s.updated_fields,
            .has_vector_graph = s.has_vector_graph,
            .has_offsets = s.has_offsets,
            .has_string_values = s.has_string_values,
            .has_numeric_lists = s.has_numeric_lists,
            .total_tokens = s.total_tokens,
            .doc_counts = s.doc_counts,
        };
    }
    const doc = ManifestJson{
        .format_version = current_version,
        .snapshot_id = snapshot,
        .schema = fields,
        .analyzers = mn.schema.analyzers.items,
        .segments = segs,
    };
    return std.json.Stringify.valueAlloc(gpa, doc, .{});
}

/// 매니페스트를 JSON으로 직렬화해 원자 기록.
pub fn write(gpa: Allocator, dir: *directory.Directory, mn: *const Manifest) !void {
    const json_bytes = try encodeView(gpa, mn.view());
    defer gpa.free(json_bytes);
    try dir.writeManifestAtomic(json_bytes);
}

/// 매니페스트 읽기. 없으면 null.
pub fn read(gpa: Allocator, dir: *directory.Directory) !?Manifest {
    return readWithProviders(gpa, dir, &.{});
}
pub fn readWithProviders(gpa: Allocator, dir: *directory.Directory, providers: []const analyzer_mod.Provider) !?Manifest {
    const bytes = (try dir.readManifestAlloc(gpa)) orelse return null;
    defer gpa.free(bytes);

    return try decode(gpa, bytes, providers);
}

/// Decode the same complete view used by meta.json and attribute WAL frames.
pub fn decode(gpa: Allocator, bytes: []const u8, providers: []const analyzer_mod.Provider) !Manifest {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Reject incompatible versions before interpreting their segment fields.
    const header = std.json.parseFromSlice(struct { format_version: u32 }, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptManifest,
    };
    defer header.deinit();
    if (header.value.format_version != current_version) return error.UnsupportedFormat;

    const parsed = std.json.parseFromSlice(ManifestJson, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptManifest,
    };
    defer parsed.deinit();
    const v = parsed.value;

    var mn = Manifest{ .schema = Schema.init(gpa), .gpa = gpa };
    errdefer mn.deinit();
    for (providers) |provider| try mn.schema.registerProvider(provider);
    for (v.analyzers) |definition| try mn.schema.registerAnalyzer(definition);
    for (v.schema) |f| {
        const ft = std.meta.stringToEnum(schema_mod.FieldType, f.type) orelse return error.CorruptManifest;
        _ = try mn.schema.addField(.{
            .name = f.name,
            .type = ft,
            .indexed = f.indexed,
            .stored = f.stored,
            .positions = f.positions,
            .offsets = f.offsets,
            .fast = f.fast,
            .filter_index = f.filter_index,
            .multi_valued = f.multi_valued,
            .position_gap = f.position_gap,
            .offset_gap = f.offset_gap,
            .analyzer = f.analyzer,
            .query_analyzer = f.query_analyzer,
            .stop_words = f.stop_words,
            .analysis_chain = f.analysis_chain,
            .query_synonyms = f.query_synonyms,
            .synonym_keep_original = f.synonym_keep_original,
            .index_synonyms = f.index_synonyms,
            .index_synonym_keep_original = f.index_synonym_keep_original,
            .index_graph = f.index_graph,
            .dimensions = f.dimensions,
            .json_options = f.json_options,
            .metric = f.metric,
            .vector_index = f.vector_index,
            .vector_kind = f.vector_kind,
            .vector_datatype = f.vector_datatype,
            .sparse_modifier = f.sparse_modifier,
        });
    }
    const nfields = mn.schema.numFields();
    for (v.segments) |s| {
        if (s.id.len != segment_mod.segment_id_len) return error.CorruptManifest;
        for (s.id) |byte| if (!std.ascii.isHex(byte)) return error.CorruptManifest;
        if (s.total_tokens.len != nfields or s.doc_counts.len != nfields or s.deleted > s.num_docs or (s.deleted > 0 and s.del_gen == 0)) return error.CorruptManifest;
        if (s.del_gen == 0 and s.del_stamp != 0) return error.CorruptManifest;
        for (s.doc_counts) |count| if (count > s.num_docs) return error.CorruptManifest;
        for (mn.segments.items) |*previous| if (std.mem.eql(u8, previous.idSlice(), s.id)) return error.CorruptManifest;
        for (s.updated_fields, 0..) |fid, i| {
            if (fid >= nfields or (i > 0 and fid <= s.updated_fields[i - 1])) return error.CorruptManifest;
            const def = mn.schema.field(fid);
            if (def.type != .vector and !def.hasReplaceableColumn()) return error.CorruptManifest;
        }
        if ((s.column_view_stamp == 0) != (s.column_views.len == 0)) return error.CorruptManifest;
        for (s.column_views, 0..) |ref, i| {
            if (ref.field >= nfields or (i > 0 and ref.field <= s.column_views[i - 1].field) or (ref.base == 0 and ref.delta == 0)) return error.CorruptManifest;
            const def = mn.schema.field(ref.field);
            if (!def.canUpdateColumn()) return error.CorruptManifest;
            if (std.mem.indexOfScalar(u16, s.updated_fields, ref.field) == null) return error.CorruptManifest;
        }
        const views = try gpa.dupe(delta_mod.Ref, s.column_views);
        errdefer gpa.free(views);
        const updated = try gpa.dupe(u16, s.updated_fields);
        errdefer gpa.free(updated);
        var id: segment_mod.SegmentId = undefined;
        @memcpy(&id, s.id);
        const tokens = try gpa.dupe(u64, s.total_tokens);
        errdefer gpa.free(tokens);
        const counts = try gpa.dupe(u32, s.doc_counts);
        errdefer gpa.free(counts);
        try mn.segments.append(gpa, .{
            .id = id,
            .num_docs = s.num_docs,
            .deleted = s.deleted,
            .del_gen = s.del_gen,
            .del_stamp = s.del_stamp,
            .column_view_stamp = s.column_view_stamp,
            .column_views = views,
            .updated_fields = updated,
            .has_vector_graph = s.has_vector_graph,
            .has_offsets = s.has_offsets,
            .has_string_values = s.has_string_values,
            .has_numeric_lists = s.has_numeric_lists,
            .total_tokens = tokens,
            .doc_counts = counts,
        });
    }
    if (!std.mem.eql(u8, &v.snapshot_id, &snapshot_mod.snapshot(&mn.schema, mn.segments.items))) return error.CorruptManifest;
    return mn;
}

test "manifest rejects unsupported formats without per-feature compatibility branches" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var dir = try directory.Directory.create(a, io, path);
    defer dir.close();
    for ([_]u32{ 0, 5, 39, current_version - 1, current_version + 1 }) |version| {
        const bytes = try std.fmt.allocPrint(a, "{{\"format_version\":{d},\"schema\":[],\"segments\":[]}}", .{version});
        defer a.free(bytes);
        try dir.dir.writeFile(io, .{ .sub_path = "meta.json", .data = bytes });
        try std.testing.expectError(error.UnsupportedFormat, read(a, &dir));
    }
    // Previous manifests include fields no longer present in SegmentJson.
    // Their version must be rejected before interpreting their payload.
    const legacy = "{\"format_version\":42,\"schema\":[],\"segments\":[{\"column_gen\":1,\"column_stamp\":7}]}";
    try dir.dir.writeFile(io, .{ .sub_path = "meta.json", .data = legacy });
    try std.testing.expectError(error.UnsupportedFormat, read(a, &dir));
    const invalid_current = try std.fmt.allocPrint(a, "{{\"format_version\":{d},\"schema\":[],\"segments\":[{{\"id\":\"0123456789abcdef\",\"num_docs\":0,\"total_tokens\":[],\"doc_counts\":[],\"column_gen\":1,\"column_stamp\":7}}]}}", .{current_version});
    defer a.free(invalid_current);
    try dir.dir.writeFile(io, .{ .sub_path = "meta.json", .data = invalid_current });
    try std.testing.expectError(error.CorruptManifest, read(a, &dir));
}

test "manifest snapshot rejects a semantically valid metadata mutation" {
    const a = std.testing.allocator;
    var schema = Schema.init(a);
    _ = try schema.addField(.{ .name = "body", .type = .text });
    var mn = Manifest{ .schema = schema, .gpa = a };
    defer mn.deinit();
    const encoded = try encode(a, &mn);
    defer a.free(encoded);
    const corrupted = try a.dupe(u8, encoded);
    defer a.free(corrupted);
    const field_name = std.mem.indexOf(u8, corrupted, "body") orelse return error.TestUnexpectedResult;
    corrupted[field_name] = 'x';
    try std.testing.expectError(error.CorruptManifest, decode(a, corrupted, &.{}));
}
