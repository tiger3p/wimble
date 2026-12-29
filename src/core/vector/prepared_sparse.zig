//! Schema-bound owned sparse query weights. No Reader, collection or publication.
const std = @import("std");
const NativeSchema = @import("../index/catalog/native_schema.zig").NativeSchema;
const contract = @import("search.zig");
const extra = @import("extra.zig");
const idf = @import("idf.zig");
const memory_mod = @import("../runtime/memory.zig");
const execution_mod = @import("../runtime/execution.zig");
const A = std.mem.Allocator;
const Hash = std.crypto.hash.sha2.Sha256;
pub const Dimension = struct { dimension: u32, documents: u64 };
pub const CorpusInput = struct { binding: [32]u8, documents: u64, dimensions: []const Dimension };

pub const PreparedSparseQuery = opaque {
    const Data = struct {
        allocator: A,
        budget: memory_mod.Budget,
        storage: std.heap.ArenaAllocator,
        schema: [32]u8,
        field: u16,
        source_hash: [32]u8,
        effective_hash: [32]u8,
        prepared: contract.PreparedScoringQuery,
    };
    fn data(self: *const PreparedSparseQuery) *const Data {
        return @ptrCast(@alignCast(self));
    }
    /// Inputs are borrowed for the call; all executable state is owned.
    /// Backing allocator must reclaim individual frees, rather than retain them.
    pub fn create(a: A, native: *NativeSchema, field: u16, source: contract.ScoringQuery, corpus: CorpusInput, options: contract.Options) !*PreparedSparseQuery {
        try options.validate();
        var scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = options.max_work, .local_only = true };
        scope.enter();
        defer scope.leave();
        var execution = contract.Execution{ .options = options };
        try execution.check();
        const schema = native.borrow();
        if (field >= schema.numFields()) return error.UnknownField;
        const def = schema.field(field);
        if (def.type != .vector or def.vector_kind != .sparse or def.sparse_modifier != .idf) return error.InvalidQuery;
        try extra.validateScoringQuery(source, def);
        if (options.max_workspace_bytes < @sizeOf(Data)) return error.QueryTooComplex;
        const owned = try a.create(Data);
        errdefer a.destroy(owned);
        owned.* = .{ .allocator = a, .budget = .{ .backing = a, .max_bytes = options.max_workspace_bytes - @sizeOf(Data), .refund = true }, .storage = undefined, .schema = native.fingerprint(), .field = field, .source_hash = undefined, .effective_hash = undefined, .prepared = undefined };
        owned.storage = std.heap.ArenaAllocator.init(owned.budget.allocator());
        errdefer owned.storage.deinit();
        prepare(owned, source, corpus, &execution) catch |err| return if (err == error.OutOfMemory and owned.budget.limited) error.QueryTooComplex else err;
        return @ptrCast(owned);
    }
    fn prepare(owned: *Data, source: contract.ScoringQuery, corpus: CorpusInput, execution: *contract.Execution) !void {
        var evidence = Hash.init(.{});
        evidence.update("wimble-sparse-corpus-v1");
        evidence.update(&corpus.binding);
        number(&evidence, u64, corpus.documents);
        number(&evidence, u64, corpus.dimensions.len);
        for (corpus.dimensions, 0..) |entry, i| {
            try execution.check();
            if (entry.documents > corpus.documents or (i != 0 and corpus.dimensions[i - 1].dimension >= entry.dimension)) return error.InvalidCorpus;
            number(&evidence, u32, entry.dimension);
            number(&evidence, u64, entry.documents);
        }
        const arena = owned.storage.allocator();
        const references = try arena.alloc(contract.Input, source.referenceCount());
        for (references, 0..) |*reference, i| {
            try execution.check();
            const original = source.referenceAt(i).sparse;
            const indices = try arena.dupe(u32, original.indices);
            const values = try arena.alloc(f32, original.values.len);
            for (indices, original.values, values) |dimension, original_weight, *mapped| {
                try execution.check();
                const df = find(corpus.dimensions, dimension) orelse return error.InvalidCorpus;
                mapped.* = try idf.weight(original_weight, corpus.documents, df);
            }
            reference.* = .{ .sparse = .{ .indices = indices, .values = values } };
        }
        const effective = try source.replaceReferences(arena, references);
        owned.prepared = try contract.PreparedScoringQuery.prepare(arena, effective, execution);
        owned.source_hash = fingerprint(source, owned.schema, owned.field);
        var hash = Hash.init(.{});
        hash.update("wimble-sparse-effective-v1");
        hash.update(&owned.source_hash);
        hash.update(&evidence.finalResult());
        hash.update(&fingerprint(effective, owned.schema, owned.field));
        owned.effective_hash = hash.finalResult();
        try execution.check();
    }
    /// Read-only executable view; caller keeps this owner live during collection.
    pub fn borrow(self: *const PreparedSparseQuery) *const contract.PreparedScoringQuery {
        return &self.data().prepared;
    }
    pub fn fieldId(self: *const PreparedSparseQuery) u16 {
        return self.data().field;
    }
    pub fn checkSchema(self: *const PreparedSparseQuery, schema: [32]u8) !void {
        if (!std.mem.eql(u8, &schema, &self.data().schema)) return error.SchemaMismatch;
    }
    pub fn sourceFingerprint(self: *const PreparedSparseQuery) [32]u8 {
        return self.data().source_hash;
    }
    pub fn effectiveFingerprint(self: *const PreparedSparseQuery) [32]u8 {
        return self.data().effective_hash;
    }
    pub fn memoryBytes(self: *const PreparedSparseQuery) usize {
        return @sizeOf(Data) + self.data().budget.requested;
    }
    pub fn destroy(self: *PreparedSparseQuery) void {
        const owned = @constCast(self.data());
        const a = owned.allocator;
        owned.storage.deinit();
        a.destroy(owned);
    }
};
fn find(entries: []const Dimension, dimension: u32) ?u64 {
    var low: usize = 0;
    var high = entries.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (entries[mid].dimension < dimension) low = mid + 1 else high = mid;
    }
    return if (low < entries.len and entries[low].dimension == dimension) entries[low].documents else null;
}
fn number(hash: *Hash, comptime T: type, value: T) void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    hash.update(&bytes);
}
fn fingerprint(source: contract.ScoringQuery, schema: [32]u8, field: u16) [32]u8 {
    var hash = Hash.init(.{});
    hash.update("wimble-sparse-source-v1");
    hash.update(&schema);
    number(&hash, u16, field);
    number(&hash, u8, @backingInt(std.meta.activeTag(source)));
    number(&hash, u64, source.referenceCount());
    switch (source) {
        .recommend_best_score, .recommend_sum_scores => |q| number(&hash, u64, q.positives.len),
        .feedback => |q| {
            inline for (.{ q.coefficients.a, q.coefficients.b, q.coefficients.c }) |value| number(&hash, u32, @bitCast(value));
            for (q.items) |item| number(&hash, u32, @bitCast(item.score));
        },
        else => {},
    }
    for (0..source.referenceCount()) |i| {
        const vector = source.referenceAt(i).sparse;
        number(&hash, u64, vector.indices.len);
        for (vector.indices, vector.values) |dimension, value| {
            number(&hash, u32, dimension);
            number(&hash, u32, @bitCast(value));
        }
    }
    return hash.finalResult();
}

