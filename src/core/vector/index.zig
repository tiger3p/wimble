//! Backend boundary: persisted construction, mapped lifetime and candidate retrieval.
//! Shared filtering, exact oracle/fallback and final score collection live in IndexReader.
const hnsw = @import("hnsw.zig");
const vectors = @import("column.zig");
const checksum_mod = @import("../storage/checksum.zig");
const directory = @import("../index/catalog/directory.zig");
const schema_mod = @import("../model/schema.zig");
const config_mod = @import("config.zig");
const contract = @import("search.zig");
const payload_index_mod = @import("../index/read/payload_index.zig");

const std = @import("std");
const A = std.mem.Allocator;

const Schema = schema_mod.Schema;
pub const Config = config_mod.Config;
pub const Algorithm = config_mod.Algorithm;

pub const Options = contract.Options;
pub const Stats = contract.Stats;
pub const Outcome = contract.Outcome;

pub fn needsIndex(schema: *const Schema) bool {
    for (schema.fields.items) |f| if (f.type == .vector and f.vector_kind == .dense and f.vector_index.algorithm != .flat) return true;
    return false;
}
/// The graph borrows mapped numeric trees only for its synchronous build.
/// Both segment creation and vector-base replacement use this owner.
pub const PayloadFields = struct {
    allocator: A,
    files: std.ArrayList(directory.BlockReader) = .empty,
    fields: std.ArrayList(hnsw.PayloadField) = .empty,

    pub fn init(a: A, dir: *directory.Directory, id: []const u8, docs: u32, schema: *const Schema) !PayloadFields {
        var result = PayloadFields{ .allocator = a };
        errdefer result.deinit();
        for (schema.fields.items, 0..) |def, fid| {
            if (!def.type.isNumeric() or !def.filter_index or def.multi_valued) continue;
            var name: [64]u8 = undefined;
            var reader_file = try dir.openBlockReader(id, try payload_index_mod.baseExt(&name, @intCast(fid)));
            errdefer reader_file.close();
            const reader = try payload_index_mod.Reader.initSource(reader_file.byteSource(), def);
            if (reader.docs != docs or reader.field != fid) return error.CorruptFile;
            try result.fields.append(a, .{ .fid = @intCast(fid), .tree = reader.tree orelse return error.CorruptFile });
            try result.files.append(a, reader_file);
        }
        return result;
    }

    pub fn deinit(self: *PayloadFields) void {
        for (self.files.items) |*file| file.close();
        self.files.deinit(self.allocator);
        self.fields.deinit(self.allocator);
    }
};
/// One dispatch point for flush and merge; flat fields retain only the shared vector column.
pub fn build(a: A, dir: *directory.Directory, id: []const u8, vr: vectors.Reader, schema: *const Schema) !void {
    var fields: std.ArrayList(hnsw.FieldBuild) = .empty;
    defer fields.deinit(a);
    for (schema.fields.items, 0..) |f, fid| {
        if (f.type != .vector or f.vector_kind != .dense) continue;
        try f.vector_index.validate();
        switch (f.vector_index.algorithm) {
            .flat => {},
            .hnsw => try fields.append(a, .{
                .fid = @intCast(fid),
                .options = f.vector_index.hnsw,
                .binary_shortcuts = f.vector_index.quantization == .binary,
                .quantization = f.vector_index.quantization,
            }),
            .muvera => return error.InvalidVector,
        }
    }
    if (fields.items.len == 0) return;
    var payload_fields = try PayloadFields.init(a, dir, id, vr.num_docs, schema);
    defer payload_fields.deinit();
    for (fields.items) |*field| if (field.binary_shortcuts) {
        field.payload_fields = payload_fields.fields.items;
    };
    const fs = try directory.FileSink.create(a, dir.io, dir, id, directory.ext_graph);
    var finished = false;
    errdefer if (!finished) fs.abort();
    var sink = fs.sink();
    hnsw.writeFields(a, &sink, vr, fields.items) catch |err| return fs.resolveError(err);
    try fs.finish();
    finished = true;
}

