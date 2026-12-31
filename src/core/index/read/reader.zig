//! IndexReader: 커밋된 매니페스트 스냅샷을 열고 세그먼트를 mmap으로 읽어 검색을 실행한다.
//! 세그먼트는 불변이므로 열려 있는 동안 일관된 뷰가 보장된다.
const public = @import("../../model/document.zig");
const native_base_mod = @import("native_base.zig");
const NativeSchema = @import("../catalog/native_schema.zig").NativeSchema;
const membership_mod = @import("../../query/membership.zig");
const corpus_mod = @import("../../query/corpus.zig");
const sparse_query_mod = @import("../../vector/prepared_sparse.zig");
const multiterm_mod = @import("../../query/multiterm.zig");

const allocation_test_mod = @import("../../testing/allocations.zig");
const count_collection = @import("../../query/collect/count.zig");
const field_collection = @import("../../query/collect/fields.zig");
const collection_policy = @import("../../query/collect/policy.zig");
const highlight_inspection = @import("../../query/inspect/highlight.zig");
const explanation_inspection = @import("../../query/inspect/explain.zig");
const norm_table_mod = @import("../../query/score/norm_table.zig");
const snapshot_mod = @import("../catalog/snapshot.zig");
const collection_mod = @import("../../query/collection.zig");
const column_view_mod = @import("../../values/view.zig");
const value_source_plan = @import("../../values/source_plan.zig");
const json_source_mod = @import("../../json/source.zig");
const typed_values_mod = @import("../../values/typed.zig");
const json_fields_mod = @import("../../json/fields.zig");
const aggregation_tree_mod = @import("../../aggregation/tree.zig");
const flat_aggregation_mod = @import("../../aggregation/execute.zig");
const term_buckets_mod = @import("../../aggregation/terms_stats.zig");
const aggregation_numeric_mod = @import("../../aggregation/numeric.zig");
const aggregation_ranges_mod = @import("../../aggregation/ranges.zig");
const aggregation_histogram_mod = @import("../../aggregation/histogram.zig");
const field_order_mod = @import("../../query/collect/field_order.zig");
const sort_plan_mod = @import("../../query/collect/sort_plan.zig");
const fusion_mod = @import("../../query/ranking/fusion.zig");

const binary_mod = @import("../../values/binary.zig");
const aggregation = @import("../../aggregation/terms.zig");
const numeric_mod = @import("../../values/numeric.zig");
const strings_mod = @import("../../values/strings.zig");
const highlight_mod = @import("../../text/snippet.zig");
const offsets_mod = @import("../../storage/token_offsets.zig");
const index_mod = @import("../../testing/index.zig");
const execution_mod = @import("../../runtime/execution.zig");
const explanation = @import("../../query/inspect/explanation.zig");
const vector_contract = @import("../../vector/search.zig");
const vector_index = @import("../../vector/index.zig");
const presence_mod = @import("../../values/presence.zig");
const formats = @import("../../storage/formats.zig");
const posting_codec = @import("../../storage/postings.zig");
const directory = @import("../catalog/directory.zig");
const manifest_mod = @import("../catalog/manifest.zig");
const schema_mod = @import("../../model/schema.zig");
const search_mod = @import("../../query/model.zig");
const paging = @import("../../query/paging.zig");
const segment_reader_mod = @import("segment_reader.zig");
const spans = @import("../../query/spans.zig");
const query_memory = @import("../../runtime/memory.zig");

const vector_execution = @import("../../query/execute/vector.zig");
const vector_matrix_mod = @import("../../vector/matrix.zig");
const lowering_mod = @import("../../query/prepare/lowering.zig");
const prepare_mod = @import("../../query/prepare/context.zig");
const analyzer_mod = @import("../../analysis/analyzer.zig");
const results_mod = @import("../../query/collect/results.zig");
const relevance_mod = @import("../../query/collect/relevance.zig");
const conjunction_mod = @import("../../query/execute/conjunction.zig");
const composite = @import("../../query/execute/composite.zig");
const union_plan = @import("../../query/execute/union_plan.zig");