test "global sparse weights preserve scores across unequal partitions and all scoring references" {
    const zs = @import("../root.zig");
    const a = std.testing.allocator;
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot, .sparse_modifier = .idf });
    var full_fixture = try @import("../testing/index.zig").Index.init();
    defer full_fixture.deinit();
    var left_fixture = try @import("../testing/index.zig").Index.init();
    defer left_fixture.deinit();
    var right_fixture = try @import("../testing/index.zig").Index.init();
    defer right_fixture.deinit();
    const paths = [_][]const u8{ full_fixture.path(), left_fixture.path(), right_fixture.path() };
    const rows = [_]contract.Sparse{
        .{ .indices = &.{ 0, 1 }, .values = &.{ 2, 1 } },
        .{ .indices = &.{0}, .values = &.{1} },
        .{ .indices = &.{ 1, 2 }, .values = &.{ 2, 3 } },
        .{ .indices = &.{ 0, 2 }, .values = &.{ 0, 1 } },
    };
    for (paths, 0..) |path, partition| {
        var writer = try zs.IndexWriter.create(a, std.testing.io, path, &schema);
        defer writer.deinit();
        const documents = if (partition == 0) &rows else if (partition == 1) rows[0..1] else rows[1..];
        for (documents) |row| try writer.addEncodedDocument(.{ .sparse_vectors = &.{.{ .field_id = 0, .indices = row.indices, .values = row.values }} });
        try writer.commit();
    }
    var full = try zs.IndexReader.open(a, std.testing.io, paths[0]);
    defer full.deinit();
    var left = try zs.IndexReader.open(a, std.testing.io, paths[1]);
    defer left.deinit();
    var right = try zs.IndexReader.open(a, std.testing.io, paths[2]);
    defer right.deinit();
    const binding = try NativeSchema.copy(a, &schema);
    defer binding.release();
    const corpus = CorpusInput{ .binding = @splat(1), .documents = 4, .dimensions = &.{ .{ .dimension = 0, .documents = 3 }, .{ .dimension = 1, .documents = 2 }, .{ .dimension = 2, .documents = 2 }, .{ .dimension = 3, .documents = 0 } } };
    const positive = contract.Input{ .sparse = .{ .indices = &.{ 0, 1, 3 }, .values = &.{ 1, 0.5, 1 } } };
    const negative = contract.Input{ .sparse = .{ .indices = &.{ 1, 2 }, .values = &.{ 0.2, -0.4 } } };
    const pair = contract.ContextPair{ .positive = positive, .negative = negative };
    const queries = [_]contract.ScoringQuery{
        .{ .nearest = positive },
        .{ .recommend_best_score = .{ .positives = &.{positive}, .negatives = &.{negative} } },
        .{ .recommend_sum_scores = .{ .positives = &.{positive}, .negatives = &.{negative} } },
        .{ .context = .{ .pairs = &.{pair} } },
        .{ .discover = .{ .target = positive, .pairs = &.{pair} } },
        .{ .feedback = .{ .target = positive, .items = &.{ .{ .vector = positive, .score = 2 }, .{ .vector = negative, .score = 1 } }, .coefficients = .{ .a = 1, .b = 1, .c = 0.5 } } },
    };
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const arena = memory.allocator();
    for (queries) |source| {
        const prepared = owned: {
            const temporary_schema = try NativeSchema.copy(a, binding.borrow());
            defer temporary_schema.release();
            break :owned try zs.PreparedSparseQuery.create(a, temporary_schema, 0, source, corpus, .{});
        };
        defer prepared.destroy();
        const expected = try full.vectorQuery(arena, 0, source, 4, null, .{ .mode = .exact });
        const same = try full.vectorQueryWithSparseWeights(arena, prepared, 4, null, .{ .mode = .exact });
        try std.testing.expectEqualSlices(zs.search.Hit, expected.hits, same.hits);
        var count: usize = 0;
        for ([_]*const zs.IndexReader{ &left, &right }, 0..) |reader, ordinal| {
            const result = try reader.vectorQueryWithSparseWeights(arena, prepared, 4, null, .{ .mode = .exact });
            count += result.hits.len;
            for (result.hits) |hit| {
                var found = false;
                for (expected.hits) |oracle| if (oracle.doc_id == hit.doc_id + @as(u32, if (ordinal == 0) 0 else 1)) {
                    try std.testing.expectEqual(oracle.score, hit.score);
                    found = true;
                    break;
                };
                try std.testing.expect(found);
            }
        }
        try std.testing.expectEqual(expected.hits.len, count);
        // Membership is result eligibility, not a new scoring corpus.
        var domain: ?zs.OwnedDomain = try zs.OwnedDomain.create(a, &.{.{ .docs = 4, .values = .{ .ids = &.{ 0, 2 } } }});
        defer if (domain) |*value| value.deinit();
        const members = try full.adoptMembership(a, &domain);
        defer members.release();
        var filter = try full.prepareWithMembership(a, .{ .root = .match_all }, members);
        defer filter.deinit();
        const selected = try full.vectorQueryWithSparseWeights(arena, prepared, 4, &filter, .{ .mode = .exact });
        for (selected.hits) |hit| {
            try std.testing.expect(hit.doc_id == 0 or hit.doc_id == 2);
            for (expected.hits) |oracle| if (oracle.doc_id == hit.doc_id) try std.testing.expectEqual(oracle.score, hit.score);
        }
        try std.testing.expectError(error.StalePreparedQuery, left.vectorQueryWithSparseWeights(arena, prepared, 4, &filter, .{}));
        try std.testing.expectError(error.QueryTooComplex, full.vectorQueryWithSparseWeights(arena, prepared, 4, null, .{ .max_workspace_bytes = prepared.memoryBytes() - 1 }));
    }
}

