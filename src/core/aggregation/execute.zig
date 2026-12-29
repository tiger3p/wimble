//! Flat aggregations over one reader snapshot.
//! The caller validates prepared-query identity; this module owns preparation,
//! collection, budget translation, and result ownership for the execution call.
const aggregation = @import("terms.zig");
const term_buckets_mod = @import("terms_stats.zig");
const aggregation_numeric_mod = @import("numeric.zig");
const aggregation_ranges_mod = @import("ranges.zig");
const aggregation_histogram_mod = @import("histogram.zig");
const column_view_mod = @import("../values/view.zig");
const typed_values_mod = @import("../values/typed.zig");
const strings_mod = @import("../values/strings.zig");
const execution_mod = @import("../runtime/execution.zig");
const query_memory = @import("../runtime/memory.zig");
const stream_mod = @import("../query/execute/stream.zig");
const schema_mod = @import("../model/schema.zig");
const search_mod = @import("../query/model.zig");
const segment_reader_mod = @import("../index/read/segment_reader.zig");
const lowering_mod = @import("../query/prepare/lowering.zig");
const prepare_mod = @import("../query/prepare/context.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;
const SegmentReader = segment_reader_mod.SegmentReader;
const Prepared = prepare_mod.Prepared;

pub const Context = struct {
    schema: *const schema_mod.Schema,
    segments: []SegmentReader,

    fn preparation(self: Context) prepare_mod.Context {
        return .{ .schema = self.schema, .segments = self.segments };
    }

    fn lowering(self: Context) lowering_mod.Context {
        return .{ .schema = self.schema, .segments = self.segments };
    }

    fn requireStringValues(self: Context, field: u16) !void {
        if (field >= self.schema.numFields()) return error.UnknownField;
        const def = self.schema.field(field);
        if (!def.fast or (def.type != .text and def.type != .string)) return error.NotStringFastField;
    }
};

pub const Input = union(enum) {
    raw: search_mod.Query,
    prepared: Prepared,

    fn resolve(self: Input, context: Context, arena: Allocator, demand: prepare_mod.StatisticsDemand) !Prepared {
        return switch (self) {
            .raw => |query| context.preparation().prepareQueryDemand(arena, query, demand),
            .prepared => |prepared| prepared,
        };
    }
};

pub fn aggregateTerms(context: Context, allocator: Allocator, input: Input, field: u16, options: aggregation.Options) !aggregation.Result {
    try context.requireStringValues(field);
    if (options.max_buckets == 0 or options.max_bytes == 0 or options.max_work == 0) return error.InvalidQuery;
    var scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = std.math.maxInt(usize), .local_only = true };
    if (options.cancelled != null) scope.enter();
    defer if (options.cancelled != null) scope.leave();
    try execution_mod.charge(0);
    const storage = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(storage);
    storage.* = std.heap.ArenaAllocator.init(allocator);
    errdefer storage.deinit();
    var work_storage = std.heap.ArenaAllocator.init(allocator);
    defer work_storage.deinit();
    var memory = query_memory.Budget{ .backing = work_storage.allocator(), .max_bytes = options.max_bytes };
    var transient = query_memory.Budget{ .backing = allocator, .max_bytes = options.max_bytes, .refund = true, .external = &memory.requested };
    memory.external = &transient.requested;
    var collector = aggregation.Collector{ .allocator = memory.allocator(), .options = options };
    const result = aggregateTermsCollect(context, &collector, transient.allocator(), input, field) catch |err| return if (err == error.OutOfMemory and (memory.limited or transient.limited)) error.QueryTooComplex else err;
    memory.backing = storage.allocator();
    const buckets = collector.ownBuckets(memory.allocator(), result.buckets) catch |err| return if (err == error.OutOfMemory and memory.limited) error.QueryTooComplex else err;
    return .{ .allocator = allocator, .storage = storage, .matched_docs = collector.matched, .missing_docs = collector.missing, .other_docs = result.other_docs, .buckets = buckets };
}
fn aggregateTermsCollect(context: Context, collector: *aggregation.Collector, transient: Allocator, input: Input, field: u16) !struct { buckets: []const aggregation.Bucket, other_docs: u64 } {
    var preparation = std.heap.ArenaAllocator.init(transient);
    defer preparation.deinit();
    const owned = try input.resolve(context, preparation.allocator(), .membership);
    collector.pinExecutionScope();
    for (context.segments) |*seg| {
        var scratch = std.heap.ArenaAllocator.init(transient);
        defer scratch.deinit();
        if (try seg.unmodifiedStringColumn(field)) |column| {
            var ordinals: ?aggregation.OrdinalAccumulator = aggregation.OrdinalAccumulator.init(scratch.allocator(), column) catch null;
            if (ordinals) |*counts| {
                if (owned.root == .match_all) {
                    const scoped = collector.hasExecutionScope();
                    const deleted = seg.hasDeletions();
                    if (scoped and deleted) try collectAllTerms(true, true, counts, collector, column, seg) else if (scoped) try collectAllTerms(true, false, counts, collector, column, seg) else if (deleted) try collectAllTerms(false, true, counts, collector, column, seg) else try collectAllTerms(false, false, counts, collector, column, seg);
                    try counts.flush(collector, column);
                    continue;
                }
                var scorer = (try context.lowering().compileNodeMode(scratch.allocator(), seg, owned.root, owned.statistics, .membership)) orelse continue;
                while (try scorer.next()) try counts.collect(collector, column, scorer.doc());
                try counts.flush(collector, column);
                continue;
            }
        }
        var scorer = (try context.lowering().compileNodeMode(scratch.allocator(), seg, owned.root, owned.statistics, .membership)) orelse continue;
        while (try scorer.next()) try collector.collectRow(try seg.stringRow(field, scorer.doc()));
    }
    const result = try collector.finish();
    return .{ .buckets = result.buckets, .other_docs = result.other_docs };
}