// Test-only module dependencies.
const stream_mod = @import("../../query/execute/stream.zig");
const lib_mod = @import("../../root.zig");
const similarity_mod = @import("../../query/score/similarity.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const Allocator = std.mem.Allocator;

const Directory = directory.Directory;
const Schema = schema_mod.Schema;

pub const SegmentReader = segment_reader_mod.SegmentReader;

const NormTable = norm_table_mod.NormTable;

const Prepared = prepare_mod.Prepared;
/// Owns a rewritten query and immutable global statistics, independent of input lifetimes.
/// Search execution still needs a live reader of the exact prepared snapshot.
/// Move this handle; deinit exactly once after all borrowed consumers return.
/// Change raw input and prepare again instead of mutating executable proof data.
pub const PreparedQuery = struct {
    const Handle = opaque {};
    const Data = struct {
        references: std.atomic.Value(usize) = .init(1),
        allocator: Allocator,
        storage: std.heap.ArenaAllocator,
        snapshot: [32]u8,
        prepared: Prepared,
        memberships: []const *membership_mod.PreparedMembership = &.{},
    };
    handle: *const Handle,

    fn data(self: *const PreparedQuery) *const Data {
        return @ptrCast(@alignCast(self.handle));
    }
    pub fn snapshot(self: *const PreparedQuery) [32]u8 {
        return self.data().snapshot;
    }
    pub fn demand(self: *const PreparedQuery) prepare_mod.StatisticsDemand {
        return self.data().prepared.demand;
    }
    pub fn localConstantTerms(self: *const PreparedQuery) usize {
        return self.data().prepared.local_constant_terms;
    }
    /// Same normalized-query identity used by cursors and aggregation/ranking.
    /// Returns a value only; executable AST/statistics never escape this owner.
    pub fn fingerprint(self: *const PreparedQuery) [32]u8 {
        const prepared = self.data().prepared;
        return paging.queryWithCorpus(.{ .root = prepared.root, .similarity = prepared.identity_similarity }, prepared.statistics.corpus_fingerprint);
    }
    /// Read-only scoring statistics summary. Copies
    /// the field collection counters, one scoring term's counters, and the
    /// TTF cache-hit count; scorer state and the AST stay owned. Term text
    /// An independent immutable handle for joined/frame consumers. The reader
    /// remains a separate execution borrow and is never retained here.
    pub fn retain(self: *const PreparedQuery) error{TooManyReaders}!PreparedQuery {
        const owned = @constCast(self.data());
        try @import("../../runtime/reference.zig").retain(&owned.references);
        return .{ .handle = self.handle };
    }
    pub fn deinit(self: *PreparedQuery) void {
        const owned = @constCast(self.data());
        const before = owned.references.fetchSub(1, .acq_rel);
        std.debug.assert(before != 0);
        self.* = undefined;
        if (before != 1) return;
        const allocator = owned.allocator;
        for (owned.memberships) |membership| membership.release();
        owned.storage.deinit();
        allocator.destroy(owned);
    }
};

/// Engine-private snapshot proof. The reader and query owner must both outlive
/// every synchronous visit and joined worker using this value.
pub const CheckedPrepared = struct {
    reader: *const IndexReader,
    owner: *const PreparedQuery,

    pub fn fingerprint(self: CheckedPrepared) [32]u8 {
        return self.owner.fingerprint();
    }
    /// Only a normalized, unrestricted match-all has this population proof.
    pub fn allLiveScore(self: CheckedPrepared) ?f32 {
        return if (self.owner.data().prepared.root == .match_all) prepare_mod.fixedPageScore(.match_all) else null;
    }
    pub fn visitMatchingDocs(self: CheckedPrepared, allocator: Allocator, visitor: anytype) !void {
        try self.reader.visitPreparedDocs(allocator, self.owner.data().prepared, visitor);
    }
    pub fn visitMatchingBlocks(self: CheckedPrepared, allocator: Allocator, visitor: anytype) !void {
        for (0..self.reader.segments.len) |ord| try self.reader.visitPreparedSegmentMode(allocator, self.owner.data().prepared, ord, visitor, true);
    }
    /// Score-competitive block/WAND visit preserving strict `<` threshold pruning
    /// so equal-score canonical-key ties are never dropped.
    pub fn visitCompetitiveBlocks(self: CheckedPrepared, allocator: Allocator, visitor: anytype) !void {
        for (0..self.reader.segments.len) |ord| try self.reader.visitPreparedSegmentCompetitive(allocator, self.owner.data().prepared, ord, visitor);
    }
    pub fn visitSegmentDocs(self: CheckedPrepared, allocator: Allocator, ord: usize, visitor: anytype) !void {
        if (ord >= self.reader.segments.len) return error.InvalidSegment;
        try self.reader.visitPreparedSegment(allocator, self.owner.data().prepared, ord, visitor);
    }
    /// Internal composed retrieval. The lexical owner supplies every score;
    /// the optional filter contributes membership before source top-K only.
    pub fn collectFiltered(self: CheckedPrepared, arena: Allocator, scratch: Allocator, filter: ?CheckedPrepared, top_k: usize, control: anytype) ![]search_mod.Hit {
        if (filter) |value| if (value.reader != self.reader) return error.StalePreparedQuery;
        return self.reader.collectPreparedFilteredWithScratch(arena, scratch, self.owner.data().prepared, if (filter) |value| value.owner.data().prepared else null, top_k, control);
    }
};

pub fn checkedPrepared(reader: *const IndexReader, query: *const PreparedQuery) !CheckedPrepared {
    try reader.checkPrepared(query);
    return .{ .reader = reader, .owner = query };
}

pub const NativeBase = native_base_mod.NativeBase;
pub const Snapshot = @import("query_snapshot.zig").Snapshot;

/// Owns view of an immutable snapshot; resource fields are read-only borrows.
pub const IndexReader = struct {
    pub fn openAdditionalHeapBound(schema: *const Schema, segments: []const SegmentReader.OpenCounts) !usize {
        var bytes = try NativeBase.containerHeapBytes(schema, segments.len);
        bytes = try std.math.add(usize, bytes, NativeSchema.ownerHeapBytes());
        bytes = try std.math.add(usize, bytes, try std.math.mul(usize, segments.len, @sizeOf(@import("../catalog/segment.zig").SegmentMeta)));
        for (segments) |counts| bytes = try std.math.add(usize, bytes, try SegmentReader.openHeapBound(schema, counts));
        return bytes;
    }
    // The resource fields below are borrowed aliases, never independent owners.
    // Native readers borrow the base array; derived readers own view leases.
    native_base: *NativeBase,
    view_allocator: ?Allocator = null,
    refreshable: bool = true,
    gpa: Allocator,
    io: std.Io,
    dir: Directory,
    schema: Schema,
    segments: []SegmentReader,
    snapshot_hash: [32]u8,
    /// Immutable default-BM25 field preparation. Requests borrow it only while
    /// this reader is live; PreparedQuery and owned results never retain it.
    default_norm_tables: []?*const NormTable = &.{},

    pub fn open(gpa: Allocator, io: std.Io, path: []const u8) !IndexReader {
        return openWithProviders(gpa, io, path, &.{});
    }
    pub fn openWithProviders(gpa: Allocator, io: std.Io, path: []const u8, providers: []const analyzer_mod.Provider) !IndexReader {
        return openChecked(gpa, io, path, providers, acceptSchema);
    }

    /// Reject an incompatible descriptor before reading its WAL or opening segments.
    pub fn openChecked(gpa: Allocator, io: std.Io, path: []const u8, providers: []const analyzer_mod.Provider, comptime check: anytype) !IndexReader {
        var dir = try Directory.open(gpa, io, path);
        errdefer dir.close();
        var guard = try dir.snapshotGuard(.shared);
        defer guard.deinit();
        var mn = (try manifest_mod.readWithProviders(gpa, &dir, providers)) orelse return error.IndexNotFound;
        check(&mn.schema, gpa) catch |err| {
            mn.deinit();
            return err;
        };

        return try openManifest(gpa, io, &dir, &mn, .fresh);
    }

    /// Caller holds a snapshot guard from manifest capture, or exclusively owns the writer
    /// whose unpublished manifest is supplied. This low-level API cannot pin already-stale files.
    pub fn openSnapshot(gpa: Allocator, io: std.Io, source_dir: *const Directory, source: *const manifest_mod.Manifest) !IndexReader {
        return openOwnedSnapshot(io, source_dir, try source.clone(gpa));
    }

    /// Consume the manifest on success and failure. The caller holds the same
    /// snapshot guard/writer authority as openSnapshot, but transfers ownership.
    /// Metadata and the new directory use the manifest's owning allocator.
    pub fn openOwnedSnapshot(io: std.Io, source_dir: *const Directory, owned: manifest_mod.Manifest) !IndexReader {
        return openOwnedSnapshotBound(io, source_dir, owned, .fresh);
    }
    pub fn openOwnedSnapshotBound(io: std.Io, source_dir: *const Directory, owned: manifest_mod.Manifest, binding: native_base_mod.LayoutBinding) !IndexReader {
        var mn = owned;
        const gpa = mn.gpa;
        var dir = source_dir.share(gpa) catch |err| {
            mn.deinit();
            return err;
        };
        dir.io = io;
        dir.resources = source_dir.resources;
        dir.paged_blocks = source_dir.paged_blocks;
        errdefer {
            var d = dir;
            d.close();
        }
        return try openManifest(gpa, io, &dir, &mn, binding);
    }

    fn openManifest(gpa: Allocator, io: std.Io, dir: *Directory, mn: *manifest_mod.Manifest, binding: native_base_mod.LayoutBinding) !IndexReader {
        // 소유권 이전:
        // 스키마와 세그먼트 메타는 IndexReader 측이 소유한다.
        defer mn.deinit();
        try dir.ensureShared(gpa);
        const schema_owner = try NativeSchema.take(&mn.schema);
        errdefer schema_owner.release();
        const schema = schema_owner.borrow();
        const metas = try mn.segments.toOwnedSlice(gpa);
        defer gpa.free(metas);
        var opened: usize = 0;
        errdefer for (metas[opened..]) |*m| m.deinit(gpa);
        const segs = try gpa.alloc(SegmentReader, metas.len);
        errdefer {
            for (segs[0..opened]) |*segment| segment.deinit(gpa);
            gpa.free(segs);
        }
        for (metas) |meta| {
            segs[opened] = try SegmentReader.openWithSchema(gpa, dir, meta, schema_owner);
            // Bound retained decoded storage across the complete snapshot.
            segs[opened].docstore.cache_limit_bytes = 8 * 1024 * 1024 / @max(metas.len, 1);
            opened += 1;
        }
        const norm_tables = try native_base_mod.buildNormTables(gpa, schema, segs);
        errdefer {
            for (norm_tables) |table| if (table) |value| gpa.destroy(value);
            gpa.free(norm_tables);
        }
        return native_base_mod.adopt(.{
            .gpa = gpa,
            .io = io,
            .dir = dir.*,
            .schema_owner = schema_owner,
            .segments = segs,
            .binding = binding,
            .refreshable = binding == .fresh,
            .snapshot_hash = snapshot_mod.snapshot(schema, metas),
            .default_norm_tables = norm_tables,
        });
    }

    /// Retained physical base, valid after this reader refreshes or closes.
    /// The caller releases it; derived reader views retain their own reference.
    pub fn captureBase(self: *const IndexReader) error{TooManyReaders}!*NativeBase {
        return self.native_base.retain();
    }

    pub fn deinit(self: *IndexReader) void {
        if (self.view_allocator) |allocator| {
            for (self.segments) |*segment| segment.deinit(allocator);
            allocator.free(self.segments);
        }
        self.native_base.release();
        self.* = undefined;
    }

    /// Caller synchronizes refresh with use of this mutable reader. Existing separately opened snapshots remain valid.
    pub fn refresh(self: *IndexReader) !bool {
        return self.refreshChecked(acceptSchema);
    }
    fn acceptSchema(_: *const Schema, _: Allocator) !void {}
    /// Validate a replacement schema before publishing it to this reader.
    pub fn refreshChecked(self: *IndexReader, comptime check: anytype) !bool {
        if (!self.refreshable) return error.ImmutableNativeBase;
        var guard = try self.dir.snapshotGuard(.shared);
        defer guard.deinit();
        var mn = (try manifest_mod.readWithProviders(self.gpa, &self.dir, self.schema.providers.items)) orelse return error.IndexNotFound;
        check(&mn.schema, self.gpa) catch |err| {
            mn.deinit();
            return err;
        };
        const hash = snapshot_mod.snapshot(&mn.schema, mn.segments.items);
        if (std.mem.eql(u8, &hash, &self.snapshot_hash)) {
            mn.deinit();
            return false;
        }
        var replacement = try openOwnedSnapshot(self.io, &self.dir, mn);
        std.mem.swap(IndexReader, self, &replacement);
        replacement.deinit();
        return true;
    }

    /// Exact k-NN, filtered before ranking. Embeddings are supplied by the caller.
    pub fn knn(self: *const IndexReader, arena: Allocator, field_id: u16, query: []const f32, top_k: usize, filter: ?search_mod.Query) ![]search_mod.Hit {
        return (try self.knnSearch(arena, field_id, query, top_k, filter, .{ .mode = .exact })).hits;
    }

    pub fn knnPrepared(self: *const IndexReader, arena: Allocator, field_id: u16, query: []const f32, top_k: usize, filter: ?*const PreparedQuery) ![]search_mod.Hit {
        return (try self.knnSearchPrepared(arena, field_id, query, top_k, filter, .{ .mode = .exact })).hits;
    }

    /// Selectable exact/ANN search. Execution statistics disclose every exact fallback.
    pub fn knnSearch(self: *const IndexReader, arena: Allocator, field_id: u16, query: []const f32, top_k: usize, filter: ?search_mod.Query, options: vector_index.Options) !search_mod.VectorSearchResult {
        var execution_scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = options.max_work, .local_only = true };
        execution_scope.enter();
        defer execution_scope.leave();
        try (vector_contract.Execution{ .options = options }).check();
        const prepared_filter = if (filter) |f| try self.queryPreparation().prepareQuery(arena, f) else null;
        return self.vectorExecution().collectVectorWithScratch(arena, self.gpa, field_id, query, top_k, if (prepared_filter) |*p| p else null, options);
    }
    pub fn vectorSearch(self: *const IndexReader, arena: Allocator, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?search_mod.Query, options: vector_index.Options) !search_mod.VectorSearchResult {
        return self.vectorSearchRawCore(false, arena, field_id, input, top_k, filter, {}, options);
    }
    /// Result eligibility and IDF statistics are independent query domains.
    pub fn vectorWindow(reader: *const IndexReader, vector: *const @import("../../query/frame/vector.zig").PreparedVectorQuery, filter: ?*const PreparedQuery, tie: *const @import("../../query/frame/tie.zig").PreparedTieOrder, limit: usize, options: vector_contract.Options, a: Allocator, scratch: Allocator) !search_mod.VectorSearchResult {
        try options.validate();
        if (!std.mem.eql(u8, &reader.snapshot_hash, &vector.snapshot())) return error.StaleVector;
        if (!std.mem.eql(u8, &reader.snapshot_hash, &tie.snapshot())) return error.StaleTieOrder;
        var scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = options.max_work, .local_only = true };
        scope.enter();
        defer scope.leave();
        var control = vector_contract.Execution{ .options = options };
        try control.check();
        if (filter) |query| try reader.checkPrepared(query);
        const keys = struct {
            fn key(context: *const anyopaque, hit: search_mod.Hit) ![]const u8 {
                const owner: *const @import("../../query/frame/tie.zig").PreparedTieOrder = @ptrCast(@alignCast(context));
                try execution_mod.charge(1);
                return owner.key(.{ .segment = hit.segment_ord, .doc = hit.doc_id });
            }
        };
        const context = vector_execution.Context{ .schema = &reader.schema, .segments = reader.segments, .io = reader.io, .key_order = .{ .context = tie, .key_fn = keys.key, .complete_for_snapshot = tie.isNative() } };
        var stats = vector_contract.Stats{ .timings = if (options.measure_phases) .{} else null };
        const bytes = vector.memoryBytes();
        return context.collectPreparedScoringWithScratch(a, scratch, vector.fieldId(), vector.scoring(), limit, if (filter) |query| &query.data().prepared else null, &control, &stats, &bytes);
    }

    pub const VectorFilters = struct { result: ?search_mod.Query = null, idf_corpus: ?search_mod.Query = null };
    pub const PreparedVectorFilters = struct { result: ?*const PreparedQuery = null, idf_corpus: ?*const PreparedQuery = null };
    pub fn vectorSearchWithFilters(self: *const IndexReader, arena: Allocator, field_id: u16, input: vector_contract.Input, top_k: usize, filters: VectorFilters, options: vector_index.Options) !search_mod.VectorSearchResult {
        if (filters.idf_corpus) |corpus| return self.vectorSearchRawCore(true, arena, field_id, input, top_k, filters.result, corpus, options);
        return self.vectorSearch(arena, field_id, input, top_k, filters.result, options);
    }
    pub fn vectorQuery(self: *const IndexReader, arena: Allocator, field_id: u16, query: vector_contract.ScoringQuery, top_k: usize, filter: ?search_mod.Query, options: vector_index.Options) !search_mod.VectorSearchResult {
        return self.vectorQueryWithFilters(arena, field_id, query, top_k, .{ .result = filter }, options);
    }
    pub fn vectorQueryWithFilters(self: *const IndexReader, arena: Allocator, field_id: u16, query: vector_contract.ScoringQuery, top_k: usize, filters: VectorFilters, options: vector_index.Options) !search_mod.VectorSearchResult {
        var execution_scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = options.max_work, .local_only = true };
        execution_scope.enter();
        defer execution_scope.leave();
        try (vector_contract.Execution{ .options = options }).check();
        const prepared_filter = if (filters.result) |filter| try self.queryPreparation().prepareQuery(arena, filter) else null;
        const prepared_corpus = if (filters.idf_corpus) |corpus| try self.queryPreparation().prepareQuery(arena, corpus) else null;
        return self.vectorExecution().collectScoringQueryWithScratch(arena, self.gpa, field_id, query, top_k, if (prepared_filter) |*value| value else null, if (prepared_corpus) |*value| value else null, options);
    }
    pub fn vectorQueryPreparedWithScratch(self: *const IndexReader, arena: Allocator, scratch: Allocator, field_id: u16, query: vector_contract.ScoringQuery, top_k: usize, filters: PreparedVectorFilters, options: vector_index.Options) !search_mod.VectorSearchResult {
        var execution_scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = options.max_work, .local_only = true };
        execution_scope.enter();
        defer execution_scope.leave();
        if (filters.result) |filter| try self.checkPrepared(filter);
        if (filters.idf_corpus) |corpus| try self.checkPrepared(corpus);
        return self.vectorExecution().collectScoringQueryWithScratch(arena, scratch, field_id, query, top_k, if (filters.result) |value| &value.data().prepared else null, if (filters.idf_corpus) |value| &value.data().prepared else null, options);
    }
    /// Explicit global sparse evidence; result filtering never alters its IDF.
    pub fn vectorQueryWithSparseWeights(self: *const IndexReader, arena: Allocator, weights: *const sparse_query_mod.PreparedSparseQuery, top_k: usize, filter: ?*const PreparedQuery, options: vector_index.Options) !search_mod.VectorSearchResult {
        return self.vectorQueryWithSparseWeightsAndScratch(arena, self.gpa, weights, top_k, filter, options);
    }
    pub fn vectorQueryWithSparseWeightsAndScratch(self: *const IndexReader, arena: Allocator, scratch: Allocator, weights: *const sparse_query_mod.PreparedSparseQuery, top_k: usize, filter: ?*const PreparedQuery, options: vector_index.Options) !search_mod.VectorSearchResult {
        try options.validate();
        var scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = options.max_work, .local_only = true };
        scope.enter();
        defer scope.leave();
        var control = vector_contract.Execution{ .options = options };
        try control.check();
        try weights.checkSchema(self.native_base.schemaBinding().fingerprint());
        if (filter) |value| try self.checkPrepared(value);
        var stats = vector_index.Stats{ .timings = if (options.measure_phases) .{} else null };
        const prepared_bytes = weights.memoryBytes();
        return self.vectorExecution().collectPreparedScoringWithScratch(arena, scratch, weights.fieldId(), weights.borrow(), top_k, if (filter) |value| &value.data().prepared else null, &control, &stats, &prepared_bytes);
    }
    /// Internal staged-ranking preparation. The result borrows allocator and
    /// remains valid only while this reader and optional corpus proof are live.
    pub fn prepareVectorScoringQuery(self: *const IndexReader, allocator: Allocator, field_id: u16, query: vector_contract.ScoringQuery, corpus: ?*const PreparedQuery, control: *vector_contract.Execution) !vector_contract.PreparedScoringQuery {
        if (corpus) |value| try self.checkPrepared(value);
        return self.vectorExecution().prepareScoringQuery(allocator, field_id, query, if (corpus) |value| &value.data().prepared else null, control);
    }
    // Default entry points retain their original argument/frame shape. Only
    // corpus callers carry the second query; both use the same execution core.
    inline fn vectorSearchRawCore(self: *const IndexReader, comptime scoped: bool, arena: Allocator, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?search_mod.Query, corpus: if (scoped) search_mod.Query else void, options: vector_index.Options) !search_mod.VectorSearchResult {
        var execution_scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = options.max_work, .local_only = true };
        execution_scope.enter();
        defer execution_scope.leave();
        try (vector_contract.Execution{ .options = options }).check();
        const prepared = if (filter) |f| try self.queryPreparation().prepareQuery(arena, f) else null;
        const prepared_corpus: ?Prepared = if (scoped) try self.queryPreparation().prepareQuery(arena, corpus) else null;
        return self.vectorExecution().collectInputWithScratch(arena, self.gpa, field_id, input, top_k, if (prepared) |*p| p else null, if (prepared_corpus) |*p| p else null, options);
    }
    pub fn vectorSearchPrepared(self: *const IndexReader, arena: Allocator, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?*const PreparedQuery, options: vector_index.Options) !search_mod.VectorSearchResult {
        return self.vectorSearchPreparedWithScratch(arena, self.gpa, field_id, input, top_k, filter, options);
    }
    pub fn vectorSearchPreparedWithScratch(self: *const IndexReader, arena: Allocator, scratch: Allocator, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?*const PreparedQuery, options: vector_index.Options) !search_mod.VectorSearchResult {
        return self.vectorSearchPreparedCore(false, arena, scratch, field_id, input, top_k, filter, {}, options);
    }
    pub fn vectorSearchPreparedFiltersWithScratch(self: *const IndexReader, arena: Allocator, scratch: Allocator, field_id: u16, input: vector_contract.Input, top_k: usize, filters: PreparedVectorFilters, options: vector_index.Options) !search_mod.VectorSearchResult {
        if (filters.idf_corpus) |corpus| return self.vectorSearchPreparedCore(true, arena, scratch, field_id, input, top_k, filters.result, corpus, options);
        return self.vectorSearchPreparedWithScratch(arena, scratch, field_id, input, top_k, filters.result, options);
    }
    inline fn vectorSearchPreparedCore(self: *const IndexReader, comptime scoped: bool, arena: Allocator, scratch: Allocator, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?*const PreparedQuery, corpus: if (scoped) *const PreparedQuery else void, options: vector_index.Options) !search_mod.VectorSearchResult {
        var execution_scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = options.max_work, .local_only = true };
        execution_scope.enter();
        defer execution_scope.leave();
        if (filter) |f| try self.checkPrepared(f);
        if (scoped) try self.checkPrepared(corpus);
        return self.vectorExecution().collectInputWithScratch(arena, scratch, field_id, input, top_k, if (filter) |f| &f.data().prepared else null, if (scoped) &corpus.data().prepared else null, options);
    }
    pub fn knnSearchPrepared(self: *const IndexReader, arena: Allocator, field_id: u16, query: []const f32, top_k: usize, filter: ?*const PreparedQuery, options: vector_index.Options) !search_mod.VectorSearchResult {
        var execution_scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = options.max_work, .local_only = true };
        execution_scope.enter();
        defer execution_scope.leave();
        if (filter) |f| try self.checkPrepared(f);
        return self.vectorExecution().collectVectorWithScratch(arena, self.gpa, field_id, query, top_k, if (filter) |f| &f.data().prepared else null, options);
    }
    pub fn vectorValuesOwned(self: *const IndexReader, allocator: Allocator, address: explanation.Address, field: u16) !vector_contract.OwnedValues {
        if (field >= self.schema.numFields()) return error.UnknownField;
        const def = self.schema.field(field);
        if (def.type != .vector) return error.NotVector;
        if (address.segment_ord >= self.segments.len) return error.InvalidDocument;
        const seg = &self.segments[address.segment_ord];
        if (address.doc_id >= seg.meta.num_docs) return error.InvalidDocument;
        var storage = std.heap.ArenaAllocator.init(allocator);
        errdefer storage.deinit();
        const value = if (seg.isDeleted(address.doc_id)) null else try seg.vectorValue(storage.allocator(), field, address.doc_id);
        return .{ .storage = storage, .value = value };
    }

    /// Filtering occurs inside matching, before lexical top-K collection.
    pub fn searchFiltered(self: *const IndexReader, arena: Allocator, query: search_mod.Query, top_k: usize, filter: ?search_mod.Query) ![]search_mod.Hit {
        const f = filter orelse return try self.search(arena, query, top_k);
        const filter_node = f.root;
        const children = [_]search_mod.Node{ query.root, .{ .boost = .{ .query = &filter_node, .factor = 0 } } };
        return self.search(arena, .{ .root = .{ .boolean = .{ .musts = &children } }, .similarity = query.similarity }, top_k);
    }

    /// Both retrieval branches apply the same eligibility filter before candidate truncation.
    pub fn hybrid(self: *const IndexReader, arena: Allocator, lexical: search_mod.Query, field_id: u16, vector: []const f32, top_k: usize, filter: ?search_mod.Query, options: search_mod.HybridOptions) ![]search_mod.Hit {
        return self.hybridInput(arena, lexical, field_id, .{ .dense = vector }, top_k, filter, options);
    }
    pub fn hybridInput(self: *const IndexReader, arena: Allocator, lexical: search_mod.Query, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?search_mod.Query, options: search_mod.HybridOptions) ![]search_mod.Hit {
        return (try self.hybridInputSearch(arena, lexical, field_id, input, top_k, filter, options)).hits;
    }
    pub fn hybridSearch(self: *const IndexReader, arena: Allocator, lexical: search_mod.Query, field_id: u16, vector: []const f32, top_k: usize, filter: ?search_mod.Query, options: search_mod.HybridOptions) !search_mod.HybridSearchResult {
        return self.hybridInputSearch(arena, lexical, field_id, .{ .dense = vector }, top_k, filter, options);
    }
    pub fn hybridInputSearch(self: *const IndexReader, arena: Allocator, lexical: search_mod.Query, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?search_mod.Query, options: search_mod.HybridOptions) !search_mod.HybridSearchResult {
        return self.hybridInputWithScratch(arena, self.gpa, lexical, field_id, input, top_k, filter, options);
    }
    fn hybridInputWithScratch(self: *const IndexReader, arena: Allocator, scratch_backing: Allocator, lexical: search_mod.Query, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?search_mod.Query, options: search_mod.HybridOptions) !search_mod.HybridSearchResult {
        var execution_scope = execution_mod.Scope{ .cancelled = options.vector_search.cancelled, .max_work = options.vector_search.max_work, .local_only = true };
        execution_scope.enter();
        defer execution_scope.leave();
        var control = collection_mod.Control{ .options = .{ .max_matches = std.math.maxInt(usize), .cancelled = options.vector_search.cancelled } };
        try control.check();
        try validateHybrid(options, top_k);
        // One rewrite/statistics pass owns the common eligibility filter for both branches.
        var filtered = lexical;
        var filter_root: search_mod.Node = undefined;
        var children: [2]search_mod.Node = undefined;
        if (filter) |f| {
            filter_root = f.root;
            children = .{ lexical.root, .{ .boost = .{ .query = &filter_root, .factor = 0 } } };
            filtered = .{ .root = .{ .boolean = .{ .musts = &children } }, .similarity = lexical.similarity };
        }
        const prepared = if (options.lexical_weight > 0)
            try self.queryPreparation().prepareQuery(arena, filtered)
        else if (filter) |f|
            try self.queryPreparation().prepareQuery(arena, f)
        else
            null;
        const common_filter: ?Prepared = if (filter != null) blk: {
            const owned = prepared.?;
            break :blk .{ .root = if (options.lexical_weight > 0) owned.root.boolean.musts[1].boost.query.* else owned.root, .statistics = owned.statistics, .demand = owned.demand, .identity_similarity = owned.identity_similarity };
        } else null;
        const lexical_hits = if (options.lexical_weight > 0)
            try self.collectSearchWithScratch(arena, scratch_backing, prepared.?, if (top_k == 0) 0 else options.lexical_candidates)
        else
            &.{};
        const vector_result: search_mod.VectorSearchResult = if (options.vector_weight > 0)
            try self.vectorExecution().collectInputWithScratch(arena, scratch_backing, field_id, input, if (top_k == 0) 0 else options.vector_candidates, if (common_filter) |*p| p else null, null, options.vector_search)
        else
            .{ .hits = &.{}, .stats = .{} };
        return self.fuseHybrid(arena, lexical_hits, vector_result, top_k, options, &control);
    }

    fn fuseHybrid(self: *const IndexReader, arena: Allocator, lexical_hits: []const search_mod.Hit, vector_result: search_mod.VectorSearchResult, top_k: usize, options: search_mod.HybridOptions, control: *collection_mod.Control) !search_mod.HybridSearchResult {
        _ = self;
        const vector_hits = vector_result.hits;
        var scores: std.AutoHashMap(u64, f128) = .init(arena);
        for ([_][]const search_mod.Hit{ lexical_hits, vector_hits }, 0..) |list, branch| {
            const weight = if (branch == 0) options.lexical_weight else options.vector_weight;
            for (list, 0..) |hit, rank| {
                try execution_mod.charge(1);
                try control.check();
                const key = (@as(u64, hit.segment_ord) << 32) | hit.doc_id;
                const entry = try scores.getOrPut(key);
                if (!entry.found_existing) entry.value_ptr.* = 0;
                entry.value_ptr.* += fusion_mod.reciprocalRank(weight, options.rrf_k, rank + 1);
            }
        }
        var collector = search_mod.TopKCollector.init(arena, top_k);
        var it = scores.iterator();
        while (it.next()) |entry| {
            try execution_mod.charge(1);
            try control.check();
            try collector.push(.{
                .score = @floatCast(entry.value_ptr.*),
                .segment_ord = @intCast(entry.key_ptr.* >> 32),
                .doc_id = @truncate(entry.key_ptr.*),
            });
        }
        try control.check();
        return .{ .hits = try collector.results(), .vector_stats = vector_result.stats };
    }

    fn validateHybrid(options: search_mod.HybridOptions, top_k: usize) !void {
        if (!std.math.isFinite(options.rrf_k) or options.rrf_k <= 0 or
            !std.math.isFinite(options.lexical_weight) or !std.math.isFinite(options.vector_weight) or
            options.lexical_weight < 0 or options.vector_weight < 0 or
            (options.lexical_weight == 0 and options.vector_weight == 0)) return error.InvalidQuery;
        if ((options.lexical_weight > 0 and options.lexical_candidates < top_k) or
            (options.vector_weight > 0 and options.vector_candidates < top_k)) return error.InvalidQuery;
    }
    pub fn hybridSearchPrepared(self: *const IndexReader, arena: Allocator, lexical: *const PreparedQuery, field_id: u16, vector: []const f32, top_k: usize, filter: ?*const PreparedQuery, options: search_mod.HybridOptions) !search_mod.HybridSearchResult {
        return self.hybridInputSearchPrepared(arena, lexical, field_id, .{ .dense = vector }, top_k, filter, options);
    }
    pub fn hybridInputSearchPrepared(self: *const IndexReader, arena: Allocator, lexical: *const PreparedQuery, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?*const PreparedQuery, options: search_mod.HybridOptions) !search_mod.HybridSearchResult {
        return self.hybridInputPreparedWithScratch(arena, self.gpa, lexical, field_id, input, top_k, filter, options);
    }
    fn hybridInputPreparedWithScratch(self: *const IndexReader, arena: Allocator, scratch_backing: Allocator, lexical: *const PreparedQuery, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?*const PreparedQuery, options: search_mod.HybridOptions) !search_mod.HybridSearchResult {
        var scope = execution_mod.Scope{ .cancelled = options.vector_search.cancelled, .max_work = options.vector_search.max_work, .local_only = true };
        scope.enter();
        defer scope.leave();
        var control = collection_mod.Control{ .options = .{ .max_matches = std.math.maxInt(usize), .cancelled = options.vector_search.cancelled } };
        try control.check();
        const checked_lexical = try checkedPrepared(self, lexical);
        const checked_filter: ?CheckedPrepared = if (filter) |f| try checkedPrepared(self, f) else null;
        try validateHybrid(options, top_k);
        if (options.lexical_weight > 0 and !lexical.data().prepared.satisfies(.collection)) return error.UnpreparedScore;
        const common_filter = if (filter) |f| f.data().prepared else null;
        const lexical_hits: []const search_mod.Hit = if (options.lexical_weight > 0)
            try checked_lexical.collectFiltered(arena, scratch_backing, checked_filter, if (top_k == 0) 0 else options.lexical_candidates, &control)
        else
            &.{};
        const vector_result: search_mod.VectorSearchResult = if (options.vector_weight > 0)
            try self.vectorExecution().collectInputWithScratch(arena, scratch_backing, field_id, input, if (top_k == 0) 0 else options.vector_candidates, if (common_filter) |*p| p else null, null, options.vector_search)
        else
            .{ .hits = &.{}, .stats = .{} };
        return self.fuseHybrid(arena, lexical_hits, vector_result, top_k, options, &control);
    }

    /// Owns results independently of reader/prepared input; budgets preparation,
    /// both candidate branches and per-segment eligibility/navigation scratch.
    pub fn knnOwned(self: *const IndexReader, allocator: Allocator, field_id: u16, vector: []const f32, top_k: usize, filter: ?search_mod.Query, options: vector_index.Options, max_bytes: usize) !vector_contract.OwnedResult {
        return self.vectorOwnedInternal(allocator, field_id, .{ .dense = vector }, top_k, filter, null, options, max_bytes);
    }
    pub fn knnOwnedPrepared(self: *const IndexReader, allocator: Allocator, field_id: u16, vector: []const f32, top_k: usize, filter: ?*const PreparedQuery, options: vector_index.Options, max_bytes: usize) !vector_contract.OwnedResult {
        return self.vectorOwnedInternal(allocator, field_id, .{ .dense = vector }, top_k, null, filter, options, max_bytes);
    }
    pub fn vectorOwned(self: *const IndexReader, allocator: Allocator, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?search_mod.Query, options: vector_index.Options, max_bytes: usize) !vector_contract.OwnedResult {
        return self.vectorOwnedInternal(allocator, field_id, input, top_k, filter, null, options, max_bytes);
    }
    pub fn vectorOwnedPrepared(self: *const IndexReader, allocator: Allocator, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?*const PreparedQuery, options: vector_index.Options, max_bytes: usize) !vector_contract.OwnedResult {
        return self.vectorOwnedInternal(allocator, field_id, input, top_k, null, filter, options, max_bytes);
    }
    fn vectorOwnedInternal(self: *const IndexReader, allocator: Allocator, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?search_mod.Query, prepared_filter: ?*const PreparedQuery, options: vector_index.Options, max_bytes: usize) !vector_contract.OwnedResult {
        var execution_scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = options.max_work, .local_only = true };
        execution_scope.enter();
        defer execution_scope.leave();
        try (vector_contract.Execution{ .options = options }).check();
        var storage = std.heap.ArenaAllocator.init(allocator);
        errdefer storage.deinit();
        var memory = query_memory.Budget{ .backing = storage.allocator(), .max_bytes = max_bytes };
        var transient = query_memory.Budget{ .backing = allocator, .max_bytes = max_bytes, .refund = true, .external = &memory.requested };
        memory.external = &transient.requested;
        defer memory.external = null;
        const a = memory.allocator();
        if (prepared_filter) |f| try self.checkPrepared(f);
        const prepared = if (prepared_filter) |f| f.data().prepared else if (filter) |f| self.queryPreparation().prepareQuery(a, f) catch |err| return if (memory.limited or transient.limited) error.QueryTooComplex else err else null;
        const result = self.vectorExecution().collectInputWithScratch(a, transient.allocator(), field_id, input, top_k, if (prepared) |*p| p else null, null, options) catch |err| return if (memory.limited or transient.limited) error.QueryTooComplex else err;
        return .{ .storage = storage, .hits = result.hits, .vector_stats = result.stats, .requested_bytes = @max(memory.peak_bytes, transient.peak_bytes) };
    }
    pub fn hybridOwned(self: *const IndexReader, allocator: Allocator, lexical: search_mod.Query, field_id: u16, vector: []const f32, top_k: usize, filter: ?search_mod.Query, options: search_mod.HybridOptions, max_bytes: usize) !vector_contract.OwnedResult {
        return self.hybridInputOwned(allocator, lexical, field_id, .{ .dense = vector }, top_k, filter, options, max_bytes);
    }
    pub fn hybridInputOwned(self: *const IndexReader, allocator: Allocator, lexical: search_mod.Query, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?search_mod.Query, options: search_mod.HybridOptions, max_bytes: usize) !vector_contract.OwnedResult {
        var storage = std.heap.ArenaAllocator.init(allocator);
        errdefer storage.deinit();
        var memory = query_memory.Budget{ .backing = storage.allocator(), .max_bytes = max_bytes };
        var transient = query_memory.Budget{ .backing = allocator, .max_bytes = max_bytes, .refund = true, .external = &memory.requested };
        memory.external = &transient.requested;
        defer memory.external = null;
        const a = memory.allocator();
        const result = self.hybridInputWithScratch(a, transient.allocator(), lexical, field_id, input, top_k, filter, options) catch |err| return if (memory.limited or transient.limited) error.QueryTooComplex else err;
        return .{ .storage = storage, .hits = result.hits, .vector_stats = result.vector_stats, .requested_bytes = @max(memory.peak_bytes, transient.peak_bytes) };
    }
    pub fn hybridOwnedPrepared(self: *const IndexReader, allocator: Allocator, lexical: *const PreparedQuery, field_id: u16, vector: []const f32, top_k: usize, filter: ?*const PreparedQuery, options: search_mod.HybridOptions, max_bytes: usize) !vector_contract.OwnedResult {
        return self.hybridInputOwnedPrepared(allocator, lexical, field_id, .{ .dense = vector }, top_k, filter, options, max_bytes);
    }
    pub fn hybridInputOwnedPrepared(self: *const IndexReader, allocator: Allocator, lexical: *const PreparedQuery, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?*const PreparedQuery, options: search_mod.HybridOptions, max_bytes: usize) !vector_contract.OwnedResult {
        var storage = std.heap.ArenaAllocator.init(allocator);
        errdefer storage.deinit();
        var memory = query_memory.Budget{ .backing = storage.allocator(), .max_bytes = max_bytes };
        var transient = query_memory.Budget{ .backing = allocator, .max_bytes = max_bytes, .refund = true, .external = &memory.requested };
        memory.external = &transient.requested;
        defer memory.external = null;
        const a = memory.allocator();
        const result = self.hybridInputPreparedWithScratch(a, transient.allocator(), lexical, field_id, input, top_k, filter, options) catch |err| return if (memory.limited or transient.limited) error.QueryTooComplex else err;
        return .{ .storage = storage, .hits = result.hits, .vector_stats = result.vector_stats, .requested_bytes = @max(memory.peak_bytes, transient.peak_bytes) };
    }
    pub fn numDocs(self: *const IndexReader) u64 {
        var n: u64 = 0;
        for (self.segments) |*segment| {
            const deleted = if (segment.del) |deletions| deletions.deleted_count else 0;
            n += segment.meta.num_docs - deleted;
        }
        return n;
    }

    pub fn numSegments(self: *const IndexReader) usize {
        return self.segments.len;
    }

    /// Schedule the first dictionary page of a fielded point lookup across
    /// independent readers before consuming any one of them. Advisory only.
    pub fn prefetchTerm(self: *const IndexReader, field: u16, term: []const u8) !void {
        for (self.segments) |*segment| {
            try execution_mod.charge(1);
            if (!segment.term_reader.supportsPageAdvice()) continue;
            const offset = segment.term_dict.takeLookupHint(field, term) orelse continue;
            segment.term_reader.advisePage(offset);
        }
    }

    /// Borrows the pinned reader, immutable term and caller's scratch until
    /// prepare returns. The resulting PreparedQuery owns its own term sources.
    pub const ExactTermSeek = struct {
        reader: *const IndexReader,
        clause: search_mod.TermClause,
        offsets: []const ?u64,

        pub fn prepare(self: ExactTermSeek, allocator: Allocator, similarity: similarity_mod.BM25, inputs: PrepareInputs) !PreparedQuery {
            return self.reader.prepareWithOffsets(allocator, .{ .root = .{ .term = self.clause }, .similarity = similarity }, inputs, self.offsets);
        }
    };

    pub fn seekTerm(self: *const IndexReader, scratch: *std.heap.ArenaAllocator, field: u16, term: []const u8) !ExactTermSeek {
        if (field >= self.schema.numFields() or term.len > @import("../../storage/terms.zig").max_term_len) return error.InvalidQuery;
        const offsets = try scratch.allocator().alloc(?u64, self.segments.len);
        for (self.segments, offsets) |*segment, *offset| {
            try execution_mod.charge(1);
            const found = try segment.term_dict.findPosting(field, term);
            offset.* = if (found) |posting| posting.offset else null;
            if (found) |posting| {
                if (segment.idx_reader.supportsPageAdvice() and posting.takePageHint())
                    segment.idx_reader.advisePage(posting.offset);
            }
        }
        return .{ .reader = self, .clause = .{ .field = field, .term = term }, .offsets = offsets };
    }

    /// 저장된 문서 필드 조회 (arena에 할당).
    /// Current column/vector values at this snapshot, without stored fallback.
    /// Arena owns results. Empty rows include explicit clears and absent values.
    pub fn currentFields(self: *const IndexReader, arena: Allocator, hit: search_mod.Hit, fid: u16) ![]public.Field {
        if (fid >= self.schema.numFields()) return error.UnknownField;
        if (hit.segment_ord >= self.segments.len) return error.InvalidDocument;
        const seg = &self.segments[hit.segment_ord];
        if (hit.doc_id >= seg.meta.num_docs or seg.isDeleted(hit.doc_id)) return error.InvalidDocument;
        const def = self.schema.field(fid);
        if (def.type == .vector) {
            const v = try seg.vectorValue(arena, fid, hit.doc_id) orelse return &.{};
            const result = try arena.alloc(public.Field, 1);
            result[0] = .{ .field = fid, .value = .{ .vector = v } };
            return result;
        }
        if (def.type.isNumeric()) {
            const row = try seg.numericRow(fid, hit.doc_id);
            const result = try arena.alloc(public.Field, row.len());
            for (result, 0..) |*out, i| out.* = .{ .field = fid, .value = try public.Value.fromNumeric(def.type, try row.at(i)) };
            return result;
        }
        if (def.type.isBinaryColumn()) {
            const row = try seg.binaryRow(fid, hit.doc_id);
            const result = try arena.alloc(public.Field, row.len());
            var original: ?[]formats.StoredField = null;
            var stored_at: usize = 0;
            var stored_ordinal: usize = 0;
            for (result, 0..) |*out, i| {
                const bytes = try row.at(arena, i);
                if (def.type == .json) {
                    try typed_values_mod.validate(def, bytes);
                    const raw = try json_fields_mod.source(bytes, def.json_options) orelse blk: {
                        // Initial JSON values preserve input order and multiplicity
                        // in both columns and docstore. Updates always inline source.
                        if (!def.stored) return error.CorruptFile;
                        if (original == null) original = try self.storedFieldsEncoded(arena, hit);
                        while (stored_at < original.?.len) {
                            const stored = original.?[stored_at];
                            stored_at += 1;
                            if (stored.field_id != fid) continue;
                            const ordinal = stored_ordinal;
                            stored_ordinal += 1;
                            if (ordinal == i) break :blk stored.value;
                        }
                        return error.CorruptFile;
                    };
                    out.* = .{ .field = fid, .value = .{ .json = try arena.dupe(u8, raw) } };
                    continue;
                }

                try typed_values_mod.validate(def, bytes);
                out.* = .{ .field = fid, .value = try public.Value.fromColumn(arena, def, bytes) };
            }
            return result;
        }
        try self.requireStringValues(fid);
        const row = try seg.stringRow(fid, hit.doc_id);
        const result = try arena.alloc(public.Field, row.len());
        for (result, 0..) |*out, i| {
            const vlen = try row.byteLen(i);
            const buf = try arena.alloc(u8, vlen);
            _ = try row.readInto(i, buf);
            out.* = .{ .field = fid, .value = .{ .string = buf } };
        }
        return result;
    }
    /// Original stored input, allocated in arena. Partial column/vector updates
    /// do not change this document; use column/vector accessors for current values.
    pub fn storedFields(self: *const IndexReader, arena: Allocator, hit: search_mod.Hit) ![]public.Field {
        const encoded = try self.storedFieldsEncoded(arena, hit);
        const result = try arena.alloc(public.Field, encoded.len);
        for (encoded, result) |field, *out| out.* = .{
            .field = field.field_id,
            .value = try public.Value.fromStored(arena, self.schema.field(field.field_id), field.value),
        };
        return result;
    }
    pub fn storedFieldsEncoded(self: *const IndexReader, arena: Allocator, hit: search_mod.Hit) ![]formats.StoredField {
        if (hit.segment_ord >= self.segments.len) return error.InvalidDocument;
        const seg = &self.segments[hit.segment_ord];
        if (hit.doc_id >= seg.meta.num_docs) return error.InvalidDocument;
        seg.docstore_mutex.lockUncancelable(self.io);
        defer seg.docstore_mutex.unlock(self.io);
        const fields = try seg.docstore.getDoc(arena, hit.doc_id);
        errdefer {
            for (fields) |field| arena.free(field.value);
            arena.free(fields);
        }
        for (fields, 0..) |field, i| {
            if (field.field_id >= self.schema.numFields() or !self.schema.field(field.field_id).stored or
                (!seg.meta.columnUpdated(field.field_id) and !presence_mod.contains(seg.presence_reader.column(field.field_id), hit.doc_id))) return error.CorruptFile;
            if (!self.schema.field(field.field_id).multi_valued) {
                for (fields[0..i]) |previous| if (previous.field_id == field.field_id) return error.CorruptFile;
            }
        }
        return fields;
    }

    /// 쿼리 실행. 반환 히트 배열은 arena에 할당되고 점수 내림차순.
    pub fn search(self: *const IndexReader, arena: Allocator, query: search_mod.Query, top_k: usize) ![]search_mod.Hit {
        return self.collectSearch(arena, try self.queryPreparation().prepareQueryDemand(arena, query, .collection), top_k);
    }
    fn collectSearch(self: *const IndexReader, arena: Allocator, prepared: Prepared, top_k: usize) ![]search_mod.Hit {
        if (top_k == 0) return &.{};
        var collector = search_mod.TopKCollector.init(arena, top_k);
        for (self.segments, 0..) |*seg, ord| try self.searchSegment(arena, seg, @intCast(ord), prepared, &collector);
        return collector.results();
    }
    fn collectSearchWithScratch(self: *const IndexReader, arena: Allocator, scratch_backing: Allocator, prepared: Prepared, top_k: usize) ![]search_mod.Hit {
        try execution_mod.charge(1);
        if (top_k == 0) return &.{};
        var collector = search_mod.TopKCollector.init(arena, top_k);
        for (self.segments, 0..) |*seg, ord| {
            try execution_mod.charge(1);
            var temporary = std.heap.ArenaAllocator.init(scratch_backing);
            defer temporary.deinit();
            try self.searchSegment(temporary.allocator(), seg, @intCast(ord), prepared, &collector);
        }
        try execution_mod.charge(1);
        return collector.results();
    }
    fn collectPreparedFilteredWithScratch(self: *const IndexReader, arena: Allocator, scratch_backing: Allocator, lexical: Prepared, filter: ?Prepared, top_k: usize, control: anytype) ![]search_mod.Hit {
        if (!lexical.satisfies(.collection)) return error.UnpreparedScore;
        try execution_mod.charge(1);
        if (top_k == 0) return &.{};
        var collector = search_mod.TopKCollector.init(arena, top_k);
        for (self.segments, 0..) |*seg, ord| {
            try execution_mod.charge(1);
            var temporary = std.heap.ArenaAllocator.init(scratch_backing);
            defer temporary.deinit();
            const scratch = temporary.allocator();
            var scorer = (try self.compilePreparedFiltered(scratch, seg, lexical, filter, true)) orelse continue;
            try collectSegmentScorer(&scorer, @intCast(ord), &collector, control);
        }
        try execution_mod.charge(1);
        return collector.results();
    }

    /// Original indexing terms/positions/byte offsets, with independent ownership.
    pub fn termOffsets(self: *const IndexReader, allocator: Allocator, address: explanation.Address, field: u16, options: offsets_mod.Options) !offsets_mod.Document {
        if (field >= self.schema.numFields()) return error.UnknownField;
        if (!self.schema.field(field).offsets) return error.OffsetsNotIndexed;
        if (address.segment_ord >= self.segments.len) return error.InvalidDocument;
        const seg = &self.segments[address.segment_ord];
        if (address.doc_id >= seg.meta.num_docs) return error.InvalidDocument;
        if (options.max_bytes == 0 or options.max_entries == 0) return error.InvalidQuery;
        const storage = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(storage);
        storage.* = std.heap.ArenaAllocator.init(allocator);
        errdefer storage.deinit();
        var memory = query_memory.Budget{ .backing = storage.allocator(), .max_bytes = options.max_bytes };
        const arena = memory.allocator();
        var entries: std.ArrayList(offsets_mod.Entry) = .empty;
        if (!seg.isDeleted(address.doc_id)) {
            var it = (seg.offsets_reader orelse return error.CorruptFile).iteratorAlloc(arena, address.doc_id) catch |err|
                return if (memory.limited) error.QueryTooComplex else err;
            defer it.deinit();
            while (try it.next()) |entry| {
                if (entry.field != field) continue;
                if (entries.items.len == options.max_entries) return error.QueryTooComplex;
                var owned = entry;
                owned.term = arena.dupe(u8, entry.term) catch |err| return if (memory.limited) error.QueryTooComplex else err;
                entries.append(arena, owned) catch |err| return if (memory.limited) error.QueryTooComplex else err;
            }
        }
        return .{ .allocator = allocator, .storage = storage, .entries = entries.items };
    }

    const HighlightTextSource = union(enum) {
        stored,
        external: []const []const u8,
    };

    pub fn highlight(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, address: explanation.Address, field: u16, options: highlight_mod.Options) !highlight_mod.Result {
        return self.highlightOwned(allocator, .{ .raw = query }, address, field, .stored, options);
    }
    pub fn highlightPrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, address: explanation.Address, field: u16, options: highlight_mod.Options) !highlight_mod.Result {
        try self.checkPreparedDemand(query, .full);
        return self.highlightOwned(allocator, .{ .prepared = query.data().prepared }, address, field, .stored, options);
    }
    /// Highlight one physical document using caller-supplied canonical field values
    /// (zero Core `.store` dependency for single-SSOT callers that persist canonical
    /// text outside the inverted index while indexing `.offsets` inside Core).
    pub fn highlightPreparedWithValues(
        self: *const IndexReader,
        allocator: Allocator,
        query: *const PreparedQuery,
        address: explanation.Address,
        field: u16,
        external_values: []const []const u8,
        options: highlight_mod.Options,
    ) !highlight_mod.Result {
        try self.checkPreparedDemand(query, .full);
        return self.highlightOwned(allocator, .{ .prepared = query.data().prepared }, address, field, .{ .external = external_values }, options);
    }
    fn highlightOwned(self: *const IndexReader, allocator: Allocator, input: QueryInput, address: explanation.Address, field: u16, text_source: HighlightTextSource, options: highlight_mod.Options) !highlight_mod.Result {
        if (field >= self.schema.numFields()) return error.UnknownField;
        const def = self.schema.field(field);
        if (!def.offsets) return error.OffsetsNotIndexed;
        switch (text_source) {
            .stored => if (!def.stored) return error.FieldNotStored,
            .external => |vals| if (!def.multi_valued and vals.len > 1) return error.DuplicateDocumentField,
        }
        if (address.segment_ord >= self.segments.len or address.doc_id >= self.segments[address.segment_ord].meta.num_docs) return error.InvalidDocument;
        if (options.max_bytes == 0 or options.max_work == 0 or options.max_ranges == 0 or options.max_passages == 0 or options.passage_chars == 0) return error.InvalidQuery;
        if (options.passage_scorer == .bm25) try options.passage_parameters.validate();
        const storage = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(storage);
        storage.* = std.heap.ArenaAllocator.init(allocator);
        errdefer storage.deinit();
        var ledger = query_memory.Ledger{ .max_bytes = options.max_bytes };
        var memory = ledger.budget(storage.allocator(), false);
        var scratch_memory = ledger.budget(allocator, true);
        var scratch_storage = std.heap.ArenaAllocator.init(scratch_memory.allocator());
        defer scratch_storage.deinit();
        var context = highlight_mod.Context{ .allocator = memory.allocator(), .scratch_allocator = scratch_storage.allocator(), .options = options };
        const result = self.highlightBuild(&context, input, address, field, text_source) catch |err| {
            return if (err == error.OutOfMemory and ledger.hitLimit()) error.QueryTooComplex else err;
        };
        return .{ .allocator = allocator, .storage = storage, .matched = result.matched, .text = result.text, .ranges = context.ranges.items, .values = context.value_ranges, .passages = result.passages };
    }
    fn highlightBuild(self: *const IndexReader, context: *highlight_mod.Context, input: QueryInput, address: explanation.Address, field: u16, text_source: HighlightTextSource) !struct { matched: bool, text: []const u8, passages: []const highlight_mod.Passage } {
        const output = context.allocator;
        const scratch = context.scratch_allocator orelse output;
        const owned = try input.resolve(self, scratch, .full);
        const seg = &self.segments[address.segment_ord];
        if (seg.isDeleted(address.doc_id)) return .{ .matched = false, .text = "", .passages = &.{} };
        var combined: std.ArrayList(u8) = .empty;
        var boundaries: std.ArrayList(highlight_mod.Range) = .empty;
        const gap = self.schema.field(field).offset_gap;
        switch (text_source) {
            .stored => {
                for (try self.storedFieldsEncoded(scratch, .{ .segment_ord = address.segment_ord, .doc_id = address.doc_id, .score = 0 })) |stored| if (stored.field_id == field) {
                    try context.charge(1 + stored.value.len);
                    if (boundaries.items.len > 0) {
                        try context.charge(gap);
                        try combined.appendNTimes(output, '\n', gap);
                    }
                    const start = combined.items.len;
                    if (start > std.math.maxInt(u32) or stored.value.len > std.math.maxInt(u32) - start) return error.QueryTooComplex;
                    try combined.appendSlice(output, stored.value);
                    try boundaries.append(output, .{ .start = @intCast(start), .end = @intCast(combined.items.len) });
                };
            },
            .external => |vals| {
                for (vals) |val| {
                    try context.charge(1 + val.len);
                    // Validate each value independently BEFORE concatenation so a multi-valued
                    // field with `offset_gap == 0` cannot smuggle a split UTF-8 codepoint across
                    // `value_ranges` boundaries into `snippet.Context.normalize`.
                    if (!std.unicode.utf8ValidateSlice(val)) return error.InvalidUtf8;
                    if (boundaries.items.len > 0) {
                        try context.charge(gap);
                        try combined.appendNTimes(output, '\n', gap);
                    }
                    const start = combined.items.len;
                    if (start > std.math.maxInt(u32) or val.len > std.math.maxInt(u32) - start) return error.QueryTooComplex;
                    try combined.appendSlice(output, val);
                    try boundaries.append(output, .{ .start = @intCast(start), .end = @intCast(combined.items.len) });
                }
            },
        }
        const text = combined.items;
        context.value_ranges = boundaries.items;
        var tokens: std.ArrayList(offsets_mod.Entry) = .empty;
        var iterator = try (seg.offsets_reader orelse return error.CorruptFile).iteratorAlloc(scratch, address.doc_id);
        defer iterator.deinit();
        while (try iterator.next()) |entry| {
            try context.charge(1);
            if (entry.field == field) try tokens.append(scratch, entry);
        }
        try context.documentTokens(tokens.items);
        context.individual_token_ranges = self.schema.field(field).type == .json;
        const lowering = self.queryLowering();
        const document = highlight_inspection.Document{ .lowering = &lowering, .output = context, .scratch = scratch, .segment = seg, .doc = address.doc_id, .field = field, .tokens = tokens.items, .statistics = owned.statistics };
        const matched = try document.collect(owned.root, 0);
        try context.normalize(text);
        return .{ .matched = matched, .text = text, .passages = try context.passages(text) };
    }

    /// Explain one physical document in this snapshot; caller owns the returned tree.
    pub fn explain(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, address: explanation.Address, options: explanation.Options) !explanation.Tree {
        return self.explainOwned(allocator, .{ .raw = query }, address, options);
    }
    pub fn explainPrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, address: explanation.Address, options: explanation.Options) !explanation.Tree {
        try self.checkPreparedDemand(query, .full);
        return self.explainOwned(allocator, .{ .prepared = query.data().prepared }, address, options);
    }
    fn explainOwned(self: *const IndexReader, allocator: Allocator, input: QueryInput, address: explanation.Address, options: explanation.Options) !explanation.Tree {
        if (options.max_bytes == 0 or options.max_nodes == 0) return error.InvalidQuery;
        if (address.segment_ord >= self.segments.len) return error.InvalidDocument;
        const seg = &self.segments[address.segment_ord];
        if (address.doc_id >= seg.meta.num_docs) return error.InvalidDocument;
        const storage = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(storage);
        storage.* = std.heap.ArenaAllocator.init(allocator);
        errdefer storage.deinit();
        var ledger = query_memory.Ledger{ .max_bytes = options.max_bytes };
        var memory = ledger.budget(storage.allocator(), false);
        var scratch_memory = ledger.budget(allocator, true);
        var scratch_storage = std.heap.ArenaAllocator.init(scratch_memory.allocator());
        defer scratch_storage.deinit();
        const output = memory.allocator();
        const scratch = scratch_storage.allocator();
        const owned = input.resolve(self, scratch, .full) catch |err| {
            if (err == error.OutOfMemory and ledger.hitLimit()) return error.QueryTooComplex;
            return err;
        };
        var context = explanation.Context{ .allocator = output, .remaining = options.max_nodes };
        const lowering = self.queryLowering();
        const document = explanation_inspection.Document{ .lowering = &lowering, .output = &context, .scratch = scratch, .segment = seg, .doc = address.doc_id, .statistics = owned.statistics };
        var root = document.explain(owned.root, 0) catch |err| {
            if (err == error.OutOfMemory and ledger.hitLimit()) return error.QueryTooComplex;
            return err;
        };
        root.relation = .root;
        return .{ .allocator = allocator, .storage = storage, .root = root };
    }

    pub fn vectorMatrixOwned(self: *const IndexReader, allocator: Allocator, request: vector_matrix_mod.Request) !vector_matrix_mod.Result {
        return vector_matrix_mod.searchOwned(self, allocator, request);
    }

    pub fn prepare(self: *const IndexReader, allocator: Allocator, query: search_mod.Query) !PreparedQuery {
        return self.prepareWith(allocator, query, .{});
    }
    pub const PrepareInputs = struct {
        membership: ?*const membership_mod.PreparedMembership = null,
        corpus: ?*const corpus_mod.PreparedCorpus = null,
        allow_embedded_membership: bool = false,
        demand: @import("../../query/prepare/context.zig").StatisticsDemand = .full,
    };
    pub fn prepareWith(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, inputs: PrepareInputs) !PreparedQuery {
        return self.prepareWithOffsets(allocator, query, inputs, null);
    }
    fn prepareWithOffsets(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, inputs: PrepareInputs, offsets: ?[]const ?u64) !PreparedQuery {
        if (inputs.corpus) |corpus| if (!std.mem.eql(u8, &self.native_base.schemaBinding().fingerprint(), &corpus.schemaFingerprint())) return error.SchemaMismatch;
        if (inputs.membership) |membership| if (!std.mem.eql(u8, &self.snapshot_hash, &membership.snapshot())) return error.StaleMembership;
        const storage = try allocator.create(PreparedQuery.Data);
        errdefer allocator.destroy(storage);
        storage.* = .{ .allocator = allocator, .storage = std.heap.ArenaAllocator.init(allocator), .snapshot = self.snapshot_hash, .prepared = undefined };
        errdefer storage.storage.deinit();
        var retained: std.ArrayList(*membership_mod.PreparedMembership) = .empty;
        errdefer {
            for (retained.items) |m| m.release();
            retained.deinit(allocator);
        }
        var context = self.queryPreparation();
        context.corpus = inputs.corpus;
        context.exact_term_offsets = offsets;
        if (inputs.allow_embedded_membership) {
            context.snapshot_hash = self.snapshot_hash;
            context.retained_memberships = &retained;
            context.retain_alloc = allocator;
        }
        const arena = storage.storage.allocator();
        storage.prepared = try context.prepareQueryDemand(arena, query, inputs.demand);
        if (inputs.membership) |membership| {
            const children = try arena.alloc(search_mod.Node, 2);
            children[0] = storage.prepared.root;
            const owned_m = try membership.retain();
            errdefer owned_m.release();
            try retained.append(allocator, owned_m);
            children[1] = .{ .prepared_membership = owned_m };
            storage.prepared.root = .{ .boolean = .{ .musts = children } };
        }
        if (retained.items.len != 0) {
            storage.memberships = try arena.dupe(*membership_mod.PreparedMembership, retained.items);
        }
        retained.deinit(allocator);
        return .{ .handle = @ptrCast(storage) };
    }
    pub fn prepareWithCorpus(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, corpus: *const corpus_mod.PreparedCorpus) !PreparedQuery {
        return self.prepareWith(allocator, query, .{ .corpus = corpus });
    }
    pub fn adoptMembership(self: *const IndexReader, allocator: Allocator, domain: *?membership_mod.OwnedDomain) !*membership_mod.PreparedMembership {
        return membership_mod.PreparedMembership.adopt(allocator, self, domain);
    }
    pub fn prepareWithMembership(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, membership: *const membership_mod.PreparedMembership) !PreparedQuery {
        return self.prepareWith(allocator, query, .{ .membership = membership });
    }
    /// Validate a prepared query against this immutable snapshot, including empty snapshots.
    pub fn checkPrepared(self: *const IndexReader, query: *const PreparedQuery) !void {
        if (!std.mem.eql(u8, &self.snapshot_hash, &query.data().snapshot)) return error.StalePreparedQuery;
    }
    fn checkPreparedDemand(self: *const IndexReader, query: *const PreparedQuery, minimum: prepare_mod.StatisticsDemand) !void {
        try self.checkPrepared(query);
        if (!query.data().prepared.satisfies(minimum)) return error.UnpreparedScore;
    }
    pub fn searchPrepared(self: *const IndexReader, arena: Allocator, query: *const PreparedQuery, top_k: usize) ![]search_mod.Hit {
        try self.checkPreparedDemand(query, .collection);
        return self.collectSearch(arena, query.data().prepared, top_k);
    }
    pub fn countPrepared(self: *const IndexReader, arena: Allocator, query: *const PreparedQuery) !u64 {
        try self.checkPrepared(query);
        const lowering = self.queryLowering();
        return count_collection.countSegments(&lowering, arena, self.segments, &query.data().prepared);
    }
    pub fn searchExhaustivePrepared(self: *const IndexReader, arena: Allocator, query: *const PreparedQuery, top_k: usize) ![]search_mod.Hit {
        try self.checkPreparedDemand(query, .collection);
        return self.collectExhaustive(arena, query.data().prepared, top_k);
    }
    pub fn searchPagePrepared(self: *const IndexReader, arena: Allocator, query: *const PreparedQuery, sorts: []const search_mod.SortSpec, top_k: usize, after: ?search_mod.PageCursor) !search_mod.SearchPage {
        try self.checkPreparedDemand(query, .collection);
        return self.collectPage(arena, query.data().prepared, sorts, top_k, after);
    }

    /// Actual matching token intervals in one live document; suitable for a positional oracle.
    /// Returned half-open token ranges are caller-owned; no offsets are fabricated.
    pub fn matchingIntervals(self: *const IndexReader, arena: Allocator, query: search_mod.Query, hit: search_mod.Hit) ![]spans.Interval {
        return self.collectIntervals(arena, try self.queryPreparation().prepareQuery(arena, query), hit);
    }
    pub fn matchingIntervalsPrepared(self: *const IndexReader, arena: Allocator, query: *const PreparedQuery, hit: search_mod.Hit) ![]spans.Interval {
        try self.checkPreparedDemand(query, .collection);
        return self.collectIntervals(arena, query.data().prepared, hit);
    }
    fn collectIntervals(self: *const IndexReader, arena: Allocator, prepared: Prepared, hit: search_mod.Hit) ![]spans.Interval {
        if (prepared.root != .span and prepared.root != .interval) return error.InvalidQuery;
        if (hit.segment_ord >= self.segments.len) return error.InvalidDocument;
        const seg = &self.segments[hit.segment_ord];
        if (hit.doc_id >= seg.meta.num_docs) return error.InvalidDocument;
        if (seg.isDeleted(hit.doc_id)) return &.{};
        var scorer = (try self.queryLowering().compileNode(arena, seg, prepared.root, prepared.statistics)) orelse return &.{};
        if (!try scorer.advance(hit.doc_id) or scorer.doc() != hit.doc_id) return &.{};
        const positional: *SpanScorer = scorer.native(SpanScorer).?;
        return arena.dupe(spans.Interval, positional.root.results.items);
    }

    /// Exact count; no competitive-score pruning.
    pub fn count(self: *const IndexReader, arena: Allocator, query: search_mod.Query) !u64 {
        const prepared = try self.queryPreparation().prepareQueryDemand(arena, query, .membership);
        const lowering = self.queryLowering();
        return count_collection.countSegments(&lowering, arena, self.segments, &prepared);
    }

    /// Exhaustive live-document matching without scoring, ranking, or top-K pruning.
    /// visitor.visit(segment_ord, doc_id) may fail; no index state is changed here.
    /// A visitor exposing needsScore() and visitScored() receives the same
    /// prepared scorer's score when requested, without truncating the match set.
    /// Pass a general allocator so per-segment compilation memory is released.
    pub fn visitMatchingDocs(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, visitor: anytype) !void {
        var preparation = std.heap.ArenaAllocator.init(allocator);
        defer preparation.deinit();
        const scores = @hasDecl(@typeInfo(@TypeOf(visitor)).pointer.child, "visitScored");
        const prepared = try self.queryPreparation().prepareQueryDemand(preparation.allocator(), query, if (scores) .full else .membership);
        try self.visitPreparedDocs(allocator, prepared, visitor);
    }

    pub fn visitMatchingDocsPrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, visitor: anytype) !void {
        const checked = try checkedPrepared(self, query);
        try checked.visitMatchingDocs(allocator, visitor);
    }

    /// Complete synchronous consumption. Block borrows expire at callback return;
    /// scalar/impure producers retain their original score/callback order.
    pub fn visitMatchingBlocksPrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, visitor: anytype) !void {
        const checked = try checkedPrepared(self, query);
        try checked.visitMatchingBlocks(allocator, visitor);
    }

    /// Collect one segment using statistics/rewrite prepared over this entire snapshot.
    pub fn visitSegmentDocsPrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, ord: usize, visitor: anytype) !void {
        const checked = try checkedPrepared(self, query);
        try checked.visitSegmentDocs(allocator, ord, visitor);
    }
    fn visitPreparedSegmentCompetitive(self: *const IndexReader, allocator: Allocator, prepared: Prepared, ord: usize, visitor: anytype) !void {
        if (!prepared.satisfies(.collection)) return error.UnpreparedScore;
        const seg = &self.segments[ord];
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        var sc = (try self.queryLowering().compileNodeMode(scratch.allocator(), seg, prepared.root, prepared.statistics, .scored)) orelse return;
        const Bridge = struct {
            visitor: @TypeOf(visitor),
            ordinal: usize,
            fn consume(pointer: *anyopaque, block: stream_mod.Block) !stream_mod.Outcome {
                const bridge: *@This() = @ptrCast(@alignCast(pointer));
                try bridge.visitor.visitScoredBlock(bridge.ordinal, block);
                return .{ .threshold = bridge.visitor.scoreThreshold() };
            }
        };
        var bridge = Bridge{ .visitor = visitor, .ordinal = ord };
        var consumer = stream_mod.Consumer{
            .complete = false,
            .score_demand = .all,
            .threshold = visitor.scoreThreshold(),
            .context = &bridge,
            .consume_fn = Bridge.consume,
        };
        try sc.stream(&consumer);
    }
    fn visitPreparedSegment(self: *const IndexReader, allocator: Allocator, prepared: Prepared, ord: usize, visitor: anytype) !void {
        return self.visitPreparedSegmentMode(allocator, prepared, ord, visitor, false);
    }
    fn visitPreparedSegmentMode(self: *const IndexReader, allocator: Allocator, prepared: Prepared, ord: usize, visitor: anytype, comptime blocks: bool) !void {
        const seg = &self.segments[ord];
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const VisitorT = @typeInfo(@TypeOf(visitor)).pointer.child;
        const scores = @hasDecl(VisitorT, "visitScored");
        const has_needs_score = @hasDecl(VisitorT, "needsScore");
        // Block-streaming visitors (`blocks == true`: `Frame.collect`, `tree.Context`)
        // declare query-plan-invariant `needsScore()`; doc visitors (`blocks == false`)
        // may toggle `needsScore()` dynamically per document.
        const want_score = if (comptime blocks)
            scores and (!has_needs_score or visitor.needsScore())
        else
            scores;
        if (want_score and !prepared.satisfies(.collection)) return error.UnpreparedScore;
        var sc = (if (want_score)
            try self.queryLowering().compileNodeMode(scratch.allocator(), seg, prepared.root, prepared.statistics, .scored)
        else
            try self.queryLowering().compileNodeMode(scratch.allocator(), seg, prepared.root, prepared.statistics, .membership)) orelse return;
        if (comptime blocks) {
            if ((!want_score or sc.pure_score) and (sc.block_stream or sc.windowFn != null)) {
                const Bridge = struct {
                    visitor: @TypeOf(visitor),
                    ordinal: usize,
                    fn consume(pointer: *anyopaque, block: stream_mod.Block) !stream_mod.Outcome {
                        const bridge: *@This() = @ptrCast(@alignCast(pointer));
                        try bridge.visitor.visitScoredBlock(bridge.ordinal, block);
                        return .{};
                    }
                };
                var bridge = Bridge{ .visitor = visitor, .ordinal = ord };
                const selective = @hasDecl(VisitorT, "selectiveScore") and visitor.selectiveScore();
                var consumer = stream_mod.Consumer{ .complete = true, .score_demand = if (want_score and !selective) .all else .selected, .context = &bridge, .consume_fn = Bridge.consume };
                try sc.stream(&consumer);
                return;
            }
        }
        while (try sc.next()) {
            const doc = sc.doc();
            if (seg.isDeleted(doc)) continue;
            if (comptime scores) {
                if (if (comptime blocks) want_score else (!has_needs_score or visitor.needsScore())) {
                    try visitor.visitScored(ord, doc, sc.score());
                    continue;
                }
            }
            try visitor.visit(ord, doc);
        }
    }
    fn visitPreparedDocs(self: *const IndexReader, allocator: Allocator, prepared: Prepared, visitor: anytype) !void {
        for (0..self.segments.len) |ord| try self.visitPreparedSegment(allocator, prepared, ord, visitor);
    }

    pub fn searchExhaustive(self: *const IndexReader, arena: Allocator, query: search_mod.Query, top_k: usize) ![]search_mod.Hit {
        const prepared = try self.queryPreparation().prepareQuery(arena, query);
        return self.collectExhaustive(arena, prepared, top_k);
    }
    // Both public entry points use this unpruned oracle, independently of the
    // competitive top-K collection path. Preparation and stale checks stay above.
    fn collectExhaustive(self: *const IndexReader, arena: Allocator, prepared: Prepared, top_k: usize) ![]search_mod.Hit {
        if (top_k == 0) return &.{};
        var collector = search_mod.TopKCollector.init(arena, top_k);
        for (self.segments, 0..) |*seg, ord| {
            var sc = (try self.queryLowering().compileNode(arena, seg, prepared.root, prepared.statistics)) orelse continue;
            while (try sc.next()) try collector.push(.{ .score = sc.score(), .segment_ord = @intCast(ord), .doc_id = sc.doc() });
        }
        return collector.results();
    }

    /// Independently owned opaque byte lists, preserving input order and multiplicity.
    pub fn binaryValues(self: *const IndexReader, allocator: Allocator, address: explanation.Address, fid: u16, options: binary_mod.ReadOptions) !binary_mod.OwnedValues {
        if (fid >= self.schema.numFields()) return error.UnknownField;
        if (self.schema.field(fid).type != .binary) return error.NotBinaryField;
        return self.typedValues(allocator, address, fid, options);
    }
    /// Owned canonical values; decode f64 / i64 axes with coordinate / integerCoordinate.
    pub fn typedValues(self: *const IndexReader, allocator: Allocator, address: explanation.Address, fid: u16, options: binary_mod.ReadOptions) !binary_mod.OwnedValues {
        if (fid >= self.schema.numFields()) return error.UnknownField;
        const def = self.schema.field(fid);
        if (!def.type.isBinaryColumn()) return error.NotBinaryField;
        if (options.max_values == 0 or options.max_bytes == 0) return error.InvalidQuery;
        if (address.segment_ord >= self.segments.len) return error.InvalidDocument;
        const seg = &self.segments[address.segment_ord];
        if (address.doc_id >= seg.meta.num_docs) return error.InvalidDocument;
        if (seg.isDeleted(address.doc_id)) return .{ .allocator = allocator, .items = try allocator.alloc([]u8, 0) };
        const row = try seg.binaryRow(fid, address.doc_id);
        if (row.len() > options.max_values or row.len() > options.max_bytes / @sizeOf([]u8)) return error.QueryTooComplex;
        var remaining = options.max_bytes - row.len() * @sizeOf([]u8);
        const is_paged = switch (row) {
            .stored => |v| v.paged != null,
            .overlay => |v| v.paged != null,
            else => false,
        };
        for (0..row.len()) |i| {
            const vlen = try row.byteLen(i);
            if (!is_paged) {
                try typed_values_mod.validate(def, try row.at(allocator, i));
            }
            if (vlen > remaining) return error.QueryTooComplex;
            remaining -= vlen;
        }
        var copied = try binary_mod.OwnedValues.copyRow(allocator, row);
        errdefer copied.deinit();
        if (is_paged) {
            for (copied.items) |value| try typed_values_mod.validate(def, value);
        }
        return copied;
    }

    /// Owned typed JSON leaves at a dynamic path. Missing/null/deleted -> empty.
    pub fn jsonValues(self: *const IndexReader, allocator: Allocator, address: explanation.Address, fid: u16, path: []const []const u8, options: binary_mod.ReadOptions) !json_fields_mod.OwnedValues {
        if (fid >= self.schema.numFields()) return error.UnknownField;
        const def = self.schema.field(fid);
        if (def.type != .json) return error.NotJsonField;
        if (address.segment_ord >= self.segments.len) return error.InvalidDocument;
        const seg = &self.segments[address.segment_ord];
        if (address.doc_id >= seg.meta.num_docs) return error.InvalidDocument;
        const row: ?column_view_mod.JsonRow = if (seg.isDeleted(address.doc_id)) null else try seg.jsonRow(fid, address.doc_id, def.json_options);
        return json_fields_mod.readOwned(allocator, row, path, options, def.json_options);
    }

    /// One sortable numeric encoding without allocation. Missing/deleted -> null.
    pub fn numericValue(self: *const IndexReader, address: explanation.Address, field: u16) !?u64 {
        if (field >= self.schema.numFields()) return error.UnknownField;
        if (!self.schema.field(field).type.isNumeric()) return error.NotNumericField;
        if (address.segment_ord >= self.segments.len) return error.InvalidDocument;
        const seg = &self.segments[address.segment_ord];
        if (address.doc_id >= seg.meta.num_docs) return error.InvalidDocument;
        if (seg.isDeleted(address.doc_id)) return null;
        const row = try seg.numericRow(field, address.doc_id);
        if (row.len() > 1) return error.MultiValuedField;
        return if (row.len() == 0) null else try row.at(0);
    }

    /// Independently owned sorted numeric encodings. Missing/deleted -> empty.
    pub fn numericValues(self: *const IndexReader, allocator: Allocator, address: explanation.Address, field: u16, options: numeric_mod.ReadOptions) !numeric_mod.OwnedValues {
        if (field >= self.schema.numFields()) return error.UnknownField;
        if (!self.schema.field(field).type.isNumeric()) return error.NotNumericField;
        if (options.max_values == 0 or options.max_bytes == 0) return error.InvalidQuery;
        if (address.segment_ord >= self.segments.len) return error.InvalidDocument;
        const seg = &self.segments[address.segment_ord];
        if (address.doc_id >= seg.meta.num_docs) return error.InvalidDocument;
        if (seg.isDeleted(address.doc_id)) return .{ .allocator = allocator, .items = try allocator.alloc(u64, 0) };
        const row = try seg.numericRow(field, address.doc_id);
        const value_count = row.len();
        if (value_count > options.max_values or value_count > options.max_bytes / @sizeOf(u64)) return error.QueryTooComplex;
        const values = try allocator.alloc(u64, value_count);
        errdefer allocator.free(values);
        for (values, 0..) |*value, i| value.* = try row.at(i);
        return .{ .allocator = allocator, .items = values };
    }
    /// Caller owns a non-null returned string; missing/deleted documents return null.
    pub fn stringValue(self: *const IndexReader, allocator: Allocator, address: explanation.Address, field: u16) !?[]u8 {
        try self.requireStringValues(field);
        if (address.segment_ord >= self.segments.len) return error.InvalidDocument;
        const seg = &self.segments[address.segment_ord];
        if (address.doc_id >= seg.meta.num_docs) return error.InvalidDocument;
        if (seg.isDeleted(address.doc_id)) return null;
        const row = try seg.stringRow(field, address.doc_id);
        if (row.len() > 1) return error.MultiValuedField;
        if (row.len() == 0) return null;
        const vlen = try row.byteLen(0);
        const out = try allocator.alloc(u8, vlen);
        errdefer allocator.free(out);
        _ = try row.readInto(0, out);
        return out;
    }
    /// Returns independently owned sorted unique values. Empty means absent/deleted.
    pub fn stringValues(self: *const IndexReader, allocator: Allocator, address: explanation.Address, field: u16, options: strings_mod.ReadOptions) !strings_mod.Values {
        try self.requireStringValues(field);
        if (options.max_values == 0 or options.max_bytes == 0) return error.InvalidQuery;
        if (address.segment_ord >= self.segments.len) return error.InvalidDocument;
        const seg = &self.segments[address.segment_ord];
        if (address.doc_id >= seg.meta.num_docs) return error.InvalidDocument;
        if (seg.isDeleted(address.doc_id)) return .{ .allocator = allocator, .items = try allocator.alloc([]u8, 0) };
        const ords = try seg.stringRow(field, address.doc_id);
        if (ords.len() > options.max_values or ords.len() > options.max_bytes / @sizeOf([]u8)) return error.QueryTooComplex;
        var remaining = options.max_bytes - ords.len() * @sizeOf([]u8);
        for (0..ords.len()) |i| {
            const tlen = try ords.byteLen(i);
            if (tlen > remaining) return error.QueryTooComplex;
            remaining -= tlen;
        }
        return strings_mod.Values.copyRow(allocator, ords);
    }
    fn requireStringValues(self: *const IndexReader, field: u16) !void {
        if (field >= self.schema.numFields()) return error.UnknownField;
        const def = self.schema.field(field);
        if (!def.fast or (def.type != .text and def.type != .string)) return error.NotStringFastField;
    }
    pub fn aggregateTerms(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, field: u16, options: aggregation.Options) !aggregation.Result {
        return flat_aggregation_mod.aggregateTerms(self.flatAggregation(), allocator, .{ .raw = query }, field, options);
    }
    pub fn aggregateTermsPrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, field: u16, options: aggregation.Options) !aggregation.Result {
        try self.checkPrepared(query);
        return flat_aggregation_mod.aggregateTerms(self.flatAggregation(), allocator, .{ .prepared = query.data().prepared }, field, options);
    }

    pub fn aggregateTree(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, requests: []const aggregation_tree_mod.Request, options: aggregation_tree_mod.Options) !aggregation_tree_mod.Result {
        return aggregation_tree_mod.aggregate(self, allocator, query, requests, options);
    }

    pub fn aggregateTreePrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, requests: []const aggregation_tree_mod.Request, options: aggregation_tree_mod.Options) !aggregation_tree_mod.Result {
        try self.checkPrepared(query);
        return aggregation_tree_mod.aggregatePrepared(self, allocator, query, requests, options);
    }

    pub fn aggregateTreePartialPrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, requests: []const aggregation_tree_mod.Request, options: aggregation_tree_mod.Partial.Options) !aggregation_tree_mod.Partial.Result {
        try self.checkPrepared(query);
        return aggregation_tree_mod.collectPartialPrepared(self, allocator, query, requests, options);
    }

    pub fn discoverCompositeKeysPrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, requests: []const aggregation_tree_mod.Request, depth: usize, options: aggregation_tree_mod.Partial.Options) !aggregation_tree_mod.Partial.DiscoveryResult {
        try self.checkPrepared(query);
        return aggregation_tree_mod.discoverCompositeKeysPrepared(self, allocator, query, requests, depth, options);
    }

    pub fn aggregateTermsStats(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, bucket_field: u16, metric_field: u16, options: term_buckets_mod.Options) !term_buckets_mod.Result {
        return flat_aggregation_mod.aggregateTermsStats(self.flatAggregation(), allocator, .{ .raw = query }, bucket_field, metric_field, options);
    }
    pub fn aggregateTermsStatsPrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, bucket_field: u16, metric_field: u16, options: term_buckets_mod.Options) !term_buckets_mod.Result {
        try self.checkPrepared(query);
        return flat_aggregation_mod.aggregateTermsStats(self.flatAggregation(), allocator, .{ .prepared = query.data().prepared }, bucket_field, metric_field, options);
    }

    pub fn aggregateStats(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, field: u16, options: aggregation_numeric_mod.Options) !aggregation_numeric_mod.Result {
        return flat_aggregation_mod.aggregateStats(self.flatAggregation(), allocator, .{ .raw = query }, field, options);
    }
    pub fn aggregateStatsPrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, field: u16, options: aggregation_numeric_mod.Options) !aggregation_numeric_mod.Result {
        try self.checkPrepared(query);
        return flat_aggregation_mod.aggregateStats(self.flatAggregation(), allocator, .{ .prepared = query.data().prepared }, field, options);
    }

    pub fn aggregateRanges(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, field: u16, ranges: []const aggregation_ranges_mod.Range, options: aggregation_ranges_mod.Options) !aggregation_ranges_mod.Result {
        return flat_aggregation_mod.aggregateRanges(self.flatAggregation(), allocator, .{ .raw = query }, field, ranges, options);
    }
    pub fn aggregateRangesPrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, field: u16, ranges: []const aggregation_ranges_mod.Range, options: aggregation_ranges_mod.Options) !aggregation_ranges_mod.Result {
        try self.checkPrepared(query);
        return flat_aggregation_mod.aggregateRanges(self.flatAggregation(), allocator, .{ .prepared = query.data().prepared }, field, ranges, options);
    }

    pub fn aggregateHistogram(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, field: u16, options: aggregation_histogram_mod.Options) !aggregation_histogram_mod.Result {
        return flat_aggregation_mod.aggregateHistogram(self.flatAggregation(), allocator, .{ .raw = query }, field, options);
    }
    pub fn aggregateHistogramPrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, field: u16, options: aggregation_histogram_mod.Options) !aggregation_histogram_mod.Result {
        try self.checkPrepared(query);
        return flat_aggregation_mod.aggregateHistogram(self.flatAggregation(), allocator, .{ .prepared = query.data().prepared }, field, options);
    }

    /// Numeric sorting keeps only K entries, with query-owned block cursors.
    pub fn searchSorted(self: *const IndexReader, arena: Allocator, query: search_mod.Query, sort: search_mod.SortSpec, top_k: usize) ![]search_mod.Hit {
        return self.searchSortedMulti(arena, query, &.{sort}, top_k);
    }
    pub fn searchSortedMulti(self: *const IndexReader, arena: Allocator, query: search_mod.Query, sorts: []const search_mod.SortSpec, top_k: usize) ![]search_mod.Hit {
        return (try self.searchPage(arena, query, sorts, top_k, null)).hits;
    }
    pub const SortedEntry = field_order_mod.Entry;
    pub const SortContext = field_order_mod.Context;
    /// Empty sorts means relevance order. Cursor remains valid on the same immutable snapshot,
    /// including a separately opened reader of the identical commit. Refresh/merge/delete changes it.
    pub fn searchPage(self: *const IndexReader, arena: Allocator, query: search_mod.Query, sorts: []const search_mod.SortSpec, top_k: usize, after: ?search_mod.PageCursor) !search_mod.SearchPage {
        return self.collectPage(arena, try self.queryPreparation().prepareQueryDemand(arena, query, .collection), sorts, top_k, after);
    }
    fn collectPage(self: *const IndexReader, arena: Allocator, prepared: Prepared, sorts: []const search_mod.SortSpec, top_k: usize, after: ?search_mod.PageCursor) !search_mod.SearchPage {
        return self.collectPageControlled(arena, prepared, sorts, top_k, after, null, self.gpa);
    }

    /// Explicit column scan for reusable snapshot-bound numeric/string extrema.
    pub fn prepareSort(self: *const IndexReader, allocator: Allocator, sorts: []const search_mod.SortSpec, options: sort_plan_mod.Options) !sort_plan_mod.Plan {
        return sort_plan_mod.build(.{ .schema = &self.schema, .segments = self.segments, .snapshot_hash = self.snapshot_hash }, allocator, sorts, options);
    }

    /// Empty sorts selects relevance. Result and continuation outlive this reader.
    pub fn searchOwned(self: *const IndexReader, allocator: Allocator, query: search_mod.Query, sorts: []const search_mod.SortSpec, top_k: usize, after: ?search_mod.PageCursor, options: collection_mod.Options) !collection_mod.Result {
        return self.collectOwned(allocator, .{ .raw = query }, sorts, top_k, after, options);
    }
    pub fn searchOwnedPrepared(self: *const IndexReader, allocator: Allocator, query: *const PreparedQuery, sorts: []const search_mod.SortSpec, top_k: usize, after: ?search_mod.PageCursor, options: collection_mod.Options) !collection_mod.Result {
        try self.checkPreparedDemand(query, if (top_k != 0 or after != null) .collection else .membership);
        return self.collectOwned(allocator, .{ .prepared = query.data().prepared }, sorts, top_k, after, options);
    }
    fn collectOwned(self: *const IndexReader, allocator: Allocator, input: QueryInput, sorts: []const search_mod.SortSpec, top_k: usize, after: ?search_mod.PageCursor, options: collection_mod.Options) !collection_mod.Result {
        if (options.max_bytes == 0) return error.InvalidQuery;
        const retain_limit = if (top_k == 0) 0 else std.math.add(usize, options.offset, top_k) catch return error.QueryTooComplex;
        var execution_scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = options.max_work, .local_only = true };
        execution_scope.enter();
        defer execution_scope.leave();
        var control = collection_mod.Control{ .options = options };
        try control.check();
        const storage = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(storage);
        storage.* = std.heap.ArenaAllocator.init(allocator);
        errdefer storage.deinit();
        var ledger = query_memory.Ledger{ .max_bytes = options.max_bytes };
        var memory = ledger.budget(storage.allocator(), false);
        var transient = ledger.budget(allocator, true);
        const arena = memory.allocator();
        // Rewrites/statistics are borrowed only by joined request work. Results
        // retain copied hits/cursor values, never this preparation workspace.
        var preparation = std.heap.ArenaAllocator.init(transient.allocator());
        defer preparation.deinit();
        // A continuation still needs its real score checked, even for K=0.
        const compiled = input.resolve(self, preparation.allocator(), if (top_k != 0 or after != null) .collection else .membership) catch |err| return if (ledger.hitLimit() and err == error.OutOfMemory) error.QueryTooComplex else err;
        control.complete_collection = options.exact_count and top_k != 0 and options.sort_plan == null and compiled.statistics.similarity.provider == null;
        const page = self.collectPageControlled(arena, compiled, sorts, retain_limit, after, &control, transient.allocator()) catch |err| return if (ledger.hitLimit() and err == error.OutOfMemory) error.QueryTooComplex else err;
        try control.check();
        // Without an anchor or external sort plan, skipping starts only after
        // some collector has K hits. Fewer than K visits across all workers
        // proves every segment exhausted normally, so the count is already exact.
        const total_hits: ?u64 = if (!options.exact_count) null else if (control.complete_collection or (after == null and options.sort_plan == null and top_k != 0 and control.matches < retain_limit))
            @intCast(control.matches)
        else
            self.countPreparedControlled(transient.allocator(), &compiled) catch |err| return if (ledger.hitLimit() and err == error.OutOfMemory) error.QueryTooComplex else err;
        try control.check();
        return .{ .allocator = allocator, .storage = storage, .page = page, .snapshot = self.snapshot_hash, .matches = control.matches, .total_hits = total_hits, .work = execution_scope.work.load(.monotonic) };
    }
    /// Reuse immutable rewrite/statistics, keeping count scratch outside the
    /// owned result. Every segment is released before the next is compiled.
    fn countPreparedControlled(self: *const IndexReader, allocator: Allocator, prepared: *const Prepared) !?u64 {
        var total: u64 = 0;
        const lowering = self.queryLowering();
        for (self.segments) |*seg| {
            try execution_mod.charge(0);
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            total += try count_collection.countSegment(&lowering, scratch.allocator(), seg, prepared);
        }
        return total;
    }
    fn scoreRetainedHits(self: *const IndexReader, prepared: Prepared, hits: []search_mod.Hit, transient: Allocator) !void {
        if (hits.len == 0) return;
        const order = try transient.alloc(usize, hits.len);
        defer transient.free(order);
        for (order, 0..) |*index, i| index.* = i;
        const Order = struct {
            fn less(rows: []search_mod.Hit, l: usize, r: usize) bool {
                return rows[l].segment_ord < rows[r].segment_ord or (rows[l].segment_ord == rows[r].segment_ord and rows[l].doc_id < rows[r].doc_id);
            }
        };
        std.mem.sortUnstable(usize, order, hits, Order.less);
        var begin: usize = 0;
        while (begin < order.len) {
            const ord = hits[order[begin]].segment_ord;
            var scratch = std.heap.ArenaAllocator.init(transient);
            defer scratch.deinit();
            var scorer = (try self.queryLowering().compileNodeMode(scratch.allocator(), &self.segments[ord], prepared.root, prepared.statistics, .retained_scored)) orelse return error.CorruptFile;
            while (begin < order.len and hits[order[begin]].segment_ord == ord) : (begin += 1) {
                const index = order[begin];
                const doc_id = hits[index].doc_id;
                if (!try scorer.advance(doc_id) or scorer.doc() != doc_id) return error.CorruptFile;
                const value = scorer.score();
                if (!std.math.isFinite(value)) return error.InvalidScore;
                hits[index].score = value;
            }
        }
    }

    fn collectPageControlled(self: *const IndexReader, arena: Allocator, input: Prepared, sorts: []const search_mod.SortSpec, top_k: usize, after: ?search_mod.PageCursor, control: ?*collection_mod.Control, transient: Allocator) !search_mod.SearchPage {
        // The same snapshot-local norm preparation serves relevance, cursor
        // validation and retained-hit scoring. Bind a request-local view here
        // so owned, borrowed and prepared-query entry points share the contract.
        var statistics = input.statistics.*;
        const similarity = statistics.similarity;
        if (statistics.corpus_fingerprint == null and similarity.provider == null and similarity.k1 == 1.2 and similarity.b == 0.75)
            statistics.norm_tables = self.default_norm_tables;
        var prepared = input;
        prepared.statistics = &statistics;
        if (control) |c| try c.check();
        if (sorts.len > 64) return error.QueryTooComplex;
        for (sorts) |spec| {
            spec.validate(&self.schema) catch |err| return switch (err) {
                error.UnknownField, error.NotNumericField, error.NotStringFastField, error.NotJsonField => error.InvalidQuery,
                else => err,
            };
        }
        if (control) |c| if (c.options.sort_plan) |plan| {
            try plan.validate(self.snapshot_hash, sorts);
            if (plan.segmentCount() != self.segments.len) return error.InvalidSortPlan;
        };
        if (top_k == 0 and after == null) return .{ .hits = &.{}, .next = null };
        // Request traits are resolved once after validation. Workers only borrow
        // this policy and all join before the request-local value goes away.
        const policy = collection_policy.CollectionPolicy.resolve(prepared, sorts, top_k, control);
        const include_cursor = if (control) |c| c.options.include_cursor else true;
        // An incoming cursor is always validated, even when the caller does
        // not request another one. Plain top-K has no cursor hash dependency.
        const query_hash = if (after != null or (include_cursor and top_k != 0))
            paging.queryWithCorpus(.{ .root = prepared.root, .similarity = prepared.identity_similarity }, prepared.statistics.corpus_fingerprint)
        else
            undefined;
        const context = SortContext{ .sorts = sorts };
        // Request-wide projected paths are immutable across the anchor and all
        // joined segment workers; row/selector scratch remains document-local.
        var source_storage: ?std.heap.ArenaAllocator = if (policy.keys == .projected) std.heap.ArenaAllocator.init(transient) else null;
        defer if (source_storage) |*storage| storage.deinit();
        var sources: []const ?*const value_source_plan.Prepared = &.{};
        // Validate persisted/user-provided continuation before scanning or returning K=0.
        if (after) |cursor| {
            if (!std.mem.eql(u8, &cursor.snapshot, &self.snapshot_hash)) return error.StaleCursor;
            if (!std.mem.eql(u8, &cursor.query, &query_hash) or cursor.sorts.len != sorts.len or cursor.values.len != sorts.len) return error.InvalidCursor;
            for (sorts, cursor.sorts) |want, got| if (!want.eql(got)) return error.InvalidCursor;
            if (cursor.last.segment_ord >= self.segments.len or !std.math.isFinite(cursor.last.score)) return error.InvalidCursor;
            const seg = &self.segments[cursor.last.segment_ord];
            if (cursor.last.doc_id >= seg.meta.num_docs or seg.isDeleted(cursor.last.doc_id)) return error.InvalidCursor;
            var anchor_storage = std.heap.ArenaAllocator.init(transient);
            defer anchor_storage.deinit();
            var anchor = (if (policy.root_mode != .scored) try self.queryLowering().compileNodeMode(anchor_storage.allocator(), seg, prepared.root, prepared.statistics, .retained_scored) else try self.queryLowering().compileNode(anchor_storage.allocator(), seg, prepared.root, prepared.statistics)) orelse return error.InvalidCursor;
            if (!try anchor.advance(cursor.last.doc_id) or anchor.doc() != cursor.last.doc_id or anchor.score() != cursor.last.score) return error.InvalidCursor;
            // Projected-path allocation/work must not mask a stale or invalid
            // cursor whose identity/live membership can be checked without it.
            if (source_storage) |*storage| sources = try value_source_plan.prepareSorts(storage.allocator(), &self.schema, sorts, json_source_mod.ExecutionBudget{});
            try field_collection.validateAnchorValues(seg, sorts, sources, cursor, transient);
        }
        if (top_k == 0) return .{ .hits = &.{}, .next = null };
        if (after == null) {
            if (source_storage) |*storage| sources = try value_source_plan.prepareSorts(storage.allocator(), &self.schema, sorts, json_source_mod.ExecutionBudget{});
        }
        var heap = SortedHeap.initContext(context, top_k, arena);
        defer heap.deinit(transient);
        for (0..self.segments.len) |ord| try self.collectPageSegment(prepared, sources, after, control, transient, &heap, ord, &policy);
        const offset = if (control) |c| c.options.offset else 0;
        try heap.finish(offset);
        var next: ?search_mod.PageCursor = null;
        if (heap.mode == .relevance) {
            // Global hits already belong to the result arena. Detach before
            // collector cleanup. remap also preserves the exact allocation-size
            // contract when this lower-level API receives a non-arena allocator.
            const retained = try heap.score.detachWindow(offset);
            const hits = retained[@min(offset, retained.len)..];
            if (include_cursor and hits.len != 0) next = .{
                .snapshot = self.snapshot_hash,
                .query = query_hash,
                .sorts = &.{},
                .values = &.{},
                .last = hits[hits.len - 1],
            };
            return .{ .hits = hits, .next = next };
        }
        const hits = try arena.alloc(search_mod.Hit, heap.count());
        var i = hits.len;
        while (i > 0) {
            i -= 1;
            const taken = heap.take().?;
            defer taken.deinit(transient);
            const entry = taken.entry;
            hits[i] = entry.hit;
            if (include_cursor and i + 1 == hits.len) {
                const owned = try arena.dupe(search_mod.SortValue, entry.values);
                for (owned) |*value| value.text = try arena.dupe(u8, value.text);
                const owned_sorts = try arena.alloc(search_mod.SortSpec, sorts.len);
                for (owned_sorts, sorts) |*dst, spec| dst.* = try spec.clone(arena);
                next = .{ .snapshot = self.snapshot_hash, .query = query_hash, .sorts = owned_sorts, .values = owned, .last = entry.hit };
            }
        }
        const returned = hits[@min(offset, hits.len)..];
        if (returned.len == 0) next = null;
        if (policy.root_mode != .scored) {
            try self.scoreRetainedHits(prepared, hits, transient);
            if (next != null) next.?.last = hits[hits.len - 1];
        }
        return .{ .hits = returned, .next = next };
    }

    // The collector owns candidate ordering and key lifetimes. Fixed-width
    // fields keep immediate heap thresholds, then order only the returned suffix.
    const result_collection = results_mod;
    const SortedHeap = result_collection.SortedHeap;
    const RelevanceBlockSink = result_collection.RelevanceBlockSink;
    const offerSorted = result_collection.offerSorted;

    const relevance_collection = relevance_mod;

    fn collectPageSegment(self: *const IndexReader, prepared: Prepared, sources: []const ?*const value_source_plan.Prepared, after: ?search_mod.PageCursor, control: ?*collection_mod.Control, transient: Allocator, heap: *SortedHeap, ord: usize, policy: *const collection_policy.CollectionPolicy) !void {
        if (heap.mode != .relevance) return self.collectPageSegmentImpl(prepared, sources, after, control, transient, heap, ord, policy);
        heap.beginSegment(@intCast(ord));
        errdefer heap.abortSegment();
        try self.collectPageSegmentImpl(prepared, sources, after, control, transient, heap, ord, policy);
        try heap.endSegment(transient);
    }
    fn collectPageSegmentImpl(self: *const IndexReader, prepared: Prepared, sources: []const ?*const value_source_plan.Prepared, after: ?search_mod.PageCursor, control: ?*collection_mod.Control, transient: Allocator, heap: *SortedHeap, ord: usize, policy: *const collection_policy.CollectionPolicy) !void {
        if (control) |c| try c.check();
        var segment_scratch = std.heap.ArenaAllocator.init(transient);
        defer segment_scratch.deinit();
        const seg = &self.segments[ord];
        var scorer = (switch (policy.root_mode) {
            .scored => try self.queryLowering().compileNode(segment_scratch.allocator(), seg, prepared.root, prepared.statistics),
            .field_membership => try self.queryLowering().compileNodeMode(segment_scratch.allocator(), seg, prepared.root, prepared.statistics, .field_membership),
            .membership => try self.queryLowering().compileNodeMode(segment_scratch.allocator(), seg, prepared.root, prepared.statistics, .membership),
        }) orelse return;
        if (heap.mode == .relevance) return relevance_collection.collect(&scorer, policy.fixed_score_hint, seg.meta.num_docs, after, control, transient, heap, ord);

        const collector = field_collection.Collector{ .heap = heap, .after = after, .control = control, .allocator = transient, .policy = policy, .sources = sources };
        return collector.collect(&self.schema, seg, &scorer, ord, segment_scratch.allocator());
    }

    /// One selected numeric value is a complete sort key. Resolve the column
    /// once, then avoid generic key arrays and per-document scratch arenas.
    const NumericSink = field_collection.NumericSink;

    fn searchSegment(
        self: *const IndexReader,
        arena: Allocator,
        seg: *SegmentReader,
        ord: u32,
        query: Prepared,
        collector: *search_mod.TopKCollector,
    ) !void {
        const root = (try self.queryLowering().compileNode(arena, seg, query.root, query.statistics)) orelse return;
        var sc = root;
        try collectSegmentScorer(&sc, ord, collector, {});
    }

    fn compilePreparedFiltered(self: *const IndexReader, arena: Allocator, seg: *SegmentReader, lexical: Prepared, filter: ?Prepared, comptime scored: bool) !?search_mod.Scorer {
        const lowering = self.queryLowering();
        const lexical_scorer = (try lowering.compileNodeMode(arena, seg, lexical.root, lexical.statistics, if (scored) .scored else .membership)) orelse return null;
        const filter_query = filter orelse return lexical_scorer;
        const filter_scorer = (try lowering.compileNodeMode(arena, seg, filter_query.root, filter_query.statistics, .membership)) orelse return null;
        // This is the same score-free required child previously produced by
        // boost(filter, 0). Keep the filter's approx_df for conjunction lead
        // selection while making the lexical scorer the sole score producer.
        if (filter_scorer.specialization() == .all_documents and (!scored or lexical.statistics.similarity.provider == null)) return lexical_scorer;
        const eligibility = try BoostScorer.create(arena, filter_scorer, 0);
        const combined = try ConjunctionScorer.createOwned(arena, try arena.dupe(search_mod.Scorer, &.{ lexical_scorer, eligibility }));
        return combined;
    }

    fn collectSegmentScorer(sc: *search_mod.Scorer, ord: u32, collector: *search_mod.TopKCollector, control: anytype) !void {
        // top-K 조기종료: 힙이 찬 뒤로는 현재 블록 상한이 임계값 미만이면 블록을 통째로
        // 건너뛴다 (Lucene BlockMax). 스킵 미지원 스코어러는 그냥 순회.
        if (sc.canSkip()) {
            // 힙이 찰 때까지는 순수 순회 (스킵 판정 오버헤드 없음),
            // 찬 후부터는 상한 기반 블록 스킵으로 전환한다.
            while (!collector.isFull()) {
                if (!try sc.next()) return;
                if (comptime @TypeOf(control) != void) try control.check();
                try collector.push(.{ .score = sc.score(), .segment_ord = ord, .doc_id = sc.doc() });
            }
            while (true) {
                if (!try sc.skipBelow(collector.minScore())) break;
                if (comptime @TypeOf(control) != void) try control.check();
                try collector.push(.{ .score = sc.score(), .segment_ord = ord, .doc_id = sc.doc() });
            }
            return;
        }
        while (try sc.next()) {
            if (comptime @TypeOf(control) != void) try control.check();
            try collector.push(.{ .score = sc.score(), .segment_ord = ord, .doc_id = sc.doc() });
        }
    }

    // -----------------------------------------------------------------------
    // 쿼리 컴파일: AST 노드 → 세그먼트별 Scorer 트리
    // -----------------------------------------------------------------------

    /// Prepared inputs already passed the public entry point's snapshot check.
    /// Raw inputs are prepared in the caller's existing lifetime and budget.
    const QueryInput = union(enum) {
        raw: search_mod.Query,
        prepared: Prepared,

        fn resolve(self: QueryInput, reader: *const IndexReader, arena: Allocator, demand: prepare_mod.StatisticsDemand) !Prepared {
            return switch (self) {
                .raw => |query| reader.queryPreparation().prepareQueryDemand(arena, query, demand),
                .prepared => |prepared| prepared,
            };
        }
    };

    inline fn flatAggregation(self: *const IndexReader) flat_aggregation_mod.Context {
        return .{ .schema = &self.schema, .segments = self.segments };
    }

    fn queryPreparation(self: *const IndexReader) prepare_mod.Context {
        return .{ .schema = &self.schema, .segments = self.segments };
    }

    fn vectorExecution(self: *const IndexReader) vector_execution.Context {
        return .{ .schema = &self.schema, .segments = self.segments, .io = self.io };
    }

    fn queryLowering(self: *const IndexReader) lowering_mod.Context {
        return .{ .schema = &self.schema, .segments = self.segments };
    }
    const termInfo = prepare_mod.termInfo;
};

