//! IndexWriter: 문서 색인 → memtable → 세그먼트 flush → 원자 커밋.
//!
//! 쓰기 경로:
//!   addEncodedDocument → 토크나이즈 → (field→용어→포스팅) memtable 적재
//!   메모리 예산 초과 시 flushSegment: 용어 정렬 후 .term/.idx/.fieldnorm/.store 기록
//!   commit: 잔여 memtable flush → (머지) → meta.json 원자 교체 → 미참조 파일 GC
const public = @import("../../model/document.zig");

const allocation_test_mod = @import("../../testing/allocations.zig");
const posting_buffer = @import("posting_buffer.zig");
const posting_output = @import("posting_output.zig");
const segment_stats = @import("segment_stats.zig");
const document_mod = @import("../prepare/document.zig");
const column_codec = @import("../../storage/columns.zig");
const deletion_codec = @import("../../storage/deletions.zig");
const norm_file = @import("../../storage/norms.zig");
const stored_fields_codec = @import("../../storage/docstore.zig");
const term_dict_codec = @import("../../storage/terms.zig");
const posting_codec = @import("../../storage/postings.zig");
const index_mod = @import("../../testing/index.zig");
const vector_search_mod = @import("../../vector/search.zig");
const execution_mod = @import("../../runtime/execution.zig");
const typed_values_mod = @import("../../values/typed.zig");
const vector_extra_mod = @import("../../vector/extra.zig");
const vector_index_mod = @import("../../vector/index.zig");
const integrity_mod = @import("../catalog/integrity.zig");
const search_mod = @import("../../query/model.zig");
const reader_mod = @import("../read/reader.zig");
const schema_mod = @import("../../model/schema.zig");
const numeric_mod = @import("../../values/numeric.zig");
const strings_mod = @import("../../values/strings.zig");
const offsets_mod = @import("../../storage/token_offsets.zig");
const analysis = @import("../../analysis/analyzer.zig");
const presence_mod = @import("../../values/presence.zig");
const vectors_mod = @import("../../vector/column.zig");
const formats = @import("../../storage/formats.zig");
const directory = @import("../catalog/directory.zig");
const segment_mod = @import("../catalog/segment.zig");
const manifest_mod = @import("../catalog/manifest.zig");
const merge_mod = @import("../maintenance/merge_engine.zig");
const query_memory_mod = @import("../../runtime/memory.zig");
const document_analysis = @import("../prepare/inversion.zig");
const binary_mod = @import("../../values/binary.zig");
const payload_index_mod = @import("../read/payload_index.zig");
const segment_reader_mod = @import("../read/segment_reader.zig");

const std = @import("std");
const TestIndex = index_mod.Index;
const SegmentMeta = segment_mod.SegmentMeta;

const Allocator = std.mem.Allocator;

const Schema = schema_mod.Schema;
const Document = schema_mod.Document;
const Directory = directory.Directory;

pub const default_memtable_budget: usize = 64 * 1024 * 1024;

const TermData = posting_buffer.TermData;
const FieldMem = posting_buffer.FieldMem;

/// Linear internal token for one writer-owned candidate. It owns only the
/// canonical root image; immutable files and candidate metadata stay with writer.
const PreparedCommit = struct {
    writer: *IndexWriter,
    image: manifest_mod.OwnedImage,
    completed: bool = false,

    fn deinit(self: *PreparedCommit) void {
        if (!self.completed) self.writer.requireRollback();
        self.image.deinit();
        self.* = undefined;
    }
};

/// Owns the streaming files for one pending segment, including partial startup
/// and partial finish. The segment identity survives finish until publication/reset.
const SegmentOutput = struct {
    id: segment_mod.SegmentId,
    store_sink: ?*directory.FileSink = null,
    store: ?stored_fields_codec.DocStoreWriter = null,
    offsets_sink: ?*directory.FileSink = null,
    offsets: ?offsets_mod.Writer = null,

    fn init(allocator: Allocator, dir: *Directory, schema: *const Schema) !SegmentOutput {
        var output = SegmentOutput{ .id = segment_mod.newSegmentId(dir.io) };
        errdefer output.deinit();
        output.store_sink = try directory.FileSink.create(allocator, dir.io, dir, &output.id, directory.ext_store);
        output.store = stored_fields_codec.DocStoreWriter.init(allocator, output.store_sink.?.sink()) catch |err| return output.store_sink.?.resolveError(err);
        if (schema.hasOffsets()) {
            output.offsets_sink = try directory.FileSink.create(allocator, dir.io, dir, &output.id, directory.ext_offsets);
            output.offsets = offsets_mod.Writer.init(allocator, output.offsets_sink.?.sink(), schema.numFields()) catch |err| return output.offsets_sink.?.resolveError(err);
        }
        return output;
    }

    fn addStored(self: *SegmentOutput, fields: []const stored_fields_codec.StoredField) !void {
        self.store.?.addDoc(fields) catch |err| return self.store_sink.?.resolveError(err);
    }

    fn addOffsets(self: *SegmentOutput, entries: []offsets_mod.Entry) !void {
        if (self.offsets) |*writer| writer.addDoc(entries) catch |err| return self.offsets_sink.?.resolveError(err);
    }

    fn bufferedBytes(self: *const SegmentOutput) usize {
        return if (self.offsets) |writer| writer.offsets.capacity * @sizeOf(u64) else 0;
    }

    fn finish(self: *SegmentOutput) !void {
        self.store.?.finish() catch |err| return self.store_sink.?.resolveError(err);
        try self.store_sink.?.finish();
        self.store.?.deinit();
        self.store = null;
        self.store_sink = null;
        if (self.offsets) |*writer| {
            writer.finish() catch |err| return self.offsets_sink.?.resolveError(err);
            try self.offsets_sink.?.finish();
            self.offsets_sink = null;
            writer.deinit();
            self.offsets = null;
        }
    }

    fn deinit(self: *SegmentOutput) void {
        if (self.store) |*writer| writer.deinit();
        if (self.store_sink) |sink| sink.abort();
        if (self.offsets) |*writer| writer.deinit();
        if (self.offsets_sink) |sink| sink.abort();
        self.* = undefined;
    }
};

/// Writer-owned in-memory deletion buffer and cached reader view (`ZS-434`).
/// Absorbs repeated `deleteExactTerm`/`deleteQuery` mutations without opening a fresh
/// snapshot or fsyncing `del.<gen>`/`check.<gen>` per call; materialized atomically
/// at `reader()`, `mergeEligible()`, `optimize()`, and `commit()`, or discarded on
/// `rollback()`/`deinit()`.
const PendingDeletes = struct {
    cached_reader: ?reader_mod.IndexReader = null,
    staged: std.AutoHashMapUnmanaged(segment_mod.SegmentId, deletion_codec.DelBitmap) = .empty,
    pending_count: u64 = 0,

    fn invalidateReader(self: *PendingDeletes) void {
        if (self.cached_reader) |*r| {
            r.deinit();
            self.cached_reader = null;
        }
    }

    fn clear(self: *PendingDeletes, gpa: Allocator) void {
        self.invalidateReader();
        var it = self.staged.valueIterator();
        while (it.next()) |bm| bm.deinit(gpa);
        self.staged.deinit(gpa);
        self.staged = .empty;
        self.pending_count = 0;
    }

    fn isEmpty(self: *const PendingDeletes) bool {
        return self.staged.count() == 0;
    }
};

