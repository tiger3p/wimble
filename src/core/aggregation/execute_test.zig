const std = @import("std");
const zs = @import("../root.zig");
const execution = @import("../runtime/execution.zig");
const TestIndex = @import("../testing/index.zig").Index;

const a = std.testing.allocator;
const io = std.testing.io;
const all: zs.search.Query = .{ .root = .match_all };
const ranges = [_]zs.range_aggregation.Range{.{ .from = 0, .to = 15 }};

const Expected = struct {
    matched: u64,
    missing: u64,
    count: u64,
    sum: u128,
    low_docs: u64,
    low_values: u64,
    high_docs: u64,
};

fn checkAggregations(reader: *zs.IndexReader, field: u16, expected: Expected, prepared_input: bool) !void {
    var prepared = try reader.prepare(a, all);
    defer prepared.deinit();
    const stats_work: usize = @intCast(expected.matched + expected.count);
    const stats_options: zs.numeric_stats.Options = .{ .max_work = stats_work };
    const stats = if (prepared_input)
        try reader.aggregateStatsPrepared(a, &prepared, field, stats_options)
    else
        try reader.aggregateStats(a, all, field, stats_options);
    try std.testing.expectEqual(expected.matched, stats.matched_docs);
    try std.testing.expectEqual(expected.missing, stats.missing_docs);
    try std.testing.expectEqual(expected.count, stats.count);
    try std.testing.expectEqual(expected.sum, stats.sum.unsigned);
    try std.testing.expectEqual(@as(?u64, 10), stats.min_encoded);
    try std.testing.expectEqual(@as(?u64, if (expected.high_docs == 0) 10 else 20), stats.max_encoded);
    try std.testing.expectEqual(@as(f64, @floatFromInt(expected.sum)) / @as(f64, @floatFromInt(expected.count)), stats.average.?);
    if (prepared_input) {
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateStatsPrepared(a, &prepared, field, .{ .max_work = stats_work - 1 }));
    } else {
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateStats(a, all, field, .{ .max_work = stats_work - 1 }));
    }

    // One range charges one visit per value, in addition to document/value work.
    const ranges_work: usize = @intCast(expected.matched + 2 * expected.count);
    const ranges_options: zs.range_aggregation.Options = .{ .max_work = ranges_work };
    var ranged = if (prepared_input)
        try reader.aggregateRangesPrepared(a, &prepared, field, &ranges, ranges_options)
    else
        try reader.aggregateRanges(a, all, field, &ranges, ranges_options);
    defer ranged.deinit();
    try std.testing.expectEqual(expected.matched, ranged.matched_docs);
    try std.testing.expectEqual(expected.missing, ranged.missing_docs);
    try std.testing.expectEqual(expected.high_docs, ranged.outside_docs);
    try std.testing.expectEqual(@as(usize, 1), ranged.buckets.len);
    try std.testing.expectEqual(expected.low_docs, ranged.buckets[0].doc_count);
    try std.testing.expectEqual(expected.low_values, ranged.buckets[0].value_count);
    if (prepared_input) {
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateRangesPrepared(a, &prepared, field, &ranges, .{ .max_work = ranges_work - 1 }));
    } else {
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateRanges(a, all, field, &ranges, .{ .max_work = ranges_work - 1 }));
    }

    const histogram_count: usize = if (expected.high_docs == 0) 1 else 2;
    const histogram_work = stats_work + histogram_count;
    const histogram_options: zs.histogram.Options = .{ .interval = .{ .integer = .{ .width = 10 } }, .max_work = histogram_work };
    var histogram = if (prepared_input)
        try reader.aggregateHistogramPrepared(a, &prepared, field, histogram_options)
    else
        try reader.aggregateHistogram(a, all, field, histogram_options);
    defer histogram.deinit();
    try std.testing.expectEqual(expected.matched, histogram.matched_docs);
    try std.testing.expectEqual(expected.missing, histogram.missing_docs);
    try std.testing.expectEqual(histogram_count, histogram.buckets.len);
    try std.testing.expectEqual(@as(i128, 10), histogram.buckets[0].key.integer);
    try std.testing.expectEqual(expected.low_docs, histogram.buckets[0].doc_count);
    try std.testing.expectEqual(expected.low_values, histogram.buckets[0].value_count);
    if (expected.high_docs != 0) {
        try std.testing.expectEqual(@as(i128, 20), histogram.buckets[1].key.integer);
        try std.testing.expectEqual(expected.high_docs, histogram.buckets[1].doc_count);
        try std.testing.expectEqual(expected.high_docs, histogram.buckets[1].value_count);
    }
    var limited_histogram = histogram_options;
    limited_histogram.max_work -= 1;
    if (prepared_input) {
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateHistogramPrepared(a, &prepared, field, limited_histogram));
    } else {
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateHistogram(a, all, field, limited_histogram));
    }
}

