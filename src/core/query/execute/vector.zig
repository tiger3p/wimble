//! Vector candidate collection over borrowed segment views. Request budgets,
//! segment scratch and row scratch retain their distinct existing lifetimes.
const schema_mod = @import("../../model/schema.zig");
const segment_reader_mod = @import("../../index/read/segment_reader.zig");
const search_mod = @import("../model.zig");
const vector_contract = @import("../../vector/search.zig");
const vector_index = @import("../../vector/index.zig");
const execution_mod = @import("../../runtime/execution.zig");
const vectors_mod = @import("../../vector/column.zig");
const query_memory = @import("../../runtime/memory.zig");
const lowering = @import("../prepare/lowering.zig");
const context_mod = @import("../prepare/context.zig");
const extra_mod = @import("../../vector/extra.zig");
const sparse_mod = @import("../../vector/sparse.zig");
const sparse_idf_mod = @import("sparse_idf.zig");
const hnsw_mod = @import("../../vector/hnsw.zig");
const muvera_mod = @import("../../vector/muvera.zig");
const stream_mod = @import("stream.zig");
const presence_mod = @import("../../values/presence.zig");
const payload_index_mod = @import("../../index/read/payload_index.zig");

// Test-only module dependencies.
const test_index = @import("../../testing/index.zig");
const lib_mod = @import("../../root.zig");
const similarity_mod = @import("../score/similarity.zig");
const allocation_test_mod = @import("../../testing/allocations.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

const SegmentReader = segment_reader_mod.SegmentReader;

const Prepared = context_mod.Prepared;

/// Storage datatypes also define the request-side arithmetic representation.
/// The public input remains f32; compact fields prepare one request-owned copy.
fn compactInput(allocator: Allocator, input: vector_contract.Input, datatype: vectors_mod.Datatype) !vector_contract.Input {
    if (datatype == .float32 or input == .sparse) return input;
    return switch (input) {
        .dense => |values| compact: {
            const rounded = try allocator.alloc(f32, values.len);
            for (rounded, values) |*target, value| target.* = try vectors_mod.storedValue(datatype, value);
            break :compact .{ .dense = rounded };
        },
        .multi_dense => |multi| compact: {
            const rounded = try allocator.alloc(f32, multi.values.len);
            for (rounded, multi.values) |*target, value| target.* = try vectors_mod.storedValue(datatype, value);
            break :compact .{ .multi_dense = .{ .values = rounded, .rows = multi.rows } };
        },
        .sparse => input,
    };
}

/// Dense and extended vectors share filtering, not their search/fallback policy.
fn fillVectorEligibility(eligible: *vector_contract.Eligibility, selection: *vector_contract.EligibilityBuilder, scorer: *search_mod.Scorer, execution: *vector_contract.Execution, stats: *vector_index.Stats) !u32 {
    const Sink = struct {
        eligible: *const vector_contract.Eligibility,
        selection: *vector_contract.EligibilityBuilder,
        execution: *vector_contract.Execution,
        stats: *vector_index.Stats,
        base_count: u32 = 0,

        inline fn isDeleted(self: *const @This(), doc: u32) bool {
            if (self.eligible.deleted) |deleted| if (vector_contract.bit(deleted, doc)) return true;
            if (self.eligible.deletion_view) |view| if (view.isDeleted(doc)) return true;
            return false;
        }

        inline fn visit(self: *@This(), doc: u32) !void {
            try self.execution.check();
            self.stats.eligibility_docs_tested += 1;
            if (doc >= self.eligible.docs) return error.CorruptFile;
            if (!self.isDeleted(doc)) self.stats.live_filter_matches += 1;
            if (self.eligible.contains(doc)) {
                try self.selection.add(doc, self.execution);
                self.base_count += 1;
            }
        }

        fn select(self: *@This(), first: u32, bits: stream_mod.Mask) !void {
            if (bits == 0) return;
            // Check once before publishing this bounded batch, with the same
            // successful work and tested-document count as scalar visitation.
            try self.execution.checkMany(@popCount(bits));
            const live = try self.eligible.mask(first, bits);
            var non_deleted = bits;
            if (self.eligible.deleted) |deleted| non_deleted &= ~presence_mod.word(u128, deleted, first);
            if (self.eligible.deletion_view) |view| non_deleted &= ~view.word(u128, first);
            self.stats.live_filter_matches += @popCount(non_deleted);
            self.stats.eligibility_docs_tested += @popCount(bits);
            try self.selection.addMask(first, live, self.execution);
            self.base_count += @popCount(live);
        }

        fn adoptNumericMask(self: *@This(), owned: lowering.RangeScorer.OwnedMask) !void {
            var transferred = false;
            defer if (!transferred) owned.allocator.free(owned.bits);
            if (owned.bits.len != vector_contract.maskBytes(self.eligible.docs)) return error.CorruptFile;
            if (owned.summary) |summary| if (self.eligible.present == null and self.eligible.deleted == null and self.eligible.deletion_view == null and self.eligible.excluded == null and self.eligible.mapped == null and self.eligible.filter == .all) {
                try self.execution.checkMany(summary.count);
                self.stats.eligibility_docs_tested += summary.count;
                self.stats.live_filter_matches += summary.count;
                self.selection.allocator = owned.allocator;
                self.selection.dense = owned.bits;
                self.selection.count = summary.count;
                self.selection.previous = summary.previous;
                self.base_count = summary.count;
                transferred = true;
                return;
            };
            var count: u32 = 0;
            var previous: ?u32 = null;
            var address: usize = 0;
            while (address < self.eligible.docs) : (address += 128) {
                const first: u32 = @intCast(address);
                var matches = presence_mod.word(u128, owned.bits, first);
                if (self.eligible.deleted) |deleted| matches &= ~presence_mod.word(u128, deleted, first);
                if (self.eligible.deletion_view) |view| matches &= ~view.word(u128, first);
                try self.execution.checkMany(@popCount(matches));
                self.stats.eligibility_docs_tested += @popCount(matches);
                self.stats.live_filter_matches += @popCount(matches);
                const live = try self.eligible.mask(first, matches);
                self.base_count += @popCount(live);
                count += @popCount(live);
                if (live != 0) previous = first + (127 - @as(u32, @clz(live)));
                const start = address / 8;
                const bytes = @min(@as(usize, 16), owned.bits.len - start);
                for (owned.bits[start..][0..bytes], 0..) |*byte, i| byte.* = @truncate(live >> @intCast(i * 8));
            }
            // Preserve the builder's existing sparse/dense crossover. Dense
            // filters take the producer allocation; narrow vector presence
            // retains the existing ordered sparse representation.
            if (owned.bits.len <= 32 or count > owned.bits.len / 8) {
                try self.execution.checkMany(count);
                self.selection.allocator = owned.allocator;
                self.selection.dense = owned.bits;
                self.selection.count = count;
                self.selection.previous = previous;
                transferred = true;
            } else {
                address = 0;
                while (address < self.eligible.docs) : (address += 128) {
                    const first: u32 = @intCast(address);
                    try self.selection.addMask(first, presence_mod.word(u128, owned.bits, first), self.execution);
                }
            }
        }

        fn consume(ctx: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var live = block.live;
            while (live != 0) {
                const slot: usize = @ctz(live);
                live &= live - 1;
                try self.visit(block.docs[slot]);
            }
            return .{};
        }

        fn consumeMembership(ctx: *anyopaque, first: u32, bits: stream_mod.Mask) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.select(first, bits);
        }
    };
    var sink = Sink{ .eligible = eligible, .selection = selection, .execution = execution, .stats = stats };
    const exact_mask = if (scorer.native(lowering.RangeScorer)) |range| try range.takeExactNumericMask(selection.allocator) else null;
    if (exact_mask) |owned| {
        try sink.adoptNumericMask(owned);
    } else if (scorer.pure_score and scorer.windowFn != null) {
        // The caller lowered membership demand; pure_score alone does not
        // promise that a score-bearing window avoids eager score work.
        // Reuse bounded windows without opting unrelated lexical scorers into
        // native scored streams and their eager term/slot workspaces.
        var consumer = stream_mod.Consumer{ .context = &sink, .complete = true, .score_demand = .selected, .consume_fn = Sink.consume, .consume_membership_fn = Sink.consumeMembership };
        try stream_mod.windows(scorer, &consumer);
    } else {
        while (try scorer.next()) try sink.visit(scorer.doc());
    }
    eligible.* = selection.view();
    if (eligible.filter == .sparse) stats.sparse_filter_segments += 1 else stats.dense_filter_segments += 1;
    return sink.base_count;
}

const EligibilityKind = enum { dense, extended };

/// Caller-owned storage stays in place through preparation and consumption.
/// A successful constructor returns only a small borrow of this owner.
fn EligibilityStorage(comptime kind: EligibilityKind) type {
    const can_prepare_sparse = kind == .extended;
    return struct {
        membership: vector_contract.Eligibility,
        selection: vector_contract.EligibilityBuilder,
        count: u32,
        base_count: u32,
        sparse: if (can_prepare_sparse) SparsePreparation else void,

        const SparsePreparation = union(enum) {
            fresh,
            posting_count: u64,
            predicate: struct {
                accumulator: sparse_mod.Accumulator,
                range: payload_index_mod.DocumentRange,
            },
        };

        fn init(self: *@This(), scratch: Allocator, seg: *SegmentReader, field: u16) void {
            // Snapshot open checks base presence against vector rows, applies
            // the current overlay/deletions, and counts each live document once.
            // A complete live domain needs no second presence intersection.
            // Address checks and any independent deletion/shadow masks remain.
            // The caller has already resolved a valid vector field.
            const live_count = seg.liveVectorCount(field) catch unreachable;
            self.membership = .{ .docs = seg.meta.num_docs, .present = if (live_count == seg.meta.num_docs) null else seg.vectorPresence(field), .deletion_view = if (seg.del) |*d| d else null };
            self.selection = .{ .allocator = scratch, .docs = seg.meta.num_docs };
            self.count = 0;
            self.base_count = live_count;
            self.sparse = if (can_prepare_sparse) .fresh else {};
        }

        /// Move the numeric producer's allocation into this selection owner.
        /// The caller proves the numeric and live vector document domains agree.
        fn adoptNumericCandidates(self: *@This(), candidates: payload_index_mod.NumericCandidates) void {
            self.selection.count = candidates.count;
            switch (candidates.values) {
                .bitmap => |bits| self.selection.dense = bits,
                .ids => |ids| self.selection.ids = .fromOwnedSlice(@constCast(ids)),
            }
            self.membership = self.selection.view();
        }

        fn deinit(self: *@This()) void {
            // Preserve teardown order: accumulator borrows end before selection.
            if (can_prepare_sparse) switch (self.sparse) {
                .fresh, .posting_count => {},
                .predicate => |*owned| owned.accumulator.deinit(),
            };
            self.selection.deinit();
            self.* = undefined;
        }
    };
}

/// Only successful preparation produces this view. Its owner must not move or
/// deinit until synchronous collection returns, including allocation callbacks.
fn PreparedEligibility(comptime kind: EligibilityKind) type {
    return struct { storage: *EligibilityStorage(kind) };
}

/// Produced only after delta collection and exclusion of shadowed base ids.
/// The preparation owner keeps the membership and its allocation alive.
const BaseEligibility = struct {
    membership: *const vector_contract.Eligibility,
    count: u32,
};

const DenseSearchPlan = union(enum) { exact, ann: vector_index.Field };
const MultiDenseSearchPlan = union(enum) { exact, ann: hnsw_mod.Reader };
const CandidateOutcome = enum { complete, exact_fallback };
const ExactScoring = enum { nearest, scoring_query };

const MuveraPreparedReference = struct {
    values: []f32,
    squared_norm: f64,
    rows: u32,
};

const MuveraQueryState = struct {
    budget: query_memory.Budget,
    base_prep: usize,
    combined_prep: usize,
    references: ?[]MuveraPreparedReference = null,

    fn init(scratch: Allocator, max_bytes: usize, preparation_bytes: ?*const usize) MuveraQueryState {
        const base: usize = if (preparation_bytes) |p| p.* else 0;
        return .{
            .budget = .{ .backing = scratch, .max_bytes = max_bytes, .refund = true },
            .base_prep = base,
            .combined_prep = base,
        };
    }

    fn deinit(self: *MuveraQueryState) void {
        if (self.references) |refs| {
            const a = self.budget.allocator();
            for (refs) |r| a.free(r.values);
            a.free(refs);
            self.references = null;
        }
    }

    fn ensurePrepared(
        self: *MuveraQueryState,
        seg_requested: usize,
        def: schema_mod.FieldDef,
        input: vector_contract.Input,
        scoring_query: ?*const vector_contract.PreparedScoringQuery,
    ) ![]const MuveraPreparedReference {
        if (self.references) |existing| return existing;
        const occupied_before = self.base_prep +| seg_requested;
        self.budget.external = &occupied_before;
        defer {
            self.budget.external = null;
            self.combined_prep = self.base_prep +| self.budget.requested;
        }
        const a = self.budget.allocator();
        var encoder = muvera_mod.Encoder.init(a, def.vector_index.muvera, def.dimensions, def.metric, def.vector_datatype) catch |err| return if (err == error.OutOfMemory and self.budget.limited) error.QueryTooComplex else err;
        defer encoder.deinit(a);
        const ref_count: usize = if (scoring_query) |sq| sq.source.referenceCount() else 1;
        const refs = a.alloc(MuveraPreparedReference, ref_count) catch |err| return if (err == error.OutOfMemory and self.budget.limited) error.QueryTooComplex else err;
        var built: usize = 0;
        errdefer {
            for (refs[0..built]) |r| a.free(r.values);
            a.free(refs);
        }
        for (0..ref_count) |i| {
            const multi = if (scoring_query) |sq| sq.source.referenceAt(i).multi_dense else input.multi_dense;
            const vals = a.alloc(f32, encoder.fde_dims) catch |err| return if (err == error.OutOfMemory and self.budget.limited) error.QueryTooComplex else err;
            encoder.encodeQuery(a, multi, vals) catch |err| {
                a.free(vals);
                return if (err == error.OutOfMemory and self.budget.limited) error.QueryTooComplex else err;
            };
            var sq_norm: f64 = 0;
            for (vals) |v| sq_norm += @as(f64, v) * v;
            refs[i] = .{ .values = vals, .squared_norm = sq_norm, .rows = multi.rows };
            built += 1;
        }
        self.references = refs;
        return refs;
    }
};

fn MuveraCompoundScorer(comptime Distance: type) type {
    return struct {
        query: *const vector_contract.PreparedScoringQuery,
        distances: []const Distance,
        references: []const MuveraPreparedReference,
        field_metric: vectors_mod.Metric,
        fde_dimensions: u16,
        execution: *vector_contract.Execution,

        pub fn score(self: @This(), doc: u32) !f64 {
            return self.scoreWithWork(false, {}, doc);
        }

        pub fn scoreWithLocalWork(self: @This(), work: *execution_mod.LocalWork, doc: u32) !f64 {
            return self.scoreWithWork(true, work, doc);
        }

        inline fn scoreWithWork(self: @This(), comptime local_work: bool, work: if (local_work) *execution_mod.LocalWork else void, doc: u32) !f64 {
            const Similarity = struct {
                distances: []const Distance,
                references: []const MuveraPreparedReference,
                field_metric: vectors_mod.Metric,
                fde_dimensions: u16,
                execution: *vector_contract.Execution,
                work: if (local_work) *execution_mod.LocalWork else void,
                doc: u32,
                pub fn similarityAt(state: @This(), index: usize) !f32 {
                    if (local_work)
                        try state.execution.evaluateLocalWork(state.work)
                    else
                        try state.execution.evaluate();
                    const raw = try state.distances[index].scoreQuery(state.doc);
                    const rows_f: f64 = @floatFromInt(state.references[index].rows);
                    const approx_dot: f64 = if (Distance == hnsw_mod.BinaryQueryDistance)
                        (@as(f64, @floatFromInt(raw)) / @as(f64, @floatFromInt(state.fde_dimensions))) * rows_f
                    else
                        raw;
                    const sim: f64 = if (state.field_metric == .cosine)
                        0.5 * rows_f + 0.5 * approx_dot
                    else
                        approx_dot;
                    return @floatCast(sim);
                }
            };
            return try self.query.score(Similarity{
                .distances = self.distances,
                .references = self.references,
                .field_metric = self.field_metric,
                .fde_dimensions = self.fde_dimensions,
                .execution = self.execution,
                .work = work,
                .doc = doc,
            });
        }
    };
}

const DensePreparedReferences = struct {
    exact: []const vectors_mod.PreparedScorer,
    queries: []const vectors_mod.PreparedQuery = &.{},
};

const DensePreparedQueryScorer = struct {
    query: *const vector_contract.PreparedScoringQuery,
    references: []const vectors_mod.PreparedScorer,
    execution: *vector_contract.Execution,

    pub fn scoreDocument(self: @This(), doc: u32) !f32 {
        if (execution_mod.borrowLocalWork(execution_mod.borrowCurrent())) |borrowed| {
            var work = borrowed;
            defer work.finish();
            return self.scoreDocumentWithWork(true, &work, doc);
        }
        return self.scoreDocumentWithWork(false, {}, doc);
    }

    /// A word consumer already owns the callback-free work scope. Keep this
    /// boundary out of line so heap modes do not duplicate every score formula.
    pub fn scoreDocumentWithLocalWork(self: @This(), work: *execution_mod.LocalWork, doc: u32) !f32 {
        return self.scoreDocumentWithWork(true, work, doc);
    }

    inline fn scoreDocumentWithWork(self: @This(), comptime local_work: bool, work: if (local_work) *execution_mod.LocalWork else void, doc: u32) !f32 {
        const Similarity = struct {
            references: []const vectors_mod.PreparedScorer,
            execution: *vector_contract.Execution,
            work: if (local_work) *execution_mod.LocalWork else void,
            doc: u32,
            pub fn similarityAt(state: @This(), index: usize) !f32 {
                if (local_work)
                    try state.execution.evaluateLocalWork(state.work)
                else
                    try state.execution.evaluate();
                return state.references[index].score(state.doc);
            }
        };
        return self.query.score(Similarity{ .references = self.references, .execution = self.execution, .work = work, .doc = doc });
    }
};

inline fn navigationMetricToSimilarity(metric: vectors_mod.Metric, raw: f64) f64 {
    return switch (metric) {
        .dot => raw,
        .cosine => (1 + std.math.clamp(raw, -1, 1)) / 2,
        .l2, .manhattan => 1 / (1 + @max(-raw, 0)),
    };
}

inline fn binaryNavigationToSimilarity(metric: vectors_mod.Metric, raw: i16, dimensions: u16) f64 {
    const raw_f: f64 = @floatFromInt(raw);
    const dims_f: f64 = @floatFromInt(dimensions);
    return switch (metric) {
        .dot => raw_f,
        .cosine => (1 + std.math.clamp(raw_f / dims_f, -1, 1)) / 2,
        .l2 => 1 / (1 + 2 * @max(dims_f - raw_f, 0)),
        .manhattan => 1 / (1 + @max(dims_f - raw_f, 0)),
    };
}

fn DenseNavigationQueryScorer(comptime Distance: type) type {
    return struct {
        query: *const vector_contract.PreparedScoringQuery,
        references: []const Distance,
        execution: *vector_contract.Execution,

        pub fn score(self: @This(), doc: u32) !f64 {
            return self.scoreWithWork(false, {}, doc);
        }

        pub fn scoreWithLocalWork(self: @This(), work: *execution_mod.LocalWork, doc: u32) !f64 {
            return self.scoreWithWork(true, work, doc);
        }

        inline fn scoreWithWork(self: @This(), comptime local_work: bool, work: if (local_work) *execution_mod.LocalWork else void, doc: u32) !f64 {
            const Similarity = struct {
                references: []const Distance,
                execution: *vector_contract.Execution,
                work: if (local_work) *execution_mod.LocalWork else void,
                doc: u32,
                pub fn similarityAt(state: @This(), index: usize) !f32 {
                    if (local_work)
                        try state.execution.evaluateLocalWork(state.work)
                    else
                        try state.execution.evaluate();
                    const reference = state.references[index];
                    const raw = try reference.scoreQuery(state.doc);
                    const sim = if (Distance == hnsw_mod.BinaryQueryDistance)
                        binaryNavigationToSimilarity(reference.metric, raw, reference.dimensions)
                    else
                        navigationMetricToSimilarity(reference.metric, raw);
                    return @floatCast(sim);
                }
            };
            return try self.query.score(Similarity{ .references = self.references, .execution = self.execution, .work = work, .doc = doc });
        }
    };
}

fn DenseOriginalNavigationRows(comptime metric: vectors_mod.Metric, comptime datatype: vectors_mod.Datatype) type {
    return struct {
        reader: vectors_mod.ImmutableReader,
        field: vectors_mod.Reader.Field,
        query: *const vector_contract.PreparedScoringQuery,
        references: []const vectors_mod.PreparedQuery,
        execution: *vector_contract.Execution,

        fn score(self: @This(), doc: u32) !f64 {
            return self.scoreWithWork(false, {}, doc);
        }

        fn scoreWithLocalWork(self: @This(), work: *execution_mod.LocalWork, doc: u32) !f64 {
            return self.scoreWithWork(true, work, doc);
        }

        inline fn scoreWithWork(self: @This(), comptime local_work: bool, work: if (local_work) *execution_mod.LocalWork else void, doc: u32) !f64 {
            var row_buf: [16384]u8 = undefined;
            const row = try self.reader.readRowBytes(self.field, doc, &row_buf);
            const persisted_norm = if (metric == .cosine) try self.reader.trySquaredNorm(self.field, doc) else 0;
            const Similarity = struct {
                row: []const u8,
                persisted_norm: f64,
                references: []const vectors_mod.PreparedQuery,
                execution: *vector_contract.Execution,
                work: if (local_work) *execution_mod.LocalWork else void,
                pub fn similarityAt(state: @This(), index: usize) !f32 {
                    if (local_work)
                        try state.execution.evaluateLocalWork(state.work)
                    else
                        try state.execution.evaluate();
                    const reference = state.references[index];
                    const raw = try hnsw_mod.scoreOriginalNavigationRow(metric, datatype, false, state.row, reference.values, reference.squared_norm, state.persisted_norm);
                    return @floatCast(navigationMetricToSimilarity(metric, raw));
                }
            };
            return try self.query.score(Similarity{ .row = row, .persisted_norm = persisted_norm, .references = self.references, .execution = self.execution, .work = work });
        }
    };
}