pub const Field = union(Algorithm) {
    flat: void,
    hnsw: struct { reader: hnsw.Reader, field: hnsw.Reader.Field },
    muvera: void,
    pub fn estimatedVisits(self: Field, k: usize, options: Options) u64 {
        return switch (self) {
            .flat, .muvera => 0,
            .hnsw => |index| @as(u64, @max(k, options.ef_search)) * index.field.count,
        };
    }
    /// All implementations must apply eligibility before retaining top-K candidates.
    /// Graph navigation may visit ineligible nodes; those are never returned.
    pub fn searchControlledPrepared(self: Field, a: A, vr: anytype, vf: vectors.Reader.Field, query: *const vectors.PreparedScorer, eligible: contract.Eligibility, k: usize, options: Options, execution: *contract.Execution) !Outcome {
        return switch (self) {
            .flat, .muvera => error.NoApproximateIndex,
            .hnsw => |index| hnsw.searchControlledPrepared(a, index.reader, index.field, vr, vf, query, eligible, k, options, execution),
        };
    }
    pub fn searchControlledScored(self: Field, a: A, eligible: contract.Eligibility, k: usize, options: Options, execution: *contract.Execution, scorer: anytype) !Outcome {
        return switch (self) {
            .flat, .muvera => error.NoApproximateIndex,
            .hnsw => |index| hnsw.searchControlledScored(a, index.reader, index.field, eligible, k, options, execution, scorer),
        };
    }
};

pub const Reader = struct {
    file: directory.BlockReader = .{},
    implementation: union(enum) { none, hnsw: hnsw.Reader } = .none,
    pub fn open(dir: *directory.Directory, id: []const u8, has_index: bool, vr: ?vectors.Reader, schema: *const Schema) !Reader {
        var self = Reader{};
        errdefer self.deinit();
        if (has_index and !needsIndex(schema)) return error.CorruptFile;
        if (!has_index) return self;
        const values = vr orelse return error.CorruptFile;
        self.file = try dir.openBlockReader(id, directory.ext_graph);
        const graph = try hnsw.Reader.initSource(self.file.byteSource());
        try graph.validateVectorSubset(values);
        var count: usize = 0;
        for (schema.fields.items, 0..) |f, fid| {
            if (f.type != .vector or f.vector_kind != .dense) continue;
            const stored = graph.field(@intCast(fid));
            switch (f.vector_index.algorithm) {
                .flat => if (stored != null) return error.CorruptFile,
                .hnsw => {
                    const stored_field = stored orelse return error.CorruptFile;
                    if (stored_field.m != f.vector_index.hnsw.m or stored_field.binary_shortcuts != (f.vector_index.quantization == .binary)) return error.CorruptFile;
                    count += 1;
                },
                .muvera => return error.CorruptFile,
            }
        }
        if (count != graph.num_fields) return error.CorruptFile;
        self.implementation = .{ .hnsw = graph };
        return self;
    }
    pub fn deinit(self: *Reader) void {
        self.file.close();
        self.* = .{};
    }
    pub fn isMapped(self: *const Reader) bool {
        return self.file.isMapped();
    }
    pub fn integrityBytes(self: *const Reader) ?[]const u8 {
        return switch (self.implementation) {
            .none => null,
            .hnsw => self.file.slice(),
        };
    }
    pub fn integrityReceipt(self: *const Reader) ?checksum_mod.Receipt {
        return switch (self.implementation) {
            .none => null,
            .hnsw => |graph| graph.integrityReceipt(),
        };
    }
    pub fn field(self: Reader, fid: u16, config: Config) !?Field {
        if (config.algorithm == .flat) return .flat;
        return switch (self.implementation) {
            .none => null,
            .hnsw => |graph| .{ .hnsw = .{ .reader = graph, .field = graph.field(fid) orelse return error.CorruptFile } },
        };
    }
};