test "flat numeric scalar and row aggregations count live documents and exact work" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "complete", .type = .u64 });
    _ = try schema.addField(.{ .name = "sparse", .type = .u64 });
    _ = try schema.addField(.{ .name = "many", .type = .u64, .multi_valued = true });
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "10" },
        .{ .field_id = 1, .value = "10" },
        .{ .field_id = 2, .value = "10" },
        .{ .field_id = 2, .value = "10" },
    } });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "10" }} });
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "20" },
        .{ .field_id = 1, .value = "20" },
        .{ .field_id = 2, .value = "20" },
    } });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, fixture.path());
    defer reader.deinit();
    for ([_]bool{ false, true }) |deleted| {
        if (deleted) {
            try std.testing.expectEqual(@as(usize, 1), try writer.deleteQuery(.{ .root = .{ .range = .{ .field = 0, .min = 20, .max = 20 } } }));
            try writer.commit();
            try std.testing.expect(try reader.refresh());
        }
        try std.testing.expectEqual(@as(usize, 1), reader.segments.len);
        try std.testing.expectEqual(deleted, reader.segments[0].hasDeletions());
        // Prove this fixture takes the optimized complete-scalar path, while the
        // sparse and multivalue controls retain their document-row accounting.
        for (0..3) |field| {
            var cursor = try reader.segments[0].numericCursor(@intCast(field));
            try std.testing.expectEqual(field == 0, (try cursor.completeScalar()) != null);
        }
        const matched: u64 = if (deleted) 2 else 3;
        const high: u64 = if (deleted) 0 else 1;
        const expected = [_]Expected{
            .{ .matched = matched, .missing = 0, .count = matched, .sum = if (deleted) 20 else 40, .low_docs = 2, .low_values = 2, .high_docs = high },
            .{ .matched = matched, .missing = 1, .count = matched - 1, .sum = if (deleted) 10 else 30, .low_docs = 1, .low_values = 1, .high_docs = high },
            .{ .matched = matched, .missing = 1, .count = matched, .sum = if (deleted) 20 else 40, .low_docs = 1, .low_values = 2, .high_docs = high },
        };
        for (0..3) |scope_kind| {
            var scope = execution.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize), .local_only = scope_kind == 2 };
            if (scope_kind != 0) scope.enter();
            defer if (scope_kind != 0) scope.leave();
            for ([_]bool{ false, true }) |prepared_input| {
                for (expected, 0..) |want, field| try checkAggregations(&reader, @intCast(field), want, prepared_input);
            }
        }
    }
}