const DenseOriginalNavigationQueryScorer = union(enum) {
    cosine_float32: DenseOriginalNavigationRows(.cosine, .float32),
    dot_float32: DenseOriginalNavigationRows(.dot, .float32),
    l2_float32: DenseOriginalNavigationRows(.l2, .float32),
    manhattan_float32: DenseOriginalNavigationRows(.manhattan, .float32),
    cosine_float16: DenseOriginalNavigationRows(.cosine, .float16),
    dot_float16: DenseOriginalNavigationRows(.dot, .float16),
    l2_float16: DenseOriginalNavigationRows(.l2, .float16),
    manhattan_float16: DenseOriginalNavigationRows(.manhattan, .float16),
    cosine_uint8: DenseOriginalNavigationRows(.cosine, .uint8),
    dot_uint8: DenseOriginalNavigationRows(.dot, .uint8),
    l2_uint8: DenseOriginalNavigationRows(.l2, .uint8),
    manhattan_uint8: DenseOriginalNavigationRows(.manhattan, .uint8),

    pub noinline fn score(self: @This(), doc: u32) !f64 {
        return switch (self) {
            inline else => |rows| rows.score(doc),
        };
    }

    pub noinline fn scoreWithLocalWork(self: @This(), work: *execution_mod.LocalWork, doc: u32) !f64 {
        return switch (self) {
            inline else => |rows| rows.scoreWithLocalWork(work, doc),
        };
    }
};

const SparseQueryScorer = struct {
    query: *const vector_contract.PreparedScoringQuery,
    field: *const extra_mod.Reader.Field,
    execution: *vector_contract.Execution,

    pub fn scoreDocument(self: @This(), doc: u32) !f32 {
        const Similarity = struct {
            source: SparseQueryScorer,
            doc: u32,
            pub fn similarityAt(state: @This(), index: usize) !f32 {
                const input = state.source.query.source.referenceAt(index);
                if (input != .sparse) return error.InvalidVector;
                return state.source.field.scoreControlled(state.doc, input, state.source.execution);
            }
        };
        return self.query.score(Similarity{ .source = self, .doc = doc });
    }
    pub fn score(self: @This(), doc: u32) !f64 {
        return @floatCast(try self.scoreDocument(doc));
    }
};

fn PreparedMultiPayload(comptime scoring_query: bool, comptime metric: vectors_mod.Metric, comptime datatype: vectors_mod.Datatype) type {
    const RowScorer = vectors_mod.PreparedRows(metric, datatype);
    return if (scoring_query) MultiQueryScorer(RowScorer) else MultiNearestScorer(RowScorer);
}

/// Metric and storage layout are properties of one validated field. Keep the
/// runtime choice at preparation/collection boundaries instead of repeating a
/// union dispatch for every document-reference-row score.
fn PreparedMultiScorer(comptime scoring_query: bool) type {
    return union(enum) {
        cosine_float32: PreparedMultiPayload(scoring_query, .cosine, .float32),
        dot_float32: PreparedMultiPayload(scoring_query, .dot, .float32),
        l2_float32: PreparedMultiPayload(scoring_query, .l2, .float32),
        manhattan_float32: PreparedMultiPayload(scoring_query, .manhattan, .float32),
        cosine_float16: PreparedMultiPayload(scoring_query, .cosine, .float16),
        dot_float16: PreparedMultiPayload(scoring_query, .dot, .float16),
        l2_float16: PreparedMultiPayload(scoring_query, .l2, .float16),
        manhattan_float16: PreparedMultiPayload(scoring_query, .manhattan, .float16),
        cosine_uint8: PreparedMultiPayload(scoring_query, .cosine, .uint8),
        dot_uint8: PreparedMultiPayload(scoring_query, .dot, .uint8),
        l2_uint8: PreparedMultiPayload(scoring_query, .l2, .uint8),
        manhattan_uint8: PreparedMultiPayload(scoring_query, .manhattan, .uint8),
    };
}

const PreparedMultiQueryScorer = PreparedMultiScorer(true);

fn MultiReference(comptime RowScorer: type) type {
    return struct { rows: []const RowScorer };
}

fn MultiScorer(comptime RowScorer: type) type {
    return struct {
        const DocumentRows = struct { first: u32, count: u32 };
        const SharedPairGuard = struct {
            execution: *vector_contract.Execution,
            dimensions: usize,
            pub inline fn beforeScore(self: *const @This()) !void {
                try self.execution.evaluate();
                try execution_mod.charge(self.dimensions);
            }
            pub inline fn tryChargeBatch(self: *const @This(), pairs: usize) bool {
                const scope = execution_mod.borrowCurrent();
                if (scope) |s| {
                    // `chargeScope` mutates `s.work` before checking `s.parent`; fall back
                    // to per-pair guarding whenever a parent scope exists to avoid phantom
                    // partial charges on parent failure.
                    if (s.parent != null) return false;
                    if (s.cancelled) |c| if (c.load(.acquire)) return false;
                }
                if (self.execution.options.cancelled) |c| if (c.load(.acquire)) return false;
                const work_units = std.math.mul(usize, pairs, self.dimensions + 1) catch return false;
                if (pairs > self.execution.options.max_distance_evaluations -| self.execution.evaluations) return false;
                if (scope) |s| {
                    if (work_units > s.max_work -| s.work.load(.monotonic)) return false;
                    execution_mod.chargeScope(s, work_units) catch return false;
                }
                self.execution.evaluations += pairs;
                return true;
            }
        };
        const LocalPairGuard = struct {
            execution: *vector_contract.Execution,
            work: *execution_mod.LocalWork,
            dimensions: usize,
            pub inline fn beforeScore(self: *const @This()) !void {
                try self.execution.evaluateLocalWork(self.work);
                try self.work.charge(self.dimensions);
            }
            pub inline fn tryChargeBatch(self: *const @This(), pairs: usize) bool {
                if (self.work.cancelled) |c| if (c.load(.acquire)) return false;
                if (self.execution.options.cancelled) |c| if (c.load(.acquire)) return false;
                const work_units = std.math.mul(usize, pairs, self.dimensions + 1) catch return false;
                if (pairs > self.execution.options.max_distance_evaluations -| self.execution.evaluations) return false;
                if (work_units > self.work.limit -| self.work.used) return false;
                self.work.used += work_units;
                self.execution.evaluations += pairs;
                return true;
            }
        };
        const UncancelledLocalPairGuard = struct {
            execution: *vector_contract.Execution,
            work: *execution_mod.LocalWork,
            dimensions: usize,
            pub inline fn beforeScore(self: *const @This()) !void {
                try self.execution.evaluateAndChargeUncancelledLocalWork(self.work, self.dimensions);
            }
            pub inline fn tryChargeBatch(self: *const @This(), pairs: usize) bool {
                const work_units = std.math.mul(usize, pairs, self.dimensions + 1) catch return false;
                if (pairs > self.execution.options.max_distance_evaluations -| self.execution.evaluations) return false;
                if (work_units > self.work.limit -| self.work.used) return false;
                self.work.used += work_units;
                self.execution.evaluations += pairs;
                return true;
            }
        };
        field: *const extra_mod.Reader.Field,
        row_count: u32,
        references: []const MultiReference(RowScorer),
        execution: *vector_contract.Execution,
        fn documentRows(self: @This(), doc: u32) !DocumentRows {
            const rows = self.field.multiRowRange(doc) orelse return error.InvalidVector;
            if (rows.count == 0 or rows.first >= self.row_count or rows.count > self.row_count - rows.first) return error.InvalidVector;
            return .{ .first = rows.first, .count = rows.count };
        }
        fn scoreReference(self: @This(), index: usize, document: DocumentRows) !f32 {
            // A reference score is synchronous and allocation/callback-free. Keep
            // the existing per-pair cancellation, work and distance prefix while
            // borrowing an unshared request counter once for this bounded span.
            if (execution_mod.borrowLocalWork(execution_mod.borrowCurrent())) |borrowed| {
                var work = borrowed;
                defer work.finish();
                return self.scoreReferenceWithLocalWork(&work, index, document);
            }
            return self.scoreReferenceGuard(index, document, SharedPairGuard{ .execution = self.execution, .dimensions = self.field.dimensions });
        }
        fn scoreReferenceWithLocalWork(self: @This(), work: *execution_mod.LocalWork, index: usize, document: DocumentRows) !f32 {
            if (work.cancelled == null and self.execution.options.cancelled == null) {
                return self.scoreReferenceGuard(index, document, UncancelledLocalPairGuard{ .execution = self.execution, .work = work, .dimensions = self.field.dimensions });
            }
            return self.scoreReferenceGuard(index, document, LocalPairGuard{ .execution = self.execution, .work = work, .dimensions = self.field.dimensions });
        }
        fn scoreReferenceGuard(self: @This(), index: usize, document: DocumentRows, guard: anytype) !f32 {
            var sum: f64 = 0;
            if (comptime @hasDecl(RowScorer, "sumMaxRangeWide")) {
                if (self.field.shared_rows) {
                    sum = try RowScorer.sumMaxRangeWide(true, self.references[index].rows, document.first, document.count, &guard);
                } else {
                    sum = try RowScorer.sumMaxRangeWide(false, self.references[index].rows, document.first, document.count, &guard);
                }
            } else {
                for (self.references[index].rows) |*query_row| sum += try query_row.maxRangeWide(document.first, document.count, &guard);
            }
            const score: f32 = @floatCast(sum);
            if (!std.math.isFinite(score)) return error.InvalidVector;
            return score;
        }
    };
}

fn MultiNearestScorer(comptime RowScorer: type) type {
    return struct {
        prepared: MultiScorer(RowScorer),
        pub fn scoreDocument(self: @This(), doc: u32) !f32 {
            return self.prepared.scoreReference(0, try self.prepared.documentRows(doc));
        }
        pub fn scoreDocumentWithLocalWork(self: @This(), work: *execution_mod.LocalWork, doc: u32) !f32 {
            return self.prepared.scoreReferenceWithLocalWork(work, 0, try self.prepared.documentRows(doc));
        }
        pub fn score(self: @This(), doc: u32) !f64 {
            return @floatCast(try self.scoreDocument(doc));
        }
        pub fn scoreWithLocalWork(self: @This(), work: *execution_mod.LocalWork, doc: u32) !f64 {
            return @floatCast(try self.scoreDocumentWithLocalWork(work, doc));
        }
    };
}

fn MultiQueryScorer(comptime RowScorer: type) type {
    return struct {
        query: *const vector_contract.PreparedScoringQuery,
        prepared: MultiScorer(RowScorer),
        pub fn scoreDocument(self: @This(), doc: u32) !f32 {
            const document = try self.prepared.documentRows(doc);
            if (execution_mod.borrowLocalWork(execution_mod.borrowCurrent())) |borrowed| {
                var work = borrowed;
                defer work.finish();
                return self.scoreDocumentWithWork(true, &work, document);
            }
            return self.scoreDocumentWithWork(false, {}, document);
        }
        pub fn scoreDocumentWithLocalWork(self: @This(), work: *execution_mod.LocalWork, doc: u32) !f32 {
            return self.scoreDocumentWithWork(true, work, try self.prepared.documentRows(doc));
        }
        inline fn scoreDocumentWithWork(self: @This(), comptime local_work: bool, work: if (local_work) *execution_mod.LocalWork else void, document: MultiScorer(RowScorer).DocumentRows) !f32 {
            const Similarity = struct {
                scorer: MultiScorer(RowScorer),
                document: MultiScorer(RowScorer).DocumentRows,
                work: if (local_work) *execution_mod.LocalWork else void,
                pub fn similarityAt(state: @This(), index: usize) !f32 {
                    if (local_work) return state.scorer.scoreReferenceWithLocalWork(state.work, index, state.document);
                    return state.scorer.scoreReference(index, state.document);
                }
            };
            return self.query.score(Similarity{ .scorer = self.prepared, .document = document, .work = work });
        }
        pub fn score(self: @This(), doc: u32) !f64 {
            return @floatCast(try self.scoreDocument(doc));
        }
        pub fn scoreWithLocalWork(self: @This(), work: *execution_mod.LocalWork, doc: u32) !f64 {
            return @floatCast(try self.scoreDocumentWithLocalWork(work, doc));
        }
    };
}

fn prepareMultiScorer(
    comptime scoring_query: bool,
    allocator: Allocator,
    original: vectors_mod.ImmutableReader,
    field_id: u16,
    field: *const extra_mod.Reader.Field,
    input: if (scoring_query) *const vector_contract.PreparedScoringQuery else vector_contract.MultiDense,
    execution: *vector_contract.Execution,
) !PreparedMultiScorer(scoring_query) {
    const original_field = original.field(field_id) orelse return error.CorruptFile;
    return switch (original_field.datatype) {
        inline else => |datatype| switch (original_field.metric) {
            inline else => |metric| prepareMultiScorerAs(scoring_query, metric, datatype, allocator, original, field_id, original_field, field, input, execution),
        },
    };
}

fn prepareMultiScorerAs(
    comptime scoring_query: bool,
    comptime metric: vectors_mod.Metric,
    comptime datatype: vectors_mod.Datatype,
    allocator: Allocator,
    original: vectors_mod.ImmutableReader,
    field_id: u16,
    original_field: vectors_mod.Reader.Field,
    field: *const extra_mod.Reader.Field,
    input: if (scoring_query) *const vector_contract.PreparedScoringQuery else vector_contract.MultiDense,
    execution: *vector_contract.Execution,
) !PreparedMultiScorer(scoring_query) {
    const RowScorer = vectors_mod.PreparedRows(metric, datatype);
    const reference_count = if (scoring_query) input.source.referenceCount() else 1;
    const references = try allocator.alloc(MultiReference(RowScorer), reference_count);
    for (references, 0..) |*reference, reference_index| {
        const multi = if (scoring_query) input.source.referenceAt(reference_index).multi_dense else input;
        const rows = try allocator.alloc(RowScorer, multi.rows);
        for (rows, 0..) |*row, row_index| {
            const start = row_index * @as(usize, original_field.dimensions);
            row.* = try original.prepareAs(metric, datatype, field_id, multi.values[start..][0..original_field.dimensions]);
        }
        reference.* = .{ .rows = rows };
    }
    const prepared = MultiScorer(RowScorer){ .field = field, .row_count = original.num_docs, .references = references, .execution = execution };
    const payload = if (scoring_query)
        MultiQueryScorer(RowScorer){ .query = input, .prepared = prepared }
    else
        MultiNearestScorer(RowScorer){ .prepared = prepared };
    return @unionInit(PreparedMultiScorer(scoring_query), @tagName(metric) ++ "_" ++ @tagName(datatype), payload);
}

/// Navigation only. Original row scorers still own final scores and exact fallback.
fn MultiCompressedRow(comptime Distance: type) type {
    return struct {
        distance: Distance,
        pub fn maxRangeWide(self: *const @This(), first: u32, count: u32, guard: anytype) !f64 {
            if (count == 0) return error.InvalidVector;
            if (Distance == hnsw_mod.BinaryQueryDistance) {
                var best: i16 = std.math.minInt(i16);
                for (0..count) |i| {
                    try guard.beforeScore();
                    best = @max(best, try self.distance.scoreQuery(first + @as(u32, @intCast(i))));
                }
                return binaryNavigationToSimilarity(self.distance.metric, best, self.distance.dimensions);
            }
            var best = -std.math.inf(f64);
            for (0..count) |i| {
                try guard.beforeScore();
                best = @max(best, try self.distance.scoreQuery(first + @as(u32, @intCast(i))));
            }
            return navigationMetricToSimilarity(self.distance.metric, best);
        }
    };
}
fn NavigationDistance(comptime quantization: extra_mod.Quantization) type {
    return switch (quantization) {
        .scalar8 => hnsw_mod.ScalarQueryDistance,
        .binary => hnsw_mod.BinaryQueryDistance,
        .product8 => hnsw_mod.ProductQueryDistance,
        .rotated4 => hnsw_mod.RotatedQueryDistance,
        .none => @compileError("quantized navigation requires non-none quantization"),
    };
}
fn MultiNavigationRow(comptime quantization: extra_mod.Quantization) type {
    return MultiCompressedRow(NavigationDistance(quantization));
}

// Exact preparation already validated these same query rows and owns their norms.
fn prepareMultiNavigationReference(comptime quantization: extra_mod.Quantization, allocator: Allocator, field: extra_mod.Reader.Field, input: vector_contract.MultiDense, exact: anytype) !MultiReference(MultiNavigationRow(quantization)) {
    const navigation = field.navigationField();
    const rows = try allocator.alloc(MultiNavigationRow(quantization), input.rows);
    for (rows, 0..) |*row, i| {
        const values = input.values[i * field.dimensions ..][0..field.dimensions];
        const norm = if (quantization == .binary) 0 else exact.rows[i].squared_norm;
        row.* = .{ .distance = try NavigationDistance(quantization).init(allocator, navigation, values, norm) };
    }
    return .{ .rows = rows };
}

const VectorPhaseTimer = struct {
    io: std.Io,
    started: ?std.Io.Timestamp,
    fn start(io: std.Io, stats: *const vector_index.Stats) VectorPhaseTimer {
        return .{ .io = io, .started = if (stats.timings != null) std.Io.Timestamp.now(io, .awake) else null };
    }
    fn finish(self: VectorPhaseTimer, stats: *vector_index.Stats, comptime phase: []const u8) void {
        if (self.started) |started| {
            const elapsed = started.durationTo(std.Io.Timestamp.now(self.io, .awake)).nanoseconds;
            @field(stats.timings.?, phase) +|= @intCast(@max(0, elapsed));
        }
    }
};