/// Single-owner mutable view. Successful mutations become visible to new NRT
/// readers; only commit/optimize publishes a durable manifest. Existing readers
/// retain their snapshots. An error does not imply that nothing was written.
///
/// Failure boundaries are operation-specific: input validation can be recoverable,
/// but mutation/snapshot preparation, matching and publication can require rollback
/// even before any requested change is adopted. A failed writer rejects further
/// mutation/NRT calls with WriterFailed until rollback reloads the disk manifest.
/// A failed commit may already have replaced that manifest; rollback never promises
/// to undo a published commit. See each entry's preflight and failure contract.
pub const IndexWriter = struct {
    gpa: Allocator,
    io: std.Io,
    dir: Directory,
    mn: manifest_mod.Manifest,

    memtable_arena: std.heap.ArenaAllocator,
    doc_arena: std.heap.ArenaAllocator,
    /// field_id → 필드 memtable (indexed 필드만)
    field_mem: []?*FieldMem,
    /// field_id → fast field 값 (숫자 필드만)
    column_values: []std.ArrayList(u64),
    numeric_lists: []std.ArrayList([]const u64),
    string_values: []std.ArrayList([]const []const u8),
    norm_columns: []std.ArrayList(u8),
    total_tokens: []u64,
    doc_counts: []u32,
    vector_values: []std.ArrayList(f32),
    vector_present: []std.ArrayList(bool),
    vector_inputs: []std.ArrayList(?vector_search_mod.Input),
    /// Read-only status for callers. Only this owner transitions it: operation
    /// failure requires rollback; successful disk-manifest reload clears it.
    failed: bool = false,
    presence_fields: []std.ArrayList(u8),
    lock_file: ?std.Io.File = null,
    /// memtable에 대응하는 세그먼트 — 첫 문서에서 배정. docstore는 즉시 파일로 스트리밍.
    output: ?SegmentOutput = null,
    mem_docs: u32 = 0,
    /// 문서 수 기반 예산 체크 카운터 — 실측(queryCapacity 순회)은 드물게 보정
    mem_estimate: usize = 0,
    next_capacity_check: usize = 1,
    budget: usize = default_memtable_budget,
    // Append-run producers hand physical segments to their caller, which owns compaction.
    segment_owner: enum { writer, caller } = .writer,
    /// When non-zero, flushed delta segments with fewer than this many docs skip
    /// building throwaway `.graph` files (served via exact scan until compaction).
    defer_vector_graph_below_docs: u32 = 0,
    /// Optional collector receiving one sorted `SegmentStats` per flushed segment.
    stats_collector: ?*std.ArrayList(segment_stats.SegmentStats) = null,
    /// Commit remains successful when only post-publication reclamation fails.
    /// Retry collectGarbage; retained files are safe but consume disk space.
    gc_failure: ?anyerror = null,
    pending_deletes: PendingDeletes = .{},
    /// Ledgers `(segment_id, del_gen)` already written/verified by this exclusive writer (`ZS-450`).
    /// Prevents `prepareCurrentCommit` from re-reading & CRC32-hashing the entire index on every commit.
    verified_ledgers: std.AutoHashMapUnmanaged(LedgerKey, void) = .empty,

    const LedgerKey = struct {
        id: [16]u8,
        del_gen: u32,
        column_view_stamp: u64,
        del_stamp: u64,
    };

    /// Monotonic failure transition for writer-owned operation boundaries.
    /// Never use this for recoverable preflight or post-commit maintenance errors.
    fn requireRollback(self: *IndexWriter) void {
        self.failed = true;
    }

    /// 새 인덱스 생성. 스키마는 내부에서 복제된다 (호출자 소유 유지).
    pub fn create(gpa: Allocator, io: std.Io, path: []const u8, schema: *const Schema) !IndexWriter {
        const dir = try Directory.create(gpa, io, path);
        return createInDirectory(gpa, io, dir, schema);
    }

    /// Pure-Zig in-memory 인덱스 생성 (`RamStore` 기반, POSIX lock/파일 없음).
    pub fn createInRam(gpa: Allocator, io: std.Io, store: *directory.RamStore, schema: *const Schema) !IndexWriter {
        const dir = try Directory.fromRam(gpa, io, store);
        return createInDirectory(gpa, io, dir, schema);
    }

    fn createInDirectory(gpa: Allocator, io: std.Io, initial_dir: Directory, schema: *const Schema) !IndexWriter {
        var result = blk: {
            var dir = initial_dir;
            errdefer dir.close();
            const lock = try acquireLock(&dir);
            errdefer if (lock) |l| l.close(io);
            if (try dir.readManifestAlloc(gpa)) |bytes| {
                gpa.free(bytes);
                return error.IndexAlreadyExists;
            }
            try dir.ensureLayout();
            const mn = manifest_mod.Manifest{ .schema = try schema.clone(gpa), .gpa = gpa };
            break :blk try initCommon(gpa, io, dir, mn, lock);
        };
        errdefer result.deinit();
        try manifest_mod.write(gpa, &result.dir, &result.mn);
        result.gc();
        return result;
    }

    /// 기존 인덱스 열기. 스키마는 매니페스트에서 복원된다.
    pub fn open(gpa: Allocator, io: std.Io, path: []const u8) !IndexWriter {
        return openWithProviders(gpa, io, path, &.{});
    }
    pub fn openWithProviders(gpa: Allocator, io: std.Io, path: []const u8, providers: []const analysis.Provider) !IndexWriter {
        return openChecked(gpa, io, path, providers, acceptSchema);
    }

    pub fn openChecked(gpa: Allocator, io: std.Io, path: []const u8, providers: []const analysis.Provider, comptime check: anytype) !IndexWriter {
        var result = blk: {
            var dir = try Directory.open(gpa, io, path);
            errdefer dir.close();
            const lock = try acquireLock(&dir);
            errdefer if (lock) |l| l.close(io);
            const recovered = try recoverPublishedChecked(gpa, &dir, providers, check);
            break :blk try initCommon(gpa, io, dir, recovered, lock);
        };
        errdefer result.deinit();
        _ = try result.collectGarbage();
        return result;
    }

    fn recoverPublished(gpa: Allocator, dir: *Directory, providers: []const analysis.Provider) !manifest_mod.Manifest {
        return recoverPublishedChecked(gpa, dir, providers, acceptSchema);
    }

    fn acceptSchema(_: *const Schema, _: Allocator) !void {}

    fn recoverPublishedChecked(gpa: Allocator, dir: *Directory, providers: []const analysis.Provider, comptime check: anytype) !manifest_mod.Manifest {
        var guard = try dir.snapshotGuard(.exclusive);
        defer guard.deinit();
        var committed = (try manifest_mod.readWithProviders(gpa, dir, providers)) orelse return error.IndexNotFound;
        errdefer committed.deinit();
        try check(&committed.schema, gpa);
        try dir.syncManifestNamespace();
        return committed;
    }

    fn acquireLock(dir: *Directory) !?std.Io.File {
        if (dir.isRam()) return null;
        const file = try dir.dir.createFile(dir.io, "write.lock", .{ .truncate = false });
        errdefer file.close(dir.io);
        if (!try file.tryLock(dir.io, .exclusive)) return error.WriterLocked;
        var guard = try dir.snapshotGuard(.shared);
        guard.deinit();
        return file;
    }

    fn initCommon(gpa: Allocator, io: std.Io, dir: Directory, mn: manifest_mod.Manifest, lock: ?std.Io.File) !IndexWriter {
        errdefer {
            var m = mn;
            m.deinit();
        }
        const nf = mn.schema.numFields();
        const field_mem = try gpa.alloc(?*FieldMem, nf);
        errdefer gpa.free(field_mem);
        @memset(field_mem, null);
        const nn = mn.schema.numNormFields();
        const norm_columns = try gpa.alloc(std.ArrayList(u8), nn);
        errdefer gpa.free(norm_columns);
        for (norm_columns) |*c| c.* = .empty;
        const total_tokens = try gpa.alloc(u64, nf);
        errdefer gpa.free(total_tokens);
        @memset(total_tokens, 0);
        const doc_counts = try gpa.alloc(u32, nf);
        errdefer gpa.free(doc_counts);
        @memset(doc_counts, 0);
        const presence_fields = try gpa.alloc(std.ArrayList(u8), nf);
        errdefer gpa.free(presence_fields);
        for (presence_fields) |*c| c.* = .empty;
        const vector_values = try gpa.alloc(std.ArrayList(f32), nf);
        errdefer gpa.free(vector_values);
        for (vector_values) |*c| c.* = .empty;
        const vector_inputs = try gpa.alloc(std.ArrayList(?vector_search_mod.Input), nf);
        errdefer gpa.free(vector_inputs);
        for (vector_inputs) |*c| c.* = .empty;
        const vector_present = try gpa.alloc(std.ArrayList(bool), nf);
        errdefer gpa.free(vector_present);
        for (vector_present) |*c| c.* = .empty;
        const string_values = try gpa.alloc(std.ArrayList([]const []const u8), nf);
        errdefer gpa.free(string_values);
        for (string_values) |*c| c.* = .empty;
        const numeric_lists = try gpa.alloc(std.ArrayList([]const u64), nf);
        errdefer gpa.free(numeric_lists);
        for (numeric_lists) |*c| c.* = .empty;
        const column_values = try gpa.alloc(std.ArrayList(u64), nf);
        errdefer gpa.free(column_values);
        for (column_values) |*c| c.* = .empty;
        return .{
            .gpa = gpa,
            .io = io,
            .dir = dir,
            .mn = mn,
            .memtable_arena = std.heap.ArenaAllocator.init(gpa),
            .doc_arena = std.heap.ArenaAllocator.init(gpa),
            .field_mem = field_mem,
            .column_values = column_values,
            .numeric_lists = numeric_lists,
            .string_values = string_values,
            .norm_columns = norm_columns,
            .total_tokens = total_tokens,
            .doc_counts = doc_counts,
            .vector_values = vector_values,
            .presence_fields = presence_fields,
            .lock_file = lock,
            .vector_present = vector_present,
            .vector_inputs = vector_inputs,
        };
    }

    pub fn deinit(self: *IndexWriter) void {
        self.deinitOwned(true);
    }

    fn deinitOwned(self: *IndexWriter, close_handles: bool) void {
        self.pending_deletes.clear(self.gpa);
        self.verified_ledgers.deinit(self.gpa);
        self.verified_ledgers = .empty;
        self.resetMemtable();
        self.memtable_arena.deinit();
        self.doc_arena.deinit();
        self.gpa.free(self.field_mem);
        for (self.norm_columns) |*c| c.deinit(self.gpa);
        self.gpa.free(self.norm_columns);
        for (self.column_values) |*c| c.deinit(self.gpa);
        self.gpa.free(self.column_values);
        for (self.numeric_lists) |*c| c.deinit(self.gpa);
        self.gpa.free(self.numeric_lists);
        for (self.string_values) |*c| c.deinit(self.gpa);
        self.gpa.free(self.string_values);
        self.gpa.free(self.total_tokens);
        self.gpa.free(self.doc_counts);
        for (self.vector_values) |*c| c.deinit(self.gpa);
        self.gpa.free(self.vector_values);
        for (self.vector_present) |*c| c.deinit(self.gpa);
        self.gpa.free(self.vector_present);
        for (self.vector_inputs) |*c| c.deinit(self.gpa);
        self.gpa.free(self.vector_inputs);
        for (self.presence_fields) |*c| c.deinit(self.gpa);
        self.gpa.free(self.presence_fields);
        if (close_handles) {
            if (self.lock_file) |lf| {
                lf.unlock(self.io);
                lf.close(self.io);
            }
        }
        self.mn.deinit();
        if (close_handles) self.dir.close();
    }

    fn resetMemtable(self: *IndexWriter) void {
        // Release growable map storage and postings before their arena-owned
        // keys disappear. This also handles partially appended failed docs.
        for (self.field_mem) |fm| {
            if (fm) |f| {
                f.deinit(self.gpa);
                self.gpa.destroy(f);
            }
        }
        @memset(self.field_mem, null);
        _ = self.memtable_arena.reset(.free_all);
        if (self.doc_arena.queryCapacity() > 1024 * 1024) _ = self.doc_arena.reset(.free_all);
        const releaseOversized = struct {
            fn reset(gpa: Allocator, list: anytype) void {
                const Elem = @typeInfo(@TypeOf(list.items)).pointer.child;
                if (list.capacity * @sizeOf(Elem) > 1024 * 1024) {
                    list.clearAndFree(gpa);
                } else {
                    list.clearRetainingCapacity();
                }
            }
        }.reset;
        for (self.norm_columns) |*c| releaseOversized(self.gpa, c);
        for (self.column_values) |*c| releaseOversized(self.gpa, c);
        for (self.numeric_lists) |*c| releaseOversized(self.gpa, c);
        for (self.string_values) |*c| releaseOversized(self.gpa, c);
        @memset(self.total_tokens, 0);
        @memset(self.doc_counts, 0);
        for (self.vector_values) |*c| releaseOversized(self.gpa, c);
        for (self.vector_present) |*c| releaseOversized(self.gpa, c);
        for (self.vector_inputs) |*c| releaseOversized(self.gpa, c);
        for (self.presence_fields) |*c| releaseOversized(self.gpa, c);
        if (self.output) |*output| output.deinit();
        self.output = null;
        self.mem_docs = 0;
        self.mem_estimate = 0;
        self.next_capacity_check = 1;
    }

    /// Live documents in the writer's current flushed manifest, including
    /// uncommitted additions and deletions. Excludes buffered memtable documents.
    /// Does not flush or perform I/O; this is not the durable committed count.
    pub fn numFlushedLiveDocs(self: *const IndexWriter) u64 {
        return self.mn.totalDocs() -| self.pending_deletes.pending_count;
    }
    pub fn flushedSegmentCount(self: *const IndexWriter) usize {
        return self.mn.segments.items.len;
    }

    /// Validate without mutation. Any error leaves the writer's failure state unchanged.
    pub fn validateEncodedDocument(self: *IndexWriter, doc: Document) !void {
        return document_mod.Prepared.validate(self.gpa, &self.mn.schema, doc);
    }

    pub const ParallelOptions = struct {
        workers: usize = 2,
        max_documents: usize = 65536,
        /// Sum of cumulative heap allocation budgets across workers, excluding input slices/mmap.
        max_bytes: usize = 512 * 1024 * 1024,
        memtable_bytes_per_worker: usize = 16 * 1024 * 1024,
        /// Borrowed until return. Cooperative cancellation at document/publication boundaries.
        cancelled: ?*const std.atomic.Value(bool) = null,
    };

    fn Worker(comptime is_typed: bool) type {
        return struct {
            const ParallelWorker = @This();
            batch_failed: *std.atomic.Value(bool),
            budget: query_memory_mod.Budget,
            source: *IndexWriter,
            documents: []const (if (is_typed) public.Document else Document),
            memtable_bytes: usize,
            writer: ?IndexWriter = null,
            failure: ?anyerror = null,
            thread: ?std.Thread = null,
            cancelled: ?*const std.atomic.Value(bool) = null,
            execution_parent: ?*execution_mod.Scope = null,

            fn run(self: *ParallelWorker) void {
                // Synchronous dispatch joins every worker before the coordinator's
                // request scope can leave. Keep its work/cancellation chain active
                // on resident workers as well as newly spawned threads.
                var request_scope = execution_mod.Scope{ .cancelled = self.cancelled, .max_work = std.math.maxInt(usize) };
                request_scope.enterWithParent(self.execution_parent);
                defer request_scope.leave();
                var sibling_scope = execution_mod.Scope{ .cancelled = self.batch_failed, .max_work = std.math.maxInt(usize) };
                sibling_scope.enter();
                defer sibling_scope.leave();
                self.execute() catch |err| {
                    self.failure = if (err == error.SearchCancelled) error.IndexingCancelled else if (err == error.OutOfMemory and self.budget.limited) error.IndexingBudgetExceeded else err;
                    self.batch_failed.store(true, .release);
                };
            }

            fn execute(self: *ParallelWorker) !void {
                try execution_mod.charge(0);
                const allocator = self.budget.allocator();
                var dir = self.source.dir;
                dir.gpa = allocator;
                const mn = manifest_mod.Manifest{ .gpa = allocator, .schema = try self.source.mn.schema.clone(allocator) };
                // initCommon consumes mn even on failure. The outer writer owns the shared handles.
                self.writer = try initCommon(allocator, self.source.io, dir, mn, self.source.lock_file);
                const writer = &self.writer.?;
                writer.segment_owner = .caller;
                writer.budget = self.memtable_bytes;
                for (self.documents) |doc| {
                    if (self.batch_failed.load(.acquire)) return error.IndexingCancelled;
                    try checkIndexingCancellation(self.cancelled);
                    try execution_mod.charge(1);
                    if (is_typed) try writer.addDocument(doc) else try writer.addEncodedDocument(doc);
                }
                try checkIndexingCancellation(self.cancelled);
                if (self.batch_failed.load(.acquire)) return error.IndexingCancelled;
                try writer.flushSegment();
                try execution_mod.charge(0);
            }

            fn deinit(self: *ParallelWorker) void {
                if (self.thread) |thread| thread.join();
                if (self.writer) |*writer| writer.deinitOwned(false);
            }
        };
    }

    /// Synchronous bounded batch with genuinely parallel analysis and segment writing.
    /// Caller retains immutable documents until return and serializes calls on this writer.
    /// Publishes all worker segments together in input partition order; commit remains explicit.
    /// Initial option/budget/cancellation rejection is recoverable. Once prior-document
    /// flushing or worker preparation starts, any error requires rollback; no partial
    /// worker batch is adopted. Earlier buffered documents may already have been flushed.
    pub fn addEncodedDocumentsParallel(self: *IndexWriter, documents: []const Document, options: ParallelOptions) !void {
        return self.addParallel(false, documents, options);
    }
    pub fn addDocumentsParallel(self: *IndexWriter, documents: []const public.Document, options: ParallelOptions) !void {
        return self.addParallel(true, documents, options);
    }
    fn addParallel(self: *IndexWriter, comptime is_typed: bool, documents: anytype, options: ParallelOptions) !void {
        const ParallelWorker = Worker(is_typed);

        if (self.failed) return error.WriterFailed;
        try checkIndexingCancellation(options.cancelled);
        if (options.workers == 0 or options.workers > 64 or options.memtable_bytes_per_worker == 0) return error.InvalidIndexingOptions;
        if (documents.len > options.max_documents) return error.IndexingBudgetExceeded;
        if (documents.len == 0) return;
        const count = @min(options.workers, documents.len);
        if (options.max_bytes / count == 0) return error.IndexingBudgetExceeded;
        // Flush earlier documents first so partition order also preserves insertion order.
        self.flushSegment() catch |err| return if (err == error.SearchCancelled) error.IndexingCancelled else err;
        errdefer self.requireRollback();
        const workers = try self.gpa.alloc(ParallelWorker, count);
        defer self.gpa.free(workers);
        var initialized: usize = 0;
        var batch_failed = std.atomic.Value(bool).init(false);
        defer for (workers[0..initialized]) |*worker| worker.deinit();
        // Spawn/dispatch failures must request cancellation before deferred joins.
        errdefer batch_failed.store(true, .release);
        var begin: usize = 0;
        for (workers, 0..) |*worker, ordinal| {
            const length = documents.len / count + @as(usize, @intFromBool(ordinal < documents.len % count));
            worker.* = .{
                .batch_failed = &batch_failed,
                .budget = .{ .backing = std.heap.smp_allocator, .max_bytes = options.max_bytes / count, .refund = true },
                .source = self,
                .documents = documents[begin..][0..length],
                .memtable_bytes = options.memtable_bytes_per_worker,
                .cancelled = options.cancelled,
                .execution_parent = execution_mod.current(),
            };
            initialized += 1;
            worker.thread = try std.Thread.spawn(.{}, ParallelWorker.run, .{worker});
            begin += length;
        }
        // Join all before inspecting errors or moving any owned metadata.
        for (workers) |*worker| {
            worker.thread.?.join();
            worker.thread = null;
        }
        for (workers) |worker| if (worker.failure) |err| {
            if (err != error.IndexingCancelled) return err;
        };
        for (workers) |worker| if (worker.failure) |err| return err;
        try checkIndexingCancellation(options.cancelled);
        var staged: std.ArrayList(SegmentMeta) = .empty;
        defer {
            for (staged.items) |*meta| meta.deinit(self.gpa);
            staged.deinit(self.gpa);
        }
        for (workers) |*worker| {
            const source = worker.writer.?.mn.segments.items;
            try staged.ensureUnusedCapacity(self.gpa, source.len);
            for (source) |meta| staged.appendAssumeCapacity(try meta.clone(self.gpa));
        }
        try checkIndexingCancellation(options.cancelled);
        try self.mn.segments.appendSlice(self.gpa, staged.items);
        staged.clearRetainingCapacity();
        self.pending_deletes.invalidateReader();
    }

    fn checkIndexingCancellation(cancelled: ?*const std.atomic.Value(bool)) !void {
        if (cancelled) |flag| if (flag.load(.acquire)) return error.IndexingCancelled;
        execution_mod.charge(0) catch |err| return if (err == error.SearchCancelled) error.IndexingCancelled else err;
    }

    /// Borrows input until return and retains copied values. Initial cancellation and
    /// input-preparation errors are recoverable; any error while appending the prepared
    /// document requires rollback, including allocation/analysis/automatic-flush errors.
    pub fn validateDocument(self: *IndexWriter, doc: public.Document) !void {
        return document_mod.Prepared.validate(self.gpa, &self.mn.schema, doc);
    }
    pub fn addDocument(self: *IndexWriter, doc: public.Document) !void {
        if (self.failed) return error.WriterFailed;
        try execution_mod.charge(0);
        var prepared = try document_mod.Prepared.initTyped(self.gpa, &self.mn.schema, doc);
        defer prepared.deinit();
        try self.addPreparedDocument(&prepared);
    }
    /// Single-pass append for already boundary-validated typed documents.
    /// Reuses the writer's persistent `doc_arena` (zero per-document arena churn)
    /// and skips redundant UTF-8 / pre-tokenization passes.
    pub fn addValidatedDocument(self: *IndexWriter, doc: public.Document) !void {
        if (self.failed) return error.WriterFailed;
        try execution_mod.charge(1 +| doc.fields.len);
        var prepared = try document_mod.Prepared.initTrustedInArena(&self.doc_arena, self.gpa, &self.mn.schema, doc);
        defer prepared.releaseInto(&self.doc_arena);
        try self.addPreparedDocument(&prepared);
    }
    pub fn addEncodedDocument(self: *IndexWriter, doc: Document) !void {
        if (self.failed) return error.WriterFailed;
        try execution_mod.charge(0);
        var prepared = try document_mod.Prepared.init(self.gpa, &self.mn.schema, doc);
        defer prepared.deinit();
        try self.addPreparedDocument(&prepared);
    }

    const AnalysisSink = struct {
        writer: *IndexWriter,
        scratch: Allocator,
        offsets: *std.ArrayList(offsets_mod.Entry),
        doc_id: u32,
        cur_fm: ?*FieldMem = null,
        cur_positions: bool = false,
        mem_alloc: Allocator = undefined,
        pub fn field(self: *@This(), fid: u16) !void {
            if (self.writer.field_mem[fid] == null) {
                const fm = try self.writer.gpa.create(FieldMem);
                fm.* = .{};
                self.writer.field_mem[fid] = fm;
            }
            self.cur_fm = self.writer.field_mem[fid].?;
            self.cur_positions = self.writer.mn.schema.field(fid).positions;
            self.mem_alloc = self.writer.memtable_arena.allocator();
        }
        pub inline fn token(self: *@This(), _: u16, text: []const u8, position: u32) !void {
            try self.cur_fm.?.add(self.mem_alloc, self.writer.gpa, text, self.doc_id, position, self.cur_positions);
        }
        pub fn offset(self: *@This(), entry: offsets_mod.Entry) !void {
            try self.offsets.append(self.scratch, entry);
        }
    };

    /// Only canonical retained values are copied into the memtable. Validation
    /// and decoding temporaries die with the call-scoped prepared document.
    fn addPreparedDocument(self: *IndexWriter, prepared: *document_mod.Prepared) !void {
        const scratch = prepared.arena.allocator();
        errdefer self.requireRollback();
        if (self.output == null) self.output = try SegmentOutput.init(self.gpa, &self.dir, &self.mn.schema);
        var offset_entries: std.ArrayList(offsets_mod.Entry) = .empty;
        const doc_id = self.mem_docs;
        for (self.norm_columns) |*c| try c.append(self.gpa, 0);
        if (doc_id % 8 == 0) for (self.presence_fields) |*c| try c.append(self.gpa, 0);
        for (prepared.entries) |entry| presence_mod.set(self.presence_fields[entry.field].items, doc_id);

        try self.output.?.addStored(try prepared.storedFields(&self.mn.schema, scratch));

        for (self.mn.schema.fields.items, 0..) |def, fid| {
            if (def.type != .vector) continue;
            const input = prepared.vectorInput(fid);
            if (def.vector_kind == .dense) {
                try self.vector_present[fid].append(self.gpa, input != null);
                if (input) |v| try self.vector_values[fid].appendSlice(self.gpa, v.dense) else try self.vector_values[fid].appendNTimes(self.gpa, 0, def.dimensions);
            }
            if (def.vector_kind != .dense) {
                try self.vector_inputs[fid].append(self.gpa, if (input) |v| try vector_extra_mod.copy(self.memtable_arena.allocator(), v) else null);
            }
        }

        for (self.mn.schema.fields.items, 0..) |def, fid| {
            if (!def.type.isBinaryColumn() and (!def.fast or (def.type != .text and def.type != .string))) continue;
            var values: std.ArrayList([]const u8) = .empty;
            var fields = prepared.field(fid);
            while (fields.next()) |value| {
                const bytes = value.columnBytes();
                try values.append(self.memtable_arena.allocator(), try self.memtable_arena.allocator().dupe(u8, bytes));
            }
            try self.string_values[fid].append(self.gpa, values.items);
        }

        // 숫자 fast field: 파싱해 컬럼에 적재 (문서당 필드 하나 가정, 미포함 시 0)
        {
            var fid_n: u16 = 0;
            while (fid_n < self.mn.schema.numFields()) : (fid_n += 1) {
                const def = self.mn.schema.field(fid_n);
                if (!def.type.isNumeric()) continue;
                if (def.multi_valued) {
                    var row: std.ArrayList(u64) = .empty;
                    var fields = prepared.field(fid_n);
                    while (fields.next()) |value| try row.append(self.memtable_arena.allocator(), value.numeric);
                    try self.numeric_lists[fid_n].append(self.gpa, row.items);
                    continue;
                }
                var fields = prepared.field(fid_n);
                const val = if (fields.next()) |value| value.numeric else @as(u64, 0);
                try self.column_values[fid_n].append(self.gpa, val);
            }
        }

        var sink = AnalysisSink{ .writer = self, .scratch = scratch, .offsets = &offset_entries, .doc_id = doc_id };
        const lengths = try document_analysis.invert(&self.mn.schema, prepared, &sink);
        var doc_tokens: u64 = 0;
        for (lengths, 0..) |length, fid| {
            doc_tokens +|= length;
            self.total_tokens[fid] += length;
            if (length > 0) self.doc_counts[fid] += 1;
            if (self.mn.schema.hasNorms(@intCast(fid))) {
                const col = self.mn.schema.normColumnOf(@intCast(fid)).?;
                self.norm_columns[col].items[doc_id] = formats.quantizeLen(length);
            }
        }
        try execution_mod.charge(@intCast(@min(doc_tokens, std.math.maxInt(usize))));

        try self.output.?.addOffsets(offset_entries.items);
        self.mem_docs += 1;
        // 예산: 증분 카운터. queryCapacity()는 노드 리스트 순회라 매 문서 호출 시
        // 세그먼트가 커질수록 선형 늘어나는 2차 비용이 된다(프로파일 13%).
        // 문서당 실제 증가분은 아레나 재할당 때문에 ±여유가 있으므로
        // 문서 수가 카운터를 따라잡을 때만 실측값으로 보정한다.
        self.mem_estimate += 1;
        if (self.mem_estimate >= self.next_capacity_check) {
            const live_doc_arena = if (!prepared.owns_arena) prepared.arena.queryCapacity() else 0;
            const cap = self.memoryUsage() + live_doc_arena;
            if (cap > self.budget) {
                try self.flushSegment();
                if (self.segment_owner == .writer) try self.maintainFlushedSegments();
            } else {
                // 실측 주기 재조정: 남은 예산 여유를 문서당 평균 사용량으로 나눠
                // 절반 시점에 다시 실측하도록 한다
                const per_doc = cap / @max(self.mem_docs, 1);
                const remaining = if (self.budget > cap) (self.budget - cap) / @max(per_doc, 1) else 1;
                self.next_capacity_check = self.mem_estimate + @max(remaining / 4, 1) + 1;
            }
        }
        try execution_mod.charge(0);
    }

    pub fn memoryUsage(self: *IndexWriter) usize {
        var bytes = self.memtable_arena.queryCapacity() + self.doc_arena.queryCapacity();
        for (self.field_mem) |fm| if (fm) |field| {
            bytes += field.memoryUsage();
        };
        if (self.output) |*output| bytes += output.bufferedBytes();
        for (self.vector_values) |c| bytes += c.capacity * @sizeOf(f32);
        for (self.vector_present) |c| bytes += c.capacity;
        for (self.vector_inputs) |c| bytes += c.capacity * @sizeOf(?vector_search_mod.Input);
        for (self.column_values) |c| bytes += c.capacity * @sizeOf(u64);
        for (self.numeric_lists) |c| bytes += c.capacity * @sizeOf([]const u64);
        for (self.string_values) |c| bytes += c.capacity * @sizeOf([]const []const u8);
        for (self.norm_columns) |c| bytes += c.capacity;
        for (self.presence_fields) |c| bytes += c.capacity;
        return bytes;
    }

    /// memtable을 새 세그먼트로 기록한다 — 세그먼트 파일 전부 스트리밍 기록.
    /// A nonempty flush failure requires rollback. Success changes the writer's view,
    /// not the durable manifest; partial files on failure may remain until reclamation.
    pub fn flushSegment(self: *IndexWriter) !void {
        if (self.failed) return error.WriterFailed;
        if (self.stats_collector) |collector| {
            var builder = segment_stats.SegmentStats.Builder.init(self.gpa);
            errdefer builder.deinit();
            const flushed_docs = self.mem_docs;
            if (flushed_docs == 0) return;
            try self.flushSegmentWithStats(&builder);
            errdefer self.requireRollback();
            var stats = try builder.finish(flushed_docs);
            errdefer stats.deinit();
            try collector.append(self.gpa, stats);
            return;
        }
        return self.flushSegmentWithStats(null);
    }

    pub fn flushSegmentWithStats(self: *IndexWriter, stats_out: ?*segment_stats.SegmentStats.Builder) !void {
        if (self.failed) return error.WriterFailed;
        if (self.mem_docs == 0) return;
        errdefer self.requireRollback();
        const segid = (self.output orelse return error.CorruptFile).id;
        const segid_str: []const u8 = &segid;

        try posting_output.write(self.gpa, self.io, &self.dir, segid_str, .{
            .schema = &self.mn.schema,
            .documents = self.mem_docs,
            .fields = self.field_mem,
            .norms = self.norm_columns,
            .doc_counts = self.doc_counts,
            .total_tokens = self.total_tokens,
            .stats_out = stats_out,
        });

        // .fieldnorm (소규모 — RAM 조립 후 일괄)
        {
            var fn_out: std.ArrayList(u8) = .empty;
            defer fn_out.deinit(self.gpa);
            var cols: std.ArrayList([]const u8) = .empty;
            defer cols.deinit(self.gpa);
            for (self.norm_columns) |*c| try cols.append(self.gpa, c.items);
            try norm_file.writeFieldNorms(&fn_out, self.gpa, cols.items);
            try self.dir.writeSegmentFile(segid_str, directory.ext_fieldnorm, fn_out.items);
        }

        // .store — 이미 memtable 단계부터 스트리밍됨. 마무리만.
        try self.output.?.finish();

        if (self.mn.schema.numBinaryValues() > 0) {
            const fs = try directory.FileSink.create(self.gpa, self.io, &self.dir, segid_str, directory.ext_binary);
            var finished = false;
            errdefer if (!finished) fs.abort();
            var bw = binary_mod.Writer.init(fs.sink(), self.mem_docs, self.mn.schema.numBinaryValues()) catch |err| return fs.resolveError(err);
            for (self.mn.schema.fields.items, 0..) |def, binary_fid| {
                if (def.type.isBinaryColumn()) bw.fieldIndexed(self.gpa, @intCast(binary_fid), self.string_values[binary_fid].items, def) catch |err| return fs.resolveError(err);
            }
            bw.finish() catch |err| return fs.resolveError(err);
            try fs.finish();
            finished = true;
        }

        if (self.mn.schema.numStringValues() > 0) {
            const fs = try directory.FileSink.create(self.gpa, self.io, &self.dir, segid_str, directory.ext_strings);
            var finished = false;
            errdefer if (!finished) fs.abort();
            var sw = strings_mod.Writer.init(fs.sink(), self.mem_docs, self.mn.schema.numStringValues()) catch |err| return fs.resolveError(err);
            for (self.mn.schema.fields.items, 0..) |def, string_fid| {
                if (def.fast and (def.type == .text or def.type == .string)) sw.setField(self.gpa, @intCast(string_fid), self.string_values[string_fid].items) catch |err| return fs.resolveError(err);
            }
            sw.finish() catch |err| return fs.resolveError(err);
            try fs.finish();
            finished = true;
        }

        if (self.mn.schema.numNumericLists() > 0) {
            const fs = try directory.FileSink.create(self.gpa, self.io, &self.dir, segid_str, directory.ext_numeric_lists);
            var finished = false;
            errdefer if (!finished) fs.abort();
            var nw = numeric_mod.Writer.init(fs.sink(), self.mem_docs, self.mn.schema.numNumericLists()) catch |err| return fs.resolveError(err);
            for (self.mn.schema.fields.items, 0..) |def, numeric_fid| {
                if (def.multi_valued and def.type.isNumeric()) nw.field(self.gpa, @intCast(numeric_fid), self.numeric_lists[numeric_fid].items) catch |err| return fs.resolveError(err);
            }
            nw.finish() catch |err| return fs.resolveError(err);
            try fs.finish();
            finished = true;
        }
        // .column (숫자 fast field — RAM 조립 후 일괄)
        {
            var has_numeric = false;
            for (self.mn.schema.fields.items) |f| {
                if (f.type.isNumeric() and !f.multi_valued) has_numeric = true;
            }
            if (has_numeric) {
                var col_out: std.ArrayList(u8) = .empty;
                defer col_out.deinit(self.gpa);
                var col_list: std.ArrayList(column_codec.ColumnData) = .empty;
                defer col_list.deinit(self.gpa);
                var fid_c: u16 = 0;
                while (fid_c < self.mn.schema.numFields()) : (fid_c += 1) {
                    const def = self.mn.schema.field(fid_c);
                    if (!def.type.isNumeric() or def.multi_valued) continue;
                    while (self.column_values[fid_c].items.len < self.mem_docs) {
                        try self.column_values[fid_c].append(self.gpa, 0);
                    }
                    try col_list.append(self.gpa, .{ .field_id = fid_c, .values = self.column_values[fid_c].items });
                }
                try column_codec.writeColumns(&col_out, self.gpa, self.mem_docs, col_list.items);
                try self.dir.writeSegmentFile(segid_str, directory.ext_column, col_out.items);
            }
        }

        // The graph builder consumes the same immutable payload index used by
        // filtering. Finish presence and payload indexing before vector HNSW.
        var presence_out: std.ArrayList(u8) = .empty;
        defer presence_out.deinit(self.gpa);
        try presence_mod.write(&presence_out, self.gpa, self.mem_docs, self.presence_fields);
        try self.dir.writeSegmentFile(segid_str, directory.ext_presence, presence_out.items);
        try payload_index_mod.buildBase(self.gpa, &self.dir, segid_str, self.mem_docs, &self.mn.schema);

        var vector_columns: std.ArrayList(vectors_mod.Column) = .empty;
        defer vector_columns.deinit(self.gpa);
        for (self.mn.schema.fields.items, 0..) |def, vector_fid| {
            if (def.type != .vector or def.vector_kind != .dense) continue;
            try vector_columns.append(self.gpa, .{ .field_id = @intCast(vector_fid), .dimensions = def.dimensions, .metric = def.metric, .datatype = def.vector_datatype, .values = self.vector_values[vector_fid].items, .present = self.vector_present[vector_fid].items });
        }
        const build_vector_graph = vector_index_mod.needsIndex(&self.mn.schema) and
            (self.defer_vector_graph_below_docs == 0 or self.mem_docs >= self.defer_vector_graph_below_docs);
        if (vector_columns.items.len > 0 or vector_extra_mod.expected(&self.mn.schema)) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.gpa);
            try vectors_mod.write(&out, self.gpa, self.mem_docs, vector_columns.items);
            try self.dir.writeSegmentFile(segid_str, directory.ext_vector, out.items);
            if (build_vector_graph) {
                try vector_index_mod.build(self.gpa, &self.dir, segid_str, try vectors_mod.Reader.initTrusted(out.items), &self.mn.schema);
            }
        }

        if (vector_extra_mod.expected(&self.mn.schema)) {
            var columns: std.ArrayList(vector_extra_mod.Column) = .empty;
            defer columns.deinit(self.gpa);
            for (self.mn.schema.fields.items, 0..) |def, extra_fid| {
                if (def.type != .vector or (def.vector_kind == .dense and def.vector_index.quantization == .none)) continue;
                const rows: vector_extra_mod.Rows = if (def.vector_kind == .dense)
                    .{ .dense = .{ .values = self.vector_values[extra_fid].items, .present = self.vector_present[extra_fid].items } }
                else
                    .{ .inputs = self.vector_inputs[extra_fid].items };
                try columns.append(self.gpa, .{
                    .field = @intCast(extra_fid),
                    .kind = def.vector_kind,
                    .dimensions = def.dimensions,
                    .metric = def.metric,
                    .datatype = def.vector_datatype,
                    .quantization = def.vector_index.quantization,
                    .rows = rows,
                    .hnsw = if (def.vector_kind == .multi_dense and def.vector_index.algorithm == .hnsw) def.vector_index.hnsw else null,
                    .muvera = if (def.vector_kind == .multi_dense and def.vector_index.algorithm == .muvera) .{ .muvera = def.vector_index.muvera, .hnsw = def.vector_index.hnsw } else null,
                });
            }
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.gpa);
            try vector_extra_mod.write(&out, self.gpa, self.mem_docs, columns.items);
            try self.dir.writeSegmentFile(segid_str, "vextra", out.items);
        }

        // 세그먼트 메타 등록
        const total_tokens = try self.gpa.dupe(u64, self.total_tokens);
        errdefer self.gpa.free(total_tokens);
        const doc_counts = try self.gpa.dupe(u32, self.doc_counts);
        errdefer self.gpa.free(doc_counts);
        try self.mn.segments.append(self.gpa, .{
            .id = segid,
            .num_docs = self.mem_docs,
            .has_offsets = self.mn.schema.hasOffsets(),
            .has_string_values = self.mn.schema.numStringValues() > 0,
            .has_numeric_lists = self.mn.schema.numNumericLists() > 0,
            .has_vector_graph = build_vector_graph,
            .deleted = 0,
            .total_tokens = total_tokens,
            .doc_counts = doc_counts,
        });
        self.pending_deletes.invalidateReader();
        self.resetMemtable();
    }

    pub fn flushPendingDeletes(self: *IndexWriter) !void {
        if (self.failed) return error.WriterFailed;
        if (self.pending_deletes.isEmpty()) {
            self.pending_deletes.invalidateReader();
            return;
        }
        self.pending_deletes.invalidateReader();
        const GenEntry = struct { seg_idx: usize, generation: u32 };
        var dirty: std.ArrayList(GenEntry) = .empty;
        defer dirty.deinit(self.gpa);
        for (self.mn.segments.items, 0..) |meta, idx| {
            if (self.pending_deletes.staged.getPtr(meta.id) != null) {
                try dirty.append(self.gpa, .{
                    .seg_idx = idx,
                    .generation = try self.nextDeletionGeneration(meta),
                });
            }
        }
        var stamp: u64 = 0;
        if (dirty.items.len != 0) {
            while (stamp == 0) std.Io.random(self.io, std.mem.asBytes(&stamp));
        }
        errdefer self.requireRollback();
        for (dirty.items) |entry| {
            const meta = self.mn.segments.items[entry.seg_idx];
            const bm = self.pending_deletes.staged.getPtr(meta.id).?;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.gpa);
            try bm.serialize(&out, self.gpa);
            var name_buf: [32]u8 = undefined;
            const ext = try std.fmt.bufPrint(&name_buf, "del.{d}", .{entry.generation});
            try self.dir.writeSegmentFile(meta.idSlice(), ext, out.items);
            var next = meta;
            next.del_gen = entry.generation;
            next.del_stamp = stamp;
            next.deleted = bm.deleted_count;
            try integrity_mod.writeDerived(self.gpa, &self.dir, &next, &meta, &self.mn.schema);
        }
        try execution_mod.charge(0);
        for (dirty.items) |entry| {
            const meta = &self.mn.segments.items[entry.seg_idx];
            const bm = self.pending_deletes.staged.getPtr(meta.id).?;
            meta.del_gen = entry.generation;
            meta.del_stamp = stamp;
            meta.deleted = bm.deleted_count;
        }
        self.pending_deletes.clear(self.gpa);
    }

    fn mergeEligible(self: *IndexWriter) !void {
        try self.flushPendingDeletes();
        try merge_mod.maybeMerge(.{ .gpa = self.gpa, .io = self.io, .dir = &self.dir, .schema = &self.mn.schema, .segments = &self.mn.segments });
    }

    fn maintainFlushedSegments(self: *IndexWriter) !void {
        try self.mergeEligible();
    }

    /// 현재 상태를 커밋: 잔여 flush → (머지) → 매니페스트 원자 교체 → GC.
    pub fn commit(self: *IndexWriter) !void {
        if (self.failed) return error.WriterFailed;
        errdefer self.requireRollback();
        try self.flushSegment();
        try self.flushPendingDeletes();
        try self.mergeEligible();
        try self.publishCurrentManifest();
    }

    /// Completes immutable files and fixes one encoded root before any authority
    /// publishes it. The writer continues to own the candidate manifest and files.
    fn prepareCurrentCommit(self: *IndexWriter) !PreparedCommit {
        var next_verified: std.AutoHashMapUnmanaged(LedgerKey, void) = .empty;
        errdefer next_verified.deinit(self.gpa);
        try next_verified.ensureTotalCapacity(self.gpa, @intCast(self.mn.segments.items.len));
        for (self.mn.segments.items) |*meta| {
            const lkey = LedgerKey{
                .id = meta.id,
                .del_gen = meta.del_gen,
                .column_view_stamp = meta.column_view_stamp,
                .del_stamp = meta.del_stamp,
            };
            if (!self.verified_ledgers.contains(lkey)) {
                try integrity_mod.write(self.gpa, &self.dir, meta, &self.mn.schema);
            }
            next_verified.putAssumeCapacity(lkey, {});
        }
        var image = try manifest_mod.prepareView(self.gpa, self.mn.view());
        errdefer image.deinit();
        try self.dir.syncImmutableNames();
        self.verified_ledgers.deinit(self.gpa);
        self.verified_ledgers = next_verified;
        return .{ .writer = self, .image = image };
    }

    /// Embedded publication authority. After atomic manifest replacement,
    /// reclamation is status-only and cannot undo publication.
    fn publishEmbedded(self: *IndexWriter, prepared: *PreparedCommit) !void {
        std.debug.assert(prepared.writer == self);
        try self.dir.publishManifestPrepared(prepared.image.bytes);
        prepared.completed = true;
        self.gc();
    }

    fn publishCurrentManifest(self: *IndexWriter) !void {
        var prepared = try self.prepareCurrentCommit();
        defer prepared.deinit();
        try self.publishEmbedded(&prepared);
    }

    /// Analyzed OR deletion. Visibility changes on commit or a new NRT snapshot.
    /// Field/UTF-8/analysis preflight errors are recoverable; after delegation to
    /// deleteQuery, every error requires rollback even when matching changes nothing.
    pub fn deleteTerm(self: *IndexWriter, field_name: []const u8, term: []const u8) !usize {
        if (self.failed) return error.WriterFailed;
        const fid = self.mn.schema.fieldByName(field_name) orelse return error.UnknownField;
        if (self.mn.schema.field(fid).type == .vector or self.mn.schema.field(fid).type.isNumeric()) return error.NotText;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const def = self.mn.schema.field(fid);
        if (!std.unicode.utf8ValidateSlice(term)) return error.InvalidUtf8;
        const tokens = try analysis.tokenizeAll(arena, &(try self.mn.schema.configureAnalyzer(arena, def)), term);
        const clauses = try arena.alloc(search_mod.Node, tokens.len);
        for (tokens, clauses) |token, *node| node.* = .{ .term = .{ .field = fid, .term = token.text } };
        return self.deleteQuery(.{ .root = .{ .boolean = .{ .shoulds = clauses } } });
    }

    /// Exact indexed term deletion, without analysis.
    /// Field/term validation errors are recoverable; deleteQuery's failure contract
    /// applies once validation succeeds.
    pub fn deleteExactTerm(self: *IndexWriter, field_name: []const u8, term: []const u8) !usize {
        if (self.failed) return error.WriterFailed;
        const fid = self.mn.schema.fieldByName(field_name) orelse return error.UnknownField;
        const fdef = self.mn.schema.field(fid);
        if (fdef.type == .vector or fdef.type.isNumeric()) return error.NotText;
        try validateIndexedTerm(term);
        if (!fdef.indexed) return self.deleteQuery(.{ .root = .{ .term = .{ .field = fid, .term = term } } });
        errdefer self.requireRollback();
        try self.flushSegment();
        if (self.pending_deletes.cached_reader == null) {
            self.pending_deletes.cached_reader = try reader_mod.IndexReader.openSnapshot(self.gpa, self.io, &self.dir, &self.mn);
        }
        const snapshot = &self.pending_deletes.cached_reader.?;
        var deleted: usize = 0;
        var decode_buf: [posting_codec.postings_block_len]u32 = undefined;
        var delete_scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer delete_scratch.deinit();
        for (snapshot.segments) |*seg| {
            try execution_mod.charge(1);
            const postings_offset = (try seg.term_dict.lookup(fid, term)) orelse continue;
            _ = delete_scratch.reset(.retain_capacity);
            var it = try posting_codec.PostingsIterator.initMembershipSourceWithDecodeBuffer(
                delete_scratch.allocator(),
                seg.idx_reader.byteSource(),
                seg.pos_reader.byteSource(),
                postings_offset,
                fdef.positions,
                &decode_buf,
            );
            if (it.df > seg.meta.num_docs) return error.CorruptFile;
            it.doc_limit = seg.meta.num_docs;
            while (try it.nextDocs()) |docs| {
                for (docs) |doc| {
                    if (seg.isDeleted(doc)) continue;
                    const gop = try self.pending_deletes.staged.getOrPut(self.gpa, seg.meta.id);
                    if (!gop.found_existing) {
                        errdefer _ = self.pending_deletes.staged.remove(seg.meta.id);
                        gop.value_ptr.* = if (seg.del) |old| deletion_codec.DelBitmap{
                            .num_docs = old.num_docs,
                            .deleted_count = old.deleted_count,
                            .bits = try self.gpa.dupe(u8, old.bits),
                        } else try deletion_codec.DelBitmap.init(self.gpa, seg.meta.num_docs);
                    }
                    const bm = gop.value_ptr;
                    if (!bm.isDeleted(doc)) {
                        bm.deleteDoc(doc);
                        deleted += 1;
                        self.pending_deletes.pending_count += 1;
                    }
                }
            }
        }
        try execution_mod.charge(0);
        return deleted;
    }

    fn validateIndexedTerm(term: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(term)) return error.InvalidUtf8;
        if (term.len > term_dict_codec.max_term_len) return error.TermTooLong;
    }

    fn nextDeletionGeneration(self: *IndexWriter, meta: segment_mod.SegmentMeta) !u32 {
        var candidate = meta;
        var name: [96]u8 = undefined;
        while (candidate.del_gen < std.math.maxInt(u32)) {
            try execution_mod.charge(1);
            candidate.del_gen += 1;
            const bitmap = try std.fmt.bufPrint(&name, "del.{d}", .{candidate.del_gen});
            if (try self.dir.segmentFileExists(meta.idSlice(), bitmap)) continue;
            // Rollback GC is best effort. Neither a bitmap nor its ledger may
            // reuse an abandoned immutable name, even if only one survived.
            if (try self.dir.segmentFileExists(meta.idSlice(), try candidate.ledgerExt(&name))) continue;
            return candidate.del_gen;
        }
        return error.GenerationOverflow;
    }

    /// Delete every live match from the current writer snapshot, including pending documents.
    /// Later inserts are unaffected. Commit/new NRT publishes the changes; existing readers
    /// keep their snapshot. Every error after the failed-state check requires rollback,
    /// including snapshot/query preparation and matching. No deletion metadata is adopted
    /// on failure, but prior maintenance or pending-document flush may change the writer
    /// view and partial files may remain. This call does not publish a durable commit.
    pub fn deleteQuery(self: *IndexWriter, query: search_mod.Query) !usize {
        if (self.failed) return error.WriterFailed;
        errdefer self.requireRollback();
        try self.flushSegment();
        if (self.pending_deletes.cached_reader == null) {
            self.pending_deletes.cached_reader = try reader_mod.IndexReader.openSnapshot(self.gpa, self.io, &self.dir, &self.mn);
        }
        const snapshot = &self.pending_deletes.cached_reader.?;
        const Collector = struct {
            gpa: Allocator,
            segments: []segment_reader_mod.SegmentReader,
            pending: *PendingDeletes,
            deleted: usize = 0,

            pub fn visit(c: *@This(), ord: usize, doc: u32) !void {
                const seg = &c.segments[ord];
                const gop = try c.pending.staged.getOrPut(c.gpa, seg.meta.id);
                if (!gop.found_existing) {
                    errdefer _ = c.pending.staged.remove(seg.meta.id);
                    gop.value_ptr.* = if (seg.del) |old| deletion_codec.DelBitmap{
                        .num_docs = old.num_docs,
                        .deleted_count = old.deleted_count,
                        .bits = try c.gpa.dupe(u8, old.bits),
                    } else try deletion_codec.DelBitmap.init(c.gpa, seg.meta.num_docs);
                }
                const bm = gop.value_ptr;
                if (!bm.isDeleted(doc)) {
                    bm.deleteDoc(doc);
                    c.deleted += 1;
                    c.pending.pending_count += 1;
                }
            }
        };
        var collector = Collector{ .gpa = self.gpa, .segments = snapshot.segments, .pending = &self.pending_deletes };
        try snapshot.visitMatchingDocs(self.gpa, query, &collector);
        try execution_mod.charge(0);
        return collector.deleted;
    }

    /// Exact-term deletion then insert, visible together in new NRT/commit on success.
    /// Term/field/document preflight errors are recoverable. Once deletion starts, any
    /// error requires rollback: deletion may already be adopted if insertion fails.
    pub fn updateEncodedDocument(self: *IndexWriter, field_name: []const u8, term: []const u8, doc: Document) !usize {
        return self.replaceDocument(false, field_name, term, doc);
    }
    pub fn updateDocument(self: *IndexWriter, field_name: []const u8, term: []const u8, doc: public.Document) !usize {
        return self.replaceDocument(true, field_name, term, doc);
    }
    fn replaceDocument(self: *IndexWriter, comptime is_typed: bool, field_name: []const u8, term: []const u8, doc: anytype) !usize {
        if (self.failed) return error.WriterFailed;
        try validateIndexedTerm(term);
        const fid = self.mn.schema.fieldByName(field_name) orelse return error.UnknownField;
        const field_type = self.mn.schema.field(fid).type;
        if (field_type == .vector or field_type.isNumeric()) return error.NotText;
        var prepared = if (is_typed) try document_mod.Prepared.initTyped(self.gpa, &self.mn.schema, doc) else try document_mod.Prepared.init(self.gpa, &self.mn.schema, doc);
        defer prepared.deinit();
        errdefer self.requireRollback();
        const deleted = try self.deleteExactTerm(field_name, term);
        // The same input was checked before deletion. Keep the cancellation
        // boundary, but do not allocate/reparse it a second time after mutation.
        try execution_mod.charge(0);
        try self.addPreparedDocument(&prepared);
        return deleted;
    }

    /// Join/discard pending maintenance and reload the current disk manifest, discarding
    /// uncommitted writer changes. Only a successful reload clears failed; a read error
    /// leaves its prior value unchanged. A previously published uncertain commit remains.
    /// Reclamation is best effort (gc_failure); existing reader snapshots stay valid.
    /// An indexing queue must be closed/joined before calling this.
    pub fn rollback(self: *IndexWriter) !void {
        const recovered = try recoverPublished(self.gpa, &self.dir, self.mn.schema.providers.items);
        self.pending_deletes.clear(self.gpa);
        self.verified_ledgers.clearRetainingCapacity();
        self.resetMemtable();
        self.mn.deinit();
        self.mn = recovered;
        self.failed = false;
        self.gc();
    }

    /// In-process NRT snapshot; flushes without publishing a commit.
    /// Any flush/open error requires rollback. Caller owns the returned reader; existing
    /// snapshots survive later writer changes, rollback and writer destruction.
    pub fn reader(self: *IndexWriter) !reader_mod.IndexReader {
        if (self.failed) return error.WriterFailed;
        errdefer self.requireRollback();
        try self.flushSegment();
        try self.flushPendingDeletes();
        return try reader_mod.IndexReader.openSnapshot(self.gpa, self.io, &self.dir, &self.mn);
    }

    /// Append-only callers may reuse already sealed SegmentBase leases. Only
    /// the not-yet-opened segment suffix is cloned, checksummed and mapped.
    pub fn readerAppendRunSuffix(self: *IndexWriter, namespace: [32]u8, first: usize) !reader_mod.IndexReader {
        if (self.failed) return error.WriterFailed;
        errdefer self.requireRollback();
        try self.flushSegment();
        try self.flushPendingDeletes();
        if (first > self.mn.segments.items.len) return error.InvalidTrackedState;
        var captured = manifest_mod.Manifest{ .gpa = self.gpa, .schema = try self.mn.schema.clone(self.gpa) };
        var transferred = false;
        defer if (!transferred) captured.deinit();
        captured.segments = try segment_mod.SegmentMeta.cloneList(self.gpa, self.mn.segments.items[first..]);
        transferred = true;
        var opened = try reader_mod.IndexReader.openOwnedSnapshotBound(self.io, &self.dir, captured, .{ .run = namespace });
        errdefer opened.deinit();
        for (opened.segments) |*segment| try integrity_mod.writeOpened(self.gpa, &self.dir, segment, &opened.schema);
        return opened;
    }

    /// 모든 세그먼트를 하나로 강제 병합.
    /// Publishes a durable manifest and has commit's returned-error/uncertain-publication
    /// contract. Post-publication GC failure is status only.
    pub fn optimize(self: *IndexWriter) !void {
        if (self.failed) return error.WriterFailed;
        errdefer self.requireRollback();
        try self.flushSegment();
        try self.flushPendingDeletes();
        try merge_mod.optimizeSegments(.{ .gpa = self.gpa, .io = self.io, .dir = &self.dir, .schema = &self.mn.schema, .segments = &self.mn.segments });
        try self.publishCurrentManifest();
    }

    /// 매니페스트가 참조하지 않는 세그먼트 파일 삭제 (머지/크래시 잔여물 정리).
    fn gc(self: *IndexWriter) void {
        _ = self.collectGarbage() catch {};
    }

    /// Serialized owner only. Protects both the published commit and pending writer state.
    pub fn collectGarbage(self: *IndexWriter) !usize {
        if (self.failed) return error.GarbageCollectionDeferred;
        const count = self.gcChecked() catch |err| {
            self.gc_failure = err;
            return err;
        };
        self.gc_failure = null;
        return count;
    }

    fn references(meta: segment_mod.SegmentMeta, segid: []const u8, ext: []const u8) bool {
        if (!std.mem.eql(u8, meta.idSlice(), segid)) return false;
        var buffer: [96]u8 = undefined;
        if (std.mem.startsWith(u8, ext, "cv.")) {
            const data_ext = if (std.mem.endsWith(u8, ext, ".fi")) ext[0 .. ext.len - 3] else ext;
            for (meta.column_views) |ref| {
                if (ref.base != 0 and std.mem.eql(u8, data_ext, ref.ext(&buffer, ref.base) catch return true)) return true;
                if (ref.delta != 0 and std.mem.eql(u8, data_ext, ref.ext(&buffer, ref.delta) catch return true)) return true;
            }
            return false;
        }
        if (std.mem.startsWith(u8, ext, "check.")) return std.mem.eql(u8, ext, meta.ledgerExt(&buffer) catch return true);
        if (std.mem.startsWith(u8, ext, "del.")) return (std.fmt.parseInt(u32, ext[4..], 10) catch return true) == meta.del_gen;
        return true;
    }

    fn gcChecked(self: *IndexWriter) !usize {
        // The worker owns immutable input generations and unpublished output names.
        // Keep both until join/publication; also retains the last committed inputs.
        var guard = try self.dir.snapshotGuard(.exclusive);
        defer guard.deinit();
        var committed = (try manifest_mod.readWithProviders(self.gpa, &self.dir, self.mn.schema.providers.items)) orelse return error.IndexNotFound;
        defer committed.deinit();
        const names = try self.dir.listSegmentFiles(self.gpa);
        defer {
            for (names) |n| self.gpa.free(n);
            self.gpa.free(names);
        }
        var reclaimed: usize = 0;
        for (names) |name| {
            // listSegmentFiles는 segments/ 디렉토리를 열어 순회하므로 이름은
            // "<segid>.<ext>" 형태다. del.<gen>의 gen은 ext에 포함된다.
            const dot = std.mem.indexOfScalar(u8, name, '.') orelse continue;
            const segid = name[0..dot];
            const ext = name[dot + 1 ..];
            // The memtable streams stored fields/offsets before its metadata is
            // appended to mn. Keep those open files until flush or rollback.
            if (self.output) |output| {
                const pending = output.id;
                if (std.mem.eql(u8, &pending, segid)) continue;
            }
            var referenced = false;
            for (self.mn.segments.items) |s| {
                if (references(s, segid, ext)) {
                    referenced = true;
                    break;
                }
            }
            if (!referenced) for (committed.segments.items) |s| {
                if (references(s, segid, ext)) {
                    referenced = true;
                    break;
                }
            };
            if (!referenced) {
                try self.dir.deleteSegmentFileChecked(segid, ext);
                reclaimed += 1;
            }
        }
        return reclaimed;
    }
};