// ---------------------------------------------------------------------------
// Scorer 구현체들 (D계층) — 삭제 문서는 Term/Phrase 스코어러에서 걸러진다.
// ---------------------------------------------------------------------------

const ConjunctionScorer = conjunction_mod.Scorer;

const RequiredOptionalScorer = composite.RequiredOptionalScorer;
const BoostScorer = composite.BoostScorer;
const ExclusionScorer = composite.ExclusionScorer;

const DisjunctionScorer = union_plan.DisjunctionScorer;
const MembershipDisjunctionScorer = union_plan.MembershipDisjunctionScorer;
const SpanScorer = lowering_mod.SpanScorer;

test "BM25 kernel unions match provider oracle with custom parameters and page ties" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "title", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const titles = [_][]const u8{ "alpha beta", "beta gamma", "alpha alpha", "gamma" };
    const bodies = [_][]const u8{ "beta beta gamma", "alpha beta gamma", "gamma alpha alpha beta", "beta" };
    for (0..320) |i| try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = titles[i % titles.len] },
        .{ .field_id = 1, .value = bodies[(i / 4) % bodies.len] },
    } });
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    _ = try writer.deleteQuery(.{ .root = .{ .term = .{ .field = 0, .term = "gamma" } } });
    try writer.commit();
    var reader = try IndexReader.open(a, io, path);
    defer reader.deinit();
    var count_storage = std.heap.ArenaAllocator.init(a);
    defer count_storage.deinit();
    try std.testing.expectEqual(@as(u64, 320), try pinned.count(count_storage.allocator(), .{ .root = .match_all }));
    try std.testing.expectEqual(@as(u64, 160), try reader.count(count_storage.allocator(), .{ .root = .match_all }));
    const alpha = search_mod.Node{ .term = .{ .term = "alpha" } };
    const beta = search_mod.Node{ .term = .{ .term = "beta" } };
    const gamma = search_mod.Node{ .term = .{ .term = "gamma" } };
    const flat = search_mod.Node{ .boolean = .{ .shoulds = &.{ alpha, beta } } };
    const nested = search_mod.Node{ .boolean = .{ .shoulds = &.{ flat, gamma } } };
    const conjunction = search_mod.Node{ .boolean = .{ .musts = &.{ alpha, beta } } };
    const optional = search_mod.Node{ .boolean = .{ .musts = &.{alpha}, .shoulds = &.{ beta, gamma } } };
    const excluded = search_mod.Node{ .boolean = .{ .musts = &.{alpha}, .shoulds = &.{beta}, .must_nots = &.{gamma} } };
    const union_excluded = search_mod.Node{ .boolean = .{ .shoulds = &.{ alpha, beta }, .must_nots = &.{gamma} } };
    const negative_optional = search_mod.Node{ .boolean = .{ .musts = &.{beta}, .must_nots = &.{optional} } };
    const constant_optional = search_mod.Node{ .constant_score = &optional };
    {
        var probe_storage = std.heap.ArenaAllocator.init(a);
        defer probe_storage.deinit();
        const probe = try reader.queryPreparation().prepareQuery(probe_storage.allocator(), .{ .root = negative_optional });
        const sc = (try reader.queryLowering().compileNode(probe_storage.allocator(), &reader.segments[0], probe.root, probe.statistics)).?;
        const exclude_node: *ExclusionScorer = sc.native(ExclusionScorer).?;
        // The optional subtree only affects score, so it is not constructed
        // inside a NOT membership demand, even though the outer query scores.
        try std.testing.expect(sc.specialization() == .exclusion);
        try std.testing.expect(exclude_node.nots[0].specialization() == .membership_union);
    }
    const explicit_alpha = search_mod.Node{ .boolean = .{ .shoulds = &.{
        .{ .term = .{ .field = 0, .term = "alpha" } }, .{ .term = .{ .field = 1, .term = "alpha" } },
    } } };
    const explicit_beta = search_mod.Node{ .boolean = .{ .shoulds = &.{
        .{ .term = .{ .field = 0, .term = "beta" } }, .{ .term = .{ .field = 1, .term = "beta" } },
    } } };
    const explicit_not = search_mod.Node{ .boolean = .{ .musts = &.{explicit_alpha}, .must_nots = &.{explicit_beta} } };
    const nested_and = search_mod.Node{ .boolean = .{ .musts = &.{ nested, optional } } };
    const Request = struct {
        fn run(allocator: Allocator, index: *IndexReader, root: search_mod.Node) !void {
            var result = try index.searchOwned(allocator, .{ .root = root }, &.{}, 10, null, .{});
            defer result.deinit();
        }
    };
    // The pinned pre-deletion snapshot has a completely full 64-bit window.
    // Exercise accounting at popCount == 64, not only sparse/deleted masks.
    const dense_optional = search_mod.Node{ .boolean = .{ .musts = &.{beta}, .shoulds = &.{alpha} } };
    {
        var full = try pinned.searchOwned(a, .{ .root = dense_optional }, &.{}, 100, null, .{});
        defer full.deinit();
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const oracle = try pinned.searchExhaustive(scratch.allocator(), .{ .root = dense_optional }, 100);
        try std.testing.expectEqualSlices(search_mod.Hit, oracle, full.page.hits);
        try std.testing.expectError(error.QueryTooComplex, pinned.searchOwned(a, .{ .root = dense_optional }, &.{}, 10, null, .{ .max_matches = 63 }));
    }
    try allocation_test_mod.checkAllFailures(a, Request.run, .{ &reader, optional });
    for ([_]usize{ 1, 128, 512 }) |limit|
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, .{ .root = optional }, &.{}, 10, null, .{ .max_work = limit }));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, reader.searchOwned(a, .{ .root = optional }, &.{}, 10, null, .{ .cancelled = &cancelled }));
    try Request.run(a, &reader, optional);
    const Oracle = struct {
        fn score(context: []const u8, input: similarity_mod.Inputs) f32 {
            const parameters = std.mem.bytesToValue([2]f32, context[0..8]);
            const similarity = similarity_mod.BM25{ .k1 = parameters[0], .b = parameters[1] };
            return input.idf * similarity.tf(input.frequency, input.length, input.average_length);
        }
    };
    const Route = struct {
        fn containsBuffered(sc: search_mod.Scorer) bool {
            if (sc.specialization() == .scored_term_union or sc.specialization() == .membership_union) return true;
            if (sc.specialization() == .conjunction) {
                const c: *ConjunctionScorer = sc.native(ConjunctionScorer).?;
                if (containsBuffered(c.lead)) return true;
                for (c.others) |child| if (containsBuffered(child)) return true;
            } else if (sc.specialization() == .required_optional) {
                const c: *RequiredOptionalScorer = sc.native(RequiredOptionalScorer).?;
                return containsBuffered(c.required) or containsBuffered(c.optional);
            } else if (sc.specialization() == .exclusion) {
                const c: *ExclusionScorer = sc.native(ExclusionScorer).?;
                if (containsBuffered(c.main)) return true;
                for (c.nots) |child| if (containsBuffered(child)) return true;
            } else if (sc.specialization() == .sum) {
                const c: *DisjunctionScorer = sc.native(DisjunctionScorer).?;
                for (c.scorers) |child| if (containsBuffered(child)) return true;
            } else if (sc.specialization() == .membership_sum) {
                const c: *MembershipDisjunctionScorer = sc.native(MembershipDisjunctionScorer).?;
                for (c.scorers) |child| if (containsBuffered(child)) return true;
            }
            // .term_union owns direct term pointers, not Scorer children;
            // none can contain a composable term union below this node.
            return false;
        }
    };
    for ([_][2]f32{ .{ 1.2, 0.75 }, .{ 0, 1 }, .{ 2, 0 }, .{ 2, 1 } }) |parameters| {
        for ([_]search_mod.Node{ alpha, flat, nested, conjunction, optional, excluded, union_excluded, negative_optional, constant_optional, explicit_not, nested_and }) |root| {
            const query = search_mod.Query{ .root = root, .similarity = .{ .k1 = parameters[0], .b = parameters[1] } };
            var oracle_query = query;
            oracle_query.similarity.provider = .{
                .name = "unoptimized-bm25-oracle",
                .context = std.mem.asBytes(&parameters),
                .score = Oracle.score,
            };
            var storage = std.heap.ArenaAllocator.init(a);
            defer storage.deinit();
            // A provider cannot enter the concrete term-union/kernel paths.
            // Its TF computation is the unchanged general BM25 implementation.
            const prepared = try reader.queryPreparation().prepareQuery(storage.allocator(), oracle_query);
            const oracle_scorer = (try reader.queryLowering().compileNode(storage.allocator(), &reader.segments[0], prepared.root, prepared.statistics)).?;
            try std.testing.expect(oracle_scorer.specialization() != .term_union);
            try std.testing.expect(oracle_scorer.specialization() != .flat_union);
            try std.testing.expect(!Route.containsBuffered(oracle_scorer));
            try std.testing.expect(oracle_scorer.windowFn == null);
            const expected = try reader.searchExhaustive(storage.allocator(), oracle_query, 320);
            // Reuse the independent provider oracle's complete live set to
            // check membership transport after the fixture's actual deletions.
            try std.testing.expectEqual(@as(u64, @intCast(expected.len)), try reader.count(storage.allocator(), query));
            if (root == .boolean and (root.boolean.musts.len != 0 or root.boolean.must_nots.len != 0)) {
                const optimized = try reader.queryPreparation().prepareQuery(storage.allocator(), query);
                if (try reader.queryLowering().compileNode(storage.allocator(), &reader.segments[0], optimized.root, optimized.statistics)) |compiled| {
                    var fast = compiled;
                    // The optimized path now lives in child operators, rather
                    // than requiring the old terminal-only Boolean collector.
                    try std.testing.expect(Route.containsBuffered(fast));
                    if (fast.windowFn) |read_window| if (try fast.next()) {
                        const current = fast.doc();
                        const view = (try read_window(fast.ctx)).?;
                        try std.testing.expectEqual(current, fast.doc());
                        var saved: [64]f32 = undefined;
                        @memcpy(saved[0..view.scores.len], view.scores);
                        var bits = view.bits;
                        while (bits != 0) {
                            const bit = @ctz(bits);
                            const id = view.first + @as(u32, bit);
                            try std.testing.expect(try fast.advance(id));
                            try std.testing.expectEqual(id, fast.doc());
                            try std.testing.expectEqual(@as(u32, @bitCast(saved[bit])), @as(u32, @bitCast(fast.score())));
                            const suffix = (try read_window(fast.ctx)).?;
                            try std.testing.expectEqual(id, fast.doc());
                            try std.testing.expectEqual(@as(u32, id), suffix.first + @as(u32, @ctz(suffix.bits)));
                            bits &= bits - 1;
                        }
                        // Crossing the borrowed interval must join the ordinary
                        // scalar cursor again, with no skipped/duplicated hit.
                        if (try fast.advance(view.end_doc + 1)) {
                            var found = false;
                            for (expected) |hit| if (hit.doc_id == fast.doc()) {
                                try std.testing.expectEqual(@as(u32, @bitCast(hit.score)), @as(u32, @bitCast(fast.score())));
                                found = true;
                                break;
                            };
                            try std.testing.expect(found);
                        }
                    };
                }
            }
            for ([_]usize{ 1, 10, 100 }) |k| {
                var cursor: ?search_mod.PageCursor = null;
                var consumed: usize = 0;
                for (0..2) |_| {
                    var result = try reader.searchOwned(a, query, &.{}, k, cursor, .{});
                    defer result.deinit();
                    const want = expected[consumed..@min(consumed + k, expected.len)];
                    try std.testing.expectEqual(want.len, result.page.hits.len);
                    for (want, result.page.hits) |reference, hit| {
                        try std.testing.expectEqual(reference.segment_ord, hit.segment_ord);
                        try std.testing.expectEqual(reference.doc_id, hit.doc_id);
                        try std.testing.expectEqual(@as(u32, @bitCast(reference.score)), @as(u32, @bitCast(hit.score)));
                    }
                    consumed += want.len;
                    // Copy scalar cursor state; empty sort/value slices need
                    // no reference to the result storage that is about to close.
                    cursor = result.page.next;
                    if (cursor) |*anchor| {
                        anchor.sorts = &.{};
                        anchor.values = &.{};
                    }
                }
            }
        }
    }
    // Complete collection reaches the direct term union's borrowed posting
    // batches. Compare both the undeleted snapshot and deletion fallback with
    // the independent provider, retaining repeated clauses and their order.
    for ([_]*IndexReader{ &pinned, &reader }) |snapshot| {
        for ([_]usize{ 2, 5, 9 }) |arity| {
            var clauses: [9]search_mod.Node = undefined;
            for (clauses[0..arity], 0..) |*clause, i| clause.* = .{ .term = .{ .field = 1, .term = ([_][]const u8{ "alpha", "beta", "gamma" })[i % 3] } };
            for ([_][2]f32{ .{ 1.2, 0.75 }, .{ 0, 1 }, .{ 2, 0 }, .{ 2, 1 } }) |parameters| {
                const query = search_mod.Query{ .root = .{ .boolean = .{ .shoulds = clauses[0..arity] } }, .similarity = .{ .k1 = parameters[0], .b = parameters[1] } };
                var oracle_query = query;
                oracle_query.similarity.provider = .{ .name = "unoptimized-bm25-oracle", .context = std.mem.asBytes(&parameters), .score = Oracle.score };
                var storage = std.heap.ArenaAllocator.init(a);
                defer storage.deinit();
                const expected = try snapshot.searchExhaustive(storage.allocator(), oracle_query, 320);
                var result = try snapshot.searchOwned(a, query, &.{}, 100, null, .{ .exact_count = true });
                defer result.deinit();
                try std.testing.expectEqual(@as(?u64, @intCast(expected.len)), result.total_hits);
                try std.testing.expectEqualSlices(search_mod.Hit, expected[0..@min(100, expected.len)], result.page.hits);
            }
        }
    }
}