pub const Context = struct {
    key_order: ?@import("../collect/score_topk.zig").KeyOrder = null,
    schema: *const schema_mod.Schema,
    segments: []SegmentReader,
    io: std.Io,

    /// Query-wide borrowed state. K/options come from their existing owners;
    /// per-segment and per-row memory budgets keep their separate lifetimes.
    const SegmentCollection = struct {
        context: *const Context,
        scratch: Allocator,
        field: u16,
        input: vector_contract.Input,
        scoring_query: ?*const vector_contract.PreparedScoringQuery = null,
        // The entry point owns this immutable prepared query through collection.
        // Segments borrow it; no copied AST or independent query lifetime.
        filter: ?*const Prepared,
        execution: *vector_contract.Execution,
        stats: *vector_index.Stats,
        collector: *search_mod.TopKCollector,
        muvera_state: ?*MuveraQueryState = null,

        inline fn materializeFilter(
            self: *const SegmentCollection,
            comptime kind: EligibilityKind,
            storage: *EligibilityStorage(kind),
            scratch: Allocator,
            seg: *SegmentReader,
            filter: *const Prepared,
        ) !?u32 {
            var scorer = (try (lowering.Context{ .schema = self.context.schema, .segments = self.context.segments }).compileNodeMode(scratch, seg, filter.root, filter.statistics, .membership)) orelse return null;
            // The producer already resolved immutable range/presence facts.
            // Its native identity and ctx are bound together by lowering;
            // the vector owner independently proves a complete live domain.
            if (storage.membership.present == null and storage.membership.deleted == null and storage.membership.deletion_view == null) {
                if (scorer.native(lowering.RangeScorer)) |range| if (range.allDocuments()) {
                    storage.base_count = seg.meta.num_docs;
                    self.stats.eligibility_docs_tested += seg.meta.num_docs;
                    self.stats.live_filter_matches += seg.meta.num_docs;
                    self.stats.identity_filter_segments += 1;
                    return seg.meta.num_docs;
                };
            }
            storage.base_count = try fillVectorEligibility(&storage.membership, &storage.selection, &scorer, self.execution, self.stats);
            return storage.selection.count;
        }

        const RangeFastPath = union(enum) {
            none,
            resolved: u32,
            materialize: struct { predicate: payload_index_mod.DocumentRange, count: u32 },
        };

        inline fn tryCompleteRangeFastPath(
            self: *const SegmentCollection,
            comptime kind: EligibilityKind,
            comptime check_execution: bool,
            storage: *EligibilityStorage(kind),
            seg: *SegmentReader,
            filter: *const Prepared,
        ) !RangeFastPath {
            if (seg.del != null or try seg.liveVectorCount(self.field) != seg.meta.num_docs) return .none;
            const predicate = (if (filter.root == .range) seg.payload.documentRange(filter.root.range.field, filter.root.range.min, filter.root.range.max) else null) orelse return .none;
            const count = try predicate.count();
            if (check_execution) try self.execution.check();
            storage.base_count = count;
            self.stats.eligibility_docs_tested += count;
            self.stats.live_filter_matches += count;
            if (count == 0) return .{ .resolved = 0 };
            if (count == seg.meta.num_docs) {
                self.stats.identity_filter_segments += 1;
                return .{ .resolved = count };
            }
            return .{ .materialize = .{ .predicate = predicate, .count = count } };
        }

        inline fn adoptMaterializedRange(
            self: *const SegmentCollection,
            comptime kind: EligibilityKind,
            storage: *EligibilityStorage(kind),
            scratch: Allocator,
            predicate: payload_index_mod.DocumentRange,
        ) !void {
            storage.adoptNumericCandidates(try predicate.materialize(scratch));
            if (storage.membership.filter == .sparse) self.stats.sparse_filter_segments += 1 else self.stats.dense_filter_segments += 1;
        }

        inline fn prepareDenseEligibility(
            self: *const SegmentCollection,
            storage: *EligibilityStorage(.dense),
            seg: *SegmentReader,
        ) !?PreparedEligibility(.dense) {
            const scratch = storage.selection.allocator;
            const timer = VectorPhaseTimer.start(self.context.io, self.stats);
            storage.count = if (self.filter) |filter| filtered: {
                switch (try self.tryCompleteRangeFastPath(.dense, true, storage, seg, filter)) {
                    .resolved => |count| break :filtered count,
                    .materialize => |found| {
                        try self.adoptMaterializedRange(.dense, storage, scratch, found.predicate);
                        break :filtered found.count;
                    },
                    .none => {},
                }
                const count = (try self.materializeFilter(.dense, storage, scratch, seg, filter)) orelse {
                    timer.finish(self.stats, "filter_ns");
                    return null;
                };
                break :filtered count;
            } else borrowed: {
                self.stats.borrowed_eligibility_segments += 1;
                break :borrowed try seg.liveVectorCount(self.field);
            };
            storage.membership.known_count = storage.count;
            if (self.filter) |filter| if (filter.root == .range and storage.count < seg.meta.num_docs and seg.del == null) {
                const range = filter.root.range;
                if (!self.context.schema.field(range.field).multi_valued and seg.payload.documentRange(range.field, range.min, range.max) != null)
                    storage.membership.payload_field = range.field;
            };
            timer.finish(self.stats, "filter_ns");
            return .{ .storage = storage };
        }

        inline fn prepareExtraEligibility(
            self: *const SegmentCollection,
            comptime compound: bool,
            storage: *EligibilityStorage(.extended),
            seg: *SegmentReader,
            field: *const extra_mod.Reader.Field,
        ) !?PreparedEligibility(.extended) {
            const scratch = storage.selection.allocator;
            var timer = VectorPhaseTimer.start(self.context.io, self.stats);
            storage.count = if (self.filter) |filter| filtered: {
                if (!compound and self.input == .sparse) {
                    switch (try self.tryCompleteRangeFastPath(.extended, false, storage, seg, filter)) {
                        .resolved => |count| break :filtered count,
                        .materialize => |found| {
                            timer.finish(self.stats, "filter_ns");
                            const init_timer = VectorPhaseTimer.start(self.context.io, self.stats);
                            const posting_count = try sparse_mod.postingCount(field.*, self.input.sparse, self.execution);
                            init_timer.finish(self.stats, "exact_ns");
                            timer = VectorPhaseTimer.start(self.context.io, self.stats);
                            if (posting_count <= found.count) {
                                storage.sparse = .{ .predicate = .{
                                    .accumulator = try sparse_mod.Accumulator.init(scratch, field.*, self.input.sparse, self.execution),
                                    .range = found.predicate,
                                } };
                                self.stats.predicate_filter_segments += 1;
                            } else {
                                try self.adoptMaterializedRange(.extended, storage, scratch, found.predicate);
                                storage.sparse = .{ .posting_count = posting_count };
                            }
                            break :filtered found.count;
                        },
                        .none => {},
                    }
                }
                const count = (try self.materializeFilter(.extended, storage, scratch, seg, filter)) orelse {
                    timer.finish(self.stats, "filter_ns");
                    return null;
                };
                break :filtered count;
            } else borrowed: {
                self.stats.borrowed_eligibility_segments += 1;
                break :borrowed try seg.liveVectorCount(self.field);
            };
            timer.finish(self.stats, "filter_ns");
            return .{ .storage = storage };
        }

        inline fn borrowBaseEligibility(
            self: *const SegmentCollection,
            comptime kind: EligibilityKind,
            prepared: PreparedEligibility(kind),
        ) ?BaseEligibility {
            self.stats.eligible_docs += prepared.storage.count;
            if (prepared.storage.count == 0 or prepared.storage.base_count == 0) return null;
            return .{ .membership = &prepared.storage.membership, .count = prepared.storage.base_count };
        }

        inline fn chooseDenseSearch(
            self: *const SegmentCollection,
            config: vector_index.Config,
            backend: ?vector_index.Field,
            base_count: u32,
            eligible_count: u32,
            local_k: usize,
            row_bytes: usize,
            options: vector_index.Options,
        ) DenseSearchPlan {
            if (config.algorithm == .flat) self.stats.flat_segments += 1;
            if (options.mode == .exact or config.algorithm == .flat) return .exact;
            const available = backend orelse {
                self.stats.missing_graph_segments += 1;
                self.stats.fallback_segments += 1;
                return .exact;
            };
            if (options.mode == .automatic and base_count <= @max(options.exact_threshold, @max(local_k, options.ef_search))) {
                self.stats.small_filter_segments += 1;
                return .exact;
            }
            if (options.mode == .automatic and options.full_scan_threshold_bytes != 0 and @as(u64, base_count) * @as(u64, row_bytes) <= @as(u64, options.full_scan_threshold_bytes)) {
                self.stats.cost_based_segments += 1;
                return .exact;
            }
            if (options.mode == .automatic and available.estimatedVisits(local_k, options) >= @as(u64, eligible_count) * eligible_count) {
                self.stats.cost_based_segments += 1;
                return .exact;
            }
            return .{ .ann = available };
        }

        inline fn chooseMultiDenseSearch(
            self: *const SegmentCollection,
            config: vector_index.Config,
            graph: ?hnsw_mod.Reader,
            base_count: u32,
            local_k: usize,
        ) MultiDenseSearchPlan {
            const options = self.execution.options;
            if (config.algorithm == .flat) self.stats.flat_segments += 1;
            if (options.mode == .exact or config.algorithm == .flat) return .exact;
            const available = graph orelse {
                self.stats.missing_graph_segments += 1;
                self.stats.fallback_segments += 1;
                return .exact;
            };
            // Multi-row policy deliberately differs from Dense: no ef_search
            // threshold or Dense estimated-visit test is introduced here.
            const muvera_mult: usize = if (options.rescore_multiplier) |rm| rm else config.muvera.rescore_multiplier;
            const min_ann_docs: usize = if (config.algorithm == .muvera)
                @max(options.exact_threshold, @max(local_k *| muvera_mult, 32))
            else
                @max(options.exact_threshold, local_k);
            if (options.mode == .automatic and base_count <= min_ann_docs) {
                self.stats.small_filter_segments += 1;
                return .exact;
            }
            return .{ .ann = available };
        }

        fn collectExtra(self: *const SegmentCollection, budget: *query_memory.Budget, seg: *SegmentReader, ord: usize) !void {
            const context = self.context;
            const field_id = self.field;
            const top_k = self.collector.cap;
            const execution = self.execution;
            const stats = self.stats;
            const collector = self.collector;
            const input = self.input;
            const scratch = budget.allocator();
            const def = context.schema.field(field_id);
            const field = seg.vector_extra.?.field(field_id) orelse return error.CorruptFile;
            var storage: EligibilityStorage(.extended) = undefined;
            storage.init(scratch, seg, field_id);
            defer storage.deinit();
            const prepared = (try self.prepareExtraEligibility(false, &storage, seg, &field)) orelse return;
            const base_eligibility = self.borrowBaseEligibility(.extended, prepared) orelse return;
            const eligible = base_eligibility.membership;
            const base_count = base_eligibility.count;
            if (input == .sparse) {
                const exact_timer = VectorPhaseTimer.start(context.io, stats);
                defer exact_timer.finish(stats, "exact_ns");
                stats.flat_segments += 1;
                stats.exact_segments += 1;
                // Segment open validated this field's document domain. The
                // reader owns its immutable snapshot bytes, and selection's
                // defer keeps the completed filter alive through collection.
                const planned_postings: ?u64 = switch (storage.sparse) {
                    .fresh => null,
                    .posting_count => |count| count,
                    .predicate => |*owned| {
                        try sparse_mod.consumeSnapshot(&owned.accumulator, field, input.sparse, eligible.*, owned.range, @intCast(ord), execution, stats, collector);
                        return;
                    },
                };
                if (eligible.filter == .sparse) {
                    const postings = planned_postings orelse try sparse_mod.postingCount(field, input.sparse, execution);
                    if (try sparse_mod.preferSelectedRows(field, input.sparse, eligible.*, postings, execution)) {
                        try sparse_mod.collectSelectedRowsSnapshot(field, input.sparse, eligible.*, @intCast(ord), execution, stats, collector);
                        return;
                    }
                    if (sparse_mod.preferDenseFilter(eligible.*, postings)) {
                        try storage.selection.promoteDense(execution);
                        storage.membership.filter = storage.selection.view().filter;
                        stats.sparse_filter_segments -= 1;
                        stats.dense_filter_segments += 1;
                    }
                }
                try sparse_mod.collectSnapshot(scratch, field, input.sparse, eligible.*, @intCast(ord), execution, stats, collector);
                return;
            }
            const original = try seg.vectorOriginals(field_id);
            const prepared_scorer = try prepareMultiScorer(false, scratch, original, field_id, &field, input.multi_dense, execution);
            const local_k = @min(top_k, base_count);
            const graph = seg.multi_graphs[field_id];
            const plan = self.chooseMultiDenseSearch(def.vector_index, graph, base_count, local_k);
            switch (prepared_scorer) {
                inline else => |scorer| {
                    const needs_exact = switch (plan) {
                        .exact => true,
                        .ann => |available| (if (def.vector_index.algorithm == .muvera)
                            try self.collectMultiAnnMuvera(false, budget, &field, available, base_eligibility, scorer, local_k, ord)
                        else switch (field.quantization) {
                            .none => try self.collectMultiAnnExact(budget, available, base_eligibility, scorer, local_k, ord),
                            inline .scalar8, .binary, .product8, .rotated4 => |quantization| try self.collectMultiAnnQuantized(false, quantization, budget, available, base_eligibility, scorer, local_k, ord),
                        }) == .exact_fallback,
                    };
                    if (needs_exact) try self.collectPreparedExact(null, scorer, base_eligibility, ord);
                },
            }
        }

        fn selectRescoreCandidates(
            quantization: extra_mod.Quantization,
            candidates: []hnsw_mod.Candidate,
            local_k: usize,
        ) []const hnsw_mod.Candidate {
            const cap = quantization.exactRescoreLimit(local_k) orelse return candidates;
            if (candidates.len <= cap) return candidates;
            std.mem.sortUnstable(hnsw_mod.Candidate, candidates, {}, struct {
                fn lessThan(_: void, lhs: hnsw_mod.Candidate, rhs: hnsw_mod.Candidate) bool {
                    return lhs.score > rhs.score or (lhs.score == rhs.score and lhs.doc < rhs.doc);
                }
            }.lessThan);
            return candidates[0..cap];
        }

        fn collectMultiAnnMuvera(
            self: *const SegmentCollection,
            comptime compound: bool,
            budget: *query_memory.Budget,
            field: *const extra_mod.Reader.Field,
            graph: hnsw_mod.Reader,
            base: BaseEligibility,
            exact_scorer: anytype,
            local_k: usize,
            ord: usize,
        ) !CandidateOutcome {
            const def = self.context.schema.field(self.field);
            const mstate = self.muvera_state orelse return error.InvalidQuery;
            const refs = try mstate.ensurePrepared(budget.requested, def, self.input, self.scoring_query);
            const scratch = budget.allocator();
            const fde_vr = try field.fdeVectors();
            var fde_vf = fde_vr.field(self.field) orelse return error.CorruptFile;
            if (try field.fdeQuantizedReader()) |qr| {
                const qf = qr.field(self.field) orelse return error.CorruptFile;
                fde_vf.quantized = qf.navigationStorage() orelse return error.CorruptFile;
            }
            const graph_field = graph.field(self.field) orelse return error.CorruptFile;
            const rescore_mult: usize = if (self.execution.options.rescore_multiplier) |rm| rm else def.vector_index.muvera.rescore_multiplier;
            const fde_k: usize = @min(@as(usize, base.count), @max(local_k *| rescore_mult, 32));

            var bounded_options = self.execution.options;
            const used_before = budget.requested +| (if (budget.external) |ext| ext.* else 0);
            if (used_before >= self.execution.options.max_workspace_bytes) return error.QueryTooComplex;
            bounded_options.max_workspace_bytes = self.execution.options.max_workspace_bytes - used_before;

            const ann_timer = VectorPhaseTimer.start(self.context.io, self.stats);
            const result = if (!compound) nearest_blk: {
                const fde_q = vectors_mod.PreparedQuery{
                    .values = refs[0].values,
                    .squared_norm = refs[0].squared_norm,
                    .metric = .dot,
                };
                break :nearest_blk try hnsw_mod.searchControlledQuery(scratch, graph, graph_field, fde_vr, fde_vf, fde_q, base.membership.*, fde_k, bounded_options, self.execution);
            } else switch (def.vector_index.quantization) {
                .none => compound_orig: {
                    const Dist = hnsw_mod.QueryDistance(vectors_mod.Reader, .float32, .dot);
                    const distances = try scratch.alloc(Dist, refs.len);
                    for (distances, refs) |*d, ref| {
                        d.* = .{ .reader = fde_vr, .field = fde_vf, .query = ref.values, .query_norm = ref.squared_norm };
                    }
                    const used_now = budget.requested +| (if (budget.external) |ext| ext.* else 0);
                    if (used_now >= self.execution.options.max_workspace_bytes) return error.QueryTooComplex;
                    bounded_options.max_workspace_bytes = self.execution.options.max_workspace_bytes - used_now;
                    const nav = MuveraCompoundScorer(Dist){
                        .query = self.scoring_query.?,
                        .distances = distances,
                        .references = refs,
                        .field_metric = def.metric,
                        .fde_dimensions = fde_vf.dimensions,
                        .execution = self.execution,
                    };
                    break :compound_orig try hnsw_mod.searchControlledScored(scratch, graph, graph_field, base.membership.*, fde_k, bounded_options, self.execution, nav);
                },
                inline .scalar8, .binary, .product8, .rotated4 => |q| compound_quant: {
                    const Dist = NavigationDistance(q);
                    const distances = try scratch.alloc(Dist, refs.len);
                    var d_built: usize = 0;
                    defer for (distances[0..d_built]) |d| d.deinit(scratch);
                    for (distances, refs) |*d, ref| {
                        d.* = try Dist.init(scratch, fde_vf, ref.values, ref.squared_norm);
                        d_built += 1;
                    }
                    const used_now = budget.requested +| (if (budget.external) |ext| ext.* else 0);
                    if (used_now >= self.execution.options.max_workspace_bytes) return error.QueryTooComplex;
                    bounded_options.max_workspace_bytes = self.execution.options.max_workspace_bytes - used_now;
                    const nav = MuveraCompoundScorer(Dist){
                        .query = self.scoring_query.?,
                        .distances = distances,
                        .references = refs,
                        .field_metric = def.metric,
                        .fde_dimensions = fde_vf.dimensions,
                        .execution = self.execution,
                    };
                    break :compound_quant try hnsw_mod.searchControlledScored(scratch, graph, graph_field, base.membership.*, fde_k, bounded_options, self.execution, nav);
                },
            };
            ann_timer.finish(self.stats, "ann_ns");

            if (!self.annResultReady(result, local_k)) return .exact_fallback;
            const rescore_timer = VectorPhaseTimer.start(self.context.io, self.stats);
            defer rescore_timer.finish(self.stats, "rescore_ns");
            const rescore_cap: ?usize = switch (def.vector_index.quantization) {
                .binary, .product8 => null,
                .none, .scalar8, .rotated4 => fde_k,
            };
            const chosen: []const hnsw_mod.Candidate = if (rescore_cap) |cap| blk: {
                if (result.candidates.len <= cap) break :blk result.candidates;
                std.mem.sortUnstable(hnsw_mod.Candidate, result.candidates, {}, struct {
                    fn lessThan(_: void, lhs: hnsw_mod.Candidate, rhs: hnsw_mod.Candidate) bool {
                        return lhs.score > rhs.score or (lhs.score == rhs.score and lhs.doc < rhs.doc);
                    }
                }.lessThan);
                break :blk result.candidates[0..cap];
            } else result.candidates;
            for (chosen) |candidate| {
                if (!base.membership.contains(candidate.doc)) return error.CorruptFile;
                const before = self.execution.evaluations;
                const score = try exact_scorer.scoreDocument(candidate.doc);
                self.stats.distance_evaluations += self.execution.evaluations - before;
                self.stats.rescored_documents += 1;
                try self.collector.push(.{ .segment_ord = @intCast(ord), .doc_id = candidate.doc, .score = score });
            }
            return .complete;
        }

        fn collectMultiAnnExact(
            self: *const SegmentCollection,
            budget: *query_memory.Budget,
            graph: hnsw_mod.Reader,
            base: BaseEligibility,
            scorer: anytype,
            local_k: usize,
            ord: usize,
        ) !CandidateOutcome {
            const scratch = budget.allocator();
            var bounded_options = self.execution.options;
            bounded_options.max_workspace_bytes -= budget.requested;
            if (bounded_options.max_workspace_bytes == 0) return error.QueryTooComplex;
            const ann_timer = VectorPhaseTimer.start(self.context.io, self.stats);
            const result = try hnsw_mod.searchControlledScored(scratch, graph, graph.field(self.field).?, base.membership.*, local_k, bounded_options, self.execution, scorer);
            ann_timer.finish(self.stats, "ann_ns");
            return self.collectExactAnnCandidates(base, result, local_k, ord);
        }

        fn collectMultiAnnQuantized(
            self: *const SegmentCollection,
            comptime compound: bool,
            comptime quantization: extra_mod.Quantization,
            budget: *query_memory.Budget,
            graph: hnsw_mod.Reader,
            base: BaseEligibility,
            exact_scorer: anytype,
            local_k: usize,
            ord: usize,
        ) !CandidateOutcome {
            const scratch = budget.allocator();
            var bounded_options = self.execution.options;
            bounded_options.max_workspace_bytes -= budget.requested;
            if (bounded_options.max_workspace_bytes == 0) return error.QueryTooComplex;
            const ann_timer = VectorPhaseTimer.start(self.context.io, self.stats);
            const result = if (compound) navigation: {
                const query = self.scoring_query.?;
                const references = try scratch.alloc(MultiReference(MultiNavigationRow(quantization)), query.source.referenceCount());
                for (references, 0..) |*reference, i| reference.* = try prepareMultiNavigationReference(quantization, scratch, exact_scorer.prepared.field.*, query.source.referenceAt(i).multi_dense, &exact_scorer.prepared.references[i]);
                const approximate = MultiQueryScorer(MultiNavigationRow(quantization)){ .query = query, .prepared = .{ .field = exact_scorer.prepared.field, .row_count = exact_scorer.prepared.row_count, .references = references, .execution = self.execution } };
                bounded_options.max_workspace_bytes = self.execution.options.max_workspace_bytes - budget.requested;
                if (bounded_options.max_workspace_bytes == 0) return error.QueryTooComplex;
                break :navigation try hnsw_mod.searchControlledScored(scratch, graph, graph.field(self.field).?, base.membership.*, local_k, bounded_options, self.execution, approximate);
            } else navigation: {
                const references = [1]MultiReference(MultiNavigationRow(quantization)){try prepareMultiNavigationReference(quantization, scratch, exact_scorer.prepared.field.*, self.input.multi_dense, &exact_scorer.prepared.references[0])};
                const approximate = MultiNearestScorer(MultiNavigationRow(quantization)){ .prepared = .{ .field = exact_scorer.prepared.field, .row_count = exact_scorer.prepared.row_count, .references = &references, .execution = self.execution } };
                bounded_options.max_workspace_bytes = self.execution.options.max_workspace_bytes - budget.requested;
                if (bounded_options.max_workspace_bytes == 0) return error.QueryTooComplex;
                break :navigation try hnsw_mod.searchControlledScored(scratch, graph, graph.field(self.field).?, base.membership.*, local_k, bounded_options, self.execution, approximate);
            };
            ann_timer.finish(self.stats, "ann_ns");
            return self.collectPreparedAnnCandidates(quantization, exact_scorer, base, result, local_k, ord);
        }

        inline fn collectPreparedAnnCandidates(
            self: *const SegmentCollection,
            quantization: extra_mod.Quantization,
            scorer: anytype,
            base: BaseEligibility,
            result: anytype,
            local_k: usize,
            ord: usize,
        ) !CandidateOutcome {
            const execution = self.execution;
            const stats = self.stats;
            const collector = self.collector;
            const eligible = base.membership;
            if (!self.annResultReady(result, local_k)) return .exact_fallback;
            const rescore_timer = VectorPhaseTimer.start(self.context.io, stats);
            defer rescore_timer.finish(stats, "rescore_ns");
            for (selectRescoreCandidates(quantization, result.candidates, local_k)) |candidate| {
                if (!eligible.contains(candidate.doc)) return error.CorruptFile;
                const before = execution.evaluations;
                const score = try scorer.scoreDocument(candidate.doc);
                stats.distance_evaluations += execution.evaluations - before;
                stats.rescored_documents += 1;
                try collector.push(.{ .segment_ord = @intCast(ord), .doc_id = candidate.doc, .score = score });
            }
            return .complete;
        }

        noinline fn collectExactAnnCandidates(self: *const SegmentCollection, base: BaseEligibility, result: hnsw_mod.Outcome, local_k: usize, ord: usize) !CandidateOutcome {
            const eligible = base.membership;
            if (!self.annResultReady(result, local_k)) return .exact_fallback;
            for (result.candidates) |candidate| {
                if (!eligible.contains(candidate.doc)) return error.CorruptFile;
                try self.collector.push(.{ .segment_ord = @intCast(ord), .doc_id = candidate.doc, .score = @floatCast(candidate.score) });
            }
            return .complete;
        }

        noinline fn annResultReady(self: *const SegmentCollection, result: hnsw_mod.Outcome, local_k: usize) bool {
            const stats = self.stats;
            stats.ann_segments += 1;
            stats.distance_evaluations += result.evaluations;
            stats.visited_nodes += result.visited_nodes;
            if (!result.limit_reached and result.candidates.len >= local_k) return true;
            stats.fallback_segments += 1;
            if (result.limit_reached) stats.visit_limit_segments += 1 else stats.underfilled_segments += 1;
            return false;
        }

        fn prepareDenseReferences(self: *const SegmentCollection, allocator: Allocator, original: vectors_mod.ImmutableReader, with_navigation: bool, quantized: bool) !DensePreparedReferences {
            const query = self.scoring_query orelse return error.InvalidQuery;
            const exact = try allocator.alloc(vectors_mod.PreparedScorer, query.source.referenceCount());
            for (exact, 0..) |*prepared, index| prepared.* = try original.prepare(self.field, query.source.referenceAt(index).dense);
            if (!with_navigation) return .{ .exact = exact };
            const queries = try allocator.alloc(vectors_mod.PreparedQuery, exact.len);
            for (queries, exact) |*prepared, *scorer| prepared.* = if (quantized) scorer.queryView() else scorer.originalQueryView();
            return .{ .exact = exact, .queries = queries };
        }

        fn prepareDenseNavigationScorers(comptime quantization: extra_mod.Quantization, allocator: Allocator, field: vectors_mod.Reader.Field, queries: []const vectors_mod.PreparedQuery) ![]NavigationDistance(quantization) {
            const Distance = NavigationDistance(quantization);
            const references = try allocator.alloc(Distance, queries.len);
            for (references, queries) |*distance, query| {
                distance.* = try Distance.init(allocator, field, query.values, query.squared_norm);
            }
            return references;
        }

        fn prepareDenseOriginalNavigationScorer(original: vectors_mod.ImmutableReader, field: vectors_mod.Reader.Field, scorer: DensePreparedQueryScorer, references: []const vectors_mod.PreparedQuery) !DenseOriginalNavigationQueryScorer {
            if (field.quantized != null) return error.InvalidVector;
            return switch (field.datatype) {
                inline else => |datatype| switch (field.metric) {
                    inline else => |metric| @unionInit(DenseOriginalNavigationQueryScorer, @tagName(metric) ++ "_" ++ @tagName(datatype), .{
                        .reader = original,
                        .field = field,
                        .query = scorer.query,
                        .references = references,
                        .execution = scorer.execution,
                    }),
                },
            };
        }

        fn prepareMultiQueryScorer(self: *const SegmentCollection, allocator: Allocator, original: vectors_mod.ImmutableReader, field: *const extra_mod.Reader.Field) !PreparedMultiQueryScorer {
            const query = self.scoring_query orelse return error.InvalidQuery;
            return prepareMultiScorer(true, allocator, original, self.field, field, query, self.execution);
        }

        fn collectCompound(self: *const SegmentCollection, budget: *query_memory.Budget, seg: *SegmentReader, ord: usize) !void {
            return switch (self.input) {
                .dense => self.collectCompoundDense(budget, seg, ord),
                .sparse, .multi_dense => self.collectCompoundExtra(budget, seg, ord),
            };
        }

        fn collectCompoundDense(self: *const SegmentCollection, budget: *query_memory.Budget, seg: *SegmentReader, ord: usize) !void {
            const field_id = self.field;
            const execution = self.execution;
            try execution.check();
            const scratch = budget.allocator();
            const def = self.context.schema.field(field_id);
            const original = try seg.vectorOriginals(field_id);
            var field = original.field(field_id) orelse return error.CorruptFile;
            if (def.vector_index.quantization != .none) {
                const quantized = seg.vector_extra.?.field(field_id) orelse return error.CorruptFile;
                field.quantized = quantized.navigationStorage() orelse return error.CorruptFile;
            }
            var storage: EligibilityStorage(.dense) = undefined;
            storage.init(scratch, seg, field_id);
            defer storage.deinit();
            const prepared = (try self.prepareDenseEligibility(&storage, seg)) orelse return;
            const base_eligibility = self.borrowBaseEligibility(.dense, prepared) orelse return;
            const local_k = @min(self.collector.cap, base_eligibility.count);
            const backend: ?vector_index.Field = try seg.vector_backend.field(field_id, def.vector_index);
            const row_bytes = @as(usize, field.dimensions) * vectors_mod.componentBytes(field.datatype);
            const plan = self.chooseDenseSearch(def.vector_index, backend, base_eligibility.count, storage.count, local_k, row_bytes, self.execution.options);
            // A filter can empty the immutable base. Bind reference scorers only
            // after delta collection and the search plan establish real work.
            const references = try self.prepareDenseReferences(scratch, original, plan == .ann, field.quantized != null);
            const exact_scorer = DensePreparedQueryScorer{ .query = self.scoring_query.?, .references = references.exact, .execution = execution };
            switch (plan) {
                .exact => try self.collectPreparedExact(.scoring_query, exact_scorer, base_eligibility, ord),
                .ann => |available| {
                    const outcome = switch (def.vector_index.quantization) {
                        .none => try self.collectCompoundDenseOriginalAnn(budget, available, original, field, base_eligibility, exact_scorer, references.queries, local_k, ord),
                        inline .scalar8, .binary, .product8, .rotated4 => |quantization| try self.collectCompoundDenseQuantizedAnn(quantization, budget, available, field, base_eligibility, exact_scorer, references.queries, local_k, ord),
                    };
                    if (outcome == .exact_fallback) try self.collectPreparedExact(.scoring_query, exact_scorer, base_eligibility, ord);
                },
            }
        }

        fn collectCompoundDenseOriginalAnn(self: *const SegmentCollection, budget: *query_memory.Budget, backend: vector_index.Field, original: vectors_mod.ImmutableReader, field: vectors_mod.Reader.Field, base: BaseEligibility, exact_scorer: DensePreparedQueryScorer, navigation_queries: []const vectors_mod.PreparedQuery, local_k: usize, ord: usize) !CandidateOutcome {
            const scratch = budget.allocator();
            const execution = self.execution;
            const stats = self.stats;
            var bounded_options = execution.options;
            const ann_timer = VectorPhaseTimer.start(self.context.io, stats);
            const navigation = try prepareDenseOriginalNavigationScorer(original, field, exact_scorer, navigation_queries);
            bounded_options.max_workspace_bytes -= budget.requested;
            if (bounded_options.max_workspace_bytes == 0) return error.QueryTooComplex;
            const result = try backend.searchControlledScored(scratch, base.membership.*, local_k, bounded_options, execution, navigation);
            ann_timer.finish(stats, "ann_ns");
            // `.float16`/`.uint8` dot navigation already accumulates in `f64`
            // via `kernel.raw16`/`raw8`. `.float32` dot and non-dot metrics use
            // `f32` SIMD navigation, so rescore from originals for exact `f64` parity.
            if (field.metric == .dot and field.datatype != .float32) return self.collectExactAnnCandidates(base, result, local_k, ord);
            return self.collectPreparedAnnCandidates(.none, exact_scorer, base, result, local_k, ord);
        }

        fn collectCompoundDenseQuantizedAnn(self: *const SegmentCollection, comptime quantization: extra_mod.Quantization, budget: *query_memory.Budget, backend: vector_index.Field, field: vectors_mod.Reader.Field, base: BaseEligibility, exact_scorer: DensePreparedQueryScorer, navigation_queries: []const vectors_mod.PreparedQuery, local_k: usize, ord: usize) !CandidateOutcome {
            const scratch = budget.allocator();
            const execution = self.execution;
            const stats = self.stats;
            var bounded_options = execution.options;
            const ann_timer = VectorPhaseTimer.start(self.context.io, stats);
            const navigation_references = try prepareDenseNavigationScorers(quantization, scratch, field, navigation_queries);
            const navigation = DenseNavigationQueryScorer(@TypeOf(navigation_references[0])){ .query = self.scoring_query.?, .references = navigation_references, .execution = execution };
            bounded_options.max_workspace_bytes -= budget.requested;
            if (bounded_options.max_workspace_bytes == 0) return error.QueryTooComplex;
            const result = try backend.searchControlledScored(scratch, base.membership.*, local_k, bounded_options, execution, navigation);
            ann_timer.finish(stats, "ann_ns");
            return self.collectPreparedAnnCandidates(quantization, exact_scorer, base, result, local_k, ord);
        }

        fn collectCompoundExtra(self: *const SegmentCollection, budget: *query_memory.Budget, seg: *SegmentReader, ord: usize) !void {
            const field_id = self.field;
            const scratch = budget.allocator();
            const def = self.context.schema.field(field_id);
            const field = seg.vector_extra.?.field(field_id) orelse return error.CorruptFile;
            var storage: EligibilityStorage(.extended) = undefined;
            storage.init(scratch, seg, field_id);
            defer storage.deinit();
            const prepared = (try self.prepareExtraEligibility(true, &storage, seg, &field)) orelse return;
            const base_eligibility = self.borrowBaseEligibility(.extended, prepared) orelse return;
            const original = if (self.input == .multi_dense) try seg.vectorOriginals(field_id) else null;
            if (self.input == .sparse) {
                const scorer = SparseQueryScorer{ .query = self.scoring_query.?, .field = &field, .execution = self.execution };
                self.stats.flat_segments += 1;
                self.stats.exact_segments += 1;
                const timer = VectorPhaseTimer.start(self.context.io, self.stats);
                defer timer.finish(self.stats, "exact_ns");
                return sparse_mod.collectScoringQuerySnapshot(scratch, field, self.scoring_query.?.sparse_support orelse return error.InvalidQuery, base_eligibility.membership.*, @intCast(ord), self.execution, self.stats, self.collector, scorer);
            } else {
                const prepared_scorer = try self.prepareMultiQueryScorer(scratch, original.?, &field);
                const local_k = @min(self.collector.cap, base_eligibility.count);
                const graph = seg.multi_graphs[field_id];
                const plan = self.chooseMultiDenseSearch(def.vector_index, graph, base_eligibility.count, local_k);
                switch (prepared_scorer) {
                    inline else => |scorer| {
                        const needs_exact = switch (plan) {
                            .exact => true,
                            .ann => |available| (if (def.vector_index.algorithm == .muvera)
                                try self.collectMultiAnnMuvera(true, budget, &field, available, base_eligibility, scorer, local_k, ord)
                            else switch (field.quantization) {
                                .none => try self.collectMultiAnnExact(budget, available, base_eligibility, scorer, local_k, ord),
                                inline .scalar8, .binary, .product8, .rotated4 => |quantization| try self.collectMultiAnnQuantized(true, quantization, budget, available, base_eligibility, scorer, local_k, ord),
                            }) == .exact_fallback,
                        };
                        if (needs_exact) try self.collectPreparedExact(.scoring_query, scorer, base_eligibility, ord);
                    },
                }
            }
        }

        fn collectPreparedExact(self: *const SegmentCollection, comptime word_scoring: ?ExactScoring, scorer: anytype, base: BaseEligibility, ord: usize) !void {
            const timer = VectorPhaseTimer.start(self.context.io, self.stats);
            defer timer.finish(self.stats, "exact_ns");
            self.stats.exact_segments += 1;
            // Dense and MultiDense compound scorers can consume a snapshotted
            // word while immutable rows and the full heap stay borrowed.
            if (word_scoring) |scoring| {
                if (base.membership.filter != .sparse) {
                    try self.collectScoredRows(scoring, true, scorer, base.membership.*, ord);
                    return;
                }
            }
            var iterator = base.membership.iterator();
            while (try iterator.next(self.execution)) |doc| {
                const before = self.execution.evaluations;
                const score = try scorer.scoreDocument(doc);
                self.stats.distance_evaluations += self.execution.evaluations - before;
                try self.collector.push(.{ .segment_ord = @intCast(ord), .doc_id = doc, .score = score });
            }
        }

        fn collectDense(self: *const SegmentCollection, budget: *query_memory.Budget, seg: *SegmentReader, ord: usize) !void {
            const context = self.context;
            const field_id = self.field;
            const top_k = self.collector.cap;
            const execution = self.execution;
            const query = self.input.dense;
            try execution.check();
            const scratch = budget.allocator();
            const def = context.schema.field(field_id);
            const vr = try seg.vectorOriginals(field_id);
            var vf = vr.field(field_id) orelse return error.CorruptFile;
            const scores = try vr.prepare(field_id, query);
            if (def.vector_index.quantization != .none) {
                const quantized = seg.vector_extra.?.field(field_id) orelse return error.CorruptFile;
                vf.quantized = quantized.navigationStorage() orelse return error.CorruptFile;
            }
            var storage: EligibilityStorage(.dense) = undefined;
            storage.init(scratch, seg, field_id);
            defer storage.deinit();
            const prepared = (try self.prepareDenseEligibility(&storage, seg)) orelse return;
            const base_eligibility = self.borrowBaseEligibility(.dense, prepared) orelse return;
            const base_count = base_eligibility.count;
            const eligible_count = storage.count;
            const local_k = @min(top_k, base_count);
            const backend: ?vector_index.Field = try seg.vector_backend.field(field_id, def.vector_index);
            const row_bytes = @as(usize, vf.dimensions) * vectors_mod.componentBytes(vf.datatype);
            // Respect caller's `ef_search` (floored only at `local_k`); `chooseDenseSearch`
            // already handles exact vs ANN selection via selectivity and byte-size cost model.
            // Scaling `ef_search` linearly with `num_docs / 16` destroys O(log N) scaling on
            // single-part/compacted HNSW graphs (`ZS-448`).
            var effective = execution.options;
            if (effective.mode == .automatic and def.vector_index.algorithm == .hnsw) {
                const floor_k: u32 = @intCast(@min(local_k, std.math.maxInt(u32)));
                if (floor_k > effective.ef_search) effective.ef_search = floor_k;
            }
            const plan = self.chooseDenseSearch(def.vector_index, backend, base_count, eligible_count, local_k, row_bytes, effective);
            const needs_exact = switch (plan) {
                .exact => true,
                .ann => |available| (try self.collectDenseAnn(budget, available, vr, vf, base_eligibility, &scores, local_k, ord, effective)) == .exact_fallback,
            };
            if (needs_exact) try self.collectDenseExact(&scores, base_eligibility, ord);
        }

        inline fn collectDenseAnn(
            self: *const SegmentCollection,
            budget: *query_memory.Budget,
            backend: vector_index.Field,
            vr: vectors_mod.ImmutableReader,
            vf: vectors_mod.Reader.Field,
            base: BaseEligibility,
            scores: anytype,
            local_k: usize,
            ord: usize,
            options: vector_index.Options,
        ) !CandidateOutcome {
            const context = self.context;
            const execution = self.execution;
            const stats = self.stats;
            const collector = self.collector;
            const scratch = budget.allocator();
            const eligible = base.membership;
            var bounded_options = options;
            bounded_options.max_workspace_bytes -= budget.requested;
            if (bounded_options.max_workspace_bytes == 0) return error.QueryTooComplex;
            const ann_timer = VectorPhaseTimer.start(context.io, stats);
            const result = try backend.searchControlledPrepared(scratch, vr, vf, scores, eligible.*, local_k, bounded_options, execution);
            ann_timer.finish(stats, "ann_ns");
            if (!self.annResultReady(result, local_k)) return .exact_fallback;
            const rescore_timer = VectorPhaseTimer.start(context.io, stats);
            defer rescore_timer.finish(stats, "rescore_ns");
            const quantization: extra_mod.Quantization = if (vf.quantized != null)
                context.schema.field(self.field).vector_index.quantization
            else
                .none;
            for (selectRescoreCandidates(quantization, result.candidates, local_k)) |candidate| {
                if (!eligible.contains(candidate.doc)) return error.CorruptFile;
                try execution.evaluate();
                stats.distance_evaluations += 1;
                stats.rescored_documents += 1;
                try collector.push(.{ .segment_ord = @intCast(ord), .doc_id = candidate.doc, .score = try scores.score(candidate.doc) });
            }
            return .complete;
        }

        inline fn collectDenseExact(
            self: *const SegmentCollection,
            scores: anytype,
            base: BaseEligibility,
            ord: usize,
        ) !void {
            const context = self.context;
            const stats = self.stats;
            const eligible = base.membership;
            const exact_timer = VectorPhaseTimer.start(context.io, stats);
            defer exact_timer.finish(stats, "exact_ns");
            stats.exact_segments += 1;
            // collectDense retains the same segment snapshot and completed
            // selection through all collector allocations. Borrow exact
            // membership as a word; the iterator alone owns progress and
            // the original row scorer still checks every selected doc.
            switch (scores.*) {
                inline else => |*rows| {
                    // Select the producer's existing representation once.
                    // Sparse IDs retain direct scalar publication instead
                    // of crossing a singleton-word wrapper per document.
                    switch (eligible.filter) {
                        .sparse => try self.collectScoredRows(.nearest, false, rows, eligible.*, ord),
                        else => try self.collectScoredRows(.nearest, true, rows, eligible.*, ord),
                    }
                },
            }
        }

        fn collectScoredRows(self: *const SegmentCollection, comptime scoring: ExactScoring, comptime snapshot_words: bool, scorer: anytype, eligible: vector_contract.Eligibility, ord: usize) !void {
            var it = eligible.iterator();
            while (true) {
                const word: vector_contract.Eligibility.Iterator.Word = if (snapshot_words)
                    try it.snapshotWord(self.execution) orelse break
                else
                    .{ .first = try it.next(self.execution) orelse break, .bits = 1 };
                if (snapshot_words) {
                    if (self.collector.borrowFull()) |heap| {
                        try self.collectFullScoredWord(scoring, scorer, &it, word, heap, ord);
                        it.finishWord();
                        continue;
                    }
                }
                try self.consumeScoredWord(scoring, snapshot_words, false, false, scorer, &it, word, {}, {}, ord);
                // Complete only after successful consumption. The full-heap
                // branch also ends its borrows before finishing this word.
                // On error, consumeThrough retains the attempted-doc prefix.
                if (snapshot_words) it.finishWord();
            }
        }

        inline fn collectFullScoredWord(
            self: *const SegmentCollection,
            comptime scoring: ExactScoring,
            scorer: anytype,
            iterator: *vector_contract.Eligibility.Iterator,
            word: vector_contract.Eligibility.Iterator.Word,
            heap: search_mod.TopKCollector.FullHeap,
            ord: usize,
        ) !void {
            // Refill has finished charging. Snapshot membership, the original
            // row kernel and full heap pushes cannot allocate or call out.
            // Sparse-ID/nonfull consumption never enters this work borrow.
            if (execution_mod.borrowLocalWork(execution_mod.borrowCurrent())) |borrowed| {
                var work = borrowed;
                defer work.finish();
                try self.consumeScoredWord(scoring, true, true, true, scorer, iterator, word, &work, heap, ord);
            } else try self.consumeScoredWord(scoring, true, false, true, scorer, iterator, word, {}, heap, ord);
        }

        fn consumeScoredWord(
            self: *const SegmentCollection,
            comptime scoring: ExactScoring,
            comptime snapshot_words: bool,
            comptime local_work: bool,
            comptime full_heap: bool,
            scorer: anytype,
            iterator: *vector_contract.Eligibility.Iterator,
            word: vector_contract.Eligibility.Iterator.Word,
            work: if (local_work) *execution_mod.LocalWork else void,
            heap: if (full_heap) search_mod.TopKCollector.FullHeap else void,
            ord: usize,
        ) !void {
            var remaining = word.bits;
            while (remaining != 0) {
                const shift: u6 = @intCast(@ctz(remaining));
                remaining &= remaining - 1;
                if (snapshot_words) iterator.consumeThrough(shift);
                const doc = word.first + @as(u32, shift);
                if (comptime scoring == .nearest and snapshot_words and @hasDecl(@TypeOf(scorer.*), "prefetch")) {
                    if (remaining != 0) {
                        const next_shift: u6 = @intCast(@ctz(remaining));
                        scorer.prefetch(word.first + @as(u32, next_shift));
                    }
                }
                const score = if (scoring == .nearest) nearest: {
                    // Ordinary/nonfull consumption reacquires Scope after possible
                    // allocation. Local consumption ends before another producer.
                    if (local_work) try self.execution.evaluateLocalWork(work) else try self.execution.evaluate();
                    self.stats.distance_evaluations += 1;
                    break :nearest try scorer.score(doc);
                } else compound: {
                    const before = self.execution.evaluations;
                    const value = if (local_work)
                        try scoreCompoundDocumentWithLocalWork(scorer, work, doc)
                    else
                        try scorer.scoreDocument(doc);
                    self.stats.distance_evaluations += self.execution.evaluations - before;
                    break :compound value;
                };
                const hit: search_mod.Hit = .{ .segment_ord = @intCast(ord), .doc_id = doc, .score = score };
                if (full_heap) try heap.pushWithWork(hit, if (local_work) work else null) else try self.collector.push(hit);
            }
        }
    };

    inline fn scoreCompoundDocumentWithLocalWork(scorer: anytype, work: *execution_mod.LocalWork, doc: u32) !f32 {
        return scorer.scoreDocumentWithLocalWork(work, doc);
    }

    // Retain the original caller-bound collection frame. IDF preparation has
    // its own cold boundary; adding that option must not force ordinary input
    // validation/collection through a new aggregate-argument forwarding frame.
    pub inline fn collectInputWithScratch(self: *const Context, arena: Allocator, scratch: Allocator, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?*const Prepared, corpus: ?*const Prepared, options: vector_index.Options) !search_mod.VectorSearchResult {
        if (corpus != null and (field_id >= self.schema.numFields() or input != .sparse or self.schema.field(field_id).sparse_modifier != .idf)) return error.InvalidQuery;
        if (input == .dense) return self.collectVectorWithScratch(arena, scratch, field_id, input.dense, top_k, filter, options);
        try options.validate();
        if (field_id >= self.schema.numFields()) return error.UnknownField;
        const def = self.schema.field(field_id);
        if (def.type != .vector) return error.NotVector;
        try extra_mod.validateStored(input, def.vector_kind, def.dimensions, def.metric, if (def.vector_kind == .sparse) .float32 else def.vector_datatype);
        var execution = vector_contract.Execution{ .options = options };
        try execution.check();
        var stats = vector_index.Stats{ .timings = if (options.measure_phases) .{} else null };
        if (top_k == 0) return .{ .hits = &.{}, .stats = stats };
        if (def.vector_kind == .sparse) {
            if (def.sparse_modifier == .idf) return self.collectIdfWithScratch(arena, scratch, field_id, input.sparse, top_k, filter, corpus, &execution, &stats);
            return self.collectExtraInput(arena, scratch, field_id, input, top_k, filter, &execution, &stats, null);
        }
        if (def.vector_datatype != .float32) {
            var preparation = query_memory.Budget{ .backing = scratch, .max_bytes = options.max_workspace_bytes, .refund = true };
            var query_storage = std.heap.ArenaAllocator.init(preparation.allocator());
            defer query_storage.deinit();
            const effective = compactInput(query_storage.allocator(), input, def.vector_datatype) catch |err| return if (err == error.OutOfMemory and preparation.limited) error.QueryTooComplex else err;
            return self.collectExtraInput(arena, scratch, field_id, effective, top_k, filter, &execution, &stats, &preparation.requested);
        }
        return self.collectExtraInput(arena, scratch, field_id, input, top_k, filter, &execution, &stats, null);
    }

    /// Prepare one scoring expression against this snapshot. Returned slices
    /// borrow allocator; a separate result filter never changes IDF statistics.
    pub fn prepareScoringQuery(self: *const Context, allocator: Allocator, field_id: u16, source: vector_contract.ScoringQuery, corpus: ?*const Prepared, execution: *vector_contract.Execution) !vector_contract.PreparedScoringQuery {
        if (field_id >= self.schema.numFields()) return error.UnknownField;
        const def = self.schema.field(field_id);
        if (def.type != .vector) return error.NotVector;
        try extra_mod.validateScoringQuery(source, def);
        const count = source.referenceCount();
        if (corpus != null and (def.vector_kind != .sparse or def.sparse_modifier != .idf)) return error.InvalidQuery;
        var effective = source;
        if (def.vector_kind == .sparse and def.sparse_modifier == .idf) {
            const references = try allocator.alloc(vector_contract.Input, count);
            for (references, 0..) |*reference, index| {
                const weighted = try sparse_idf_mod.transform(allocator, self.schema, self.segments, field_id, source.referenceAt(index).sparse, corpus, execution);
                reference.* = .{ .sparse = weighted };
            }
            effective = try source.replaceReferences(allocator, references);
        } else if (def.vector_datatype != .float32) {
            const references = try allocator.alloc(vector_contract.Input, count);
            for (references, 0..) |*reference, index| reference.* = try compactInput(allocator, source.referenceAt(index), def.vector_datatype);
            effective = try source.replaceReferences(allocator, references);
        }
        return vector_contract.PreparedScoringQuery.prepare(allocator, effective, execution);
    }

    pub fn collectScoringQueryWithScratch(self: *const Context, arena: Allocator, scratch: Allocator, field_id: u16, source: vector_contract.ScoringQuery, top_k: usize, filter: ?*const Prepared, corpus: ?*const Prepared, options: vector_index.Options) !search_mod.VectorSearchResult {
        if (source == .nearest) return self.collectInputWithScratch(arena, scratch, field_id, source.nearest, top_k, filter, corpus, options);
        try options.validate();
        var execution = vector_contract.Execution{ .options = options };
        try execution.check();
        var stats = vector_index.Stats{ .timings = if (options.measure_phases) .{} else null };

        var preparation = query_memory.Budget{ .backing = scratch, .max_bytes = options.max_workspace_bytes, .refund = true };
        var query_storage = std.heap.ArenaAllocator.init(preparation.allocator());
        defer query_storage.deinit();
        const query_allocator = query_storage.allocator();
        const prepared_query = self.prepareScoringQuery(query_allocator, field_id, source, corpus, &execution) catch |err| return if (err == error.OutOfMemory and preparation.limited) error.QueryTooComplex else err;
        return self.collectPreparedScoringWithScratch(arena, scratch, field_id, &prepared_query, top_k, filter, &execution, &stats, &preparation.requested);
    }

    inline fn runSegments(
        self: *const Context,
        comptime method: enum { dense, extra, compound },
        arena: Allocator,
        scratch: Allocator,
        field_id: u16,
        input: vector_contract.Input,
        scoring_query: ?*const vector_contract.PreparedScoringQuery,
        top_k: usize,
        filter: ?*const Prepared,
        execution: *vector_contract.Execution,
        stats: *vector_index.Stats,
        preparation_bytes: ?*const usize,
    ) !search_mod.VectorSearchResult {
        var collector = search_mod.TopKCollector.init(arena, top_k);
        defer collector.deinit();
        collector.min_score = execution.options.min_score;
        collector.key_order = self.key_order;
        const use_muvera = method != .dense and self.schema.field(field_id).vector_index.algorithm == .muvera;
        var muvera_state: MuveraQueryState = if (use_muvera) MuveraQueryState.init(scratch, execution.options.max_workspace_bytes, preparation_bytes) else undefined;
        defer if (use_muvera) muvera_state.deinit();
        const effective_prep: ?*const usize = if (use_muvera) &muvera_state.combined_prep else preparation_bytes;
        const collection = SegmentCollection{
            .context = self,
            .scratch = scratch,
            .field = field_id,
            .input = input,
            .scoring_query = scoring_query,
            .filter = filter,
            .execution = execution,
            .stats = stats,
            .collector = &collector,
            .muvera_state = if (use_muvera) &muvera_state else null,
        };
        var storage = std.heap.ArenaAllocator.init(scratch);
        defer storage.deinit();
        for (self.segments, 0..) |*seg, ord| {
            var budget = query_memory.Budget{ .backing = storage.allocator(), .max_bytes = execution.options.max_workspace_bytes, .external = effective_prep };
            (switch (method) {
                .dense => collection.collectDense(&budget, seg, ord),
                .extra => collection.collectExtra(&budget, seg, ord),
                .compound => collection.collectCompound(&budget, seg, ord),
            }) catch |err| {
                if (err == error.OutOfMemory and budget.limited) return error.QueryTooComplex;
                return err;
            };
            if (ord + 1 < self.segments.len) _ = storage.reset(.retain_capacity);
        }
        if (method != .extra) try execution.check();
        std.debug.assert(stats.distance_evaluations == execution.evaluations);
        return .{ .hits = try collector.results(), .stats = stats.* };
    }

    /// Consumes already validated/transformed weights. Never collects IDF again.
    pub fn collectPreparedScoringWithScratch(self: *const Context, arena: Allocator, scratch: Allocator, field_id: u16, prepared_query: *const vector_contract.PreparedScoringQuery, top_k: usize, filter: ?*const Prepared, execution: *vector_contract.Execution, stats: *vector_index.Stats, preparation_bytes: *const usize) !search_mod.VectorSearchResult {
        const options = execution.options;
        if (preparation_bytes.* > options.max_workspace_bytes) return error.QueryTooComplex;
        if (top_k == 0) return .{ .hits = &.{}, .stats = stats.* };
        if (prepared_query.source == .nearest) return switch (prepared_query.source.nearest) {
            .dense => |query| self.collectVectorValidated(arena, scratch, field_id, query, top_k, filter, execution, stats, preparation_bytes),
            else => self.collectExtraInput(arena, scratch, field_id, prepared_query.source.nearest, top_k, filter, execution, stats, preparation_bytes),
        };
        return self.runSegments(.compound, arena, scratch, field_id, prepared_query.source.referenceAt(0), prepared_query, top_k, filter, execution, stats, preparation_bytes);
    }

    /// Opt-in preparation owns weights until the shared collector finishes.
    /// Keep its budget/cleanup off the ordinary Sparse and multi-dense path.
    noinline fn collectIdfWithScratch(self: *const Context, arena: Allocator, scratch: Allocator, field_id: u16, input: vector_contract.Sparse, top_k: usize, filter: ?*const Prepared, corpus: ?*const Prepared, execution: *vector_contract.Execution, stats: *vector_index.Stats) !search_mod.VectorSearchResult {
        const options = execution.options;
        var idf_budget = query_memory.Budget{ .backing = scratch, .max_bytes = options.max_workspace_bytes, .refund = true };
        const weighted = sparse_idf_mod.transform(idf_budget.allocator(), self.schema, self.segments, field_id, input, corpus, execution) catch |err| {
            if (err == error.OutOfMemory and idf_budget.limited) return error.QueryTooComplex;
            return err;
        };
        defer idf_budget.allocator().free(weighted.values);
        return self.collectExtraInput(arena, scratch, field_id, .{ .sparse = weighted }, top_k, filter, execution, stats, &idf_budget.requested);
    }

    // Preserve the existing direct collection boundary. The opt-in caller
    // supplies retained preparation bytes; default collection has no external
    // budget reference or extra forwarding frame for this shared source core.
    inline fn collectExtraInput(self: *const Context, arena: Allocator, scratch: Allocator, field_id: u16, input: vector_contract.Input, top_k: usize, filter: ?*const Prepared, execution: *vector_contract.Execution, stats: *vector_index.Stats, preparation_bytes: ?*const usize) !search_mod.VectorSearchResult {
        return self.runSegments(.extra, arena, scratch, field_id, input, null, top_k, filter, execution, stats, preparation_bytes);
    }

    pub fn collectVectorWithScratch(self: *const Context, arena: Allocator, scratch_backing: Allocator, field_id: u16, query: []const f32, top_k: usize, filter: ?*const Prepared, options: vector_index.Options) !search_mod.VectorSearchResult {
        try options.validate();
        var execution = vector_contract.Execution{ .options = options };
        try execution.check();
        if (field_id >= self.schema.numFields()) return error.UnknownField;
        const def = self.schema.field(field_id);
        if (def.type != .vector) return error.NotVector;
        try extra_mod.validateStored(.{ .dense = query }, def.vector_kind, def.dimensions, def.metric, def.vector_datatype);
        var stats = vector_index.Stats{ .timings = if (options.measure_phases) .{} else null };
        if (top_k == 0) return .{ .hits = &.{}, .stats = stats };
        if (def.vector_datatype != .float32) {
            var preparation = query_memory.Budget{ .backing = scratch_backing, .max_bytes = options.max_workspace_bytes, .refund = true };
            var query_storage = std.heap.ArenaAllocator.init(preparation.allocator());
            defer query_storage.deinit();
            const effective = compactInput(query_storage.allocator(), .{ .dense = query }, def.vector_datatype) catch |err| return if (err == error.OutOfMemory and preparation.limited) error.QueryTooComplex else err;
            return self.collectVectorValidated(arena, scratch_backing, field_id, effective.dense, top_k, filter, &execution, &stats, &preparation.requested);
        }
        return self.collectVectorValidated(arena, scratch_backing, field_id, query, top_k, filter, &execution, &stats, null);
    }

    inline fn collectVectorValidated(self: *const Context, arena: Allocator, scratch_backing: Allocator, field_id: u16, query: []const f32, top_k: usize, filter: ?*const Prepared, execution: *vector_contract.Execution, stats: *vector_index.Stats, preparation_bytes: ?*const usize) !search_mod.VectorSearchResult {
        return self.runSegments(.dense, arena, scratch_backing, field_id, .{ .dense = query }, null, top_k, filter, execution, stats, preparation_bytes);
    }
};