/// Shared canonical numeric conversion used by indexing, parsing and updates.
pub const parseNumeric = typed_values_mod.parseNumeric;

test "writer snapshot and match failures require rollback without adopting requested changes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    _ = try schema.addField(.{ .name = "number", .type = .u64, .fast = true });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 1, .metric = .dot, .vector_index = .{ .algorithm = .flat } });
    var writer = try IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    const document: Document = .{
        .fields = &.{ .{ .field_id = 0, .value = "alpha" }, .{ .field_id = 1, .value = "1" } },
        .vectors = &.{.{ .field_id = 2, .values = &.{1} }},
    };
    try writer.addEncodedDocument(document);
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    const invalid: search_mod.Query = .{ .root = .{ .exists = 99 } };
    const Fault = struct {
        calls: usize = 0,
        fn check(ctx: *anyopaque, phase: Directory.Phase) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (phase == .segment_created) {
                self.calls += 1;
                return error.InjectedIoFailure;
            }
        }
    };
    for ([_]bool{ false, true }) |fail_snapshot| {
        try writer.addEncodedDocument(document);
        var fault = Fault{};
        if (fail_snapshot) writer.dir.fault = .{ .ctx = &fault, .check = Fault.check };
        const result = writer.deleteQuery(invalid);
        writer.dir.fault = null;
        try std.testing.expectError(if (fail_snapshot) error.InjectedIoFailure else error.InvalidQuery, result);
        try std.testing.expectEqual(@as(usize, if (fail_snapshot) 1 else 0), fault.calls);
        try std.testing.expect(writer.failed);
        try std.testing.expectError(error.WriterFailed, writer.commit());
        try std.testing.expectError(error.WriterFailed, writer.reader());
        try std.testing.expectEqual(@as(u64, if (fail_snapshot) 1 else 2), writer.numFlushedLiveDocs());
        for (writer.mn.segments.items) |meta| {
            try std.testing.expectEqual(@as(u32, 0), meta.deleted);
            try std.testing.expectEqual(@as(u64, 0), meta.column_view_stamp);
        }
        var durable = try reader_mod.IndexReader.open(a, io, fixture.path());
        defer durable.deinit();
        try std.testing.expectEqual(@as(u64, 1), durable.numDocs());
        try std.testing.expectEqual(@as(u64, 1), pinned.numDocs());
        try writer.rollback();
        try std.testing.expect(!writer.failed);
        try std.testing.expectEqual(@as(u32, 0), writer.mem_docs);
        try std.testing.expectEqual(@as(u64, 1), writer.numFlushedLiveDocs());
    }
}