test "sparse optional field unions retain exact scores through composable collection" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "title", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for (0..320) |i| {
        const text = if (i % 71 == 0 or i == 319) "alpha beta" else "alpha";
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = text }, .{ .field_id = 1, .value = text } } });
    }
    try writer.commit();
    var reader = try IndexReader.open(a, io, path);
    defer reader.deinit();
    try std.testing.expectEqual(@as(usize, 1), reader.segments.len);
    const required_terms = [_]search_mod.Node{ .{ .term = .{ .field = 0, .term = "alpha" } }, .{ .term = .{ .field = 1, .term = "alpha" } } };
    const optional_terms = [_]search_mod.Node{ .{ .term = .{ .field = 0, .term = "beta" } }, .{ .term = .{ .field = 1, .term = "beta" } } };
    const required: search_mod.Node = .{ .boolean = .{ .shoulds = &required_terms, .minimum_should_match = 1 } };
    const optional: search_mod.Node = .{ .boolean = .{ .shoulds = &optional_terms, .minimum_should_match = 1 } };
    const query: search_mod.Query = .{ .root = .{ .boolean = .{ .musts = &.{required}, .shoulds = &.{optional}, .minimum_should_match = 0 } } };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const expected = try reader.searchExhaustive(arena.allocator(), query, 320);
    // Flat SHOULD siblings and an explicit nested OR have the same parent
    // demand. Both must retain the composable child union implementation.
    const flat_query: search_mod.Query = .{ .root = .{ .boolean = .{ .musts = &.{required_terms[0]}, .shoulds = &required_terms } } };
    const nested_query: search_mod.Query = .{ .root = .{ .boolean = .{ .musts = &.{required_terms[0]}, .shoulds = &.{required} } } };
    const flat_prepared = try reader.queryPreparation().prepareQuery(arena.allocator(), flat_query);
    const flat_scorer = (try reader.queryLowering().compileNode(arena.allocator(), &reader.segments[0], flat_prepared.root, flat_prepared.statistics)).?;
    try std.testing.expect(flat_scorer.specialization() == .required_optional);
    const flat_parent: *RequiredOptionalScorer = flat_scorer.native(RequiredOptionalScorer).?;
    try std.testing.expect(flat_parent.optional.specialization() == .scored_term_union);
    const flat_hits = try reader.searchExhaustive(arena.allocator(), flat_query, 320);
    const nested_hits = try reader.searchExhaustive(arena.allocator(), nested_query, 320);
    try std.testing.expectEqualDeep(flat_hits, nested_hits);
    try std.testing.expect(flat_scorer.streamFn != null);
    const sparse_flat: search_mod.Query = .{ .root = .{ .boolean = .{ .musts = &.{required_terms[0]}, .shoulds = &optional_terms } } };
    const excluded_flat: search_mod.Query = .{ .root = .{ .boolean = .{ .musts = &.{required_terms[0]}, .shoulds = &optional_terms, .must_nots = &.{optional_terms[0]} } } };
    for ([_]search_mod.Query{ flat_query, nested_query, sparse_flat, excluded_flat }) |variant| {
        const oracle = try reader.searchExhaustive(arena.allocator(), variant, 320);
        for ([_]usize{ 1, 10, 100 }) |limit| {
            const actual = try reader.search(arena.allocator(), variant, limit);
            try std.testing.expectEqualDeep(oracle[0..@min(limit, oracle.len)], actual);
        }
    }

    // Test the actual compiler boundary: the optional side is a generic union
    // of field unions, not a direct-term union or a hand-built helper.
    for ([_]usize{ 2, 3, 7 }) |arity| {
        const alternatives = try arena.allocator().alloc(search_mod.Node, arity);
        for (alternatives, 0..) |*node, i| node.* = if (i % 2 == 0) optional else required;
        const composed: search_mod.Query = .{ .root = .{ .boolean = .{ .musts = &.{required}, .shoulds = alternatives } } };
        const plan = try reader.queryPreparation().prepareQuery(arena.allocator(), composed);
        const compiled = (try reader.queryLowering().compileNode(arena.allocator(), &reader.segments[0], plan.root, plan.statistics)).?;
        try std.testing.expect(compiled.specialization() == .required_optional);
        const parent: *RequiredOptionalScorer = compiled.native(RequiredOptionalScorer).?;
        try std.testing.expect(parent.optional.specialization() == .sum);
        try std.testing.expect(parent.optional.windowFn != null);
        try std.testing.expect(parent.optional.competitiveFn == null);
        const state: *DisjunctionScorer = parent.optional.native(DisjunctionScorer).?;
        try std.testing.expect(state.buffer == null);
        const oracle = try reader.searchExhaustive(arena.allocator(), composed, 320);
        for ([_]usize{ 1, 10, 100, 320 }) |limit| {
            const actual = try reader.search(arena.allocator(), composed, limit);
            try std.testing.expectEqualDeep(oracle[0..@min(limit, oracle.len)], actual);
        }
        // Membership lowering keeps bulk transport without exposing a new
        // borrowed window or retaining unused score-competition storage.
        for ([_]u32{ 0, 1, @intCast(arity) }) |minimum| {
            const members: search_mod.Query = .{ .root = .{ .boolean = .{ .shoulds = alternatives, .minimum_should_match = minimum } } };
            const membership = try reader.queryPreparation().prepareQueryDemand(arena.allocator(), members, .membership);
            var cursor = (try reader.queryLowering().compileNodeMode(arena.allocator(), &reader.segments[0], membership.root, membership.statistics, .membership)).?;
            try std.testing.expectEqual(.membership_sum, cursor.specialization());
            try std.testing.expect(cursor.competitiveFn == null and cursor.streamFn != null and cursor.block_stream);
            try std.testing.expect(cursor.windowFn == null);
            const union_state: *MembershipDisjunctionScorer = cursor.native(MembershipDisjunctionScorer).?;
            try std.testing.expect(union_state.buffer == null);
            try std.testing.expectEqual(@as(usize, 0), union_state.pivot_order.len);
            try std.testing.expectEqual(@as(usize, 0), union_state.pivot_bounds.len);
            const Counter = struct {
                seen: [320]bool = @splat(false),
                bulk: bool = false,
                fn consume(context: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.bulk = self.bulk or @popCount(block.live) > 1;
                    var live = block.live;
                    while (live != 0) {
                        const slot = @ctz(live);
                        const doc = block.docs[slot];
                        try std.testing.expect(doc < self.seen.len);
                        try std.testing.expect(!self.seen[doc]);
                        self.seen[doc] = true;
                        try std.testing.expectEqual(@as(f32, 0), try block.score(slot));
                        live &= live - 1;
                    }
                    return .{};
                }
            };
            var counter = Counter{};
            var consumer = stream_mod.Consumer{ .complete = true, .context = &counter, .consume_fn = Counter.consume };
            try cursor.stream(&consumer);
            // The fixture has alpha everywhere and beta only at these rows.
            // MSM=arity requires beta; MSM<=1 includes every alpha document.
            for (counter.seen, 0..) |actual, doc| try std.testing.expectEqual(minimum <= 1 or doc % 71 == 0 or doc == 319, actual);
            try std.testing.expect(counter.bulk);
            try std.testing.expect(union_state.buffer == null);

            // The same generic union has a borrowed-window role for numeric
            // collection. Its workspace is lazy and owned by segment scratch;
            // score pivots/terminal streams must not bypass a partially read window.
            var field = (try reader.queryLowering().compileNodeMode(arena.allocator(), &reader.segments[0], membership.root, membership.statistics, .field_membership)).?;
            try std.testing.expectEqual(.membership_sum, field.specialization());
            try std.testing.expect(field.windowFn != null and field.competitiveFn == null and field.streamFn == null and !field.block_stream and !field.range_stream);
            const field_state: *MembershipDisjunctionScorer = field.native(MembershipDisjunctionScorer).?;
            try std.testing.expectEqual(@sizeOf(DisjunctionScorer), @sizeOf(MembershipDisjunctionScorer));
            try std.testing.expect(field_state.buffer == null);
            try std.testing.expectEqual(@as(usize, 0), field_state.pivot_order.len);
            try std.testing.expectEqual(@as(usize, 0), field_state.pivot_bounds.len);
            var wanted: usize = 0;
            var alive = try field.next();
            while (alive) {
                while (wanted < 320 and !(minimum <= 1 or wanted % 71 == 0 or wanted == 319)) wanted += 1;
                try std.testing.expectEqual(@as(u32, @intCast(wanted)), field.doc());
                const window = (try field.windowFn.?(field.ctx)).?;
                try std.testing.expectEqual(@as(u32, @intCast(wanted)), field.doc());
                const buffer = field_state.buffer.?;
                try std.testing.expectEqual(if (minimum <= 1) @as(u32, 1) else @as(u32, @intCast(arity)), field_state.cur_matches);
                try std.testing.expectEqual(@as(usize, 544), @sizeOf(@TypeOf(buffer.*)));
                try std.testing.expect(@TypeOf(buffer.accumulators) == void and @TypeOf(buffer.values) == void and @TypeOf(buffer.bounds) == void);
                try std.testing.expectEqual(@as(usize, window.end_doc - window.first + 1), window.scores.len);
                for (window.scores) |value| try std.testing.expectEqual(@as(f32, 0), value);
                try std.testing.expectEqual(@as(f32, 0), window.upper);
                const bound = (try field.bound()).?;
                try std.testing.expectEqual(window.end_doc, bound.end_doc);
                try std.testing.expectEqual(@as(f32, 0), bound.score);
                var bits: u64 = 0;
                for (wanted..@min(@as(usize, window.end_doc) + 1, 320)) |doc| {
                    if (minimum <= 1 or doc % 71 == 0 or doc == 319) bits |= @as(u64, 1) << @as(u6, @intCast(doc - window.first));
                }
                try std.testing.expectEqual(bits, window.bits);
                try std.testing.expectEqual(window.bits, (try field.windowFn.?(field.ctx)).?.bits);
                try std.testing.expect(field_state.buffer.? == buffer);
                try std.testing.expect(try field.advance(field.doc()));
                try std.testing.expectEqual(@as(f32, 0), field.score());
                wanted += 1;
                alive = if (wanted % 2 == 0) try field.advance(@intCast(wanted)) else try field.skipBelow(-std.math.inf(f32));
            }
            while (wanted < 320 and !(minimum <= 1 or wanted % 71 == 0 or wanted == 319)) wanted += 1;
            try std.testing.expectEqual(@as(usize, 320), wanted);

            // Field policy also reaches negative children. Sparse membership
            // probes must preserve exclusions after their own window read-ahead.
            const negative_query: search_mod.Query = .{ .root = .{ .boolean = .{ .musts = &.{required}, .must_nots = &.{members.root} } } };
            const negative_plan = try reader.queryPreparation().prepareQueryDemand(arena.allocator(), negative_query, .membership);
            var negative = (try reader.queryLowering().compileNodeMode(arena.allocator(), &reader.segments[0], negative_plan.root, negative_plan.statistics, .field_membership)).?;
            var excluded_seen: [320]bool = @splat(false);
            while (try negative.next()) {
                try std.testing.expect(!excluded_seen[negative.doc()]);
                excluded_seen[negative.doc()] = true;
            }
            for (excluded_seen, 0..) |seen, doc| try std.testing.expectEqual(minimum > 1 and doc % 71 != 0 and doc != 319, seen);
        }
    }

    const prepared = try reader.queryPreparation().prepareQuery(arena.allocator(), query);
    const scorer = (try reader.queryLowering().compileNode(arena.allocator(), &reader.segments[0], prepared.root, prepared.statistics)).?;
    var heap = IndexReader.SortedHeap.initContext(.{ .sorts = &.{} }, 320, a);
    defer heap.deinit(a);
    // Dense field unions lower to a composable child. Exercise that actual
    // production route, rather than forcing an inapplicable terminal kernel.
    try std.testing.expect(scorer.specialization() == .required_optional);
    const combined: *RequiredOptionalScorer = scorer.native(RequiredOptionalScorer).?;
    try std.testing.expect(combined.required.specialization() == .scored_term_union);
    const policy = collection_policy.CollectionPolicy.resolve(prepared, heap.context.sorts, heap.limit, null);
    try std.testing.expectEqual(.scored, policy.root_mode);
    try reader.collectPageSegment(prepared, &.{}, null, null, a, &heap, 0, &policy);
    try heap.finish(0);
    try std.testing.expectEqual(expected.len, heap.count());
    var remaining = expected.len;
    while (heap.take()) |taken| {
        const entry = taken.entry;
        remaining -= 1;
        try std.testing.expectEqualDeep(expected[remaining], entry.hit);
    }
}