fn collectAllTerms(
    comptime scoped: bool,
    comptime check_deleted: bool,
    counts: *aggregation.OrdinalAccumulator,
    collector: *aggregation.Collector,
    column: strings_mod.Field,
    seg: *const SegmentReader,
) !void {
    if (scoped) {
        var work = collector.borrowExecutionWork();
        defer if (work) |*borrowed| borrowed.finish();
        for (0..seg.meta.num_docs) |doc| {
            const doc_id: u32 = @intCast(doc);
            try counts.collectMatchAll(true, check_deleted, collector, column, doc_id, if (check_deleted) seg.isDeleted(doc_id) else {}, &work);
        }
    } else {
        for (0..seg.meta.num_docs) |doc| {
            const doc_id: u32 = @intCast(doc);
            try counts.collectMatchAll(false, check_deleted, collector, column, doc_id, if (check_deleted) seg.isDeleted(doc_id) else {}, {});
        }
    }
}
pub fn aggregateTermsStats(context: Context, allocator: Allocator, input: Input, bucket_field: u16, metric_field: u16, options: term_buckets_mod.Options) !term_buckets_mod.Result {
    try context.requireStringValues(bucket_field);
    if (metric_field >= context.schema.numFields()) return error.UnknownField;
    if (!context.schema.field(metric_field).type.isNumeric()) return error.NotNumericField;
    if (options.max_bytes == 0 or options.max_work == 0 or options.max_buckets == 0) return error.InvalidQuery;
    var scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = std.math.maxInt(usize), .local_only = true };
    if (options.cancelled != null) scope.enter();
    defer if (options.cancelled != null) scope.leave();
    try execution_mod.charge(0);
    const storage = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(storage);
    storage.* = std.heap.ArenaAllocator.init(allocator);
    errdefer storage.deinit();
    var work_storage = std.heap.ArenaAllocator.init(allocator);
    defer work_storage.deinit();
    var kept = query_memory.Budget{ .backing = storage.allocator(), .max_bytes = options.max_bytes };
    var working = query_memory.Budget{ .backing = work_storage.allocator(), .max_bytes = options.max_bytes, .external = &kept.requested };
    kept.external = &working.requested;
    var collector = term_buckets_mod.Collector{ .allocator = working.allocator(), .options = options };
    const result = collectTermsStats(context, &collector, input, bucket_field, metric_field) catch |err| return if (err == error.OutOfMemory and (working.limited or kept.limited)) error.QueryTooComplex else err;
    const buckets = collector.ownBuckets(kept.allocator(), result.buckets) catch |err| return if (err == error.OutOfMemory and (working.limited or kept.limited)) error.QueryTooComplex else err;
    return .{ .allocator = allocator, .storage = storage, .matched_docs = collector.matched, .missing_bucket_docs = collector.missing, .other_docs = result.other_docs, .buckets = buckets };
}
fn collectTermsStats(context: Context, collector: *term_buckets_mod.Collector, input: Input, bucket_field: u16, metric_field: u16) !struct { buckets: []const term_buckets_mod.Bucket, other_docs: u64 } {
    const owned = try input.resolve(context, collector.allocator, .membership);
    const kind = context.schema.field(metric_field).type;
    for (context.segments) |*seg| {
        var cursor = try seg.numericCursor(metric_field);
        var scorer = (try context.lowering().compileNodeMode(collector.allocator, seg, owned.root, owned.statistics, .membership)) orelse continue;
        while (try scorer.next()) {
            try collector.charge(1);
            collector.matched += 1;
            const doc = scorer.doc();
            const ords = try seg.stringRow(bucket_field, doc);
            if (ords.len() == 0) {
                collector.missing += 1;
                continue;
            }
            var contribution = aggregation_numeric_mod.Collector{ .kind = kind, .extended = collector.options.extended, .max_work = collector.options.max_work };
            const present = seg.present(metric_field, doc);
            try contribution.document(present);
            if (present) {
                const row = try cursor.row(doc);
                if (row.len() == 0) return error.CorruptFile;
                for (0..row.len()) |i| {
                    try collector.charge(1);
                    try contribution.value(try row.at(i));
                }
            }
            for (0..ords.len()) |i| try collector.collect(try ords.at(i), &contribution);
        }
    }
    const result = try collector.finish();
    return .{ .buckets = result.buckets, .other_docs = result.other_docs };
}

