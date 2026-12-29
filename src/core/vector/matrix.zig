//! Snapshot-bound sampled distance matrix over one vector field.
const execution_mod = @import("../runtime/execution.zig");
const explanation_mod = @import("../query/inspect/explanation.zig");
const memory_mod = @import("../runtime/memory.zig");
const presence_mod = @import("../values/presence.zig");
const reader_mod = @import("../index/read/reader.zig");
const search_mod = @import("../query/model.zig");
const vector_contract = @import("search.zig");
const vector_extra = @import("extra.zig");
const vector_index = @import("index.zig");

// Test-only module dependencies.
const index_mod = @import("../testing/index.zig");
const lib_mod = @import("../root.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;
const Address = explanation_mod.Address;
const Reader = reader_mod.IndexReader;

pub const Request = struct {
    field: u16,
    sample_size: usize,
    limit_per_sample: usize,
    filter: ?search_mod.Query = null,
    /// Null uses request-time entropy; a value makes sampling reproducible.
    seed: ?u64 = null,
    options: vector_index.Options = .{ .mode = .exact },
    max_bytes: usize = 64 * 1024 * 1024,
    max_work: usize = 100_000_000,
    cancelled: ?*const std.atomic.Value(bool) = null,
};

pub const Row = struct { sample: Address, nearest: []const search_mod.Hit };
pub const Stats = struct { sampled_from: usize = 0, distance_evaluations: u64 = 0, work: usize = 0, requested_bytes: usize = 0 };
pub const Result = struct {
    storage: std.heap.ArenaAllocator,
    sample_ids: []const Address,
    rows: []const Row,
    snapshot: [32]u8,
    stats: Stats,
    pub fn deinit(self: *Result) void {
        self.storage.deinit();
        self.* = undefined;
    }
};

fn addressLess(_: void, left: Address, right: Address) bool {
    return left.segment_ord < right.segment_ord or (left.segment_ord == right.segment_ord and left.doc_id < right.doc_id);
}

const Sampler = struct {
    reader: *const Reader,
    allocator: Allocator,
    field: u16,
    limit: usize,
    random: std.Random,
    samples: std.ArrayList(Address) = .empty,
    seen: usize = 0,

    pub fn needsScore(_: *Sampler) bool {
        return false;
    }
    pub fn visitScored(_: *Sampler, _: usize, _: u32, _: f32) !void {
        return error.InvalidQuery;
    }
    pub fn visit(self: *Sampler, ord: usize, doc: u32) !void {
        try execution_mod.charge(1);
        if (ord >= self.reader.segments.len) return error.CorruptFile;
        const segment = &self.reader.segments[ord];
        if (doc >= segment.meta.num_docs or segment.isDeleted(doc)) return error.CorruptFile;
        if (!presence_mod.contains(segment.vectorPresence(self.field), doc)) return;
        self.seen += 1;
        const candidate = Address{ .segment_ord = @intCast(ord), .doc_id = doc };
        if (self.samples.items.len < self.limit) {
            try self.samples.append(self.allocator, candidate);
            return;
        }
        const replacement = self.random.uintLessThan(usize, self.seen);
        if (replacement < self.limit) self.samples.items[replacement] = candidate;
    }
};

/// Sample live filtered documents carrying the selected vector, then score
/// every sample against the same sampled set. Self is excluded before TopK.
pub fn searchOwned(reader: *const Reader, allocator: Allocator, request: Request) !Result {
    if (request.field >= reader.schema.numFields()) return error.UnknownField;
    const definition = reader.schema.field(request.field);
    if (definition.type != .vector) return error.NotVector;
    if (request.max_bytes == 0 or request.max_work == 0) return error.InvalidQuery;
    try request.options.validate();
    if (request.options.mode != .exact) return error.InvalidQuery;
    if (request.cancelled) |c| if (c.load(.acquire)) return error.SearchCancelled;
    if (request.options.cancelled) |c| if (c.load(.acquire)) return error.SearchCancelled;
    const scope_cancelled = request.cancelled orelse request.options.cancelled;
    var scope = execution_mod.Scope{ .cancelled = scope_cancelled, .max_work = request.max_work, .local_only = true };
    scope.enter();
    defer scope.leave();
    const has_second_cancel = request.cancelled != null and request.options.cancelled != null and request.options.cancelled != request.cancelled;
    var extra_scope = execution_mod.Scope{ .cancelled = request.options.cancelled, .max_work = std.math.maxInt(usize), .local_only = true };
    if (has_second_cancel) extra_scope.enter();
    defer if (has_second_cancel) extra_scope.leave();
    try execution_mod.charge(1);
    var result = Result{ .storage = std.heap.ArenaAllocator.init(allocator), .sample_ids = &.{}, .rows = &.{}, .snapshot = reader.snapshot_hash, .stats = .{} };
    errdefer result.deinit();

    var kept = memory_mod.Budget{ .backing = result.storage.allocator(), .max_bytes = request.max_bytes };
    var transient = memory_mod.Budget{ .backing = allocator, .max_bytes = request.max_bytes, .refund = true, .external = &kept.requested };
    kept.external = &transient.requested;
    defer kept.external = null;
    runBudgeted(reader, request, definition.metric, &scope, &kept, &transient, &result) catch |err| {
        if (err == error.OutOfMemory and (kept.limited or transient.limited)) return error.QueryTooComplex;
        return err;
    };
    return result;
}

fn runBudgeted(
    reader: *const reader_mod.IndexReader,
    request: Request,
    metric: anytype,
    scope: *execution_mod.Scope,
    kept: *memory_mod.Budget,
    transient: *memory_mod.Budget,
    result: *Result,
) !void {
    var scratch = std.heap.ArenaAllocator.init(transient.allocator());
    defer scratch.deinit();
    const temp = scratch.allocator();
    var seed = request.seed orelse 0;
    if (request.seed == null) std.Io.random(reader.io, std.mem.asBytes(&seed));
    var random_state = std.Random.DefaultPrng.init(seed);
    var prepared = try reader.prepare(temp, request.filter orelse .{ .root = .match_all });
    defer prepared.deinit();
    if (request.sample_size == 0 or request.limit_per_sample == 0) {
        result.stats.work = scope.work.load(.monotonic);
        result.stats.requested_bytes = @max(kept.peak_bytes, transient.peak_bytes);
        return;
    }
    var sampler = Sampler{
        .reader = reader,
        .allocator = temp,
        .field = request.field,
        .limit = request.sample_size,
        .random = random_state.random(),
    };
    defer sampler.samples.deinit(temp);
    try reader.visitMatchingDocsPrepared(temp, &prepared, &sampler);
    result.stats.sampled_from = sampler.seen;
    if (sampler.samples.items.len == 0) {
        result.stats.work = scope.work.load(.monotonic);
        result.stats.requested_bytes = @max(kept.peak_bytes, transient.peak_bytes);
        return;
    }
    std.mem.sort(Address, sampler.samples.items, {}, addressLess);
    const sample_ids = try kept.allocator().dupe(Address, sampler.samples.items);
    const values = try temp.alloc(vector_contract.Input, sample_ids.len);
    for (sample_ids, values) |sample, *value| {
        const segment = &reader.segments[sample.segment_ord];
        value.* = (try segment.vectorValue(temp, request.field, sample.doc_id)) orelse return error.CorruptFile;
    }
    const rows = try kept.allocator().alloc(Row, sample_ids.len);
    if (sample_ids.len == 1) {
        rows[0] = .{ .sample = sample_ids[0], .nearest = &.{} };
        result.sample_ids = sample_ids;
        result.rows = rows;
        result.stats.work = scope.work.load(.monotonic);
        result.stats.requested_bytes = @max(kept.peak_bytes, transient.peak_bytes);
        return;
    }
    var control_options = request.options;
    control_options.mode = .exact;
    control_options.cancelled = request.options.cancelled orelse request.cancelled;
    control_options.max_workspace_bytes = @min(control_options.max_workspace_bytes, request.max_bytes);
    var control = vector_contract.Execution{ .options = control_options };
    for (sample_ids, values, rows) |sample, query, *row| {
        var collector = search_mod.TopKCollector.init(kept.allocator(), request.limit_per_sample);
        collector.min_score = request.options.min_score;
        for (sample_ids, values) |candidate, document| {
            if (candidate.segment_ord == sample.segment_ord and candidate.doc_id == sample.doc_id) continue;
            const score = try vector_extra.scoreInputs(metric, document, query, &control);
            try collector.push(.{ .segment_ord = candidate.segment_ord, .doc_id = candidate.doc_id, .score = score });
        }
        row.* = .{ .sample = sample, .nearest = try collector.results() };
    }
    result.sample_ids = sample_ids;
    result.rows = rows;
    result.stats.distance_evaluations = control.evaluations;
    result.stats.work = scope.work.load(.monotonic);
    result.stats.requested_bytes = @max(kept.peak_bytes, transient.peak_bytes);
}

test "vector matrix samples the filtered vector domain and scores dense sparse multi rows" {
    const a = std.testing.allocator;
    var fixture = try index_mod.Index.init();
    defer fixture.deinit();
    var schema = lib_mod.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "gate", .type = .u64, .filter_index = true });
    _ = try schema.addField(.{ .name = "dense", .type = .vector, .dimensions = 2, .metric = .dot });
    _ = try schema.addField(.{ .name = "sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot });
    _ = try schema.addField(.{ .name = "multi", .type = .vector, .vector_kind = .multi_dense, .dimensions = 2, .metric = .dot });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for ([_][2]f32{ .{ 1, 0 }, .{ 0.5, 0 }, .{ 0, 1 } }) |dense| try writer.addEncodedDocument(.{
        .fields = &.{.{ .field_id = 0, .value = "1" }},
        .vectors = &.{.{ .field_id = 1, .values = &dense }},
        .sparse_vectors = &.{.{ .field_id = 2, .indices = &.{ 1, 7 }, .values = &dense }},
        .multi_vectors = &.{.{ .field_id = 3, .values = &dense, .rows = 1 }},
    });
    // Matching but missing the selected vectors: never enters the sample.
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "1" }} });
    // Carries vectors but fails the request filter.
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "0" }}, .vectors = &.{.{ .field_id = 1, .values = &.{ 10, 0 } }}, .sparse_vectors = &.{.{ .field_id = 2, .indices = &.{1}, .values = &.{10} }}, .multi_vectors = &.{.{ .field_id = 3, .values = &.{ 10, 0 }, .rows = 1 }} });
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const filter = search_mod.Query{ .root = .{ .range = .{ .field = 0, .min = 1, .max = 1 } } };
    for ([_]u16{ 1, 2, 3 }) |field| {
        var result = try reader.vectorMatrixOwned(a, .{ .field = field, .sample_size = 10, .limit_per_sample = 2, .filter = filter, .seed = 7 });
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 3), result.stats.sampled_from);
        try std.testing.expectEqual(@as(usize, 3), result.sample_ids.len);
        try std.testing.expectEqual(@as(usize, 3), result.rows.len);
        try std.testing.expectEqual(@as(u64, 6), result.stats.distance_evaluations);
        for (result.sample_ids, 0..) |sample, index| {
            try std.testing.expectEqual(@as(u32, @intCast(index)), sample.doc_id);
            try std.testing.expectEqual(sample, result.rows[index].sample);
            try std.testing.expectEqual(@as(usize, 2), result.rows[index].nearest.len);
            for (result.rows[index].nearest) |hit| try std.testing.expect(hit.doc_id != sample.doc_id);
        }
        try std.testing.expectEqual(@as(u32, 1), result.rows[0].nearest[0].doc_id);
        try std.testing.expectEqual(@as(f32, 0.5), result.rows[0].nearest[0].score);
    }
    try std.testing.expectError(error.QueryTooComplex, reader.vectorMatrixOwned(a, .{ .field = 1, .sample_size = 10, .limit_per_sample = 2, .filter = filter, .seed = 7, .options = .{ .mode = .exact, .max_distance_evaluations = 5 } }));
    var single = try reader.vectorMatrixOwned(a, .{ .field = 1, .sample_size = 1, .limit_per_sample = 2, .filter = filter, .seed = 7 });
    defer single.deinit();
    try std.testing.expectEqual(@as(usize, 1), single.sample_ids.len);
    try std.testing.expectEqual(@as(usize, 1), single.rows.len);
    try std.testing.expectEqual(@as(usize, 0), single.rows[0].nearest.len);
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, reader.vectorMatrixOwned(a, .{ .field = 1, .sample_size = 10, .limit_per_sample = 2, .filter = filter, .cancelled = &cancelled }));
    // ZS-362: max_bytes budget exhaustion returns QueryTooComplex, not OutOfMemory.
    try std.testing.expectError(error.QueryTooComplex, reader.vectorMatrixOwned(a, .{ .field = 1, .sample_size = 10, .limit_per_sample = 2, .filter = filter, .seed = 7, .max_bytes = 32 }));
    // ZS-395: min_score filtering, options.cancelled propagation, and filter validation on zero limits.
    {
        var min_res = try reader.vectorMatrixOwned(a, .{ .field = 1, .sample_size = 10, .limit_per_sample = 2, .filter = filter, .seed = 7, .options = .{ .mode = .exact, .min_score = 0.25 } });
        defer min_res.deinit();
        for (min_res.rows) |row| {
            for (row.nearest) |hit| try std.testing.expect(hit.score >= 0.25);
        }
        try std.testing.expectEqual(@as(usize, 1), min_res.rows[0].nearest.len);
        var opt_cancelled = std.atomic.Value(bool).init(true);
        try std.testing.expectError(error.SearchCancelled, reader.vectorMatrixOwned(a, .{ .field = 1, .sample_size = 10, .limit_per_sample = 2, .filter = filter, .options = .{ .mode = .exact, .cancelled = &opt_cancelled } }));
        const bad_filter = search_mod.Query{ .root = .{ .range = .{ .field = 99, .min = 0, .max = 1 } } };
        try std.testing.expectError(error.InvalidQuery, reader.vectorMatrixOwned(a, .{ .field = 1, .sample_size = 0, .limit_per_sample = 2, .filter = bad_filter }));
        try std.testing.expectError(error.InvalidQuery, reader.vectorMatrixOwned(a, .{ .field = 1, .sample_size = 2, .limit_per_sample = 0, .filter = bad_filter }));
    }
}