test "vector membership filters preserve Boolean optional MSM exclusion phrase and provider results" {
    const a = std.testing.allocator;
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "text", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "rank", .type = .u64, .filter_index = true });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .l2 });
    _ = try schema.addField(.{ .name = "optional_rank", .type = .u64, .indexed = false });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    const texts = [_][]const u8{ "alpha beta", "alpha gamma", "beta gamma", "gamma" };
    for (0..129) |id| {
        var number: [20]u8 = undefined;
        const vector = [_]f32{ @floatFromInt(id), 0 };
        const rank = try std.fmt.bufPrint(&number, "{d}", .{id % 16});
        const fields = [_]schema_mod.DocField{
            .{ .field_id = 0, .value = texts[id % texts.len] },
            .{ .field_id = 1, .value = rank },
            .{ .field_id = 3, .value = rank },
        };
        try writer.addEncodedDocument(.{
            .fields = fields[0..if (id % 13 == 0) @as(usize, 2) else 3],
            .vectors = if (id % 11 == 0) &.{} else &.{.{ .field_id = 2, .values = &vector }},
        });
    }
    try writer.commit();
    var reader = try lib_mod.IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    const range: search_mod.Node = .{ .range = .{ .field = 1, .min = 3, .max = 12 } };
    const terms = [_]search_mod.Node{ .{ .term = .{ .field = 0, .term = "alpha" } }, .{ .term = .{ .field = 0, .term = "beta" } } };
    const roots = [_]search_mod.Node{
        .{ .boolean = .{ .musts = &.{range}, .shoulds = &terms, .minimum_should_match = 0 } },
        .{ .boolean = .{ .musts = &.{range}, .shoulds = &terms, .minimum_should_match = 1 } },
        .{ .boolean = .{ .musts = &.{range}, .shoulds = &terms, .minimum_should_match = 2 } },
        .{ .boolean = .{ .shoulds = &terms } },
        .{ .boolean = .{ .musts = &.{range}, .must_nots = terms[0..1] } },
        .{ .boolean = .{ .musts = &.{.{ .boolean = .{ .shoulds = &terms } }} } },
        .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } },
        .{ .span = .{ .field = 0, .source = .{ .term = "alpha" } } },
        .match_all,
        .{ .exists = 1 },
        .{ .exists = 3 },
        .{ .range = .{ .field = 1, .min = 0, .max = 15 } },
        .{ .range = .{ .field = 3, .min = 0, .max = 15 } },
        .{ .range = .{ .field = 1, .min = 99, .max = 100 } },
    };
    const Provider = struct {
        fn score(_: []const u8, _: similarity_mod.Inputs) f32 {
            @panic("vector membership must not request a lexical score");
        }
    };
    for ([_]bool{ false, true }) |provider| {
        for (roots, 0..) |root, variant| {
            for ([_]vector_contract.Mode{ .exact, .ann }) |mode| {
                const filter = search_mod.Query{ .root = root, .similarity = .{ .provider = if (provider) .{ .name = "membership-only", .score = Provider.score } else null } };
                var result = try reader.knnOwned(a, 2, &.{ 0, 0 }, 129, filter, .{ .mode = mode, .visit_limit = 1 }, 8 * 1024 * 1024);
                defer result.deinit();
                var at: usize = 0;
                var filter_matches: u64 = 0;
                for (0..129) |id| {
                    const alpha = id % 4 < 2;
                    const beta = id % 4 == 0 or id % 4 == 2;
                    const numeric = id % 16 >= 3 and id % 16 <= 12;
                    const expected = switch (variant) {
                        0 => numeric,
                        1 => numeric and (alpha or beta),
                        2 => numeric and alpha and beta,
                        3, 5 => alpha or beta,
                        4 => numeric and !alpha,
                        6 => id % 4 == 0,
                        7 => alpha,
                        8, 9, 11 => true,
                        10, 12 => id % 13 != 0,
                        13 => false,
                        else => unreachable,
                    };
                    if (!expected) continue;
                    filter_matches += 1;
                    if (id % 11 == 0) continue;
                    try std.testing.expect(at < result.hits.len);
                    try std.testing.expectEqual(@as(u32, @intCast(id)), result.hits[at].doc_id);
                    try std.testing.expectEqual(@as(u32, 0), result.hits[at].segment_ord);
                    at += 1;
                }
                try std.testing.expectEqual(at, result.hits.len);
                try std.testing.expectEqual(filter_matches, result.vector_stats.eligibility_docs_tested);
            }
        }
    }
    // Preparation still validates a score-only optional child before lowering.
    const invalid = search_mod.Query{ .root = .{ .boolean = .{
        .musts = &.{range},
        .shoulds = &.{.{ .boost = .{ .query = &terms[0], .factor = -1 } }},
    } } };
    try std.testing.expectError(error.InvalidQuery, reader.knnOwned(a, 2, &.{ 0, 0 }, 1, invalid, .{ .mode = .exact }, 8 * 1024 * 1024));
}
test "exact numeric mask keeps narrow vector presence and releases transferred allocations on failure" {
    const a = std.testing.allocator;
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "number", .type = .u64, .filter_index = true });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .l2 });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..257) |id| {
        var buffer: [20]u8 = undefined;
        const value = try std.fmt.bufPrint(&buffer, "{d}", .{id % 16});
        const vector = [_]f32{ @floatFromInt(id), 0 };
        try writer.addEncodedDocument(.{
            .fields = &.{.{ .field_id = 0, .value = value }},
            .vectors = if (id % 113 == 0) &.{.{ .field_id = 1, .values = &vector }} else &.{},
        });
    }
    try writer.commit();
    var reader = try lib_mod.IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    const filter: search_mod.Query = .{ .root = .{ .range = .{ .field = 0, .min = 0, .max = 8 } } };
    const Check = struct {
        fn run(allocator: Allocator, r: *lib_mod.IndexReader, query: search_mod.Query) !void {
            var result = try r.knnOwned(allocator, 1, &.{ 0, 0 }, 10, query, .{ .mode = .exact }, 1024 * 1024);
            defer result.deinit();
            try std.testing.expectEqual(@as(u64, 3), result.vector_stats.eligible_docs);
            try std.testing.expectEqual(@as(u64, 145), result.vector_stats.eligibility_docs_tested);
            try std.testing.expectEqual(@as(u32, 1), result.vector_stats.sparse_filter_segments);
            try std.testing.expectEqual(@as(usize, 3), result.hits.len);
            try std.testing.expectEqual(@as(u32, 0), result.hits[0].doc_id);
            try std.testing.expectEqual(@as(u32, 113), result.hits[1].doc_id);
            try std.testing.expectEqual(@as(u32, 226), result.hits[2].doc_id);
        }
    };
    try Check.run(a, &reader, filter);
    try allocation_test_mod.checkAllFailures(a, Check.run, .{ &reader, filter });
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, reader.knnOwned(a, 1, &.{ 0, 0 }, 10, filter, .{ .mode = .exact, .cancelled = &cancelled }, 1024 * 1024));
    try std.testing.expectError(error.QueryTooComplex, reader.knnOwned(a, 1, &.{ 0, 0 }, 10, filter, .{ .mode = .exact, .max_work = 10 }, 1024 * 1024));
}
test "vector prepared originals preserve zero one candidates and one row delta snapshots" {
    const a = std.testing.allocator;
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "id", .type = .string });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .cosine, .vector_index = .{ .quantization = .scalar8 } });
    _ = try schema.addField(.{ .name = "dot", .type = .vector, .dimensions = 2, .metric = .dot });
    _ = try schema.addField(.{ .name = "distance", .type = .vector, .dimensions = 2, .metric = .l2 });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for ([_][]const u8{ "a", "b", "c" }) |id| try writer.addEncodedDocument(.{
        .fields = &.{.{ .field_id = 0, .value = id }},
        .vectors = &.{
            .{ .field_id = 1, .values = &.{ 1, 0 } },
            .{ .field_id = 2, .values = &.{ 1, 0 } },
            .{ .field_id = 3, .values = &.{ 1, 0 } },
        },
    });
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    const empty: search_mod.Query = .{ .root = .{ .term = .{ .field = 0, .term = "absent" } } };
    const one: search_mod.Query = .{ .root = .{ .term = .{ .field = 0, .term = "c" } } };
    // One public exact loop serves every owner-selected metric. Distinct
    // scores prevent the metric dispatch from passing on unit-vector ties.
    for ([_]f32{ @floatCast((1 + 1 / @sqrt(@as(f64, 2))) / 2), 1, 0.5 }, 1..) |expected, fid| {
        var singleton = try pinned.knnOwned(a, @intCast(fid), &.{ 1, 1 }, 1, one, .{ .mode = .exact, .max_distance_evaluations = 1 }, 1024 * 1024);
        defer singleton.deinit();
        try std.testing.expectEqual(@as(usize, 1), singleton.hits.len);
        try std.testing.expectEqual(@as(u32, 2), singleton.hits[0].doc_id);
        try std.testing.expectEqual(expected, singleton.hits[0].score);
        try std.testing.expectEqual(@as(u64, 1), singleton.vector_stats.distance_evaluations);
        try std.testing.expectError(error.QueryTooComplex, pinned.knnOwned(a, @intCast(fid), &.{ 1, 1 }, 1, one, .{ .mode = .exact, .max_distance_evaluations = 0 }, 1024 * 1024));
    }
    {
        var none = try pinned.knnOwned(a, 1, &.{ 1, 0 }, 1, empty, .{ .mode = .exact, .max_distance_evaluations = 0 }, 1024 * 1024);
        defer none.deinit();
        try std.testing.expectEqual(@as(usize, 0), none.hits.len);
        try std.testing.expectEqual(@as(u64, 0), none.vector_stats.distance_evaluations);
        var singleton = try pinned.knnOwned(a, 1, &.{ 1, 0 }, 1, one, .{ .mode = .exact, .max_distance_evaluations = 1 }, 1024 * 1024);
        defer singleton.deinit();
        try std.testing.expectEqual(@as(usize, 1), singleton.hits.len);
        try std.testing.expectEqual(@as(u32, 2), singleton.hits[0].doc_id);
        try std.testing.expectEqual(@as(f32, 1), singleton.hits[0].score);
        try std.testing.expectEqual(@as(u64, 1), singleton.vector_stats.distance_evaluations);
        try std.testing.expectError(error.QueryTooComplex, pinned.knnOwned(a, 1, &.{ 1, 0 }, 1, one, .{ .mode = .exact, .max_distance_evaluations = 0 }, 1024 * 1024));
    }
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteQuery(one));
    try writer.addEncodedDocument(.{
        .fields = &.{.{ .field_id = 0, .value = "c" }},
        .vectors = &.{
            .{ .field_id = 1, .values = &.{ 0, 1 } },
            .{ .field_id = 2, .values = &.{ 1, 0 } },
            .{ .field_id = 3, .values = &.{ 1, 0 } },
        },
    });
    try writer.commit();
    var current = try writer.reader();
    defer current.deinit();
    for ([_]vector_contract.Mode{ .exact, .ann }) |mode| {
        const eval_limit: u64 = if (mode == .exact) 1 else 2;
        var changed = try current.knnOwned(a, 1, &.{ 1, 0 }, 1, one, .{ .mode = mode, .max_distance_evaluations = eval_limit }, 1024 * 1024);
        defer changed.deinit();
        try std.testing.expectEqual(@as(usize, 1), changed.hits.len);
        try std.testing.expectEqual(@as(f32, 0.5), changed.hits[0].score);
        try std.testing.expectEqual(eval_limit, changed.vector_stats.distance_evaluations);
    }
    var original = try current.vectorValuesOwned(a, .{ .segment_ord = 1, .doc_id = 0 }, 1);
    defer original.deinit();
    try std.testing.expectEqualSlices(f32, &.{ 0, 1 }, original.value.?.dense);
    var old = try pinned.knnOwned(a, 1, &.{ 1, 0 }, 1, one, .{ .mode = .exact, .max_distance_evaluations = 1 }, 1024 * 1024);
    defer old.deinit();
    try std.testing.expectEqual(@as(f32, 1), old.hits[0].score);
    _ = try writer.deleteQuery(one);
    try writer.addEncodedDocument(.{
        .fields = &.{.{ .field_id = 0, .value = "c" }},
        .vectors = &.{
            .{ .field_id = 2, .values = &.{ 1, 0 } },
            .{ .field_id = 3, .values = &.{ 1, 0 } },
        },
    });
    try writer.commit();
    var cleared = try writer.reader();
    defer cleared.deinit();
    var none = try cleared.knnOwned(a, 1, &.{ 1, 0 }, 1, one, .{ .mode = .exact, .max_distance_evaluations = 0 }, 1024 * 1024);
    defer none.deinit();
    try std.testing.expectEqual(@as(usize, 0), none.hits.len);
    try std.testing.expectEqual(@as(u64, 0), none.vector_stats.distance_evaluations);
    // The native all-documents window must reflect replacement and deletion
    // cleanly while pinned readers keep their original vectors.
    const all: search_mod.Query = .{ .root = .match_all };
    for ([_]vector_contract.Mode{ .exact, .ann }) |mode| {
        var changed_all = try current.knnOwned(a, 1, &.{ 1, 0 }, 3, all, .{ .mode = mode, .visit_limit = 1 }, 1024 * 1024);
        defer changed_all.deinit();
        try std.testing.expectEqual(@as(usize, 3), changed_all.hits.len);
        try std.testing.expectEqual(@as(f32, 0.5), changed_all.hits[2].score);
        var cleared_all = try cleared.knnOwned(a, 1, &.{ 1, 0 }, 3, all, .{ .mode = mode, .visit_limit = 1 }, 1024 * 1024);
        defer cleared_all.deinit();
        try std.testing.expectEqual(@as(usize, 2), cleared_all.hits.len);
        for (cleared_all.hits, 0..) |hit, i| try std.testing.expectEqual(@as(u32, @intCast(i)), hit.doc_id);
        var pinned_all = try pinned.knnOwned(a, 1, &.{ 1, 0 }, 3, all, .{ .mode = mode, .visit_limit = 1 }, 1024 * 1024);
        defer pinned_all.deinit();
        try std.testing.expectEqual(@as(usize, 3), pinned_all.hits.len);
        for (pinned_all.hits, 0..) |hit, i| {
            try std.testing.expectEqual(@as(u32, @intCast(i)), hit.doc_id);
            try std.testing.expectEqual(@as(f32, 1), hit.score);
        }
    }
}
test "dense native full words match shared work and failure prefixes" {
    const a = std.testing.allocator;
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .l2 });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..193) |doc| {
        const vector = [_]f32{ @floatFromInt(doc % 17), 2 };
        try writer.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 0, .values = &vector }} });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const context = Context{ .schema = &reader.schema, .segments = reader.segments, .io = reader.io };
    const original = try reader.segments[0].vectorOriginals(0);
    const scores = try original.prepare(0, &.{ 0, 0 });
    const eligible = vector_contract.Eligibility{ .docs = 193, .present = reader.segments[0].vectorPresence(0) };
    for ([_]usize{ 0, 64, 80, 120, 10_000 }) |limit| for ([_]u64{ 0, 9, 70, 10_000 }) |distances| {
        var expected_hits: [12]search_mod.Hit = undefined;
        var expected_len: usize = 0;
        var expected_work: usize = 0;
        var expected_stats: vector_index.Stats = undefined;
        var expected_failure: ?anyerror = null;
        for (0..2) |mode| {
            var scope = execution_mod.Scope{ .cancelled = null, .max_work = limit, .local_only = mode == 1 };
            scope.enter();
            defer scope.leave();
            var execution = vector_contract.Execution{ .options = .{ .max_distance_evaluations = distances } };
            var stats = vector_index.Stats{};
            var collector = search_mod.TopKCollector.init(a, 12);
            defer collector.deinit();
            const collection = Context.SegmentCollection{ .context = &context, .scratch = a, .field = 0, .input = .{ .dense = &.{ 0, 0 } }, .filter = null, .execution = &execution, .stats = &stats, .collector = &collector };
            var failure: ?anyerror = null;
            switch (scores) {
                inline else => |*rows| collection.collectScoredRows(.nearest, true, rows, eligible, 0) catch |err| {
                    failure = err;
                },
            }
            const hits = try collector.results();
            defer a.free(hits);
            if (mode == 0) {
                expected_len = hits.len;
                @memcpy(expected_hits[0..expected_len], hits);
                expected_work = scope.work.load(.monotonic);
                expected_stats = stats;
                expected_failure = failure;
            } else {
                try std.testing.expectEqual(expected_failure, failure);
                try std.testing.expectEqual(expected_work, scope.work.load(.monotonic));
                try std.testing.expectEqualDeep(expected_stats, stats);
                try std.testing.expectEqualSlices(search_mod.Hit, expected_hits[0..expected_len], hits);
            }
        }
    };
}
test "vector eligibility uses complete snapshot presence and preserves deletion bounds" {
    const a = std.testing.allocator;
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "id", .type = .u64 });
    _ = try schema.addField(.{ .name = "complete", .type = .vector, .dimensions = 1, .metric = .dot });
    _ = try schema.addField(.{ .name = "partial", .type = .vector, .dimensions = 1, .metric = .dot });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "0" }}, .vectors = &.{ .{ .field_id = 1, .values = &.{1} }, .{ .field_id = 2, .values = &.{1} } } });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "1" }}, .vectors = &.{.{ .field_id = 1, .values = &.{1} }} });
    try writer.commit();
    var original = try writer.reader();
    defer original.deinit();
    const Check = struct {
        fn run(reader: *lib_mod.IndexReader, field: u16, complete: bool, expected: u128) !void {
            var storage: EligibilityStorage(.dense) = undefined;
            storage.init(std.testing.allocator, &reader.segments[0], field);
            defer storage.deinit();
            try std.testing.expectEqual(complete, storage.membership.present == null);
            try std.testing.expectEqual(expected, try storage.membership.mask(0, 3));
            try std.testing.expectError(error.CorruptFile, storage.membership.mask(1, 3));
            var result = try reader.knnOwned(std.testing.allocator, field, &.{1}, 10, null, .{ .mode = .exact }, 1024 * 1024);
            defer result.deinit();
            try std.testing.expectEqual(@as(usize, @popCount(expected)), result.hits.len);
            for (result.hits) |hit| try std.testing.expect(expected & (@as(u128, 1) << @intCast(hit.doc_id)) != 0);
        }
    };
    try Check.run(&original, 1, true, 3);
    try Check.run(&original, 2, false, 1);
    const second = search_mod.Query{ .root = .{ .range = .{ .field = 0, .min = 1, .max = 1 } } };
    _ = try writer.deleteQuery(second);
    var deleted = try writer.reader();
    defer deleted.deinit();
    try Check.run(&deleted, 1, false, 1);
    try Check.run(&original, 1, true, 3);
}
test "public composite vector queries share exact ANN filter delta and budget contracts" {
    const a = std.testing.allocator;
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "tag", .type = .string });
    _ = try schema.addField(.{ .name = "dense", .type = .vector, .dimensions = 2, .metric = .dot });
    _ = try schema.addField(.{ .name = "sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot });
    _ = try schema.addField(.{ .name = "multi", .type = .vector, .vector_kind = .multi_dense, .dimensions = 2, .metric = .dot });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    const values = [_][2]f32{ .{ 1, 0 }, .{ 0.8, 0.2 }, .{ 0, 1 }, .{ -1, 0 } };
    const sparse_indices = [_][]const u32{ &.{0}, &.{ 0, 1 }, &.{1}, &.{0} };
    const sparse_values = [_][]const f32{ &.{1}, &.{ 0.8, 0.2 }, &.{1}, &.{-1} };
    for (values, 0..) |value, doc| try writer.addEncodedDocument(.{
        .fields = &.{.{ .field_id = 0, .value = if (doc == 1) "drop" else "keep" }},
        .vectors = &.{.{ .field_id = 1, .values = &value }},
        .sparse_vectors = &.{.{ .field_id = 2, .indices = sparse_indices[doc], .values = sparse_values[doc] }},
        .multi_vectors = &.{.{ .field_id = 3, .values = &value, .rows = 1 }},
    });
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    var storage = std.heap.ArenaAllocator.init(a);
    defer storage.deinit();
    const arena = storage.allocator();
    const filter: search_mod.Query = .{ .root = .{ .term = .{ .field = 0, .term = "keep" } } };
    var prepared_filter = try reader.prepare(a, filter);
    defer prepared_filter.deinit();

    const dense_positive = [_]vector_contract.Input{.{ .dense = &.{ 1, 0 } }};
    const dense_negative = [_]vector_contract.Input{.{ .dense = &.{ 0, 1 } }};
    const dense_query: vector_contract.ScoringQuery = .{ .recommend_sum_scores = .{ .positives = &dense_positive, .negatives = &dense_negative } };
    const dense_exact = try reader.vectorQuery(arena, 1, dense_query, 4, filter, .{ .mode = .exact, .max_distance_evaluations = 6 });
    try std.testing.expectEqual(@as(usize, 3), dense_exact.hits.len);
    for (dense_exact.hits, [_]u32{ 0, 2, 3 }, [_]f32{ 1, -1, -1 }) |hit, doc, score| {
        try std.testing.expectEqual(doc, hit.doc_id);
        try std.testing.expectEqual(score, hit.score);
    }
    const dense_ann = try reader.vectorQuery(arena, 1, dense_query, 4, filter, .{ .mode = .ann, .ef_search = 16, .visit_limit = 64 });
    try std.testing.expectEqualSlices(search_mod.Hit, dense_exact.hits, dense_ann.hits);
    try std.testing.expect(dense_ann.stats.ann_segments > 0);

    const sparse_positive = [_]vector_contract.Input{.{ .sparse = .{ .indices = &.{0}, .values = &.{1} } }};
    const sparse_negative = [_]vector_contract.Input{.{ .sparse = .{ .indices = &.{1}, .values = &.{1} } }};
    const sparse_result = try reader.vectorQuery(arena, 2, .{ .recommend_sum_scores = .{ .positives = &sparse_positive, .negatives = &sparse_negative } }, 4, filter, .{ .mode = .ann });
    try std.testing.expectEqualSlices(search_mod.Hit, dense_exact.hits, sparse_result.hits);
    try std.testing.expectEqual(@as(u32, 0), sparse_result.stats.ann_segments);

    const multi_positive = [_]vector_contract.Input{.{ .multi_dense = .{ .values = &.{ 1, 0 }, .rows = 1 } }};
    const multi_negative = [_]vector_contract.Input{.{ .multi_dense = .{ .values = &.{ 0, 1 }, .rows = 1 } }};
    const multi_query: vector_contract.ScoringQuery = .{ .recommend_sum_scores = .{ .positives = &multi_positive, .negatives = &multi_negative } };
    const multi_exact = try reader.vectorQuery(arena, 3, multi_query, 4, filter, .{ .mode = .exact });
    const multi_ann = try reader.vectorQuery(arena, 3, multi_query, 4, filter, .{ .mode = .ann, .visit_limit = 64 });
    try std.testing.expectEqualSlices(search_mod.Hit, dense_exact.hits, multi_exact.hits);
    try std.testing.expectEqualSlices(search_mod.Hit, multi_exact.hits, multi_ann.hits);
    try std.testing.expect(multi_ann.stats.ann_segments > 0);

    const pair = [_]vector_contract.ContextPair{.{ .positive = dense_positive[0], .negative = dense_negative[0] }};
    const best = try reader.vectorQuery(arena, 1, .{ .recommend_best_score = .{ .positives = &dense_positive, .negatives = &dense_negative } }, 4, null, .{ .mode = .exact });
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 3, 2 }, &.{ best.hits[0].doc_id, best.hits[1].doc_id, best.hits[2].doc_id, best.hits[3].doc_id });
    const context = try reader.vectorQuery(arena, 1, .{ .context = .{ .pairs = &pair } }, 4, null, .{ .mode = .exact });
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, &.{ context.hits[0].doc_id, context.hits[1].doc_id, context.hits[2].doc_id, context.hits[3].doc_id });
    const discover = try reader.vectorQuery(arena, 1, .{ .discover = .{ .target = .{ .dense = &.{ 1, 1 } }, .pairs = &pair } }, 4, null, .{ .mode = .exact });
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, &.{ discover.hits[0].doc_id, discover.hits[1].doc_id, discover.hits[2].doc_id, discover.hits[3].doc_id });
    const feedback_items = [_]vector_contract.FeedbackItem{ .{ .vector = dense_positive[0], .score = 0.9 }, .{ .vector = dense_negative[0], .score = 0.4 } };
    const feedback = try reader.vectorQuery(arena, 1, .{ .feedback = .{ .target = .{ .dense = &.{ 1, 1 } }, .items = &feedback_items, .coefficients = .{ .a = 0.5, .b = 1, .c = 2 } } }, 4, null, .{ .mode = .exact });
    for (feedback.hits, [_]u32{ 0, 1, 2, 3 }, [_]f32{ 1.5, 1.1, -0.5, -1.5 }) |hit, doc, score| {
        try std.testing.expectEqual(doc, hit.doc_id);
        try std.testing.expectApproxEqAbs(score, hit.score, 0.000001);
    }

    try std.testing.expectError(error.QueryTooComplex, reader.vectorQuery(arena, 1, dense_query, 4, null, .{ .mode = .exact, .max_distance_evaluations = 7 }));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, reader.vectorQuery(arena, 1, dense_query, 4, null, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.InvalidVector, reader.vectorQuery(arena, 1, .{ .context = .{ .pairs = &.{.{ .positive = dense_positive[0], .negative = sparse_negative[0] }} } }, 1, null, .{}));
}
test "dense numeric selection transfers ids bitmap and identity with owned failure cleanup" {
    const a = std.testing.allocator;
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "number", .type = .u64, .filter_index = true });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .dot });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..4097) |id| {
        var bytes: [20]u8 = undefined;
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = try std.fmt.bufPrint(&bytes, "{d}", .{id}) }}, .vectors = &.{.{ .field_id = 1, .values = &.{ 1, 0 } }} });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    var eligibility: EligibilityStorage(.dense) = undefined;
    eligibility.init(a, &reader.segments[0], 1);
    defer eligibility.deinit();
    try std.testing.expect(eligibility.membership.present == null);
    const Check = struct {
        fn run(backing: Allocator, r: *lib_mod.IndexReader, maximum: u64, options: vector_contract.Options) !void {
            const filter = search_mod.Query{ .root = .{ .range = .{ .field = 0, .min = 0, .max = maximum } } };
            var result = try r.knnOwned(backing, 1, &.{ 1, 0 }, 10, filter, options, 1024 * 1024);
            defer result.deinit();
            const count = @min(maximum + 1, 4097);
            try std.testing.expectEqual(count, result.vector_stats.eligible_docs);
            try std.testing.expectEqual(@as(usize, @intCast(@min(count, 10))), result.hits.len);
            for (result.hits, 0..) |hit, id| {
                try std.testing.expectEqual(@as(u32, @intCast(id)), hit.doc_id);
                try std.testing.expectEqual(@as(f32, 1), hit.score);
            }
            if (maximum == 0) try std.testing.expectEqual(@as(u32, 1), result.vector_stats.sparse_filter_segments);
            if (maximum == 2096) try std.testing.expectEqual(@as(u32, 1), result.vector_stats.dense_filter_segments);
            if (maximum == 4096) try std.testing.expectEqual(@as(u32, 1), result.vector_stats.identity_filter_segments);
        }
    };
    for ([_]u64{ 0, 2096, 4096 }) |maximum| {
        try Check.run(a, &reader, maximum, .{ .mode = .exact });
        try Check.run(a, &reader, maximum, .{ .mode = .ann });
        try allocation_test_mod.checkAllFailures(a, Check.run, .{ &reader, maximum, vector_contract.Options{ .mode = .exact } });
    }
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, Check.run(a, &reader, 2096, .{ .mode = .exact, .cancelled = &cancelled }));
    try std.testing.expectError(error.QueryTooComplex, Check.run(a, &reader, 2096, .{ .mode = .exact, .max_workspace_bytes = 1 }));
    try std.testing.expectError(error.QueryTooComplex, Check.run(a, &reader, 2096, .{ .mode = .exact, .max_distance_evaluations = 0 }));
    try std.testing.expectError(error.QueryTooComplex, Check.run(a, &reader, 2096, .{ .mode = .exact, .max_work = 0 }));
}
test "dense transferred numeric selection preserves HNSW eligibility and fallback results" {
    const a = std.testing.allocator;
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "indexed", .type = .u64, .filter_index = true });
    _ = try schema.addField(.{ .name = "plain", .type = .u64 });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .l2, .vector_index = .{ .algorithm = .hnsw } });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..257) |id| {
        var bytes: [20]u8 = undefined;
        const value = try std.fmt.bufPrint(&bytes, "{d}", .{id});
        const values = [_]f32{ @floatFromInt(id), 0 };
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = value }, .{ .field_id = 1, .value = value } }, .vectors = &.{.{ .field_id = 2, .values = &values }} });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    for ([_]u64{ 0, 128, 256 }) |maximum| for ([_]u32{ 1, 10_000 }) |visits| {
        const options = vector_contract.Options{ .mode = .ann, .ef_search = 64, .visit_limit = visits };
        const indexed = search_mod.Query{ .root = .{ .range = .{ .field = 0, .min = 0, .max = maximum } } };
        const plain = search_mod.Query{ .root = .{ .range = .{ .field = 1, .min = 0, .max = maximum } } };
        var direct = try reader.knnOwned(a, 2, &.{ 100, 0 }, 10, indexed, options, 1024 * 1024);
        defer direct.deinit();
        var reference = try reader.knnOwned(a, 2, &.{ 100, 0 }, 10, plain, options, 1024 * 1024);
        defer reference.deinit();
        try std.testing.expectEqualSlices(search_mod.Hit, reference.hits, direct.hits);
        try std.testing.expectEqual(reference.vector_stats.ann_segments, direct.vector_stats.ann_segments);
        try std.testing.expectEqual(reference.vector_stats.fallback_segments, direct.vector_stats.fallback_segments);
        for (direct.hits) |hit| {
            try std.testing.expect(hit.doc_id <= maximum);
            const distance = @as(f32, @floatFromInt(hit.doc_id)) - 100;
            try std.testing.expectApproxEqAbs(1 / (1 + distance * distance), hit.score, 0.000001);
        }
    };
    const all = search_mod.Query{ .root = .{ .range = .{ .field = 0, .min = 0, .max = 256 } } };
    var byte_planned = try reader.knnOwned(a, 2, &.{ 100, 0 }, 10, all, .{ .mode = .automatic, .exact_threshold = 0, .ef_search = 1 }, 1024 * 1024);
    defer byte_planned.deinit();
    try std.testing.expectEqual(@as(u32, 1), byte_planned.vector_stats.exact_segments);
    try std.testing.expectEqual(@as(u32, 1), byte_planned.vector_stats.cost_based_segments);
    var graph_planned = try reader.knnOwned(a, 2, &.{ 100, 0 }, 10, all, .{ .mode = .automatic, .exact_threshold = 0, .full_scan_threshold_bytes = 0, .ef_search = 1 }, 1024 * 1024);
    defer graph_planned.deinit();
    try std.testing.expectEqual(@as(u32, 1), graph_planned.vector_stats.ann_segments);
}
test "multivector compressed navigation keeps original scores filters updates and reopen" {
    const a = std.testing.allocator;
    inline for (.{ .dot, .cosine, .l2, .manhattan }) |metric| {
        var fixture = try test_index.Index.init();
        defer fixture.deinit();
        var schema = schema_mod.Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "tag", .type = .string });
        inline for (.{ .scalar8, .binary, .product8 }, .{ "scalar", "binary", "product" }) |quantization, name| {
            _ = try schema.addField(.{ .name = name, .type = .vector, .vector_kind = .multi_dense, .dimensions = 3, .metric = metric, .vector_index = .{ .quantization = quantization } });
        }
        var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
        defer writer.deinit();
        const rows = [_][]const f32{ &.{ 1, 2, -1 }, &.{ -1, -2, 1, 2, 1, 3 }, &.{ 10, 0.1, -2 }, &.{ -4, -3, -2 }, &.{ 0.1, 4, 2 } };
        for (rows, 0..) |values, i| {
            try writer.addEncodedDocument(.{
                .fields = &.{.{ .field_id = 0, .value = if (i == 2) "drop" else "keep" }},
                .multi_vectors = &.{ .{ .field_id = 1, .values = values, .rows = @intCast(values.len / 3) }, .{ .field_id = 2, .values = values, .rows = @intCast(values.len / 3) }, .{ .field_id = 3, .values = values, .rows = @intCast(values.len / 3) } },
            });
            if (i == 2) try writer.flushSegment();
        }
        try writer.commit();
        const query: vector_contract.Input = .{ .multi_dense = .{ .values = &.{ 1, 2, -1, -1, 1, 2 }, .rows = 2 } };
        const negative = [_]vector_contract.Input{.{ .multi_dense = .{ .values = &.{ -1, -2, 1 }, .rows = 1 } }};
        const compound: vector_contract.ScoringQuery = .{ .recommend_sum_scores = .{ .positives = &.{query}, .negatives = &negative } };
        const filter: search_mod.Query = .{ .root = .{ .term = .{ .field = 0, .term = "keep" } } };
        for (0..3) |phase| {
            if (phase == 1) {
                const selection: search_mod.Query = .{ .root = .{ .term = .{ .field = 0, .term = "drop" } } };
                _ = try writer.deleteQuery(selection);
                try writer.addEncodedDocument(.{
                    .fields = &.{.{ .field_id = 0, .value = "drop" }},
                    .multi_vectors = &.{
                        .{ .field_id = 1, .values = query.multi_dense.values, .rows = query.multi_dense.rows },
                        .{ .field_id = 2, .values = query.multi_dense.values, .rows = query.multi_dense.rows },
                        .{ .field_id = 3, .values = query.multi_dense.values, .rows = query.multi_dense.rows },
                    },
                });
                try writer.commit();
            } else if (phase == 2) {
                try writer.optimize();
                try writer.commit();
            }
            var reader = try lib_mod.IndexReader.open(a, std.testing.io, fixture.path());
            defer reader.deinit();
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const mem = arena.allocator();
            for ([_]u16{ 1, 2, 3 }) |field_id| {
                for ([_]?search_mod.Query{ null, filter }) |selected| {
                    const exact = try reader.vectorSearch(mem, field_id, query, 5, selected, .{ .mode = .exact });
                    const ann = try reader.vectorSearch(mem, field_id, query, 5, selected, .{ .mode = .ann });
                    try std.testing.expectEqualSlices(search_mod.Hit, exact.hits, ann.hits);
                    try std.testing.expect(ann.stats.ann_segments > 0);
                    try std.testing.expect(ann.stats.rescored_documents > 0);
                    const exact_compound = try reader.vectorQuery(mem, field_id, compound, 5, selected, .{ .mode = .exact });
                    const ann_compound = try reader.vectorQuery(mem, field_id, compound, 5, selected, .{ .mode = .ann });
                    try std.testing.expectEqualSlices(search_mod.Hit, exact_compound.hits, ann_compound.hits);
                    try std.testing.expect(ann_compound.stats.ann_segments > 0);
                    try std.testing.expect(ann_compound.stats.rescored_documents > 0);
                }
                try std.testing.expectError(error.QueryTooComplex, reader.vectorSearch(mem, field_id, query, 5, null, .{ .mode = .ann, .max_distance_evaluations = 1 }));
                var cancelled = std.atomic.Value(bool).init(true);
                try std.testing.expectError(error.SearchCancelled, reader.vectorSearch(mem, field_id, query, 5, null, .{ .mode = .ann, .cancelled = &cancelled }));
            }
        }
    }
}
test "product dense navigation preserves original datatype scores compound filters and reopen" {
    const a = std.testing.allocator;
    inline for (.{ .dot, .cosine, .l2, .manhattan }) |metric| {
        var fixture = try test_index.Index.init();
        defer fixture.deinit();
        var schema = schema_mod.Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "v", .type = .vector, .dimensions = 5, .metric = metric, .vector_datatype = .float16, .vector_index = .{ .quantization = .product8 } });
        var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
        defer writer.deinit();
        for (0..12) |i| {
            const x: f32 = @floatFromInt(i);
            try writer.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 0, .values = &.{ x, 1, -x, 0.1, 3 } }} });
            if (i == 5) try writer.flushSegment();
        }
        try writer.commit();
        const input: vector_contract.Input = .{ .dense = &.{ 4, 1, -4, 0.1, 3 } };
        const query: vector_contract.ScoringQuery = .{ .recommend_sum_scores = .{ .positives = &.{input}, .negatives = &.{.{ .dense = &.{ 2, 1, -2, 0.1, 3 } }} } };
        for (0..3) |phase| {
            if (phase == 1) {
                _ = try writer.deleteQuery(.{ .root = .match_all });
                for (0..12) |_| try writer.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 0, .values = input.dense }} });
                try writer.commit();
            } else if (phase == 2) {
                try writer.optimize();
                try writer.commit();
            }
            var reader = try lib_mod.IndexReader.open(a, std.testing.io, fixture.path());
            defer reader.deinit();
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const mem = arena.allocator();
            const exact = try reader.vectorSearch(mem, 0, input, 12, null, .{ .mode = .exact });
            const ann = try reader.vectorSearch(mem, 0, input, 12, null, .{ .mode = .ann });
            try std.testing.expectEqualSlices(search_mod.Hit, exact.hits, ann.hits);
            const ec = try reader.vectorQuery(mem, 0, query, 12, null, .{ .mode = .exact });
            const ac = try reader.vectorQuery(mem, 0, query, 12, null, .{ .mode = .ann });
            try std.testing.expectEqualSlices(search_mod.Hit, ec.hits, ac.hits);
            try std.testing.expectError(error.QueryTooComplex, reader.vectorSearch(mem, 0, input, 2, null, .{ .mode = .ann, .max_workspace_bytes = 32 }));
        }
    }
}
test "rotated navigation connects dense multi filters compound updates merge and reopen" {
    const a = std.testing.allocator;
    inline for (.{ .dot, .cosine, .l2 }) |metric| {
        var fixture = try test_index.Index.init();
        defer fixture.deinit();
        var schema = schema_mod.Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "tag", .type = .string });
        inline for (.{ .dense, .multi_dense }, .{ "dense", "multi" }) |kind, name| {
            _ = try schema.addField(.{ .name = name, .type = .vector, .vector_kind = kind, .dimensions = 3, .metric = metric, .vector_datatype = .float16, .vector_index = .{ .quantization = .rotated4 } });
        }
        var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
        defer writer.deinit();
        for (0..8) |i| {
            const x: f32 = @floatFromInt(i);
            try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = if (i % 3 == 0) "drop" else "keep" }}, .vectors = &.{.{ .field_id = 1, .values = &.{ x, 1, -x } }}, .multi_vectors = &.{.{ .field_id = 2, .values = &.{ x, 1, -x, 0.1, 2, 3 }, .rows = 2 }} });
            if (i == 3) try writer.flushSegment();
        }
        try writer.commit();
        const inputs = [_]vector_contract.Input{ .{ .dense = &.{ 4, 1, -4 } }, .{ .multi_dense = .{ .values = &.{ 4, 1, -4, 0, 2, 1 }, .rows = 2 } } };
        const filter: search_mod.Query = .{ .root = .{ .term = .{ .field = 0, .term = "keep" } } };
        for (0..3) |phase| {
            if (phase == 1) {
                _ = try writer.deleteQuery(filter);
                for (0..5) |_| try writer.addEncodedDocument(.{
                    .fields = &.{.{ .field_id = 0, .value = "keep" }},
                    .vectors = &.{.{ .field_id = 1, .values = inputs[0].dense }},
                    .multi_vectors = &.{.{ .field_id = 2, .values = inputs[1].multi_dense.values, .rows = inputs[1].multi_dense.rows }},
                });
                try writer.commit();
            } else if (phase == 2) {
                try writer.optimize();
                try writer.commit();
            }
            var reader = try lib_mod.IndexReader.open(a, std.testing.io, fixture.path());
            defer reader.deinit();
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const mem = arena.allocator();
            for (inputs, [_]u16{ 1, 2 }) |input, field| {
                for ([_]?search_mod.Query{ null, filter }) |selected| {
                    const exact = try reader.vectorSearch(mem, field, input, 8, selected, .{ .mode = .exact });
                    const ann = try reader.vectorSearch(mem, field, input, 8, selected, .{ .mode = .ann });
                    try std.testing.expectEqualSlices(search_mod.Hit, exact.hits, ann.hits);
                    // Updated eligible rows are searched exactly in the delta.
                    if (phase != 1) try std.testing.expect(ann.stats.ann_segments > 0);
                    const query: vector_contract.ScoringQuery = .{ .recommend_sum_scores = .{ .positives = &.{input}, .negatives = &.{} } };
                    const ec = try reader.vectorQuery(mem, field, query, 8, selected, .{ .mode = .exact });
                    const ac = try reader.vectorQuery(mem, field, query, 8, selected, .{ .mode = .ann });
                    try std.testing.expectEqualSlices(search_mod.Hit, ec.hits, ac.hits);
                }
                try std.testing.expectError(error.QueryTooComplex, reader.vectorSearch(mem, field, input, 2, null, .{ .mode = .ann, .max_workspace_bytes = 1 }));
            }
        }
    }
    var invalid = schema_mod.Schema.init(a);
    defer invalid.deinit();
    try std.testing.expectError(error.InvalidVector, invalid.addField(.{ .name = "v", .type = .vector, .dimensions = 3, .metric = .manhattan, .vector_index = .{ .quantization = .rotated4 } }));
}
test "ZS-389 compound dense ANN converts raw navigation distances to public similarities across metrics and quantizations" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    // 1. Large finite L2 vectors where raw `-d^2` overflows f32 to `-inf`, plus manhattan & cosine.
    for ([_]vectors_mod.Metric{ .l2, .manhattan, .cosine }) |metric| {
        for ([_]extra_mod.Quantization{ .none, .scalar8, .binary }) |quant| {
            var fixture = try test_index.Index.init();
            defer fixture.deinit();
            var schema = schema_mod.Schema.init(a);
            defer schema.deinit();
            _ = try schema.addField(.{
                .name = "v",
                .type = .vector,
                .dimensions = 4,
                .metric = metric,
                .vector_index = .{ .quantization = quant, .hnsw = .{ .m = 8, .ef_construction = 32 } },
            });
            var writer = try lib_mod.IndexWriter.create(a, io, fixture.path(), &schema);
            defer writer.deinit();
            const scale: f32 = if (metric == .l2 and quant == .none) 1.0e20 else 1.0;
            for (0..16) |i| {
                const fi: f32 = @floatFromInt(i + 1);
                const vals = [_]f32{ scale * fi, scale * (17.0 - fi), -scale * fi, scale * 0.5 };
                try writer.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 0, .values = &vals }} });
            }
            try writer.commit();
            var reader = try lib_mod.IndexReader.open(a, io, fixture.path());
            defer reader.deinit();
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const mem = arena.allocator();
            const pos_vals = [_]f32{ scale * 2.0, scale * 15.0, -scale * 2.0, scale * 0.5 };
            const neg_vals = [_]f32{ scale * 15.0, scale * 2.0, -scale * 15.0, scale * 0.5 };
            const query: vector_contract.ScoringQuery = .{
                .recommend_sum_scores = .{
                    .positives = &.{.{ .dense = &pos_vals }},
                    .negatives = &.{.{ .dense = &neg_vals }},
                },
            };
            const res_exact = try reader.vectorQuery(mem, 0, query, 5, null, .{ .mode = .exact });
            const res_ann = try reader.vectorQuery(mem, 0, query, 5, null, .{ .mode = .ann, .ef_search = 64 });
            try std.testing.expectEqual(@as(usize, 5), res_ann.hits.len);
            try std.testing.expect(res_ann.stats.ann_segments > 0);
            try std.testing.expectEqual(res_exact.hits[0].doc_id, res_ann.hits[0].doc_id);
        }
    }
}
test "ZS-395 validateStored on top_k=0, feedback coefficients, float32 dot compound ANN exact parity, and sparse partial key_order" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try @import("../../testing/index.zig").Index.init();
    defer fixture.deinit();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    const f16_fid = try schema.addField(.{
        .name = "v16",
        .type = .vector,
        .dimensions = 2,
        .metric = .dot,
        .vector_datatype = .float16,
    });
    const u8_fid = try schema.addField(.{
        .name = "vu8",
        .type = .vector,
        .dimensions = 2,
        .metric = .cosine,
        .vector_datatype = .uint8,
    });
    const dot_fid = try schema.addField(.{
        .name = "vdot",
        .type = .vector,
        .dimensions = 3,
        .metric = .dot,
        .vector_index = .{ .hnsw = .{ .m = 8, .ef_construction = 32 } },
    });
    const sparse_fid = try schema.addField(.{
        .name = "vsp",
        .type = .vector,
        .vector_kind = .sparse,
        .metric = .dot,
    });

    var writer = try lib_mod.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    // Catastrophic cancellation test vectors for float32 dot: [2^24, 1, -2^24] · [1, 1, 1] = 1.0 in f64 vs 0.0 in f32.
    const big: f32 = 16777216.0;
    try writer.addEncodedDocument(.{
        .vectors = &.{.{ .field_id = dot_fid, .values = &.{ big, 1.0, -big } }},
        .sparse_vectors = &.{.{ .field_id = sparse_fid, .indices = &.{0}, .values = &.{10.0} }},
    });
    try writer.addEncodedDocument(.{
        .vectors = &.{.{ .field_id = dot_fid, .values = &.{ big, 0.25, -big } }},
        .sparse_vectors = &.{.{ .field_id = sparse_fid, .indices = &.{0}, .values = &.{5.0} }},
    });
    try writer.addEncodedDocument(.{
        .vectors = &.{.{ .field_id = dot_fid, .values = &.{ 0.0, 0.5, 0.0 } }},
        .sparse_vectors = &.{.{ .field_id = sparse_fid, .indices = &.{0}, .values = &.{1.0} }},
    });
    try writer.commit();

    var reader = try lib_mod.IndexReader.open(a, io, fixture.path());
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const mem = arena.allocator();

    // 1. float16 overflow & uint8 post-truncation zero-norm must fail even at top_k == 0.
    try std.testing.expectError(error.InvalidVector, reader.vectorSearch(mem, f16_fid, .{ .dense = &.{ 100000.0, 1.0 } }, 0, null, .{}));
    try std.testing.expectError(error.InvalidVector, reader.vectorSearch(mem, u8_fid, .{ .dense = &.{ 0.5, 0.5 } }, 0, null, .{}));

    // 2. collectScoringQueryWithScratch must validate on top_k == 0 and reject non-finite feedback coefficients.
    const ref_v = [_]f32{ 1.0, 1.0, 1.0 };
    const bad_feedback: vector_contract.ScoringQuery = .{ .feedback = .{
        .target = .{ .dense = &ref_v },
        .items = &.{.{ .vector = .{ .dense = &ref_v }, .score = 1.0 }},
        .coefficients = .{ .a = std.math.nan(f32), .b = 1.0, .c = 1.0 },
    } };
    try std.testing.expectError(error.InvalidQuery, reader.vectorQuery(mem, dot_fid, bad_feedback, 0, null, .{}));
    try std.testing.expectError(error.UnknownField, reader.vectorQuery(mem, 99, .{ .recommend_sum_scores = .{ .positives = &.{.{ .dense = &ref_v }}, .negatives = &.{} } }, 0, null, .{}));

    // 3. Compound float32 .dot ANN must rescore from originals for exact f64 parity.
    const pos = [_]f32{ 1.0, 1.0, 1.0 };
    const cmp_q: vector_contract.ScoringQuery = .{ .recommend_sum_scores = .{ .positives = &.{.{ .dense = &pos }}, .negatives = &.{} } };
    const exact_res = try reader.vectorQuery(mem, dot_fid, cmp_q, 3, null, .{ .mode = .exact });
    const ann_res = try reader.vectorQuery(mem, dot_fid, cmp_q, 3, null, .{ .mode = .ann, .ef_search = 16 });
    try std.testing.expectEqual(@as(usize, 3), ann_res.hits.len);
    for (exact_res.hits, ann_res.hits) |e, got| {
        try std.testing.expectEqual(e.doc_id, got.doc_id);
        try std.testing.expectEqual(e.score, got.score);
    }

    // 4. Sparse WAND pruning must NOT bypass KeyOrder.key() when complete_for_snapshot == false.
    const PartialKeys = struct {
        fn key(_: *const anyopaque, hit: search_mod.Hit) anyerror![]const u8 {
            if (hit.doc_id == 2) return error.UnpreparedTie;
            return "a";
        }
    };
    var ctx = Context{
        .io = reader.io,
        .schema = &reader.schema,
        .segments = reader.segments,
        .key_order = .{
            .context = undefined,
            .key_fn = PartialKeys.key,
            .complete_for_snapshot = false,
        },
    };
    try std.testing.expectError(error.UnpreparedTie, ctx.collectInputWithScratch(mem, a, sparse_fid, .{ .sparse = .{ .indices = &.{0}, .values = &.{1.0} } }, 1, null, null, .{}));
}