pub fn aggregateStats(context: Context, allocator: Allocator, input: Input, field: u16, options: aggregation_numeric_mod.Options) !aggregation_numeric_mod.Result {
    if (field >= context.schema.numFields()) return error.UnknownField;
    if (!context.schema.field(field).type.isNumeric()) return error.NotNumericField;
    if (options.max_bytes == 0 or options.max_work == 0) return error.InvalidQuery;
    var scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = std.math.maxInt(usize), .local_only = true };
    if (options.cancelled != null) scope.enter();
    defer if (options.cancelled != null) scope.leave();
    try execution_mod.charge(0);
    var storage = std.heap.ArenaAllocator.init(allocator);
    defer storage.deinit();
    var memory = query_memory.Budget{ .backing = storage.allocator(), .max_bytes = options.max_bytes };
    return aggregateStatsCollect(context, memory.allocator(), input, field, options) catch |err| return if (err == error.OutOfMemory and memory.limited) error.QueryTooComplex else err;
}
fn aggregateStatsCollect(context: Context, allocator: Allocator, input: Input, field: u16, options: aggregation_numeric_mod.Options) !aggregation_numeric_mod.Result {
    var collector = aggregation_numeric_mod.Collector{ .kind = context.schema.field(field).type, .extended = options.extended, .max_work = options.max_work };
    try collectNumericMatches(context, allocator, input, field, &collector);
    return collector.finish();
}