test "public aggregations cancel raw and prepared input without allocating or changing budgets" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "n", .type = .u64 });
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "key" }, .{ .field_id = 1, .value = "10" } } });
    var reader = try writer.reader();
    defer reader.deinit();
    var prepared = try reader.prepare(a, all);
    defer prepared.deinit();
    var cancelled = std.atomic.Value(bool).init(true);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const no_alloc = failing.allocator();
    const requests = [_]zs.aggregation_tree.Request{.{ .name = "stats", .field = 1, .kind = .{ .stats = .{} } }};
    try std.testing.expectError(error.SearchCancelled, reader.aggregateTerms(no_alloc, all, 0, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.SearchCancelled, reader.aggregateTermsPrepared(no_alloc, &prepared, 0, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.SearchCancelled, reader.aggregateTermsStats(no_alloc, all, 0, 1, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.SearchCancelled, reader.aggregateTermsStatsPrepared(no_alloc, &prepared, 0, 1, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.SearchCancelled, reader.aggregateStats(no_alloc, all, 1, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.SearchCancelled, reader.aggregateStatsPrepared(no_alloc, &prepared, 1, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.SearchCancelled, reader.aggregateRanges(no_alloc, all, 1, &ranges, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.SearchCancelled, reader.aggregateRangesPrepared(no_alloc, &prepared, 1, &ranges, .{ .cancelled = &cancelled }));
    const histogram: zs.histogram.Options = .{ .interval = .{ .integer = .{ .width = 10 } }, .cancelled = &cancelled };
    try std.testing.expectError(error.SearchCancelled, reader.aggregateHistogram(no_alloc, all, 1, histogram));
    try std.testing.expectError(error.SearchCancelled, reader.aggregateHistogramPrepared(no_alloc, &prepared, 1, histogram));
    try std.testing.expectError(error.SearchCancelled, reader.aggregateTree(no_alloc, all, &requests, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.SearchCancelled, reader.aggregateTreePrepared(no_alloc, &prepared, &requests, .{ .cancelled = &cancelled }));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try std.testing.expect(execution.current() == null);
    // A cancellation token must not introduce a second work-budget definition.
    cancelled.store(false, .release);
    const stats = try reader.aggregateStats(a, all, 1, .{ .cancelled = &cancelled, .max_work = 2 });
    try std.testing.expectEqual(@as(u64, 1), stats.count);
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateStats(a, all, 1, .{ .cancelled = &cancelled, .max_work = 1 }));
    try std.testing.expect(execution.current() == null);
}

// Trigger cancellation after the public entry check, through a real allocation.
const CancelOnAllocation = struct {
    token: *std.atomic.Value(bool),
    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const bytes = a.rawAlloc(len, alignment, ret) orelse return null;
        self.token.store(true, .release);
        return bytes;
    }
    fn free(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ret: usize) void {
        a.rawFree(bytes, alignment, ret);
    }
};

test "public prepared aggregations observe cancellation after entry and release allocations" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .string, .fast = true });
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "key" }} });
    var reader = try writer.reader();
    defer reader.deinit();
    var prepared = try reader.prepare(a, all);
    defer prepared.deinit();
    var cancelled = std.atomic.Value(bool).init(false);
    var during_call = CancelOnAllocation{ .token = &cancelled };
    try std.testing.expectError(error.SearchCancelled, reader.aggregateTermsPrepared(during_call.allocator(), &prepared, 0, .{ .cancelled = &cancelled }));
    try std.testing.expect(cancelled.load(.acquire));
    try std.testing.expect(execution.current() == null);
    cancelled.store(false, .release);
    const requests = [_]zs.aggregation_tree.Request{.{ .name = "keys", .field = 0, .kind = .{ .terms = .{} } }};
    try std.testing.expectError(error.SearchCancelled, reader.aggregateTreePrepared(during_call.allocator(), &prepared, &requests, .{ .cancelled = &cancelled, .parallel_workers = 2 }));
    try std.testing.expect(cancelled.load(.acquire));
    try std.testing.expect(execution.current() == null);
}