test "ZS-505 MUVERA multi-vector indexing, quantizations, compound scoring, hybridInput, merge, budgets, and corrupt-header rejection" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const snapshot_mod = @import("../../index/catalog/snapshot.zig");
    const integrity_mod = @import("../../index/catalog/integrity.zig");

    // 1. Schema & Config validation invariants + snapshot_id sensitivity.
    {
        var bad = schema_mod.Schema.init(a);
        defer bad.deinit();
        try std.testing.expectError(error.InvalidVector, bad.addField(.{
            .name = "dense_muvera",
            .type = .vector,
            .dimensions = 8,
            .metric = .cosine,
            .vector_index = .{ .algorithm = .muvera },
        }));
        try std.testing.expectError(error.InvalidVector, bad.addField(.{
            .name = "sparse_muvera",
            .type = .vector,
            .vector_kind = .sparse,
            .metric = .dot,
            .vector_index = .{ .algorithm = .muvera },
        }));
        try std.testing.expectError(error.InvalidVector, bad.addField(.{
            .name = "l2_muvera",
            .type = .vector,
            .vector_kind = .multi_dense,
            .dimensions = 8,
            .metric = .l2,
            .vector_index = .{ .algorithm = .muvera },
        }));
        try std.testing.expectError(error.InvalidVector, bad.addField(.{
            .name = "manhattan_muvera",
            .type = .vector,
            .vector_kind = .multi_dense,
            .dimensions = 8,
            .metric = .manhattan,
            .vector_index = .{ .algorithm = .muvera },
        }));
        try std.testing.expectError(error.NotVector, bad.addField(.{
            .name = "text_muvera",
            .type = .text,
            .vector_index = .{ .algorithm = .muvera },
        }));
        try std.testing.expectError(error.InvalidAnnOptions, bad.addField(.{
            .name = "too_wide_fde",
            .type = .vector,
            .vector_kind = .multi_dense,
            .dimensions = 64,
            .metric = .cosine,
            .vector_index = .{ .algorithm = .muvera, .muvera = .{ .num_repetitions = 20, .simhash_projections = 4, .projection_dimensions = 32 } },
        }));

        var s1 = schema_mod.Schema.init(a);
        defer s1.deinit();
        _ = try s1.addField(.{
            .name = "mv",
            .type = .vector,
            .vector_kind = .multi_dense,
            .dimensions = 16,
            .metric = .cosine,
            .vector_index = .{ .algorithm = .muvera, .muvera = .{ .num_repetitions = 8, .simhash_projections = 3, .projection_dimensions = 8, .seed = 11 } },
        });
        var s2 = schema_mod.Schema.init(a);
        defer s2.deinit();
        _ = try s2.addField(.{
            .name = "mv",
            .type = .vector,
            .vector_kind = .multi_dense,
            .dimensions = 16,
            .metric = .cosine,
            .vector_index = .{ .algorithm = .muvera, .muvera = .{ .num_repetitions = 8, .simhash_projections = 3, .projection_dimensions = 8, .seed = 22 } },
        });
        try std.testing.expect(!std.mem.eql(u8, &snapshot_mod.snapshot(&s1, &.{}), &snapshot_mod.snapshot(&s2, &.{})));
    }

    // 2. End-to-end indexing across .cosine and .dot, all 5 quantizations, missing docs, filter, compound query, hybridInput, delete, optimize() merge, reopen, checkIndex.
    inline for (.{ .cosine, .dot }) |metric| {
        var fixture = try test_index.Index.init();
        defer fixture.deinit();
        var schema = schema_mod.Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "title", .type = .text, .indexed = true, .stored = true }); // 0
        _ = try schema.addField(.{ .name = "tag", .type = .string, .indexed = true, .stored = true }); // 1
        inline for (.{ .none, .scalar8, .binary, .product8, .rotated4 }, .{ "mv_none", "mv_sq8", "mv_bin", "mv_pq8", "mv_rot4" }) |quant, fname| {
            _ = try schema.addField(.{
                .name = fname,
                .type = .vector,
                .vector_kind = .multi_dense,
                .dimensions = 16,
                .metric = metric,
                .vector_datatype = if (quant == .rotated4) .float16 else .float32,
                .stored = true,
                .vector_index = .{
                    .algorithm = .muvera,
                    .quantization = quant,
                    .hnsw = .{ .m = 12, .ef_construction = 64 },
                    .muvera = .{ .num_repetitions = 8, .simhash_projections = 3, .projection_dimensions = 8, .rescore_multiplier = 4 },
                },
            });
        }

        var writer = try lib_mod.IndexWriter.create(a, io, fixture.path(), &schema);
        defer writer.deinit();

        // Target query has 3 distinct 16-d tokens. Doc 17 embeds those 3 tokens among 6 tokens; other docs have orthogonal/shifted token clouds; doc 5 has null multi_vectors.
        const q_tokens = [_]f32{
            1.0, 0.2, -0.3, 0.8, 0.1, -0.5, 0.4, 0.9, -0.2, 0.7, 0.3, -0.6, 0.5, 0.1, -0.4, 0.2,
            -0.6, 0.9, 0.4, -0.1, 0.7, 0.3, -0.8, 0.2, 0.5, -0.3, 0.8, 0.1, -0.7, 0.6, 0.2, -0.5,
            0.3, -0.4, 0.9, 0.5, -0.8, 0.2, 0.6, -0.7, 0.1, 0.4, -0.5, 0.9, 0.2, -0.3, 0.8, 0.6,
        };
        for (0..48) |doc_idx| {
            const title = if (doc_idx == 17 or doc_idx == 33) "colbert late interaction zig" else "ordinary document";
            const tag = if (doc_idx % 2 == 1) "keep" else "even";
            if (doc_idx == 5) {
                try writer.addEncodedDocument(.{
                    .fields = &.{ .{ .field_id = 0, .value = title }, .{ .field_id = 1, .value = tag } },
                });
                continue;
            }
            var tok_buf: [6 * 16]f32 = undefined;
            for (0..6) |r| {
                for (0..16) |d| {
                    const phase: f32 = @as(f32, @floatFromInt(doc_idx * 17 + r * 7 + d * 3));
                    tok_buf[r * 16 + d] = @sin(phase * 0.37) + 0.5 * @cos(phase * 0.19);
                }
            }
            if (doc_idx == 17) {
                @memcpy(tok_buf[3 * 16 .. 6 * 16], &q_tokens);
            }
            try writer.addEncodedDocument(.{
                .fields = &.{ .{ .field_id = 0, .value = title }, .{ .field_id = 1, .value = tag } },
                .multi_vectors = &.{
                    .{ .field_id = 2, .values = &tok_buf, .rows = 6 },
                    .{ .field_id = 3, .values = &tok_buf, .rows = 6 },
                    .{ .field_id = 4, .values = &tok_buf, .rows = 6 },
                    .{ .field_id = 5, .values = &tok_buf, .rows = 6 },
                    .{ .field_id = 6, .values = &tok_buf, .rows = 6 },
                },
            });
            if (doc_idx == 23) try writer.flushSegment();
        }
        try writer.commit();

        const q_input = vector_contract.Input{ .multi_dense = .{ .values = &q_tokens, .rows = 3 } };
        const neg_row = [_]f32{ -1.0, -0.2, 0.3, -0.8, -0.1, 0.5, -0.4, -0.9, 0.2, -0.7, -0.3, 0.6, -0.5, -0.1, 0.4, -0.2 };
        const neg_inputs = [_]vector_contract.Input{.{ .multi_dense = .{ .values = &neg_row, .rows = 1 } }};
        const compound: vector_contract.ScoringQuery = .{ .recommend_sum_scores = .{ .positives = &.{q_input}, .negatives = &neg_inputs } };
        const keep_filter: search_mod.Query = .{ .root = .{ .term = .{ .field = 1, .term = "keep" } } };
        const lex_query: search_mod.Query = .{ .root = .{ .term = .{ .field = 0, .term = "colbert" } } };

        for (0..2) |phase| {
            if (phase == 1) {
                _ = try writer.deleteTerm("tag", "even");
                try writer.optimize();
                try writer.commit();
            }
            try integrity_mod.checkIndex(a, io, fixture.path());
            var reader = try lib_mod.IndexReader.open(a, io, fixture.path());
            defer reader.deinit();
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const mem = arena.allocator();

            for ([_]u16{ 2, 3, 4, 5, 6 }) |fid| {
                for ([_]?search_mod.Query{ null, keep_filter }) |flt| {
                    const exact = try reader.vectorSearch(mem, fid, q_input, 5, flt, .{ .mode = .exact });
                    const ann = try reader.vectorSearch(mem, fid, q_input, 5, flt, .{ .mode = .ann, .ef_search = 48 });
                    try std.testing.expectEqual(@as(usize, 5), ann.hits.len);
                    try std.testing.expect(ann.stats.ann_segments > 0);
                    try std.testing.expect(ann.stats.rescored_documents > 0);
                    // Top-1 document (doc 17) must match exact top-1 and carry exact rescored MaxSim score!
                    try std.testing.expectEqual(exact.hits[0].segment_ord, ann.hits[0].segment_ord);
                    try std.testing.expectEqual(exact.hits[0].doc_id, ann.hits[0].doc_id);
                    try std.testing.expectApproxEqAbs(exact.hits[0].score, ann.hits[0].score, 1e-5);

                    const ec = try reader.vectorQuery(mem, fid, compound, 5, flt, .{ .mode = .exact });
                    const ac = try reader.vectorQuery(mem, fid, compound, 5, flt, .{ .mode = .ann, .ef_search = 48 });
                    try std.testing.expectEqual(@as(usize, 5), ac.hits.len);
                    try std.testing.expect(ac.stats.ann_segments > 0);
                    try std.testing.expectEqual(ec.hits[0].doc_id, ac.hits[0].doc_id);
                    try std.testing.expectApproxEqAbs(ec.hits[0].score, ac.hits[0].score, 1e-5);
                }

                // Hybrid BM25 + MUVERA multi-vector RRF search (direct, prepared, and owned).
                const hyb = try reader.hybridInputSearch(mem, lex_query, fid, q_input, 5, keep_filter, .{
                    .vector_search = .{ .mode = .ann, .ef_search = 48 },
                });
                try std.testing.expect(hyb.hits.len >= 2);
                try std.testing.expect(hyb.vector_stats.ann_segments > 0);

                var prep_lex = try reader.prepare(a, lex_query);
                defer prep_lex.deinit();
                var prep_flt = try reader.prepare(a, keep_filter);
                defer prep_flt.deinit();
                var hyb_owned = try reader.hybridInputOwnedPrepared(a, &prep_lex, fid, q_input, 5, &prep_flt, .{
                    .vector_search = .{ .mode = .ann, .ef_search = 48 },
                }, 4 * 1024 * 1024);
                defer hyb_owned.deinit();
                try std.testing.expectEqualSlices(search_mod.Hit, hyb.hits, hyb_owned.hits);

                // Visit-limit = 1 triggers exact fallback and still returns exact top-K.
                const exact_all = try reader.vectorSearch(mem, fid, q_input, 5, null, .{ .mode = .exact });
                const fallback_res = try reader.vectorSearch(mem, fid, q_input, 5, null, .{ .mode = .ann, .visit_limit = 1 });
                try std.testing.expect(fallback_res.stats.fallback_segments > 0);
                try std.testing.expectEqualSlices(search_mod.Hit, exact_all.hits, fallback_res.hits);

                // Resource budgets and cancellation.
                try std.testing.expectError(error.QueryTooComplex, reader.vectorSearch(mem, fid, q_input, 5, null, .{ .mode = .ann, .max_workspace_bytes = 64 }));
                try std.testing.expectError(error.QueryTooComplex, reader.vectorSearch(mem, fid, q_input, 5, null, .{ .mode = .ann, .max_distance_evaluations = 1 }));
                var cancelled = std.atomic.Value(bool).init(true);
                try std.testing.expectError(error.SearchCancelled, reader.vectorSearch(mem, fid, q_input, 5, null, .{ .mode = .ann, .cancelled = &cancelled }));
            }
        }
    }

    // 3. Corrupt `.vextra` FDE header tampering fails closed with `error.CorruptFile`.
    {
        const rows = [_]?vector_contract.Input{
            .{ .multi_dense = .{ .values = &.{ 1.0, 0.5, -0.5, 0.25, 0.75, -1.0, 0.5, 0.5 }, .rows = 2 } },
            .{ .multi_dense = .{ .values = &.{ -0.5, 1.0, 0.25, -0.75 }, .rows = 1 } },
        };
        var image: std.ArrayList(u8) = .empty;
        defer image.deinit(a);
        try extra_mod.write(&image, a, rows.len, &.{.{
            .field = 0,
            .kind = .multi_dense,
            .dimensions = 4,
            .metric = .cosine,
            .rows = .{ .inputs = &rows },
            .muvera = .{
                .muvera = .{ .num_repetitions = 4, .simhash_projections = 2, .projection_dimensions = 4 },
                .hnsw = .{ .m = 4, .ef_construction = 16 },
            },
        }});
        const valid_reader = try extra_mod.Reader.init(image.items);
        const vf = valid_reader.field(0).?;
        try std.testing.expect(vf.fde_index);
        const hdr = try vf.fdeHeader();
        try std.testing.expectEqual(@as(u16, 4 * 4 * 4), hdr.fde_dimensions);

        // Corrupt reserved bytes in FDE header and recompute outer CRC32 so inner FDE validation catches it!
        const extra_slice = vf.extra.slice;
        const extra_off = @intFromPtr(extra_slice.ptr) - @intFromPtr(image.items.ptr);
        const count = std.mem.readInt(u32, extra_slice[0..4], .little);
        const rows_len_off = 4 + @as(usize, count) * 4;
        const rows_len: usize = @intCast(std.mem.readInt(u64, extra_slice[rows_len_off..][0..8], .little));
        const fde_hdr_off = extra_off + rows_len_off + 8 + rows_len;
        image.items[fde_hdr_off + 6] = 1; // reserved != 0
        const crc_off = image.items.len - 4;
        std.mem.writeInt(u32, image.items[crc_off..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(image.items[0..crc_off]), .little);
        try std.testing.expectError(error.CorruptFile, extra_mod.Reader.init(image.items));
    }
}