test "global sparse weights own references reject missing evidence and clean failed preparation" {
    const zs = @import("../root.zig");
    const a = std.testing.allocator;
    var schema = zs.schema.Schema.init(a);
    _ = try schema.addField(.{ .name = "s", .type = .vector, .vector_kind = .sparse, .metric = .dot, .sparse_modifier = .idf });
    const native = try NativeSchema.copy(a, &schema);
    schema.deinit();
    defer native.release();
    var indices = [_]u32{ 1, 2 };
    var values = [_]f32{ 2, -1 };
    const input = contract.Input{ .sparse = .{ .indices = &indices, .values = &values } };
    const source = contract.ScoringQuery{ .nearest = input };
    var dimensions = [_]Dimension{ .{ .dimension = 1, .documents = 2 }, .{ .dimension = 2, .documents = 0 } };
    const corpus = CorpusInput{ .binding = @splat(1), .documents = 10, .dimensions = &dimensions };
    const prepared = try PreparedSparseQuery.create(a, native, 0, source, corpus, .{});
    defer prepared.destroy();
    const expected = prepared.borrow().source.nearest.sparse.values[0];
    try std.testing.expectEqual(@as(f32, 2) * @log(@as(f32, (10.0 - 2.0 + 0.5) / (2.0 + 0.5) + 1)), expected);
    var changed = corpus;
    changed.binding = @splat(2);
    const other = try PreparedSparseQuery.create(a, native, 0, source, changed, .{});
    defer other.destroy();
    try std.testing.expectEqualSlices(u8, &prepared.sourceFingerprint(), &other.sourceFingerprint());
    try std.testing.expect(!std.mem.eql(u8, &prepared.effectiveFingerprint(), &other.effectiveFingerprint()));
    indices[0] = 0;
    values[0] = 100;
    dimensions[0].documents = 9;
    try std.testing.expectEqual(@as(u32, 1), prepared.borrow().source.nearest.sparse.indices[0]);
    try std.testing.expectEqual(expected, prepared.borrow().source.nearest.sparse.values[0]);
    indices[0] = 1;
    values[0] = 2;
    dimensions[0].documents = 2;
    changed.dimensions = &.{.{ .dimension = 1, .documents = 2 }};
    try std.testing.expectError(error.InvalidCorpus, PreparedSparseQuery.create(a, native, 0, source, changed, .{}));
    changed.dimensions = &.{ .{ .dimension = 1, .documents = 2 }, .{ .dimension = 1, .documents = 2 } };
    try std.testing.expectError(error.InvalidCorpus, PreparedSparseQuery.create(a, native, 0, source, changed, .{}));
    changed = corpus;
    changed.documents = 1;
    try std.testing.expectError(error.InvalidCorpus, PreparedSparseQuery.create(a, native, 0, source, changed, .{}));
    try std.testing.expectError(error.QueryTooComplex, PreparedSparseQuery.create(a, native, 0, source, corpus, .{ .max_workspace_bytes = 1 }));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, PreparedSparseQuery.create(a, native, 0, source, corpus, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.QueryTooComplex, PreparedSparseQuery.create(a, native, 0, source, corpus, .{ .max_work = 1 }));
    var different = zs.schema.Schema.init(a);
    defer different.deinit();
    _ = try different.addField(.{ .name = "plain", .type = .vector, .vector_kind = .sparse, .metric = .dot });
    const different_binding = try NativeSchema.copy(a, &different);
    defer different_binding.release();
    try std.testing.expectError(error.SchemaMismatch, prepared.checkSchema(different_binding.fingerprint()));
    try std.testing.expectError(error.InvalidQuery, PreparedSparseQuery.create(a, different_binding, 0, source, corpus, .{}));
    const Failure = struct {
        fn run(allocator: A, binding: *NativeSchema, query: contract.ScoringQuery, evidence: CorpusInput) !void {
            const result = try PreparedSparseQuery.create(allocator, binding, 0, query, evidence, .{});
            defer result.destroy();
        }
    };
    const feedback = contract.ScoringQuery{ .feedback = .{ .target = input, .items = &.{ .{ .vector = input, .score = 2 }, .{ .vector = input, .score = 1 } }, .coefficients = .{ .a = 1, .b = 1, .c = 1 } } };
    try @import("../testing/allocations.zig").checkAllFailures(a, Failure.run, .{ native, feedback, corpus });
}