test "decoded field cursor preserves final hits cursor replay parallel and failure cleanup" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "number", .type = .u64 });
    _ = try schema.addField(.{ .name = "label", .type = .string, .fast = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for (0..320) |i| {
        var bytes: [24]u8 = undefined;
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = if (i % 3 == 0) "alpha alpha" else "alpha beta gamma" },
            .{ .field_id = 1, .value = try std.fmt.bufPrint(&bytes, "{d}", .{i}) },
            .{ .field_id = 2, .value = if (i % 3 == 0) "z" else "a" },
        } });
        if (i == 159) try writer.commit();
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const query = search_mod.Query{ .root = .{ .term = .{ .term = "alpha", .field = 0 } } };
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const oracle = try reader.searchExhaustive(memory.allocator(), query, 320);
    for ([_]bool{ false, true }) |score_descending| for ([_]bool{ false, true }) |descending| {
        const expected = try memory.allocator().dupe(search_mod.Hit, oracle);
        std.sort.insertion(search_mod.Hit, expected, [2]bool{ score_descending, descending }, struct {
            fn less(order: [2]bool, left: search_mod.Hit, right: search_mod.Hit) bool {
                if (left.score != right.score) return if (order[0]) left.score > right.score else left.score < right.score;
                const left_id = left.segment_ord * 160 + left.doc_id;
                const right_id = right.segment_ord * 160 + right.doc_id;
                return if (order[1]) left_id > right_id else left_id < right_id;
            }
        }.less);
        const compound = [_]search_mod.SortSpec{ .{ .kind = .score, .desc = score_descending }, .{ .field = 1, .desc = descending }, .{ .kind = .score } };
        for ([_]usize{ 1, 10, 100, 400 }) |k| {
            var result = try reader.searchOwned(a, query, &compound, k, null, .{ .exact_count = true });
            defer result.deinit();
            try std.testing.expectEqualDeep(expected[0..@min(k, expected.len)], result.page.hits);
            try std.testing.expectEqual(@as(?u64, 320), result.total_hits);
            var next = try reader.searchOwned(a, query, &compound, k, result.page.next, .{});
            defer next.deinit();
            try std.testing.expectEqualDeep(expected[@min(k, expected.len)..@min(k * 2, expected.len)], next.page.hits);
        }
    };
    const membership = try reader.queryPreparation().prepareQueryDemand(memory.allocator(), query, .membership);
    try std.testing.expectEqual(@as(usize, 0), membership.statistics.terms.entries.count());
    const constant = search_mod.Query{ .root = .{ .constant_score = &query.root } };
    const constant_collection = try reader.queryPreparation().prepareQueryDemand(memory.allocator(), constant, .collection);
    try std.testing.expectEqual(@as(usize, 0), constant_collection.statistics.terms.count());
    const constant_full = try reader.queryPreparation().prepareQuery(memory.allocator(), constant);
    try std.testing.expectEqual(@as(usize, 1), constant_full.statistics.terms.count());
    const expanded = search_mod.Query{ .root = .{ .multi_term = .{ .field = 0, .kind = .prefix, .text = "a" } } };
    const expanded_collection = try reader.queryPreparation().prepareQueryDemand(memory.allocator(), expanded, .collection);
    try std.testing.expectEqual(@as(usize, 0), expanded_collection.statistics.terms.count());
    const beta = search_mod.Node{ .term = .{ .field = 0, .term = "beta" } };
    const missing = search_mod.Node{ .term = .{ .field = 0, .term = "absent" } };
    const nested_or = search_mod.Query{ .root = .{ .boolean = .{ .shoulds = &.{
        query.root, .{ .boolean = .{ .shoulds = &.{ query.root, beta } } },
    } } } };
    const nested_oracle = try reader.searchExhaustive(memory.allocator(), nested_or, 320);
    const nested_membership = try reader.queryPreparation().prepareQueryDemand(memory.allocator(), nested_or, .membership);
    for (reader.segments) |*segment| {
        const sc = (try reader.queryLowering().compileNodeMode(memory.allocator(), segment, nested_membership.root, nested_membership.statistics, .membership)).?;
        try std.testing.expectEqual(.membership_sum, sc.specialization());
        try std.testing.expect(sc.streamFn != null and sc.block_stream and sc.competitiveFn == null and sc.windowFn == null);
    }
    const nested_constant = search_mod.Node{ .constant_score = &beta };
    const mixed_demand = search_mod.Query{ .root = .{ .boolean = .{
        .musts = &.{query.root},
        .shoulds = &.{nested_constant},
        .must_nots = &.{missing},
    } } };
    const mixed_collection = try reader.queryPreparation().prepareQueryDemand(memory.allocator(), mixed_demand, .collection);
    const mixed_full = try reader.queryPreparation().prepareQuery(memory.allocator(), mixed_demand);
    try std.testing.expectEqual(@as(usize, 1), mixed_collection.statistics.terms.count());
    try std.testing.expectEqual(@as(usize, 3), mixed_full.statistics.terms.count());
    // The preparation result covers found and absent terms in every segment.
    for (reader.segments, 0..) |*segment, ordinal| {
        for ([_][]const u8{ "alpha", "beta", "absent" }) |text| {
            const saved = mixed_full.statistics.terms.sourceView(.{ .field = 0, .term = text }).?;
            const raw = try IndexReader.termInfo(segment, 0, text);
            const reused = try reader.queryLowering().preparedTermInfo(segment, mixed_full.statistics, 0, text);
            try std.testing.expectEqualDeep(raw, reused);
            try std.testing.expectEqual(raw != null, saved.find(ordinal) != null);
        }
    }
    try std.testing.expect(membership.statistics.terms.sourceView(.{ .field = 0, .term = "alpha" }) == null);
    const mixed_expected = try reader.searchExhaustive(memory.allocator(), mixed_demand, 20);
    var mixed_actual = try reader.searchOwned(a, mixed_demand, &.{}, 20, null, .{});
    defer mixed_actual.deinit();
    try std.testing.expectEqualSlices(search_mod.Hit, mixed_expected, mixed_actual.page.hits);
    const constants = search_mod.Query{ .root = .{ .boolean = .{ .shoulds = &.{ constant.root, nested_constant } } } };
    const constants_collection = try reader.queryPreparation().prepareQueryDemand(memory.allocator(), constants, .collection);
    try std.testing.expectEqual(@as(usize, 0), constants_collection.statistics.terms.count());
    try std.testing.expect(expanded_collection.root == .constant_terms);
    const locations = expanded_collection.root.constant_terms.terms[0];
    try std.testing.expectEqualStrings("alpha", locations.term);
    try std.testing.expectEqual(@as(u64, 320), locations.doc_freq);
    for (reader.segments, 0..) |*segment, ordinal| {
        const location = locations.source(ordinal).?;
        try std.testing.expectEqual((try segment.term_dict.lookup(0, "alpha")).?, location.offset);
        try std.testing.expectEqual(try posting_codec.postingsDocFreqSource(segment.idx_reader.byteSource(), location.offset), location.doc_freq);
        try std.testing.expectEqual(location.offset, (try IndexReader.termInfo(segment, 0, "alpha")).?.postings_offset);
    }
    var counted = try reader.searchOwned(a, query, &.{}, 0, null, .{ .exact_count = true });
    defer counted.deinit();
    try std.testing.expectEqual(@as(?u64, 320), counted.total_hits);
    // Fixed-score hints and field-pruning proof differ for phrase/provider
    // roots. Exercise their real lowering, retained output and cursor paths.
    const Provider = struct {
        var calls = std.atomic.Value(usize).init(0);
        fn score(_: []const u8, _: similarity_mod.Inputs) f32 {
            _ = calls.fetchAdd(1, .monotonic);
            return 2;
        }
    };
    var counted_provider = query;
    counted_provider.similarity.provider = .{ .name = "collection-policy-calls", .score = Provider.score };
    const descending_numeric = [_]search_mod.SortSpec{.{ .field = 1, .desc = true }};
    const phrase: search_mod.Node = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } };
    const fixed_phrase = search_mod.Query{ .root = .{ .constant_score = &phrase } };
    var phrase_docs: [320]u32 = undefined;
    var phrase_count: usize = 0;
    for (0..320) |i| {
        const doc: u32 = @intCast(319 - i);
        if (doc % 3 == 0) continue;
        phrase_docs[phrase_count] = doc;
        phrase_count += 1;
    }
    {
        Provider.calls.store(0, .monotonic);
        var provided = try reader.searchOwned(a, counted_provider, &descending_numeric, 7, null, .{ .exact_count = true, .offset = 2 });
        defer provided.deinit();
        try std.testing.expectEqual(@as(usize, 320), Provider.calls.load(.monotonic));
        try std.testing.expectEqual(@as(?u64, 320), provided.total_hits);
        for (provided.page.hits, 0..) |hit, i| {
            try std.testing.expectEqual(@as(u32, @intCast(317 - i)), hit.segment_ord * 160 + hit.doc_id);
            try std.testing.expectEqual(@as(f32, 2), hit.score);
        }
        Provider.calls.store(0, .monotonic);
        var zero = try reader.searchOwned(a, counted_provider, &descending_numeric, 0, provided.page.next, .{ .exact_count = true });
        defer zero.deinit();
        try std.testing.expectEqual(@as(usize, 1), Provider.calls.load(.monotonic));
        try std.testing.expectEqual(@as(?u64, 320), zero.total_hits);
        var fixed_provider = counted_provider;
        fixed_provider.root = constant.root;
        Provider.calls.store(0, .monotonic);
        var fixed = try reader.searchOwned(a, fixed_provider, &descending_numeric, 7, null, .{ .exact_count = true });
        defer fixed.deinit();
        try std.testing.expectEqual(@as(usize, 0), Provider.calls.load(.monotonic));
        try std.testing.expectEqual(@as(?u64, 320), fixed.total_hits);
        for (fixed.page.hits) |hit| try std.testing.expectEqual(@as(f32, 1), hit.score);
        var first = try reader.searchOwned(a, fixed_phrase, &descending_numeric, 7, null, .{ .exact_count = true, .offset = 2 });
        defer first.deinit();
        try std.testing.expectEqual(@as(?u64, @intCast(phrase_count)), first.total_hits);
        for (first.page.hits, phrase_docs[2..9]) |hit, doc| {
            try std.testing.expectEqual(doc, hit.segment_ord * 160 + hit.doc_id);
            try std.testing.expectEqual(@as(f32, 1), hit.score);
        }
        var next = try reader.searchOwned(a, fixed_phrase, &descending_numeric, 5, first.page.next, .{ .exact_count = true, .offset = 1 });
        defer next.deinit();
        try std.testing.expectEqual(@as(?u64, @intCast(phrase_count)), next.total_hits);
        for (next.page.hits, phrase_docs[10..15]) |hit, doc| {
            try std.testing.expectEqual(doc, hit.segment_ord * 160 + hit.doc_id);
            try std.testing.expectEqual(@as(f32, 1), hit.score);
        }
    }
    // Independent label order and numeric tie-break across full and partial
    // posting blocks. The first page streams; cursor replay uses scalar keys.
    for ([_]bool{ false, true }) |descending| {
        const expected = try memory.allocator().dupe(search_mod.Hit, oracle);
        std.sort.insertion(search_mod.Hit, expected, descending, struct {
            fn less(desc: bool, left: search_mod.Hit, right: search_mod.Hit) bool {
                const l = left.segment_ord * 160 + left.doc_id;
                const r = right.segment_ord * 160 + right.doc_id;
                const lz = l % 3 == 0;
                const rz = r % 3 == 0;
                if (lz != rz) return if (desc) lz else rz;
                return l > r;
            }
        }.less);
        const sorts = [_]search_mod.SortSpec{ .{ .kind = .string, .field = 2, .desc = descending }, .{ .field = 1, .desc = true } };
        // The nested OR has the same membership and independent label order,
        // but different scores. Exercise deferred membership's bulk transport
        // through the real string collector, then verify retained scores too.
        var nested_result = try reader.searchOwned(a, nested_or, &sorts, 17, null, .{ .exact_count = true });
        defer nested_result.deinit();
        try std.testing.expectEqual(@as(usize, 17), nested_result.page.hits.len);
        try std.testing.expectEqual(@as(?u64, 320), nested_result.total_hits);
        for (nested_result.page.hits, expected[0..17]) |actual, wanted| {
            try std.testing.expectEqual(wanted.segment_ord, actual.segment_ord);
            try std.testing.expectEqual(wanted.doc_id, actual.doc_id);
            var found = false;
            for (nested_oracle) |hit| if (hit.segment_ord == actual.segment_ord and hit.doc_id == actual.doc_id) {
                try std.testing.expectEqual(hit.score, actual.score);
                found = true;
                break;
            };
            try std.testing.expect(found);
        }
        for ([_]usize{ 1, 10, 100, 400 }) |k| {
            var result = try reader.searchOwned(a, query, &sorts, k, null, .{ .exact_count = true });
            defer result.deinit();
            try std.testing.expectEqualDeep(expected[0..@min(k, expected.len)], result.page.hits);
            try std.testing.expectEqual(@as(?u64, 320), result.total_hits);
            var next = try reader.searchOwned(a, query, &sorts, k, result.page.next, .{});
            defer next.deinit();
            try std.testing.expectEqualDeep(expected[@min(k, expected.len)..@min(k * 2, expected.len)], next.page.hits);
            var bounded_strings = try reader.searchOwned(a, query, &sorts, k, null, .{ .exact_count = true, .max_work = result.work });
            defer bounded_strings.deinit();
            try std.testing.expectEqualDeep(result.page.hits, bounded_strings.page.hits);
            try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &sorts, k, null, .{ .exact_count = true, .max_work = result.work - 1 }));
        }
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &sorts, 1, null, .{ .max_matches = 319 }));
    }
    for ([_]search_mod.Query{ query, nested_or }, 0..) |numeric_query, query_index| for ([_]bool{ false, true }) |descending| for ([_]bool{ false, true }) |exact| {
        const sorts = [_]search_mod.SortSpec{.{ .field = 1, .desc = descending }};
        var first = try reader.searchOwned(a, numeric_query, &sorts, 7, null, .{ .exact_count = exact });
        defer first.deinit();
        var second = try reader.searchOwned(a, numeric_query, &sorts, 7, first.page.next, .{ .exact_count = exact });
        defer second.deinit();
        const borrowed_page = try reader.searchPage(memory.allocator(), numeric_query, &sorts, 7, null);
        try std.testing.expectEqualDeep(first.page.hits, borrowed_page.hits);
        var zero_page = try reader.searchOwned(a, numeric_query, &sorts, 0, first.page.next, .{ .exact_count = true });
        defer zero_page.deinit();
        try std.testing.expectEqual(@as(usize, 0), zero_page.page.hits.len);
        try std.testing.expectEqual(@as(?u64, 320), zero_page.total_hits);
        var invalid_anchor = first.page.next.?;
        invalid_anchor.last.score += 1;
        try std.testing.expectError(error.InvalidCursor, reader.searchOwned(a, numeric_query, &sorts, 0, invalid_anchor, .{ .exact_count = true }));
        if (exact) {
            try std.testing.expectEqual(@as(?u64, 320), first.total_hits);
            try std.testing.expectEqual(@as(?u64, 320), second.total_hits);
        }
        for ([_][]const search_mod.Hit{ first.page.hits, second.page.hits }, 0..) |page, p| {
            try std.testing.expectEqual(@as(usize, 7), page.len);
            for (page, 0..) |hit, i| {
                const wanted: u64 = if (descending) 319 - (p * 7 + i) else p * 7 + i;
                try std.testing.expectEqual(@as(?u64, wanted), try reader.segments[hit.segment_ord].numericSortValue(1, hit.doc_id, .min));
                var found = false;
                for (if (query_index == 0) oracle else nested_oracle) |expected| if (expected.segment_ord == hit.segment_ord and expected.doc_id == hit.doc_id) {
                    try std.testing.expectEqual(expected.score, hit.score);
                    found = true;
                    break;
                };
                try std.testing.expect(found);
            }
        }
    };
    // A dense/sparse complete window counts only actual live bits, including
    // matches before a cursor. Filling K must not pre-reserve the entire window.
    for ([_]search_mod.Query{ query, .{ .root = beta }, nested_or }) |bounded_query| {
        const total: usize = @intCast(try reader.count(memory.allocator(), bounded_query));
        var bounded = try reader.searchOwned(a, bounded_query, &.{.{ .field = 1, .desc = true }}, 7, null, .{ .exact_count = true, .max_matches = total });
        defer bounded.deinit();
        try std.testing.expectEqual(@as(?u64, total), bounded.total_hits);
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, bounded_query, &.{.{ .field = 1, .desc = true }}, 7, null, .{ .exact_count = true, .max_matches = total - 1 }));
    }
    {
        // Test the initial-window boundary itself. A whole top-K request may
        // need more than K visits when a column block's bound is inconclusive.
        const specs = [_]search_mod.SortSpec{.{ .field = 1 }};
        var heap = IndexReader.SortedHeap.initContext(.{ .sorts = &specs }, 7, a);
        defer heap.deinit(a);
        var column = try reader.segments[0].numericCursor(1);
        var control = collection_mod.Control{ .options = .{ .max_matches = 7 } };
        var sink = IndexReader.NumericSink{ .column = &column, .spec = specs[0], .top_k = 7, .after = null, .control = &control, .allocator = a, .heap = &heap, .ordinal = 0 };
        const scores: [64]f32 = @splat(1);
        const window = search_mod.ScoreWindow{ .first = 0, .end_doc = 63, .bits = std.math.maxInt(u64), .scores = &scores, .upper = 1 };
        try std.testing.expectEqual(@as(u32, 6), try sink.offerWindow(window, 63, true));
        try std.testing.expectEqual(@as(usize, 7), control.matches);
        control.options.max_matches = 10;
        try std.testing.expectEqual(@as(u32, 9), try sink.offerWindow(window.suffix(7), 9, false));
        try std.testing.expectEqual(@as(usize, 10), control.matches);
        try std.testing.expectError(error.QueryTooComplex, sink.offerWindow(window.suffix(10), 10, false));
    }
    const score_sorts = [_]search_mod.SortSpec{ .{ .kind = .score, .desc = true }, .{ .field = 1, .desc = true } };
    var scored = try reader.searchOwned(a, query, &score_sorts, 17, null, .{ .exact_count = true, .max_matches = 320 });
    defer scored.deinit();
    try std.testing.expectEqual(@as(usize, 320), scored.matches);
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &score_sorts, 17, null, .{ .exact_count = true, .max_matches = 319 }));
    var exact_work = try reader.searchOwned(a, query, &score_sorts, 17, null, .{ .exact_count = true, .max_work = scored.work });
    defer exact_work.deinit();
    try std.testing.expectEqualDeep(scored.page.hits, exact_work.page.hits);
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &score_sorts, 17, null, .{ .exact_count = true, .max_work = scored.work - 1 }));
    const Request = struct {
        fn numeric(allocator: Allocator, index: *IndexReader, q: search_mod.Query) !void {
            var result = try index.searchOwned(allocator, q, &.{.{ .field = 1, .desc = true }}, 7, null, .{});
            defer result.deinit();
        }
        fn run(allocator: Allocator, index: *IndexReader, q: search_mod.Query) !void {
            var result = try index.searchOwned(allocator, q, &.{.{ .field = 1, .desc = true }}, 7, null, .{});
            defer result.deinit();
            var compound = try index.searchOwned(allocator, q, &.{ .{ .kind = .score, .desc = true }, .{ .field = 1 } }, 7, null, .{});
            defer compound.deinit();
            var strings = try index.searchOwned(allocator, q, &.{ .{ .kind = .string, .field = 2 }, .{ .field = 1 } }, 7, null, .{});
            defer strings.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Request.run, .{ &reader, query });
    try allocation_test_mod.checkAllFailures(a, Request.numeric, .{ &reader, nested_or });
    {
        // The field union's lazy arena workspace participates in the request's
        // existing allocation/work limits and is released on every error path.
        const sorts = [_]search_mod.SortSpec{.{ .field = 1, .desc = true }};
        var result = try reader.searchOwned(a, nested_or, &sorts, 7, null, .{ .exact_count = true });
        defer result.deinit();
        var bounded = try reader.searchOwned(a, nested_or, &sorts, 7, null, .{ .exact_count = true, .max_work = result.work });
        defer bounded.deinit();
        try std.testing.expectEqualDeep(result.page.hits, bounded.page.hits);
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, nested_or, &sorts, 7, null, .{ .exact_count = true, .max_work = result.work - 1 }));
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, nested_or, &sorts, 7, null, .{ .max_bytes = 1 }));
        var cancelled = std.atomic.Value(bool).init(true);
        try std.testing.expectError(error.SearchCancelled, reader.searchOwned(a, nested_or, &sorts, 7, null, .{ .cancelled = &cancelled }));
    }
    const Bad = struct {
        fn score(_: []const u8, _: similarity_mod.Inputs) f32 {
            return std.math.nan(f32);
        }
    };
    for ([_]search_mod.Query{ query, nested_or }) |provider_query| {
        var bad = provider_query;
        bad.similarity.provider = .{ .name = "bad-field-score", .score = Bad.score };
        try std.testing.expectError(error.InvalidScore, reader.searchOwned(a, bad, &.{.{ .field = 1 }}, 1, null, .{}));
        try std.testing.expectError(error.InvalidScore, reader.searchOwned(a, bad, &.{ .{ .kind = .score, .desc = true }, .{ .field = 1 } }, 1, null, .{}));
    }
    // Every scoreless buffered policy keeps impure scalar scoring. A provider
    // must not enter either membership transport merely because it is selected.
    var impure = nested_or;
    impure.similarity.provider = .{ .name = "bad-field-score", .score = Bad.score };
    const impure_plan = try reader.queryPreparation().prepareQuery(memory.allocator(), impure);
    inline for (.{ .membership, .child_membership, .field_membership }) |mode| {
        var impure_cursor = (try reader.queryLowering().compileNodeMode(memory.allocator(), &reader.segments[0], impure_plan.root, impure_plan.statistics, mode)).?;
        try std.testing.expectEqual(.membership_sum, impure_cursor.specialization());
        try std.testing.expect(!impure_cursor.pure_score and impure_cursor.windowFn == null and impure_cursor.streamFn == null);
        try std.testing.expect(try impure_cursor.next());
        try std.testing.expect(std.math.isNan(impure_cursor.score()));
    }
}