test "writer analysis scratch is released after each document" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const input = try a.alloc(u8, 64 * 1024);
    defer a.free(input);
    @memset(input, ' ');
    @memcpy(input[input.len - 5 ..], "ALPHA");
    for ([_][]const u8{ "default", "whitespace" }) |analyzer| {
        var fixture = try TestIndex.init();
        defer fixture.deinit();
        const path = fixture.path();
        var schema = Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = analyzer, .offsets = true });
        var writer = try IndexWriter.create(a, io, path, &schema);
        defer writer.deinit();
        writer.budget = 512 * 1024;
        for (0..32) |_| try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = input }} });
        // Input-sized tokenizer buffers belong to one document. Only postings,
        // term keys and column data should contribute to the retained memtable.
        try std.testing.expectEqual(@as(u32, 32), writer.mem_docs);
        try std.testing.expectEqual(@as(usize, 0), writer.mn.segments.items.len);
        try std.testing.expect(writer.memoryUsage() < 128 * 1024);
        try writer.commit();
        var reader = try reader_mod.IndexReader.open(a, io, path);
        defer reader.deinit();
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try std.testing.expectEqual(@as(u64, 32), try reader.count(scratch.allocator(), .{ .root = .{ .term = .{ .field = 0, .term = "alpha" } } }));
    }
}