test "ZS-363 flat aggregations charge parent scope work, cancel histogram enumeration, and keep Result.storage compact" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "n", .type = .u64 });
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..20) |i| {
        var num_buf: [16]u8 = undefined;
        const num_s = std.fmt.bufPrint(&num_buf, "{d}", .{i * 10}) catch unreachable;
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "g" }, .{ .field_id = 1, .value = num_s } } });
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, fixture.path());
    defer reader.deinit();
    var prepared = try reader.prepare(a, all);
    defer prepared.deinit();

    // 1. Parent execution.Scope.max_work is actually charged (not charge(0)).
    {
        var tight = execution.Scope{ .cancelled = null, .max_work = 5, .local_only = true };
        tight.enter();
        defer tight.leave();
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateStatsPrepared(a, &prepared, 1, .{}));
        try std.testing.expect(tight.work.load(.monotonic) >= 5);
    }
    {
        var tight = execution.Scope{ .cancelled = null, .max_work = 5, .local_only = true };
        tight.enter();
        defer tight.leave();
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateRangesPrepared(a, &prepared, 1, &ranges, .{}));
    }
    {
        var tight = execution.Scope{ .cancelled = null, .max_work = 5, .local_only = true };
        tight.enter();
        defer tight.leave();
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateHistogramPrepared(a, &prepared, 1, .{ .interval = .{ .integer = .{ .width = 10 } } }));
    }
    {
        var tight = execution.Scope{ .cancelled = null, .max_work = 5, .local_only = true };
        tight.enter();
        defer tight.leave();
        try std.testing.expectError(error.QueryTooComplex, reader.aggregateTermsStatsPrepared(a, &prepared, 0, 1, .{}));
    }

    // 2. histogram.Enumeration.next honors active Scope cancellation mid-enumeration.
    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var hc = try zs.histogram.Collector.init(arena.allocator(), .u64, .{ .interval = .{ .integer = .{ .width = 1 } }, .min_doc_count = 0 });
        try hc.document(true);
        try hc.value(0);
        try hc.document(true);
        try hc.value(100);
        var cancelled = std.atomic.Value(bool).init(true);
        var scope = execution.Scope{ .cancelled = &cancelled, .max_work = std.math.maxInt(usize), .local_only = true };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.SearchCancelled, hc.finish());
    }

    // 3. aggregateHistogram translates memory budget exhaustion to QueryTooComplex and retains only emitted buckets.
    var hres = try reader.aggregateHistogramPrepared(a, &prepared, 1, .{ .interval = .{ .integer = .{ .width = 10 } }, .min_doc_count = 5 });
    defer hres.deinit();
    try std.testing.expectEqual(@as(usize, 0), hres.buckets.len);
    try std.testing.expect(hres.storage.queryCapacity() == 0);
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateHistogramPrepared(a, &prepared, 1, .{ .interval = .{ .integer = .{ .width = 10 } }, .max_bytes = 16 }));
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateRangesPrepared(a, &prepared, 1, &ranges, .{ .max_bytes = 16 }));

    // 4. Flat *Prepared aggregations accept .membership-prepared term queries without failing on empty statistics.
    var membership_prepared = try reader.prepareWith(a, .{ .root = .{ .term = .{ .field = 0, .term = "g" } } }, .{ .demand = .membership });
    defer membership_prepared.deinit();
    var m_terms = try reader.aggregateTermsPrepared(a, &membership_prepared, 0, .{});
    defer m_terms.deinit();
    try std.testing.expectEqual(@as(u64, 20), m_terms.matched_docs);
    var m_tstats = try reader.aggregateTermsStatsPrepared(a, &membership_prepared, 0, 1, .{});
    defer m_tstats.deinit();
    try std.testing.expectEqual(@as(u64, 20), m_tstats.matched_docs);
    const m_stats = try reader.aggregateStatsPrepared(a, &membership_prepared, 1, .{});
    try std.testing.expectEqual(@as(u64, 20), m_stats.count);
    var m_ranges = try reader.aggregateRangesPrepared(a, &membership_prepared, 1, &ranges, .{});
    defer m_ranges.deinit();
    try std.testing.expectEqual(@as(u64, 20), m_ranges.matched_docs);
    var m_hist = try reader.aggregateHistogramPrepared(a, &membership_prepared, 1, .{ .interval = .{ .integer = .{ .width = 10 } } });
    defer m_hist.deinit();
    try std.testing.expectEqual(@as(u64, 20), m_hist.matched_docs);
}