test "prepared query seals owned proof preserves work and survives input and reader release" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expect(!@hasField(PreparedQuery, "prepared"));
    try std.testing.expect(!@hasField(PreparedQuery, "snapshot"));
    try std.testing.expect(!@hasField(PreparedQuery, "storage"));
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try lib_mod.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "alpha beta" }} });
    try writer.commit();
    var first = try IndexReader.open(a, io, fixture.path());
    var first_live = true;
    defer if (first_live) first.deinit();
    const Provider = struct {
        fn score(context: []const u8, inputs: similarity_mod.Inputs) f32 {
            return @as(f32, @floatFromInt(context[0])) * inputs.frequency;
        }
    };
    const raw = search_mod.Query{
        .root = .{ .term = .{ .field = 0, .term = "alpha" } },
        .similarity = .{ .provider = .{ .name = "owned-provider", .context = &.{2}, .requires_ttf = true, .score = Provider.score } },
    };
    var owned: PreparedQuery = undefined;
    {
        var input = std.heap.ArenaAllocator.init(a);
        defer input.deinit();
        const term = try input.allocator().dupe(u8, "alpha");
        const name = try input.allocator().dupe(u8, "owned-provider");
        const context = try input.allocator().dupe(u8, &.{2});
        var query = raw;
        query.root.term.term = term;
        query.similarity.provider.?.name = name;
        query.similarity.provider.?.context = context;
        owned = try first.prepare(a, query);
        @memset(term, 'x');
        @memset(name, 'x');
        context[0] = 99;
        query.root = .match_none;
    }
    defer owned.deinit();
    const fingerprint = owned.fingerprint();
    try std.testing.expectEqualSlices(u8, &paging.query(raw), &fingerprint);
    const snapshot = owned.snapshot();
    first.deinit();
    first_live = false;
    // Proof statistics/provider data are owned independently; there is no
    // schema, segment, cache or reader-norm-table borrow in this handle.
    const stats = owned.data().prepared.statistics;
    try std.testing.expectEqual(@as(u64, 1), stats.fields[0].documents);
    try std.testing.expectEqual(@as(u64, 1), stats.terms.get(.{ .field = 0, .term = "alpha" }).?.doc_freq);
    try std.testing.expectEqual(@as(usize, 0), stats.norm_tables.len);
    try std.testing.expectEqualStrings("owned-provider", stats.similarity.provider.?.name);
    try std.testing.expectEqual(@as(u8, 2), stats.similarity.provider.?.context[0]);
    try std.testing.expectEqualSlices(u8, &fingerprint, &owned.fingerprint());
    var same = try IndexReader.open(a, io, fixture.path());
    defer same.deinit();
    try std.testing.expectEqualSlices(u8, &snapshot, &same.snapshot_hash);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const hits = try same.searchPrepared(scratch.allocator(), &owned, 10);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqual(@as(f32, 2), hits[0].score);
    try std.testing.expectEqual(@as(u64, 1), try same.countPrepared(scratch.allocator(), &owned));
    // Owner replacement must not add preparation work or a second validation.
    var scope = execution_mod.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize) };
    scope.enter();
    defer scope.leave();
    _ = try same.queryPreparation().prepareQuery(scratch.allocator(), raw);
    const work = scope.work.load(.monotonic);
    scope.work.store(0, .monotonic);
    var measured = try same.prepare(a, raw);
    defer measured.deinit();
    try std.testing.expectEqual(work, scope.work.load(.monotonic));
    scope.work.store(0, .monotonic);
    scope.max_work = work - 1;
    try std.testing.expectError(error.QueryTooComplex, same.prepare(a, raw));
    scope.max_work = std.math.maxInt(usize);
    var cancelled = std.atomic.Value(bool).init(true);
    scope.cancelled = &cancelled;
    try std.testing.expectError(error.SearchCancelled, same.prepare(a, raw));
    scope.cancelled = null;
    const Check = struct {
        fn run(allocator: Allocator, reader: *const IndexReader, query: search_mod.Query) !void {
            var prepared = try reader.prepare(allocator, query);
            defer prepared.deinit();
            try std.testing.expectEqualSlices(u8, &paging.query(query), &prepared.fingerprint());
            try std.testing.expectEqual(@as(u64, 1), prepared.data().prepared.statistics.fields[0].documents);
        }
    };
    try allocation_test_mod.checkAllFailures(a, Check.run, .{ &same, raw });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "alpha" }} });
    try writer.commit();
    var current = try IndexReader.open(a, io, fixture.path());
    defer current.deinit();
    try std.testing.expectError(error.StalePreparedQuery, current.countPrepared(scratch.allocator(), &owned));
    try std.testing.expectError(error.StalePreparedQuery, current.searchPrepared(scratch.allocator(), &owned, 0));
    try std.testing.expectEqual(@as(u64, 1), try same.countPrepared(scratch.allocator(), &owned));
}

