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
                    const sa = scratch.allocator();
                    if (scoped and deleted) try collectAllTerms(true, true, sa, counts, collector, column, seg) else if (scoped) try collectAllTerms(true, false, sa, counts, collector, column, seg) else if (deleted) try collectAllTerms(false, true, sa, counts, collector, column, seg) else try collectAllTerms(false, false, sa, counts, collector, column, seg);
                    try counts.flush(sa, collector, column);
                    continue;
                }
                var scorer = (try context.lowering().compileNodeMode(scratch.allocator(), seg, owned.root, owned.statistics, .membership)) orelse continue;
                while (try scorer.next()) try counts.collect(scratch.allocator(), collector, column, scorer.doc());
                try counts.flush(scratch.allocator(), collector, column);
                continue;
            }
        }
        var scorer = (try context.lowering().compileNodeMode(scratch.allocator(), seg, owned.root, owned.statistics, .membership)) orelse continue;
        while (try scorer.next()) try collector.collectRow(scratch.allocator(), try seg.stringRow(field, scorer.doc()));
    }
    const result = try collector.finish();
    return .{ .buckets = result.buckets, .other_docs = result.other_docs };
}

fn collectAllTerms(
    comptime scoped: bool,
    comptime check_deleted: bool,
    scratch: Allocator,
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
            try counts.collectMatchAll(true, check_deleted, scratch, collector, column, doc_id, if (check_deleted) seg.isDeleted(doc_id) else {}, &work);
        }
    } else {
        for (0..seg.meta.num_docs) |doc| {
            const doc_id: u32 = @intCast(doc);
            try counts.collectMatchAll(false, check_deleted, scratch, collector, column, doc_id, if (check_deleted) seg.isDeleted(doc_id) else {}, {});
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
            const present = try seg.present(metric_field, doc);
            try contribution.document(present);
            if (present) {
                const row = try cursor.row(doc);
                if (row.len() == 0) return error.CorruptFile;
                for (0..row.len()) |i| {
                    try collector.charge(1);
                    try contribution.value(try row.at(i));
                }
            }
            var stack_buf: [512]u8 = undefined;
            var large_buf: std.ArrayList(u8) = .empty;
            defer large_buf.deinit(collector.allocator);
            const is_paged = switch (ords) {
                .strings => |v| v.field.paged != null,
                .overlay => |v| v.paged != null,
                else => false,
            };
            for (0..ords.len()) |i| {
                const term_text: []const u8 = if (is_paged) blk_ts: {
                    const tlen = try ords.byteLen(i);
                    if (tlen <= stack_buf.len) break :blk_ts try ords.readInto(i, &stack_buf);
                    large_buf.clearRetainingCapacity();
                    try large_buf.resize(collector.allocator, tlen);
                    break :blk_ts try ords.readInto(i, large_buf.items);
                } else try ords.at(collector.allocator, i);
                try collector.collect(term_text, &contribution);
            }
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
    try collectNumericMatches(context, allocator, null, input, field, &collector);
    return collector.finish();
}

fn collectNumericMatches(context: Context, allocator: Allocator, transient_budget: ?*query_memory.Budget, input: Input, field: u16, collector: anytype) !void {
    const owned = try input.resolve(context, allocator, .membership);
    const kind = context.schema.field(field).type;
    const execution_scope = execution_mod.borrowCurrent();
    const is_histogram = @TypeOf(collector) == *aggregation_histogram_mod.Collector;
    for (context.segments) |*seg| {
        var cursor = try seg.numericCursor(field);
        const complete_scalar = try cursor.completeScalar();
        if (owned.root == .match_all) {
            if (complete_scalar) |scalar| {
                var dense_hist: ?aggregation_histogram_mod.Collector.DenseAccumulator = if (comptime is_histogram)
                    initDenseHistogram(transient_budget, collector, scalar)
                else
                    null;
                defer if (comptime is_histogram) if (dense_hist) |*acc| acc.deinit(transient_budget.?.allocator());
                try collectAllCompleteScalar(scalar, seg, kind, collector, if (comptime is_histogram) &dense_hist else {}, execution_scope != null);
                if (comptime is_histogram) if (dense_hist) |*acc| try acc.flush(collector);
            } else {
                try collectAllNumericSource(&cursor, seg, kind, collector, execution_scope != null);
            }
            continue;
        }
        var scorer = (try context.lowering().compileNodeMode(allocator, seg, owned.root, owned.statistics, .membership)) orelse continue;
        var dense_hist: ?aggregation_histogram_mod.Collector.DenseAccumulator = if (comptime is_histogram) blk: {
            if (complete_scalar) |scalar| break :blk initDenseHistogram(transient_budget, collector, scalar);
            break :blk null;
        } else null;
        defer if (comptime is_histogram) if (dense_hist) |*acc| acc.deinit(transient_budget.?.allocator());
        if (scorer.block_stream and scorer.streamFn != null) {
            const C = @TypeOf(collector);
            const DensePtr = if (is_histogram) ?*aggregation_histogram_mod.Collector.DenseAccumulator else void;
            const BlockSink = struct {
                cursor: *column_view_mod.NumericCursor,
                scalar: ?column_view_mod.NumericCursor.CompleteScalar,
                kind: schema_mod.FieldType,
                collector: C,
                dense: DensePtr,
                fn consume(ctx: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    if (self.scalar) |scalar| {
                        var compacted: [stream_mod.capacity]u32 = undefined;
                        var values_buf: [stream_mod.capacity]u64 = undefined;
                        const docs = if (block.live == stream_mod.fullMask(block.docs.len))
                            block.docs
                        else blk: {
                            var n: usize = 0;
                            var lo: u64 = @truncate(block.live);
                            while (lo != 0) {
                                const slot: usize = @ctz(lo);
                                lo &= lo - 1;
                                compacted[n] = block.docs[slot];
                                n += 1;
                            }
                            var hi: u64 = @truncate(block.live >> 64);
                            while (hi != 0) {
                                const slot: usize = 64 + @as(usize, @ctz(hi));
                                hi &= hi - 1;
                                compacted[n] = block.docs[slot];
                                n += 1;
                            }
                            break :blk compacted[0..n];
                        };
                        if (docs.len == 0) return .{};
                        const values = values_buf[0..docs.len];
                        try scalar.readValues(docs, values);
                        if (comptime is_histogram) {
                            if (self.dense) |acc| {
                                try acc.collectCompleteBlock(self.collector, values);
                                return .{};
                            }
                        }
                        if (self.kind == .f64 or self.kind == .f32 or self.kind == .boolean) {
                            for (values) |v| if (!typed_values_mod.validNumericEncoding(self.kind, v)) return error.CorruptFile;
                        }
                        try self.collector.collectCompleteBlock(values);
                    } else {
                        var live = block.live;
                        while (live != 0) {
                            const slot: usize = @ctz(live);
                            live &= live - 1;
                            try collectNumericDocument(self.cursor, self.kind, block.docs[slot], self.collector);
                        }
                    }
                    return .{};
                }
            };
            var sink = BlockSink{
                .cursor = &cursor,
                .scalar = complete_scalar,
                .kind = kind,
                .collector = collector,
                .dense = if (comptime is_histogram) (if (dense_hist != null) &dense_hist.? else null) else {},
            };
            var consumer = stream_mod.Consumer{ .context = &sink, .complete = true, .consume_fn = BlockSink.consume, .score_demand = .selected };
            try scorer.stream(&consumer);
            if (comptime is_histogram) if (dense_hist) |*acc| try acc.flush(collector);
            continue;
        }
        if (complete_scalar) |scalar| {
            var docs_buf: [stream_mod.capacity]u32 = undefined;
            var values_buf: [stream_mod.capacity]u64 = undefined;
            var count: usize = 0;
            while (try scorer.next()) {
                docs_buf[count] = scorer.doc();
                count += 1;
                if (count == stream_mod.capacity) {
                    try scalar.readValues(docs_buf[0..count], values_buf[0..count]);
                    try collectScalarSlice(kind, values_buf[0..count], collector, if (comptime is_histogram) (if (dense_hist != null) &dense_hist.? else null) else {});
                    count = 0;
                }
            }
            if (count > 0) {
                try scalar.readValues(docs_buf[0..count], values_buf[0..count]);
                try collectScalarSlice(kind, values_buf[0..count], collector, if (comptime is_histogram) (if (dense_hist != null) &dense_hist.? else null) else {});
            }
            if (comptime is_histogram) if (dense_hist) |*acc| try acc.flush(collector);
        } else {
            while (try scorer.next()) {
                try collectNumericDocument(&cursor, kind, scorer.doc(), collector);
            }
        }
    }
}

fn initDenseHistogram(
    transient_budget: ?*query_memory.Budget,
    collector: *const aggregation_histogram_mod.Collector,
    scalar: column_view_mod.NumericCursor.CompleteScalar,
) ?aggregation_histogram_mod.Collector.DenseAccumulator {
    const budget = transient_budget orelse return null;
    const sum = scalar.summary() orelse return null;
    const used = budget.requested +| (if (budget.external) |ext| ext.* else 0);
    const remaining = budget.max_bytes -| used;
    return aggregation_histogram_mod.Collector.DenseAccumulator.init(budget.allocator(), remaining, collector, sum.minimum, sum.maximum);
}

fn collectScalarSlice(kind: schema_mod.FieldType, values: []const u64, collector: anytype, dense: anytype) !void {
    if (comptime @TypeOf(collector) == *aggregation_histogram_mod.Collector) {
        if (dense) |acc| {
            try acc.collectCompleteBlock(collector, values);
            return;
        }
    }
    if (kind == .f64 or kind == .f32 or kind == .boolean) {
        for (values) |v| if (!typed_values_mod.validNumericEncoding(kind, v)) return error.CorruptFile;
    }
    try collector.collectCompleteBlock(values);
}

fn collectAllCompleteScalar(
    scalar: column_view_mod.NumericCursor.CompleteScalar,
    seg: *const SegmentReader,
    kind: schema_mod.FieldType,
    collector: anytype,
    dense_opt: anytype,
    scoped: bool,
) !void {
    const is_histogram = @TypeOf(collector) == *aggregation_histogram_mod.Collector;
    const dense = if (comptime is_histogram) (if (dense_opt.* != null) &dense_opt.*.? else null) else {};
    const has_del = seg.hasDeletions();
    var docs_buf: [stream_mod.capacity]u32 = undefined;
    var values_buf: [stream_mod.capacity]u64 = undefined;
    var base: u32 = 0;
    while (base < seg.meta.num_docs) {
        const end = @min(seg.meta.num_docs, base + @as(u32, stream_mod.capacity));
        var n: usize = 0;
        var del_count: usize = 0;
        if (has_del) {
            for (base..end) |d| {
                const doc_id: u32 = @intCast(d);
                if (seg.isDeleted(doc_id)) {
                    del_count += 1;
                } else {
                    docs_buf[n] = doc_id;
                    n += 1;
                }
            }
            if (scoped and del_count > 0) try execution_mod.charge(del_count);
        } else {
            for (base..end, 0..) |d, slot| docs_buf[slot] = @intCast(d);
            n = end - base;
        }
        if (n > 0) {
            try scalar.readValues(docs_buf[0..n], values_buf[0..n]);
            try collectScalarSlice(kind, values_buf[0..n], collector, dense);
        }
        base = end;
    }
}

fn collectAllNumericSource(
    source: *column_view_mod.NumericCursor,
    seg: *const SegmentReader,
    kind: schema_mod.FieldType,
    collector: anytype,
    scoped: bool,
) !void {
    if (scoped) {
        if (seg.hasDeletions()) try collectAllNumeric(true, true, source, seg, kind, collector) else try collectAllNumeric(true, false, source, seg, kind, collector);
    } else {
        if (seg.hasDeletions()) try collectAllNumeric(false, true, source, seg, kind, collector) else try collectAllNumeric(false, false, source, seg, kind, collector);
    }
}

fn collectAllNumeric(
    comptime scoped: bool,
    comptime check_deleted: bool,
    source: *column_view_mod.NumericCursor,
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
        try collectNumericDocument(source, kind, doc_id, collector);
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
    collectNumericMatches(context, working.allocator(), null, input, field, &collector) catch |err| return if (err == error.OutOfMemory and (working.limited or kept.limited)) error.QueryTooComplex else err;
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
    var transient = query_memory.Budget{ .backing = allocator, .max_bytes = options.max_bytes, .refund = true, .external = &working.requested };
    working.external = &transient.requested;
    kept.external = &working.requested;
    defer kept.external = null;
    var collector = aggregation_histogram_mod.Collector.init(working.allocator(), context.schema.field(field).type, options) catch |err| return if (err == error.OutOfMemory and (working.limited or kept.limited)) error.QueryTooComplex else err;
    collectNumericMatches(context, working.allocator(), &transient, input, field, &collector) catch |err| return if (err == error.OutOfMemory and (working.limited or kept.limited or transient.limited)) error.QueryTooComplex else err;
    working.external = &kept.requested;
    const buckets = collector.finishInto(kept.allocator()) catch |err| return if (err == error.OutOfMemory and (working.limited or kept.limited)) error.QueryTooComplex else err;
    return .{ .allocator = allocator, .storage = storage, .matched_docs = collector.matched, .missing_docs = collector.missing, .buckets = buckets };
}