test "quantized dense memtables reuse original retained rows" {
    const Probe = struct {
        fn retained(a: Allocator, io: std.Io, quantization: vector_extra_mod.Quantization) !usize {
            var fixture = try TestIndex.init();
            defer fixture.deinit();
            var schema = Schema.init(a);
            defer schema.deinit();
            _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 512, .metric = .dot, .vector_index = .{ .algorithm = .flat, .quantization = quantization } });
            var writer = try IndexWriter.create(a, io, fixture.path(), &schema);
            defer writer.deinit();
            const before = writer.memoryUsage();
            var values: [512]f32 = undefined;
            for (&values, 0..) |*value, dimension| value.* = if (dimension % 2 == 0) 1 else -1;
            try writer.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 0, .values = &values }} });
            const result = writer.memoryUsage() - before;
            try writer.commit();
            try integrity_mod.checkIndex(a, io, fixture.path());
            return result;
        }
    };
    const raw = try Probe.retained(std.testing.allocator, std.testing.io, .none);
    try std.testing.expectEqual(raw, try Probe.retained(std.testing.allocator, std.testing.io, .scalar8));
    try std.testing.expectEqual(raw, try Probe.retained(std.testing.allocator, std.testing.io, .binary));
}

test "writer inline postings promote atomically preserve map moves and release allocation failures" {
    const Case = struct {
        fn moveMap(field: *FieldMem, gpa: Allocator) !void {
            const capacity = field.map.entries.capacity;
            const previous_values = @intFromPtr(field.map.values().ptr);
            // Grow the entry storage itself, rather than relying on a fixed
            // number of inserts or a hash-index-only capacity change.
            try field.map.ensureTotalCapacity(gpa, capacity + 1);
            try std.testing.expect(field.map.entries.capacity > capacity);
            try std.testing.expect(@intFromPtr(field.map.values().ptr) != previous_values);
        }

        fn run(a: Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            var field = FieldMem{};
            defer field.deinit(a);
            var text: [32]u8 = undefined;
            for (0..8) |term_id| {
                const key = try std.fmt.bufPrint(&text, "term{d}", .{term_id});
                try field.add(arena.allocator(), a, key, 0, 0, true);
            }
            try moveMap(&field, a);
            // Reacquire each view after the value storage has actually moved.
            // Singleton postings retain no pointers into the old map allocation.
            try std.testing.expectEqual(@as(usize, 0), field.arena.memoryUsage());
            for (field.map.values()) |*term| {
                try std.testing.expect(std.meta.activeTag(term.*) == .small);
                const posting = term.small.view();
                try std.testing.expectEqualSlices(u32, &.{0}, posting.docids);
                try std.testing.expectEqualSlices(u32, &.{1}, posting.freqs);
                try std.testing.expectEqualSlices(u32, &.{0}, posting.positions);
            }
            // Interleaved lists force posting growth; previous buffers must be
            // freed by the underlying allocator rather than retained by arena.
            for (1..33) |doc| for (0..8) |term_id| {
                const key = try std.fmt.bufPrint(&text, "term{d}", .{term_id});
                try field.add(arena.allocator(), a, key, @intCast(doc), 2, true);
                try field.add(arena.allocator(), a, key, @intCast(doc), 5, true);
            };
            // Moving promoted values must preserve their owned document and
            // position arrays and leave one owner for reset/failure cleanup.
            try moveMap(&field, a);
            var pos_scratch: std.ArrayList(u32) = .empty;
            defer pos_scratch.deinit(a);
            for (field.map.values()) |value| {
                try std.testing.expect(std.meta.activeTag(value) == .multiple);
                var rows = value.multiple.rows(&field.arena, true, &pos_scratch, a);
                for (0..33) |i| {
                    const row = (try rows.next()).?;
                    try std.testing.expectEqual(i, row.doc);
                    try std.testing.expectEqual(@as(u32, if (i == 0) 1 else 2), row.frequency);
                    try std.testing.expectEqualSlices(u32, if (i == 0) &.{0} else &.{ 2, 5 }, row.positions);
                }
                try std.testing.expect((try rows.next()) == null);
            }
            const capacity_bytes = field.arena.memoryUsage();
            try std.testing.expect(capacity_bytes > 0 and capacity_bytes <= posting_buffer.PostingArena.min_chunk_bytes + 256);
            for (0..3) |_| try field.add(arena.allocator(), a, "without_positions", 0, 0, false);
            try std.testing.expectEqual(capacity_bytes, field.arena.memoryUsage());
            const without_pos_idx = field.map.keys().len - 1;
            try std.testing.expectEqualStrings("without_positions", field.map.keys()[without_pos_idx]);
            const inline_term = field.map.values()[without_pos_idx];
            try std.testing.expect(std.meta.activeTag(inline_term) == .small);
            try std.testing.expectEqual(@as(u32, 3), inline_term.small.freqs[0]);
            try field.add(arena.allocator(), a, "without_positions", 4, 0, false);
            try std.testing.expectEqual(capacity_bytes, field.arena.memoryUsage());
            const frequency_only = field.map.values()[without_pos_idx];
            const posting = frequency_only.small.view();
            try std.testing.expectEqualSlices(u32, &.{ 0, 4 }, posting.docids);
            try std.testing.expectEqualSlices(u32, &.{ 3, 1 }, posting.freqs);
            try std.testing.expectEqual(@as(usize, 0), posting.positions.len);
            try std.testing.expect(frequency_only == .small);
        }
    };
    try Case.run(std.testing.allocator);
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Case.run, .{});
}