test "ZS-509 tiled SIMD MaxSim preserves exactness across slice/file, f32/f16, cosine/dot, overflow fallback, and per-query rescore_multiplier" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    inline for (.{ vectors_mod.Metric.cosine, vectors_mod.Metric.dot }) |metric| {
        inline for (.{ vectors_mod.Datatype.float32, vectors_mod.Datatype.float16 }) |dt| {
            inline for (.{ false, true }) |on_disk| {
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                const mem = arena.allocator();

                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                const dir_path = try tmp.dir.realPathFileAlloc(io, ".", mem);

                var schema = schema_mod.Schema.init(a);
                defer schema.deinit();
                const id_fid = try schema.addField(.{ .name = "id", .type = .string, .indexed = true, .stored = true });
                const mv_fid = try schema.addField(.{
                    .name = "mv",
                    .type = .vector,
                    .vector_kind = .multi_dense,
                    .dimensions = 13, // non-multiple-of-4 dims to exercise SIMD + scalar tail!
                    .metric = metric,
                    .vector_datatype = dt,
                    .vector_index = .{
                        .algorithm = .muvera,
                        .quantization = .scalar8,
                        .on_disk = on_disk,
                        .hnsw = .{ .m = 8, .ef_construction = 32 },
                        .muvera = .{ .num_repetitions = 4, .simhash_projections = 2, .projection_dimensions = 8, .rescore_multiplier = 2 },
                    },
                });

                var writer = try @import("../../index/write/writer.zig").IndexWriter.create(a, io, dir_path, &schema);
                defer writer.deinit();

                const doc_count: usize = 36;
                const doc_rows: usize = 7; // non-multiple-of-4 doc rows!
                const dims: usize = 13;
                var vals_buf = try mem.alloc(f32, doc_count * doc_rows * dims);
                for (0..doc_count) |d| {
                    for (0..doc_rows) |r| {
                        const row_slice = vals_buf[(d * doc_rows + r) * dims ..][0..dims];
                        for (row_slice, 0..) |*v, k| {
                            const seed: f32 = @floatFromInt(@as(i32, @intCast((d * 11 + r * 7 + k * 5 + 1) % 29)) - 14);
                            v.* = if (d == 5 and r < 3) (if (k == r) 2.5 else 0.05 * seed) else 0.1 * seed;
                        }
                    }
                    var id_buf: [16]u8 = undefined;
                    const id_s = try std.fmt.bufPrint(&id_buf, "d{d}", .{d});
                    try writer.addDocument(.{ .fields = &.{
                        .{ .field = id_fid, .value = .{ .string = id_s } },
                        .{ .field = mv_fid, .value = .{ .vector = .{ .multi_dense = .{ .rows = doc_rows, .values = vals_buf[d * doc_rows * dims ..][0 .. doc_rows * dims] } } } },
                    } });
                }
                try writer.commit();

                var reader = try @import("../../index/read/reader.zig").IndexReader.open(a, io, dir_path);
                defer reader.deinit();

                // Odd 9 query rows to exercise 4+4+1 query tiles!
                const q_rows: usize = 9;
                var q_vals = try mem.alloc(f32, q_rows * dims);
                for (0..q_rows) |qr| {
                    const dst = q_vals[qr * dims ..][0..dims];
                    const src_r = qr % 3;
                    @memcpy(dst, vals_buf[(5 * doc_rows + src_r) * dims ..][0..dims]);
                }
                const q_input: vector_contract.Input = .{ .multi_dense = .{ .rows = q_rows, .values = q_vals } };

                const exact = try reader.vectorSearch(mem, mv_fid, q_input, 5, null, .{ .mode = .exact });
                const ann_small = try reader.vectorSearch(mem, mv_fid, q_input, 5, null, .{ .mode = .ann, .ef_search = 32, .rescore_multiplier = 2 });
                const ann_wide = try reader.vectorSearch(mem, mv_fid, q_input, 5, null, .{ .mode = .ann, .ef_search = 64, .rescore_multiplier = 12 });
                try std.testing.expectEqual(@as(usize, 5), exact.hits.len);
                try std.testing.expectEqual(@as(usize, 5), ann_small.hits.len);
                try std.testing.expectEqual(@as(usize, 5), ann_wide.hits.len);
                try std.testing.expect(ann_wide.stats.rescored_documents >= ann_small.stats.rescored_documents);
                try std.testing.expectEqual(exact.hits[0].doc_id, ann_wide.hits[0].doc_id);
                try std.testing.expectApproxEqAbs(exact.hits[0].score, ann_wide.hits[0].score, 1e-4);

                // Invalid rescore_multiplier fails closed!
                try std.testing.expectError(error.InvalidQuery, reader.vectorSearch(mem, mv_fid, q_input, 5, null, .{ .mode = .ann, .rescore_multiplier = 0 }));
                try std.testing.expectError(error.InvalidQuery, reader.vectorSearch(mem, mv_fid, q_input, 5, null, .{ .mode = .ann, .rescore_multiplier = 1001 }));
            }
        }
    }

    // Extreme finite f32 values whose f32 dot overflows must recover cleanly via canonical f64 fallback!
    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const mem = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir_path = try tmp.dir.realPathFileAlloc(io, ".", mem);

        var schema = schema_mod.Schema.init(a);
        defer schema.deinit();
        const mv_fid = try schema.addField(.{
            .name = "mv",
            .type = .vector,
            .vector_kind = .multi_dense,
            .dimensions = 4,
            .metric = .cosine,
            .vector_index = .{ .algorithm = .flat },
        });
        var writer = try @import("../../index/write/writer.zig").IndexWriter.create(a, io, dir_path, &schema);
        defer writer.deinit();
        const huge_doc = [_]f32{ 1e20, 1e20, 1e20, 1e20, -1e20, 1e20, -1e20, 1e20 };
        try writer.addDocument(.{ .fields = &.{.{ .field = mv_fid, .value = .{ .vector = .{ .multi_dense = .{ .rows = 2, .values = &huge_doc } } } }} });
        try writer.commit();

        var reader = try @import("../../index/read/reader.zig").IndexReader.open(a, io, dir_path);
        defer reader.deinit();
        const huge_q = [_]f32{ 1e20, 1e20, 1e20, 1e20, 1e20, 1e20, 1e20, 1e20 };
        const res = try reader.vectorSearch(mem, mv_fid, .{ .multi_dense = .{ .rows = 2, .values = &huge_q } }, 1, null, .{ .mode = .exact });
        try std.testing.expectEqual(@as(usize, 1), res.hits.len);
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), res.hits[0].score, 1e-4);

        // Tiny finite f32 cosine vectors (1e-25) whose f32 dot underflows to 0.0 must recover exact 1.0 via f64 fallback!
        var tmp_tiny = std.testing.tmpDir(.{});
        defer tmp_tiny.cleanup();
        const tiny_path = try tmp_tiny.dir.realPathFileAlloc(io, ".", mem);
        var w_tiny = try @import("../../index/write/writer.zig").IndexWriter.create(a, io, tiny_path, &schema);
        defer w_tiny.deinit();
        const tiny_doc = [_]f32{ 1e-25, 1e-25, 1e-25, 1e-25, -1e-25, 1e-25, -1e-25, 1e-25 };
        try w_tiny.addDocument(.{ .fields = &.{.{ .field = mv_fid, .value = .{ .vector = .{ .multi_dense = .{ .rows = 2, .values = &tiny_doc } } } }} });
        try w_tiny.commit();
        var r_tiny = try @import("../../index/read/reader.zig").IndexReader.open(a, io, tiny_path);
        defer r_tiny.deinit();
        const tiny_q = [_]f32{ 1e-25, 1e-25, 1e-25, 1e-25, 1e-25, 1e-25, 1e-25, 1e-25 };
        const res_tiny = try r_tiny.vectorSearch(mem, mv_fid, .{ .multi_dense = .{ .rows = 2, .values = &tiny_q } }, 1, null, .{ .mode = .exact });
        try std.testing.expectEqual(@as(usize, 1), res_tiny.hits.len);
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), res_tiny.hits[0].score, 1e-4);
    }

    // Corrupt NaN doc vector and corrupt negative d_norm in sumMaxRangeWide MUST fail closed with CorruptFile!
    {
        const RowScorer = vectors_mod.PreparedRows(.cosine, .float32);
        const stride = comptime vectors_mod.rowStride(4, .cosine, .float32);
        var raw_rows: [2 * stride]u8 = @splat(0);
        // Row 0: valid unit-like vector [1, 0, 0, 0] with norm = 1.0
        raw_rows[0] = 1;
        std.mem.writeInt(u32, raw_rows[1..5], @bitCast(@as(f32, 1.0)), .little);
        std.mem.writeInt(u64, raw_rows[17..25], @bitCast(@as(f64, 1.0)), .little);
        // Row 1: corrupt NaN component with finite norm = 1.0
        raw_rows[stride] = 1;
        std.mem.writeInt(u32, raw_rows[stride + 1 ..][0..4], @bitCast(std.math.nan(f32)), .little);
        std.mem.writeInt(u64, raw_rows[stride + 17 ..][0..8], @bitCast(@as(f64, 1.0)), .little);

        const q0 = [_]f32{ 1, 0, 0, 0 };
        const q1 = [_]f32{ 0, 1, 0, 0 };
        const q_rows = [_]RowScorer{
            .{ .rows = .{ .slice = .{ .ptr = @ptrCast(raw_rows[0..].ptr), .len = raw_rows.len } }, .dimensions = 4, .num_docs = 2, .values = &q0, .squared_norm = 1.0 },
            .{ .rows = .{ .slice = .{ .ptr = @ptrCast(raw_rows[0..].ptr), .len = raw_rows.len } }, .dimensions = 4, .num_docs = 2, .values = &q1, .squared_norm = 1.0 },
        };
        var exec = vector_contract.Execution{ .options = .{} };
        const g = MultiScorer(RowScorer).SharedPairGuard{ .execution = &exec, .dimensions = 4 };
        try std.testing.expectError(error.CorruptFile, RowScorer.sumMaxRangeWide(false, &q_rows, 0, 2, &g));

        // Corrupt negative d_norm (-1.0) on Row 1 must also fail closed with CorruptFile!
        std.mem.writeInt(u32, raw_rows[stride + 1 ..][0..4], @bitCast(@as(f32, 1.0)), .little);
        std.mem.writeInt(u64, raw_rows[stride + 17 ..][0..8], @bitCast(@as(f64, -1.0)), .little);
        try std.testing.expectError(error.CorruptFile, RowScorer.sumMaxRangeWide(false, &q_rows, 0, 2, &g));

        // SharedPairGuard with parent scope must decline batching so failing parent never leaves phantom charge on child!
        var parent_scope = execution_mod.Scope{ .cancelled = null, .max_work = 3 };
        var child_scope = execution_mod.Scope{ .cancelled = null, .max_work = 100 };
        child_scope.enterWithParent(&parent_scope);
        defer child_scope.leave();
        var exec_parent = vector_contract.Execution{ .options = .{} };
        const g_parent = MultiScorer(RowScorer).SharedPairGuard{ .execution = &exec_parent, .dimensions = 4 };
        try std.testing.expect(!g_parent.tryChargeBatch(4));
        try std.testing.expectEqual(@as(usize, 0), child_scope.work.load(.monotonic));
    }
}