fn collectNumericMatches(context: Context, allocator: Allocator, input: Input, field: u16, collector: anytype) !void {
    const owned = try input.resolve(context, allocator, .membership);
    const kind = context.schema.field(field).type;
    const execution_scope = execution_mod.borrowCurrent();
    for (context.segments) |*seg| {
        var cursor = try seg.numericCursor(field);
        if (owned.root == .match_all) {
            if (try cursor.completeScalar()) |scalar| try collectAllNumericSource(true, scalar, seg, kind, collector, execution_scope != null) else try collectAllNumericSource(false, &cursor, seg, kind, collector, execution_scope != null);
            continue;
        }
        var scorer = (try context.lowering().compileNodeMode(allocator, seg, owned.root, owned.statistics, .membership)) orelse continue;
        const complete_scalar = try cursor.completeScalar();
        if (scorer.block_stream and scorer.streamFn != null) {
            const C = @TypeOf(collector);
            const BlockSink = struct {
                cursor: *column_view_mod.NumericCursor,
                scalar: ?column_view_mod.NumericCursor.CompleteScalar,
                kind: schema_mod.FieldType,
                collector: C,
                fn consume(ctx: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    var live = block.live;
                    if (self.scalar) |scalar| {
                        while (live != 0) {
                            const slot: usize = @ctz(live);
                            live &= live - 1;
                            try self.collector.document(true);
                            try collectNumericValue(self.kind, try scalar.value(block.docs[slot]), self.collector);
                        }
                    } else {
                        while (live != 0) {
                            const slot: usize = @ctz(live);
                            live &= live - 1;
                            try collectNumericDocument(self.cursor, self.kind, block.docs[slot], self.collector);
                        }
                    }
                    return .{};
                }
            };
            var sink = BlockSink{ .cursor = &cursor, .scalar = complete_scalar, .kind = kind, .collector = collector };
            var consumer = stream_mod.Consumer{ .context = &sink, .complete = true, .consume_fn = BlockSink.consume, .score_demand = .selected };
            try scorer.stream(&consumer);
            continue;
        }
        if (complete_scalar) |scalar| {
            while (try scorer.next()) {
                try collector.document(true);
                try collectNumericValue(kind, try scalar.value(scorer.doc()), collector);
            }
        } else {
            while (try scorer.next()) {
                try collectNumericDocument(&cursor, kind, scorer.doc(), collector);
            }
        }
    }
}

fn collectAllNumericSource(
    comptime scalar: bool,
    source: if (scalar) column_view_mod.NumericCursor.CompleteScalar else *column_view_mod.NumericCursor,
    seg: *const SegmentReader,
    kind: schema_mod.FieldType,
    collector: anytype,
    scoped: bool,
) !void {
    if (scoped) {
        if (seg.hasDeletions()) try collectAllNumeric(scalar, true, true, source, seg, kind, collector) else try collectAllNumeric(scalar, true, false, source, seg, kind, collector);
    } else {
        if (seg.hasDeletions()) try collectAllNumeric(scalar, false, true, source, seg, kind, collector) else try collectAllNumeric(scalar, false, false, source, seg, kind, collector);
    }
}

fn collectAllNumeric(
    comptime scalar: bool,
    comptime scoped: bool,
    comptime check_deleted: bool,
    source: if (scalar) column_view_mod.NumericCursor.CompleteScalar else *column_view_mod.NumericCursor,
    seg: *const SegmentReader,
    kind: schema_mod.FieldType,
    collector: anytype,
) !void {
    for (0..seg.meta.num_docs) |doc| {
        const doc_id: u32 = @intCast(doc);
        if (check_deleted and seg.isDeleted(doc_id)) {
            if (scoped) try execution_mod.charge(1);
            continue;
        }
        if (scalar) try collector.document(true);
        if (scalar) try collectNumericValue(kind, try source.value(doc_id), collector) else try collectNumericDocument(source, kind, doc_id, collector);
    }
}

inline fn collectNumericDocument(cursor: *column_view_mod.NumericCursor, kind: schema_mod.FieldType, doc: u32, collector: anytype) !void {
    const row = try cursor.row(doc);
    try collector.document(row.len() != 0);
    for (0..row.len()) |i| {
        const value = try row.at(i);
        try collectNumericValue(kind, value, collector);
    }
}