test "writer map backing accounts current allocations across index widths and releases before keys" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var tracked = std.testing.FailingAllocator.init(a, .{});
    const gpa = tracked.allocator();
    var field = FieldMem{};
    defer field.deinit(gpa);
    // Cover no index, the first index, and both index-width transitions. The
    // tracking allocator observes actual requests, independently of the formula.
    for ([_]usize{ 0, 1, 4, 5, 153, 154, 39321, 39322 }) |capacity| {
        try field.map.ensureTotalCapacity(gpa, capacity);
        try std.testing.expectEqual(tracked.allocated_bytes - tracked.freed_bytes, field.memoryUsage() - @sizeOf(FieldMem));
    }
    var caller_key = [_]u8{ 'k', 'e', 'y' };
    try field.add(arena.allocator(), gpa, &caller_key, 0, 3, true);
    @memset(&caller_key, 'x');
    const key = field.map.keys()[0];
    try field.add(arena.allocator(), gpa, "key", 1, 7, true);
    try std.testing.expectEqual(tracked.allocated_bytes - tracked.freed_bytes, field.memoryUsage() - @sizeOf(FieldMem));
    field.deinit(gpa);
    try std.testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
    try std.testing.expectEqual(@as(usize, @sizeOf(FieldMem)), field.memoryUsage());
    try std.testing.expectEqualStrings("key", key);
    // reset/reuse starts with no retained map allocation; keys still belong to
    // the arena, which the owning writer resets only after FieldMem.deinit.
    try field.add(arena.allocator(), gpa, "next", 0, 0, false);
    try std.testing.expectEqual(tracked.allocated_bytes - tracked.freed_bytes, field.memoryUsage() - @sizeOf(FieldMem));
}