test "explicit corpus preserves native posting DF and partition independent BM25 scores" {
    const a = std.testing.allocator;
    var whole_fixture = try TestIndex.init();
    defer whole_fixture.deinit();
    var left_fixture = try TestIndex.init();
    defer left_fixture.deinit();
    var right_fixture = try TestIndex.init();
    defer right_fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    const documents = [_][]const u8{ "alpha alpha alpha beta", "beta gamma gamma gamma", "alpha delta", "beta beta delta" };
    const paths = [_][]const u8{ whole_fixture.path(), left_fixture.path(), right_fixture.path() };
    for (paths, 0..) |path, partition| {
        var writer = try lib_mod.IndexWriter.create(a, std.testing.io, path, &schema);
        defer writer.deinit();
        const input = if (partition == 0) &documents else if (partition == 1) documents[0..1] else documents[1..];
        for (input) |text| try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = text }} });
        try writer.commit();
    }
    var whole = try IndexReader.open(a, std.testing.io, paths[0]);
    defer whole.deinit();
    var left = try IndexReader.open(a, std.testing.io, paths[1]);
    defer left.deinit();
    var right = try IndexReader.open(a, std.testing.io, paths[2]);
    defer right.deinit();
    const terms = [_]corpus_mod.Term{
        .{ .field = 0, .text = "alpha", .df = 2, .ttf = 4 },
        .{ .field = 0, .text = "beta", .df = 3, .ttf = 4 },
        .{ .field = 0, .text = "delta", .df = 2, .ttf = 2 },
        .{ .field = 0, .text = "gamma", .df = 1, .ttf = 3 },
    };
    const corpus = try corpus_mod.PreparedCorpus.create(a, whole.native_base.schemaBinding(), .{ .binding = @splat(1), .live_documents = 4, .fields = &.{.{ .documents = 4, .tokens = 13, .sum_doc_freq = 8 }}, .terms = &terms });
    defer corpus.destroy();
    const queries = [_]search_mod.Query{
        .{ .root = .{ .term = .{ .field = 0, .term = "alpha" } } },
        .{ .root = .{ .boolean = .{ .shoulds = &.{ .{ .term = .{ .field = 0, .term = "alpha" } }, .{ .term = .{ .field = 0, .term = "beta" } } } } } },
        .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } } },
        .{ .root = .{ .blended_terms = .{ .field = 0, .terms = &.{ .{ .term = "alpha" }, .{ .term = "beta" } } } } },
    };
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const arena = memory.allocator();
    // The preparation owns the physical locations after the seek scratch ends,
    // including proof that a globally present term is absent from this reader.
    for ([_][]const u8{ "alpha", "gamma" }) |word| {
        var seek_memory = std.heap.ArenaAllocator.init(a);
        defer seek_memory.deinit();
        const seek = try left.seekTerm(&seek_memory, 0, word);
        var sought = try seek.prepare(a, .{}, .{ .corpus = corpus });
        defer sought.deinit();
        _ = seek_memory.reset(.free_all);
        const term_query = search_mod.Query{ .root = .{ .term = .{ .field = 0, .term = word } } };
        var direct = try left.prepareWithCorpus(a, term_query, corpus);
        defer direct.deinit();
        try std.testing.expectEqualDeep(try left.searchPrepared(arena, &direct, 5), try left.searchPrepared(arena, &sought, 5));
    }
    for (queries) |query| {
        const expected = try whole.search(arena, query, 10);
        for ([_]*const IndexReader{ &left, &right }, 0..) |fragment, ordinal| {
            var prepared = try fragment.prepareWithCorpus(a, query, corpus);
            defer prepared.deinit();
            const hits = try fragment.searchPrepared(arena, &prepared, 10);
            for (hits) |hit| {
                const global_doc = hit.doc_id + if (ordinal == 0) @as(u32, 0) else @as(u32, 1);
                var found = false;
                for (expected) |oracle| if (oracle.doc_id == global_doc) {
                    try std.testing.expectEqual(oracle.score, hit.score);
                    found = true;
                    break;
                };
                try std.testing.expect(found);
            }
            try std.testing.expectEqual(try fragment.countPrepared(arena, &prepared), hits.len);
        }
    }
    const Provider = struct {
        fn score(_: []const u8, input: @import("../../query/score/similarity.zig").Inputs) f32 {
            if (input.documents != 4 or input.max_doc != 4 or input.total_tokens != 13 or input.sum_doc_freq != 8 or input.average_length != 3.25) return std.math.nan(f32);
            var value: f32 = 1;
            for (input.terms, input.physical_terms) |effective, original| {
                value += @as(f32, @floatFromInt(effective.doc_freq + original.doc_freq + (effective.total_term_freq orelse return std.math.nan(f32))));
            }
            return value * input.frequency / @as(f32, @floatFromInt(1 + input.length));
        }
    };
    for (queries) |raw| {
        var query = raw;
        query.similarity.provider = .{ .name = "global-corpus-oracle", .requires_ttf = true, .requires_collection_stats = true, .score = Provider.score };
        const expected = try whole.search(arena, query, 10);
        var prepared = try right.prepareWithCorpus(a, query, corpus);
        defer prepared.deinit();
        const hits = try right.searchPrepared(arena, &prepared, 10);
        try std.testing.expectEqual(@as(u64, 0), prepared.data().prepared.statistics.ttf_cache_hits);
        if (hits.len != 0) {
            var tree = try right.explainPrepared(a, &prepared, .{ .segment_ord = hits[0].segment_ord, .doc_id = hits[0].doc_id }, .{});
            defer tree.deinit();
            try std.testing.expectEqual(hits[0].score, tree.root.value);
        }
        for (hits) |hit| {
            var found = false;
            for (expected) |oracle| if (oracle.doc_id == hit.doc_id + 1) {
                try std.testing.expectEqual(oracle.score, hit.score);
                found = true;
                break;
            };
            try std.testing.expect(found);
        }
    }
    for ([_]multiterm_mod.Rewrite{ .constant_score, .scoring_boolean, .top_terms_scoring, .top_terms_blended, .top_terms_boost }) |mode| {
        const pattern = multiterm_mod.Query{ .field = 0, .kind = .wildcard, .text = "*", .max_expansions = 4, .rewrite = mode };
        const query = search_mod.Query{ .root = .{ .multi_term = pattern } };
        try std.testing.expectError(error.InvalidCorpus, left.prepareWithCorpus(a, query, corpus));
        const expanded = try corpus_mod.PreparedCorpus.create(a, whole.native_base.schemaBinding(), .{
            .binding = @splat(1),
            .live_documents = 4,
            .fields = &.{.{ .documents = 4, .tokens = 13, .sum_doc_freq = 8 }},
            .terms = &terms,
            .rewrites = &.{.{ .key = corpus_mod.rewriteKey(pattern), .terms = &.{ "alpha", "beta", "delta", "gamma" } }},
        });
        defer expanded.destroy();
        const expected = try whole.search(arena, query, 10);
        for ([_]*const IndexReader{ &left, &right }, 0..) |fragment, ordinal| {
            var prepared = try fragment.prepareWithCorpus(a, query, expanded);
            defer prepared.deinit();
            const hits = try fragment.searchPrepared(arena, &prepared, 10);
            for (hits) |hit| {
                var found = false;
                for (expected) |oracle| if (oracle.doc_id == hit.doc_id + @as(u32, if (ordinal == 0) 0 else 1)) {
                    try std.testing.expectEqual(oracle.score, hit.score);
                    found = true;
                    break;
                };
                try std.testing.expect(found);
            }
        }
    }
    try std.testing.expectError(error.InvalidCorpus, left.prepareWithCorpus(a, .{ .root = .{ .term = .{ .field = 0, .term = "missing" } } }, corpus));
    var detached = prepared: {
        const temporary = try corpus_mod.PreparedCorpus.create(a, whole.native_base.schemaBinding(), .{ .binding = @splat(1), .live_documents = 4, .fields = &.{.{ .documents = 4, .tokens = 13, .sum_doc_freq = 8 }}, .terms = &terms });
        defer temporary.destroy();
        break :prepared try whole.prepareWithCorpus(a, queries[1], temporary);
    };
    defer detached.deinit();
    try std.testing.expectEqual(@as(u64, 4), try whole.countPrepared(arena, &detached));
    var other = prepared: {
        const temporary = try corpus_mod.PreparedCorpus.create(a, whole.native_base.schemaBinding(), .{ .binding = @splat(2), .live_documents = 4, .fields = &.{.{ .documents = 4, .tokens = 13, .sum_doc_freq = 8 }}, .terms = &terms });
        defer temporary.destroy();
        break :prepared try whole.prepareWithCorpus(a, queries[1], temporary);
    };
    defer other.deinit();
    try std.testing.expect(!std.mem.eql(u8, &detached.fingerprint(), &other.fingerprint()));
    const sorts = [_]search_mod.SortSpec{.{ .kind = .score, .desc = true }};
    const first = try whole.searchPagePrepared(arena, &detached, &sorts, 1, null);
    try std.testing.expect(first.next != null);
    try std.testing.expectError(error.InvalidCursor, whole.searchPagePrepared(arena, &other, &sorts, 1, first.next));
    var domain: ?membership_mod.OwnedDomain = try membership_mod.OwnedDomain.create(a, &.{.{ .docs = 4, .values = .{ .ids = &.{ 0, 2 } } }});
    defer if (domain) |*owned| owned.deinit();
    const membership = try whole.adoptMembership(a, &domain);
    defer membership.release();
    var combined = try whole.prepareWith(a, queries[1], .{ .corpus = corpus, .membership = membership });
    defer combined.deinit();
    try std.testing.expectEqual(@as(u64, 2), try whole.countPrepared(arena, &combined));
    const full_hits = try whole.search(arena, queries[1], 4);
    const selected_hits = try whole.searchPrepared(arena, &combined, 4);
    for (selected_hits) |hit| {
        try std.testing.expect(hit.doc_id == 0 or hit.doc_id == 2);
        for (full_hits) |reference| if (reference.doc_id == hit.doc_id) try std.testing.expectEqual(reference.score, hit.score);
    }
    var single = try left.prepareWithCorpus(a, queries[0], corpus);
    defer single.deinit();
    const record = single.data().prepared.statistics.terms.get(.{ .field = 0, .term = "alpha" }).?;
    try std.testing.expectEqual(@as(u64, 1), record.doc_freq);
    try std.testing.expectEqual(@as(u64, 2), record.scoring.terms[0].doc_freq);
    try std.testing.expect(record.scoring.physical_terms == null);
    try std.testing.expectEqual(@as(u64, 4), record.scoring.documents);
    const Case = struct {
        fn run(allocator: Allocator, reader: *const IndexReader, global: *const corpus_mod.PreparedCorpus) !void {
            var prepared = try reader.prepareWithCorpus(allocator, .{ .root = .{ .term = .{ .field = 0, .term = "alpha" } } }, global);
            defer prepared.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Case.run, .{ &left, corpus });
}