inline fn collectNumericValue(kind: schema_mod.FieldType, value: u64, collector: anytype) !void {
    if (!typed_values_mod.validNumericEncoding(kind, value)) return error.CorruptFile;
    try collector.value(value);
}
pub fn aggregateRanges(context: Context, allocator: Allocator, input: Input, field: u16, ranges: []const aggregation_ranges_mod.Range, options: aggregation_ranges_mod.Options) !aggregation_ranges_mod.Result {
    if (field >= context.schema.numFields()) return error.UnknownField;
    if (!context.schema.field(field).type.isNumeric()) return error.NotNumericField;
    if (options.max_bytes == 0 or options.max_work == 0 or options.max_buckets == 0) return error.InvalidQuery;
    var scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = std.math.maxInt(usize), .local_only = true };
    if (options.cancelled != null) scope.enter();
    defer if (options.cancelled != null) scope.leave();
    try execution_mod.charge(0);
    for (ranges) |range| try range.validate(context.schema.field(field).type);
    const storage = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(storage);
    storage.* = std.heap.ArenaAllocator.init(allocator);
    errdefer storage.deinit();
    var work_storage = std.heap.ArenaAllocator.init(allocator);
    defer work_storage.deinit();
    var kept = query_memory.Budget{ .backing = storage.allocator(), .max_bytes = options.max_bytes };
    var working = query_memory.Budget{ .backing = work_storage.allocator(), .max_bytes = options.max_bytes, .external = &kept.requested };
    kept.external = &working.requested;
    defer kept.external = null;
    var collector = aggregation_ranges_mod.Collector.init(working.allocator(), ranges, options) catch |err| return if (err == error.OutOfMemory and (working.limited or kept.limited)) error.QueryTooComplex else err;
    collectNumericMatches(context, working.allocator(), input, field, &collector) catch |err| return if (err == error.OutOfMemory and (working.limited or kept.limited)) error.QueryTooComplex else err;
    const buckets = kept.allocator().dupe(aggregation_ranges_mod.Bucket, collector.buckets) catch |err| return if (err == error.OutOfMemory and (working.limited or kept.limited)) error.QueryTooComplex else err;
    return .{ .allocator = allocator, .storage = storage, .matched_docs = collector.matched, .missing_docs = collector.missing, .outside_docs = collector.outside, .buckets = buckets };
}

pub fn aggregateHistogram(context: Context, allocator: Allocator, input: Input, field: u16, options: aggregation_histogram_mod.Options) !aggregation_histogram_mod.Result {
    if (field >= context.schema.numFields()) return error.UnknownField;
    if (!context.schema.field(field).type.isNumeric()) return error.NotNumericField;
    var scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = std.math.maxInt(usize), .local_only = true };
    if (options.cancelled != null) scope.enter();
    defer if (options.cancelled != null) scope.leave();
    try execution_mod.charge(0);
    const storage = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(storage);
    storage.* = std.heap.ArenaAllocator.init(allocator);
    errdefer storage.deinit();
    var work_storage = std.heap.ArenaAllocator.init(allocator);
    defer work_storage.deinit();
    var kept = query_memory.Budget{ .backing = storage.allocator(), .max_bytes = options.max_bytes };
    var working = query_memory.Budget{ .backing = work_storage.allocator(), .max_bytes = options.max_bytes, .external = &kept.requested };
    kept.external = &working.requested;
    defer kept.external = null;
    var collector = aggregation_histogram_mod.Collector.init(working.allocator(), context.schema.field(field).type, options) catch |err| return if (err == error.OutOfMemory and (working.limited or kept.limited)) error.QueryTooComplex else err;
    collectNumericMatches(context, working.allocator(), input, field, &collector) catch |err| return if (err == error.OutOfMemory and (working.limited or kept.limited)) error.QueryTooComplex else err;
    const buckets = collector.finishInto(kept.allocator()) catch |err| return if (err == error.OutOfMemory and (working.limited or kept.limited)) error.QueryTooComplex else err;
    return .{ .allocator = allocator, .storage = storage, .matched_docs = collector.matched, .missing_docs = collector.missing, .buckets = buckets };
}