test "writer posting capacity participates in flush budget and reset reuse" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    const path = fixture.path();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const document = Document{ .fields = &.{.{ .field_id = 0, .value = "alpha" }} };
    try writer.addEncodedDocument(document);
    try std.testing.expectEqual(@as(usize, 0), writer.field_mem[0].?.arena.memoryUsage());
    const usage_before_growth = writer.memoryUsage();
    const field = writer.field_mem[0].?;
    const field_before_growth = field.memoryUsage();
    try field.map.ensureTotalCapacity(a, field.map.entries.capacity + 1);
    try std.testing.expect(field.memoryUsage() > field_before_growth);
    try std.testing.expectEqual(usage_before_growth + field.memoryUsage() - field_before_growth, writer.memoryUsage());
    try writer.addEncodedDocument(document);
    writer.budget = writer.memoryUsage() + 1;
    writer.next_capacity_check = 0;
    // The third document promotes this term. No new map entry or term key is
    // added, so arena-only accounting would overlook this capacity increase.
    try writer.addEncodedDocument(document);
    try std.testing.expectEqual(@as(usize, 1), writer.mn.segments.items.len);
    try std.testing.expectEqual(@as(u32, 0), writer.mem_docs);
    try std.testing.expect(writer.field_mem[0] == null);
    writer.budget = default_memtable_budget;
    try writer.addEncodedDocument(document);
    try std.testing.expectEqual(@as(usize, 0), writer.field_mem[0].?.arena.memoryUsage());
    try writer.rollback();
    try std.testing.expect(writer.field_mem[0] == null);
    try writer.addEncodedDocument(document);
    try writer.commit();
    var reader = try reader_mod.IndexReader.open(a, io, path);
    defer reader.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    try std.testing.expectEqual(@as(u64, 1), try reader.count(scratch.allocator(), .{ .root = .{ .term = .{ .field = 0, .term = "alpha" } } }));
}