test "prepared block visitor matches scalar scores deletions ordering and early failure" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "title", .type = .text });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..257) |i| {
        var key: [16]u8 = undefined;
        const text = try std.fmt.bufPrint(&key, "K{d}", .{i});
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = text }, .{ .field_id = 1, .value = if (i % 3 == 0) "alpha alpha beta" else "alpha gamma" } } });
        if (i == 127) try writer.commit();
    }
    try writer.commit();
    _ = try writer.deleteExactTerm("key", "K17");
    try writer.commit();
    var reader = try IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    const Tie = @import("../../query/frame/tie.zig").PreparedTieOrder;
    const native = try Tie.prepareNativeKeys(a, &reader, 0, "K");
    defer native.release();
    var domain: std.ArrayList(@import("../../query/frame/model.zig").Address) = .empty;
    defer domain.deinit(a);
    for (reader.segments, 0..) |segment, ordinal| {
        const keys = native.segmentKeys(@intCast(ordinal));
        for (0..segment.meta.num_docs) |doc| {
            const address = @import("../../query/frame/model.zig").Address{ .segment = @intCast(ordinal), .doc = @intCast(doc) };
            try std.testing.expectEqualStrings(try native.key(address), try keys.key(@intCast(doc)));
            if (doc % 2 == 0) try domain.append(a, address);
        }
        try std.testing.expectError(error.UnpreparedTie, keys.key(segment.meta.num_docs));
    }
    const sparse = try Tie.prepare(a, &reader, .{ .namespace = "K", .key = .{ .value = .{ .native = .{ .field = 0 } } }, .domain = domain.items }, null);
    defer sparse.release();
    for (reader.segments, 0..) |segment, ordinal| {
        const keys = sparse.segmentKeys(@intCast(ordinal));
        for (0..segment.meta.num_docs) |doc| {
            if (doc % 2 == 0) {
                try std.testing.expectEqualStrings(try sparse.key(.{ .segment = @intCast(ordinal), .doc = @intCast(doc) }), try keys.key(@intCast(doc)));
            } else try std.testing.expectError(error.UnpreparedTie, keys.key(@intCast(doc)));
        }
    }
    try std.testing.expectError(error.UnpreparedTie, native.segmentKeys(std.math.maxInt(u32)).key(0));
    const Row = struct { segment: usize, doc: u32, score: f32 };
    const Scalar = struct {
        rows: [257]Row = undefined,
        count: usize = 0,
        stop: bool = false,
        fn needsScore(_: *@This()) bool {
            return true;
        }
        fn visit(self: *@This(), segment: usize, doc: u32) !void {
            return self.visitScored(segment, doc, 0);
        }
        fn visitScored(self: *@This(), segment: usize, doc: u32, score: f32) !void {
            if (self.stop) return error.ConsumerStopped;
            self.rows[self.count] = .{ .segment = segment, .doc = doc, .score = score };
            self.count += 1;
        }
    };
    const Blocks = struct {
        scalar: Scalar = .{},
        blocks: usize = 0,
        fn needsScore(_: *@This()) bool {
            return true;
        }
        fn visit(self: *@This(), segment: usize, doc: u32) !void {
            return self.scalar.visit(segment, doc);
        }
        fn visitScored(self: *@This(), segment: usize, doc: u32, score: f32) !void {
            return self.scalar.visitScored(segment, doc, score);
        }
        fn visitScoredBlock(self: *@This(), segment: usize, block: stream_mod.Block) !void {
            self.blocks += 1;
            var storage: [stream_mod.capacity]f32 = undefined;
            const scores = block.values orelse if (block.score_batch_fn) |batch| prepared: {
                try batch(block.score_context, block.live, storage[0..block.docs.len]);
                break :prepared storage[0..block.docs.len];
            } else null;
            var live = block.live;
            while (live != 0) {
                const i: usize = @intCast(@ctz(live));
                try self.scalar.visitScored(segment, block.docs[i], if (scores) |values| values[i] else try block.score(i));
                live &= live - 1;
            }
        }
    };
    const roots = [_]search_mod.Node{ .{ .term = .{ .field = 1, .term = "alpha" } }, .{ .phrase = .{ .field = 1, .terms = &.{ "alpha", "beta" } } }, .match_all };
    for (roots, 0..) |root, case_index| {
        const Provider = struct {
            fn score(_: []const u8, input: @import("../../query/score/similarity.zig").Inputs) f32 {
                return input.frequency;
            }
        };
        var raw = search_mod.Query{ .root = root };
        if (case_index == 2) raw = .{ .root = roots[0], .similarity = .{ .provider = .{ .name = "scalar-provider", .score = Provider.score } } };
        var prepared = try reader.prepare(a, raw);
        defer prepared.deinit();
        var scalar: Scalar = .{};
        var blocks: Blocks = .{};
        try reader.visitMatchingDocsPrepared(a, &prepared, &scalar);
        try reader.visitMatchingBlocksPrepared(a, &prepared, &blocks);
        try std.testing.expectEqual(scalar.count, blocks.scalar.count);
        try std.testing.expectEqualSlices(Row, scalar.rows[0..scalar.count], blocks.scalar.rows[0..blocks.scalar.count]);
        if (case_index == 0) try std.testing.expect(blocks.blocks != 0);
        if (case_index == 2) try std.testing.expectEqual(@as(usize, 0), blocks.blocks);
        var failed = Blocks{ .scalar = .{ .stop = true } };
        try std.testing.expectError(error.ConsumerStopped, reader.visitMatchingBlocksPrepared(a, &prepared, &failed));
        var cancelled = std.atomic.Value(bool).init(true);
        var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 100000, .local_only = true };
        scope.enterWithParent(null);
        defer scope.leave();
        try std.testing.expectError(error.SearchCancelled, reader.visitMatchingBlocksPrepared(a, &prepared, &blocks));
        scope.cancelled = null;
        scope.max_work = 0;
        try std.testing.expectError(error.QueryTooComplex, reader.visitMatchingBlocksPrepared(a, &prepared, &blocks));
    }
}

test "highlightPreparedWithValues highlights unstored offset fields, enforces multi_valued, and rejects split UTF-8" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    const fid_single = try schema.addField(.{ .name = "title", .type = .text, .stored = false, .offsets = true });
    const fid_multi = try schema.addField(.{ .name = "tags", .type = .text, .stored = false, .offsets = true, .multi_valued = true, .offset_gap = 0 });

    {
        var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = fid_single, .value = "wimble single ssot highlight" },
            .{ .field_id = fid_multi, .value = "alpha beta" },
            .{ .field_id = fid_multi, .value = " gamma wimble" },
        } });
        try writer.commit();
    }

    var reader = try IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();

    // `.stored == false` rejects legacy `highlightPrepared`, while `highlightPreparedWithValues` succeeds!
    var prepared = try reader.prepare(a, .{ .root = .{ .term = .{ .field = fid_single, .term = "wimble" } } });
    defer prepared.deinit();
    try std.testing.expectError(error.FieldNotStored, reader.highlightPrepared(a, &prepared, .{ .segment_ord = 0, .doc_id = 0 }, fid_single, .{}));

    var hl_single = try reader.highlightPreparedWithValues(
        a,
        &prepared,
        .{ .segment_ord = 0, .doc_id = 0 },
        fid_single,
        &.{"wimble single ssot highlight"},
        .{},
    );
    defer hl_single.deinit();
    try std.testing.expect(hl_single.matched);
    try std.testing.expectEqual(@as(usize, 1), hl_single.passages.len);
    try std.testing.expect(std.mem.indexOf(u8, hl_single.passages[0].html, "<mark>wimble</mark>") != null);

    // Rejects >1 values on single-valued field.
    try std.testing.expectError(
        error.DuplicateDocumentField,
        reader.highlightPreparedWithValues(a, &prepared, .{ .segment_ord = 0, .doc_id = 0 }, fid_single, &.{ "a", "b" }, .{}),
    );

    // Multi-valued with `offset_gap == 0` highlights second value accurately AND rejects split UTF-8 codepoints!
    var prepared_m = try reader.prepare(a, .{ .root = .{ .term = .{ .field = fid_multi, .term = "wimble" } } });
    defer prepared_m.deinit();
    var hl_multi = try reader.highlightPreparedWithValues(
        a,
        &prepared_m,
        .{ .segment_ord = 0, .doc_id = 0 },
        fid_multi,
        &.{ "alpha beta", " gamma wimble" },
        .{},
    );
    defer hl_multi.deinit();
    try std.testing.expect(hl_multi.matched);
    try std.testing.expect(std.mem.indexOf(u8, hl_multi.passages[0].html, "<mark>wimble</mark>") != null);

    try std.testing.expectError(
        error.InvalidUtf8,
        reader.highlightPreparedWithValues(a, &prepared_m, .{ .segment_ord = 0, .doc_id = 0 }, fid_multi, &.{ "\xc3", "\xa9" }, .{}),
    );
}