test "writer inline posting promotion leaves the original after each allocation failure" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |same_doc| {
        var allocation: usize = 0;
        while (true) : (allocation += 1) {
            var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = allocation });
            var posting_arena: posting_buffer.PostingArena = .{};
            defer posting_arena.deinit(failing.allocator());
            var value: TermData = .empty;
            var pos_scratch: std.ArrayList(u32) = .empty;
            defer pos_scratch.deinit(a);
            try value.append(&posting_arena, failing.allocator(), 7, 11, true);
            const extra = [_]u32{ 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23 };
            if (value.appendDocument(&posting_arena, failing.allocator(), if (same_doc) 7 else 9, extra.len, &extra, true)) |_| {
                var rows = value.multiple.rows(&posting_arena, true, &pos_scratch, a);
                const first = (try rows.next()).?;
                try std.testing.expectEqual(@as(u32, 7), first.doc);
                try std.testing.expectEqual(@as(u32, if (same_doc) 13 else 1), first.frequency);
                try std.testing.expectEqual(@as(u32, 11), first.positions[0]);
                if (same_doc) {
                    try std.testing.expectEqualSlices(u32, &extra, first.positions[1..]);
                } else {
                    const next = (try rows.next()).?;
                    try std.testing.expectEqual(@as(u32, 9), next.doc);
                    try std.testing.expectEqual(@as(u32, 12), next.frequency);
                    try std.testing.expectEqualSlices(u32, &extra, next.positions);
                }
                try std.testing.expect((try rows.next()) == null);
                break;
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
            const unchanged = value.small.view();
            try std.testing.expectEqualSlices(u32, &.{7}, unchanged.docids);
            try std.testing.expectEqualSlices(u32, &.{1}, unchanged.freqs);
            try std.testing.expectEqualSlices(u32, &.{11}, unchanged.positions);
            try std.testing.expectEqual(@as(usize, 0), posting_arena.memoryUsage());
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}

test "ZS-362 flushSegment failed check, stats OOM rollback, vector_datatype preflight, and doc_arena accounting" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();

    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "v16", .type = .vector, .dimensions = 2, .metric = .cosine, .vector_datatype = .float16, .stored = true });
    _ = try schema.addField(.{ .name = "v8", .type = .vector, .dimensions = 2, .metric = .cosine, .vector_datatype = .uint8, .stored = true });
    _ = try schema.addField(.{ .name = "sp16", .type = .vector, .vector_kind = .sparse, .metric = .dot, .vector_datatype = .float16, .stored = true });
    _ = try schema.addField(.{ .name = "body", .type = .text, .stored = true });

    var writer = try IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();

    // 1. Preflight rejects invalid float16 overflow & uint8 zero-norm cosine BEFORE poisoning writer.
    try std.testing.expectError(error.InvalidVector, writer.addDocument(.{
        .fields = &.{.{ .field = 0, .value = .{ .vector = .{ .dense = &.{ std.math.floatMax(f32), 1 } } } }},
    }));
    try std.testing.expect(!writer.failed);
    try std.testing.expectError(error.InvalidVector, writer.addDocument(.{
        .fields = &.{.{ .field = 1, .value = .{ .vector = .{ .dense = &.{ 0.5, 0.5 } } } }},
    }));
    try std.testing.expect(!writer.failed);
    try std.testing.expectError(error.InvalidVector, writer.addDocument(.{
        .fields = &.{.{ .field = 2, .value = .{ .vector = .{ .sparse = .{ .indices = &.{1}, .values = &.{std.math.floatMax(f32)} } } } }},
    }));
    try std.testing.expect(!writer.failed);
    try std.testing.expectError(error.InvalidVector, writer.addEncodedDocument(.{
        .fields = &.{.{ .field_id = 1, .value = "[0.4, 0.9]" }},
    }));
    try std.testing.expect(!writer.failed);

    // Valid document still succeeds cleanly after rejected inputs.
    try writer.addDocument(.{
        .fields = &.{
            .{ .field = 0, .value = .{ .vector = .{ .dense = &.{ 1.5, -0.5 } } } },
            .{ .field = 1, .value = .{ .vector = .{ .dense = &.{ 2.9, 10.1 } } } },
            .{ .field = 2, .value = .{ .vector = .{ .sparse = .{ .indices = &.{1}, .values = &.{2.5} } } } },
            .{ .field = 3, .value = .{ .string = "healthy" } },
        },
    });
    try writer.commit();

    // 2. memoryUsage includes doc_arena capacity and resetMemtable frees >1 MiB doc_arena slabs.
    const big = try writer.doc_arena.allocator().alloc(u8, 2 * 1024 * 1024);
    @memset(big, 0);
    try std.testing.expect(writer.memoryUsage() >= 2 * 1024 * 1024);
    writer.resetMemtable();
    try std.testing.expectEqual(@as(usize, 0), writer.doc_arena.queryCapacity());

    // 2b. addValidatedDocument triggering auto-flush (>1 MiB doc_arena) must not UAF/double-free.
    {
        var af_fixture = try TestIndex.init();
        defer af_fixture.deinit();
        var af_schema = Schema.init(a);
        defer af_schema.deinit();
        _ = try af_schema.addField(.{ .name = "body", .type = .text, .stored = true });
        _ = try af_schema.addField(.{ .name = "v", .type = .vector, .dimensions = 2, .metric = .dot, .stored = true });
        var af_writer = try IndexWriter.create(a, io, af_fixture.path(), &af_schema);
        defer af_writer.deinit();
        af_writer.budget = 1024 * 1024;
        // Pre-seed doc_arena with >1 MiB slab so auto-flush runs while Prepared borrows it.
        const seed_slab = try af_writer.doc_arena.allocator().alloc(u8, 1200 * 1024);
        @memset(seed_slab, 'a');
        try af_writer.addValidatedDocument(.{
            .fields = &.{
                .{ .field = 0, .value = .{ .string = "auto flush validated doc" } },
                .{ .field = 1, .value = .{ .vector = .{ .dense = &.{ 1, 2 } } } },
            },
        });
        try std.testing.expectEqual(@as(usize, 0), af_writer.doc_arena.queryCapacity());
        try af_writer.addValidatedDocument(.{
            .fields = &.{
                .{ .field = 0, .value = .{ .string = "second validated doc after flush" } },
                .{ .field = 1, .value = .{ .vector = .{ .dense = &.{ 3, 4 } } } },
            },
        });
        try af_writer.commit();
    }

    // 3. flushSegment checks self.failed even when stats_collector != null and mem_docs == 0.
    var collector: std.ArrayList(segment_stats.SegmentStats) = .empty;
    defer {
        for (collector.items) |*s| s.deinit();
        collector.deinit(a);
    }
    writer.stats_collector = &collector;
    writer.failed = true;
    try std.testing.expectError(error.WriterFailed, writer.flushSegment());
    writer.stats_collector = null;

    // 4. OOM in stats builder.finish / collector.append after flushSegmentWithStats requires rollback.
    var oom_fixture = try TestIndex.init();
    defer oom_fixture.deinit();
    var oom_schema = Schema.init(a);
    defer oom_schema.deinit();
    _ = try oom_schema.addField(.{ .name = "body", .type = .text });
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = std.math.maxInt(usize) });
    var oom_writer = try IndexWriter.create(failing.allocator(), io, oom_fixture.path(), &oom_schema);
    defer oom_writer.deinit();
    var oom_collector: std.ArrayList(segment_stats.SegmentStats) = .empty;
    defer {
        for (oom_collector.items) |*s| s.deinit();
        oom_collector.deinit(failing.allocator());
    }
    oom_writer.stats_collector = &oom_collector;
    try oom_writer.addDocument(.{ .fields = &.{.{ .field = 0, .value = .{ .string = "alpha" } }} });
    // Probe fail indices until flushSegment fails after segment creation (during stats finish/append).
    const base_allocs = failing.alloc_index;
    var hit_stats_oom = false;
    var delta: usize = 0;
    while (delta < 256) : (delta += 1) {
        var f2 = std.testing.FailingAllocator.init(a, .{ .fail_index = std.math.maxInt(usize) });
        var fx2 = try TestIndex.init();
        defer fx2.deinit();
        var w2 = try IndexWriter.create(f2.allocator(), io, fx2.path(), &oom_schema);
        defer w2.deinit();
        var col2: std.ArrayList(segment_stats.SegmentStats) = .empty;
        defer {
            for (col2.items) |*s| s.deinit();
            col2.deinit(f2.allocator());
        }
        w2.stats_collector = &col2;
        try w2.addDocument(.{ .fields = &.{.{ .field = 0, .value = .{ .string = "alpha" } }} });
        const seg_before = w2.mn.segments.items.len;
        f2.fail_index = f2.alloc_index + delta;
        if (w2.flushSegment()) |_| {
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(w2.failed);
            if (w2.mn.segments.items.len > seg_before) hit_stats_oom = true;
        }
    }
    _ = base_allocs;
    try std.testing.expect(hit_stats_oom);
}
