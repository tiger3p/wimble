const support = @import("support.zig");
const allocation_test_mod = support.allocation_test_mod;
const zs = support.zs;
const execution_mod = support.execution_mod;
const std = support.std;
const TestIndex = support.TestIndex;
const Query = support.Query;
const gpa = support.gpa;
const io = support.io;
const add = support.add;
const term = support.term;
const sameHits = support.sameHits;

test "string docvalues sorting paging exact aggregation missing deletion merge and ownership" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "label", .type = .string, .indexed = false, .stored = false, .fast = true });
    _ = try schema.addField(.{ .name = "sequence", .type = .u64 });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    const values = [_]?[]const u8{ "z", null, "", "a", "z", "검색", "b" };
    for (values, 0..) |value, i| {
        var buffer: [20]u8 = undefined;
        var fields = [_]zs.schema.DocField{
            .{ .field_id = 0, .value = if (i == 3) "drop" else "keep" },
            .{ .field_id = 2, .value = try std.fmt.bufPrint(&buffer, "{d}", .{i}) },
            .{ .field_id = 1, .value = value orelse "" },
        };
        try writer.addEncodedDocument(.{ .fields = fields[0..if (value == null) @as(usize, 2) else 3] });
        if (i == 2) try writer.commit();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = Query{ .root = .match_all };
    const sorts = [_]zs.search.SortSpec{.{ .kind = .string, .field = 1 }};
    const sorted = try reader.searchSortedMulti(a, all, &sorts, 20);
    const expected = [_]u32{ 2, 3, 6, 0, 4, 5, 1 };
    for (sorted, expected) |hit, id| try std.testing.expectEqual(id, hit.doc_id + if (hit.segment_ord == 0) @as(u32, 0) else 3);
    // Explicit values, independent of SortContext, include absent vs empty and
    // equal strings whose ordinals differ across the two segment dictionaries.
    const variants = [_]struct { desc: bool, missing_first: bool, ids: [7]u32 }{
        .{ .desc = false, .missing_first = true, .ids = .{ 1, 2, 3, 6, 0, 4, 5 } },
        .{ .desc = true, .missing_first = false, .ids = .{ 5, 0, 4, 6, 3, 2, 1 } },
        .{ .desc = true, .missing_first = true, .ids = .{ 1, 5, 0, 4, 6, 3, 2 } },
    };
    for (variants) |variant| {
        const spec = [_]zs.search.SortSpec{.{ .kind = .string, .field = 1, .desc = variant.desc, .missing_first = variant.missing_first }};
        const hits = try reader.searchSortedMulti(a, all, &spec, 20);
        for (hits, variant.ids) |hit, id| try std.testing.expectEqual(id, hit.doc_id + if (hit.segment_ord == 0) @as(u32, 0) else 3);
        var next: ?zs.search.PageCursor = null;
        for (0..hits.len) |i| {
            const page = try reader.searchPage(a, all, &spec, 1, next);
            try sameHits(hits[i..][0..1], page.hits);
            next = page.next;
        }
    }
    // Independent compound ordering: equal labels use descending numeric keys,
    // while each segment has a different dictionary and local ordinal space.
    const compound = [_]zs.search.SortSpec{ .{ .kind = .string, .field = 1 }, .{ .field = 2, .desc = true } };
    const compound_ids = [_]u32{ 2, 3, 6, 4, 0, 5, 1 };
    for ([_]usize{ 1, 2, 4, 20 }) |k| {
        var result = try reader.searchOwned(gpa, all, &compound, k, null, .{ .exact_count = true });
        defer result.deinit();
        try std.testing.expectEqual(@as(?u64, 7), result.total_hits);
        for (result.page.hits, compound_ids[0..@min(k, compound_ids.len)]) |hit, id| {
            try std.testing.expectEqual(id, hit.doc_id + if (hit.segment_ord == 0) @as(u32, 0) else 3);
        }
        var bounded = try reader.searchOwned(gpa, all, &compound, k, null, .{ .exact_count = true, .max_work = result.work });
        defer bounded.deinit();
        try sameHits(result.page.hits, bounded.page.hits);
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(gpa, all, &compound, k, null, .{ .exact_count = true, .max_work = result.work - 1 }));
    }
    // Term membership reaches native blocks, unlike match-all. Keep the
    // missing/empty/Unicode order independent of the collector implementation.
    for (variants) |variant| {
        const spec = [_]zs.search.SortSpec{.{ .kind = .string, .field = 1, .desc = variant.desc, .missing_first = variant.missing_first }};
        for ([_]usize{ 1, 4, 20 }) |k| {
            var result = try reader.searchOwned(gpa, term("keep"), &spec, k, null, .{ .exact_count = true });
            defer result.deinit();
            try std.testing.expectEqual(@as(?u64, 6), result.total_hits);
            var at: usize = 0;
            for (variant.ids) |id| {
                if (id == 3 or at == result.page.hits.len) continue;
                const hit = result.page.hits[at];
                try std.testing.expectEqual(id, hit.doc_id + if (hit.segment_ord == 0) @as(u32, 0) else 3);
                at += 1;
            }
            try std.testing.expectEqual(@min(k, 6), at);
        }
    }
    var detached: zs.aggregation.Result = undefined;
    {
        var ephemeral = try zs.IndexReader.open(gpa, io, path);
        defer ephemeral.deinit();
        detached = try ephemeral.aggregateTerms(gpa, all, 1, .{ .order = .key_asc });
    }
    defer detached.deinit();
    try std.testing.expectEqualStrings("", detached.buckets[0].key);
    try std.testing.expectEqualStrings("검색", detached.buckets[detached.buckets.len - 1].key);
    try std.testing.expectEqual(@as(u64, 7), detached.matched_docs);
    var cursor: ?zs.search.PageCursor = null;
    var index: usize = 0;
    while (true) {
        const page = try reader.searchPage(a, all, &sorts, 2, cursor);
        if (page.hits.len == 0) break;
        try sameHits(sorted[index..][0..page.hits.len], page.hits);
        index += page.hits.len;
        cursor = page.next;
    }
    try std.testing.expectEqual(expected.len, index);
    const first = try reader.searchPage(a, all, &sorts, 1, null);
    var forged = first.next.?;
    forged.values = &.{.{ .present = true, .encoded = 0, .text = "bogus" }};
    try std.testing.expectError(error.InvalidCursor, reader.searchPage(a, all, &sorts, 2, forged));
    var owned_cursor: ?zs.search.PageCursor = null;
    {
        var ephemeral = try zs.IndexReader.open(gpa, io, path);
        defer ephemeral.deinit();
        owned_cursor = (try ephemeral.searchPage(a, all, &sorts, 2, null)).next;
    }
    try sameHits(sorted[2..4], (try reader.searchPage(a, all, &sorts, 2, owned_cursor)).hits);
    var counts = try reader.aggregateTerms(gpa, term("keep"), 1, .{ .limit = 2 });
    defer counts.deinit();
    try std.testing.expectEqual(@as(u64, 6), counts.matched_docs);
    try std.testing.expectEqual(@as(u64, 1), counts.missing_docs);
    try std.testing.expectEqual(@as(u64, 2), counts.other_docs);
    try std.testing.expectEqualStrings("z", counts.buckets[0].key);
    try std.testing.expectEqual(@as(u64, 2), counts.buckets[0].count);
    try std.testing.expectEqualStrings("", counts.buckets[1].key);
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTerms(gpa, all, 1, .{ .max_buckets = 2 }));
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTerms(gpa, all, 1, .{ .max_bytes = 1 }));
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTerms(gpa, all, 1, .{ .max_work = 1 }));
    const Failure = struct {
        fn run(allocator: std.mem.Allocator, r: *zs.IndexReader) !void {
            var result = try r.aggregateTerms(allocator, .{ .root = .match_all }, 1, .{});
            defer result.deinit();
        }
        fn sortedResult(allocator: std.mem.Allocator, r: *zs.IndexReader) !void {
            var result = try r.searchOwned(allocator, .{ .root = .match_all }, &.{ .{ .kind = .string, .field = 1 }, .{ .field = 2, .desc = true } }, 2, null, .{});
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, Failure.run, .{&reader});
    try allocation_test_mod.checkAllFailures(gpa, Failure.sortedResult, .{&reader});
    var prepared = try reader.prepare(gpa, all);
    defer prepared.deinit();
    _ = try writer.deleteExactTerm("body", "drop");
    try writer.commit();
    var current = try zs.IndexReader.open(gpa, io, path);
    defer current.deinit();
    var live = try current.aggregateTerms(gpa, all, 1, .{ .limit = 20, .order = .key_asc });
    defer live.deinit();
    try std.testing.expectEqual(@as(u64, 6), live.matched_docs);
    try writer.optimize();
    _ = try current.refresh();
    try std.testing.expectError(error.StaleCursor, current.searchPage(a, all, &sorts, 2, owned_cursor));
    var merged = try current.aggregateTerms(gpa, all, 1, .{ .limit = 20, .order = .key_asc });
    defer merged.deinit();
    for (live.buckets, merged.buckets) |x, y| {
        try std.testing.expectEqualStrings(x.key, y.key);
        try std.testing.expectEqual(x.count, y.count);
    }
    var old = try reader.aggregateTermsPrepared(gpa, &prepared, 1, .{ .limit = 20 });
    defer old.deinit();
    try std.testing.expectEqual(@as(u64, 7), old.matched_docs);
    try zs.integrity.checkIndex(gpa, io, path);
}

test "string docvalues multivalue writer selectors aggregation NRT merge and stored integrity" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .multi_valued = true, .analyzer = "whitespace", .position_gap = 10 });
    _ = try schema.addField(.{ .name = "tags", .type = .string, .fast = true, .multi_valued = true });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "red" }, .{ .field_id = 0, .value = "blue" }, .{ .field_id = 1, .value = "z" }, .{ .field_id = 1, .value = "a" }, .{ .field_id = 1, .value = "z" } } });
    try writer.commit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "red blue" }, .{ .field_id = 1, .value = "b" } } });
    try writer.addEncodedDocument(.{});
    var reader = try writer.reader();
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = Query{ .root = .match_all };
    const phrase = Query{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "red", "blue" } } } };
    try std.testing.expectEqual(@as(u64, 1), try reader.count(a, phrase));
    const sloppy = Query{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "red", "blue" }, .slop = 10 } } };
    try std.testing.expectEqual(@as(u64, 2), try reader.count(a, sloppy));
    try sameHits(try reader.search(a, term("red"), 10), try reader.searchExhaustive(a, term("red"), 10));
    const minimum = [_]zs.search.SortSpec{.{ .kind = .string, .field = 1, .selector = .min }};
    const maximum = [_]zs.search.SortSpec{.{ .kind = .string, .field = 1, .selector = .max }};
    for ([_]@TypeOf(minimum[0].selector){ .min, .max, .middle_min, .middle_max }) |selector| {
        const spec = [_]zs.search.SortSpec{.{ .kind = .string, .field = 1, .selector = selector }};
        var selected = try reader.searchOwned(gpa, term("red"), &spec, 1, null, .{});
        defer selected.deinit();
        const text = if (selector == .min or selector == .middle_min) "a" else "b";
        try std.testing.expectEqualStrings(text, selected.page.next.?.values[0].text);
    }
    const low = try reader.searchPage(a, all, &minimum, 1, null);
    const high = try reader.searchPage(a, all, &maximum, 1, null);
    try std.testing.expectEqualStrings("a", low.next.?.values[0].text);
    try std.testing.expectEqualStrings("b", high.next.?.values[0].text);
    try std.testing.expectError(error.InvalidCursor, reader.searchPage(a, all, &maximum, 1, low.next));
    try std.testing.expectError(error.MultiValuedField, reader.stringValue(a, .{ .segment_ord = low.hits[0].segment_ord, .doc_id = low.hits[0].doc_id }, 1));
    const stored = try reader.storedFieldsEncoded(a, low.hits[0]);
    try std.testing.expectEqual(@as(usize, 5), stored.len);
    for (stored, [_][]const u8{ "red", "blue", "z", "a", "z" }) |field, wanted| try std.testing.expectEqualStrings(wanted, field.value);
    const address = zs.explanation.Address{ .segment_ord = low.hits[0].segment_ord, .doc_id = low.hits[0].doc_id };
    var values = try reader.stringValues(gpa, address, 1, .{});
    defer values.deinit();
    try std.testing.expectEqual(@as(usize, 2), values.items.len);
    try std.testing.expectEqualStrings("a", values.items[0]);
    try std.testing.expectEqualStrings("z", values.items[1]);
    try std.testing.expectError(error.QueryTooComplex, reader.stringValues(gpa, address, 1, .{ .max_values = 1 }));
    try std.testing.expectError(error.QueryTooComplex, reader.stringValues(gpa, address, 1, .{ .max_bytes = 1 }));
    const Failure = struct {
        fn run(allocator: std.mem.Allocator, r: *zs.IndexReader, addr: zs.explanation.Address) !void {
            var result = try r.stringValues(allocator, addr, 1, .{});
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, Failure.run, .{ &reader, address });
    var counts = try reader.aggregateTerms(gpa, all, 1, .{ .order = .key_asc });
    defer counts.deinit();
    try std.testing.expectEqual(@as(u64, 3), counts.matched_docs);
    try std.testing.expectEqual(@as(u64, 1), counts.missing_docs);
    for (counts.buckets, [_][]const u8{ "a", "b", "z" }) |bucket, key| {
        try std.testing.expectEqualStrings(key, bucket.key);
        try std.testing.expectEqual(@as(u64, 1), bucket.count);
    }
    try writer.commit();
    try zs.integrity.checkIndex(gpa, io, path);
    try writer.optimize();
    try zs.integrity.checkIndex(gpa, io, path);
    var merged = try zs.IndexReader.open(gpa, io, path);
    defer merged.deinit();
    try std.testing.expectEqual(@as(u64, 1), try merged.count(a, phrase));
    var after = try merged.aggregateTerms(gpa, all, 1, .{ .order = .key_asc });
    defer after.deinit();
    for (counts.buckets, after.buckets) |x, y| {
        try std.testing.expectEqualStrings(x.key, y.key);
        try std.testing.expectEqual(x.count, y.count);
    }
    _ = try writer.deleteExactTerm("tags", "z");
    try writer.commit();
    _ = try merged.refresh();
    var live = try merged.aggregateTerms(gpa, all, 1, .{});
    defer live.deinit();
    try std.testing.expectEqual(@as(u64, 2), live.matched_docs);
    try std.testing.expectEqualStrings("b", live.buckets[0].key);
    try std.testing.expectEqual(@as(u64, 3), try reader.count(a, all));
    try writer.optimize();
    try zs.integrity.checkIndex(gpa, io, path);
}

test "numeric statistics aggregate all query matches with duplicate values and missing docs" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "n", .type = .i64, .multi_valued = true });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "keep" }, .{ .field_id = 1, .value = "-10" }, .{ .field_id = 1, .value = "10" }, .{ .field_id = 1, .value = "10" } } });
    try writer.commit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "drop" }, .{ .field_id = 1, .value = "1000" } } });
    try add(&writer, "keep");
    var reader = try writer.reader();
    defer reader.deinit();
    const query: zs.search.Query = .{ .root = .{ .term = .{ .field = 0, .term = "keep" } } };
    const result = try reader.aggregateStats(gpa, query, 1, .{});
    try std.testing.expectEqual(@as(u64, 2), result.matched_docs);
    try std.testing.expectEqual(@as(u64, 1), result.missing_docs);
    try std.testing.expectEqual(@as(u64, 3), result.count);
    try std.testing.expectEqual(@as(i128, 10), result.sum.signed);
    try std.testing.expectEqual(try zs.writer.parseNumeric(.i64, "-10"), result.min_encoded.?);
    try std.testing.expectEqual(try zs.writer.parseNumeric(.i64, "10"), result.max_encoded.?);
    try std.testing.expectApproxEqAbs(@as(f64, 10.0 / 3.0), result.average.?, 1e-12);
    var prepared = try reader.prepare(gpa, query);
    defer prepared.deinit();
    try std.testing.expectEqualDeep(result, try reader.aggregateStatsPrepared(gpa, &prepared, 1, .{}));
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateStats(gpa, query, 1, .{ .max_work = 1 }));
    const ranges = [_]zs.range_aggregation.Range{
        .{ .to = try zs.writer.parseNumeric(.i64, "0") },
        .{ .from = try zs.writer.parseNumeric(.i64, "0"), .to = try zs.writer.parseNumeric(.i64, "11") },
        .{},
    };
    var buckets = try reader.aggregateRangesPrepared(gpa, &prepared, 1, &ranges, .{});
    defer buckets.deinit();
    try std.testing.expectEqual(@as(u64, 2), buckets.matched_docs);
    try std.testing.expectEqual(@as(u64, 1), buckets.missing_docs);
    try std.testing.expectEqual(@as(u64, 1), buckets.buckets[1].doc_count);
    try std.testing.expectEqual(@as(u64, 2), buckets.buckets[1].value_count);
    try std.testing.expectEqual(@as(u64, 3), buckets.buckets[2].value_count);
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateRanges(gpa, query, 1, &ranges, .{ .max_bytes = 1 }));
    var histogram = try reader.aggregateHistogramPrepared(gpa, &prepared, 1, .{ .interval = .{ .integer = .{ .width = 10 } }, .min_doc_count = 0 });
    defer histogram.deinit();
    try std.testing.expectEqual(@as(u64, 2), histogram.matched_docs);
    try std.testing.expectEqual(@as(u64, 1), histogram.missing_docs);
    try std.testing.expectEqual(@as(usize, 3), histogram.buckets.len);
    try std.testing.expectEqual(@as(i128, -10), histogram.buckets[0].key.integer);
    try std.testing.expectEqual(@as(u64, 0), histogram.buckets[1].doc_count);
    try std.testing.expectEqual(@as(u64, 1), histogram.buckets[2].doc_count);
    try std.testing.expectEqual(@as(u64, 2), histogram.buckets[2].value_count);
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateHistogram(gpa, query, 1, .{ .interval = .{ .integer = .{ .width = 1 } }, .min_doc_count = 0, .max_buckets = 3 }));
    const ChargingAllocator = struct {
        const charge = 7;
        backing: std.mem.Allocator,
        calls: usize = 0,
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
        }
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            execution_mod.charge(charge) catch return null;
            self.calls += 1;
            return self.backing.rawAlloc(len, alignment, ra);
        }
        fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(bytes, alignment, ra);
        }
    };
    var baseline_scope = execution_mod.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize), .local_only = true };
    var baseline_histogram = blk: {
        baseline_scope.enter();
        defer baseline_scope.leave();
        break :blk try reader.aggregateHistogram(gpa, .{ .root = .match_all }, 1, .{ .interval = .{ .integer = .{ .width = 10 } } });
    };
    defer baseline_histogram.deinit();
    const baseline_work = baseline_scope.work.load(.monotonic);
    var charging = ChargingAllocator{ .backing = gpa };
    var reentrant_scope = execution_mod.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize), .local_only = true };
    var reentrant_histogram = blk: {
        reentrant_scope.enter();
        defer reentrant_scope.leave();
        break :blk try reader.aggregateHistogram(charging.allocator(), .{ .root = .match_all }, 1, .{ .interval = .{ .integer = .{ .width = 10 } } });
    };
    defer reentrant_histogram.deinit();
    try std.testing.expect(charging.calls > 0);
    try std.testing.expectEqual(baseline_work + charging.calls * ChargingAllocator.charge, reentrant_scope.work.load(.monotonic));
    const empty = try reader.aggregateStats(gpa, .{ .root = .match_none }, 1, .{});
    try std.testing.expectEqual(@as(u64, 0), empty.count);
    try std.testing.expect(empty.average == null and empty.min_encoded == null);
    _ = try writer.deleteQuery(query);
    try writer.commit();
    _ = try reader.refresh();
    const live = try reader.aggregateStats(gpa, .{ .root = .match_all }, 1, .{});
    try std.testing.expectEqual(@as(u64, 1), live.matched_docs);
    try std.testing.expectEqual(@as(i128, 1000), live.sum.signed);
}

test "terms statistics children count each bucket document once and own results" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "tag", .type = .string, .fast = true, .multi_valued = true });
    _ = try schema.addField(.{ .name = "price", .type = .u64, .multi_valued = true });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "a" }, .{ .field_id = 0, .value = "a" }, .{ .field_id = 0, .value = "b" }, .{ .field_id = 1, .value = "5" }, .{ .field_id = 1, .value = "5" } } });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "a" }} });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 1, .value = "100" }} });
    try writer.commit();
    var result = blk: {
        var reader = try zs.IndexReader.open(gpa, io, path);
        defer reader.deinit();
        var prepared = try reader.prepare(gpa, .{ .root = .match_all });
        defer prepared.deinit();
        break :blk try reader.aggregateTermsStatsPrepared(gpa, &prepared, 0, 1, .{});
    };
    defer result.deinit();
    try std.testing.expectEqual(@as(u64, 3), result.matched_docs);
    try std.testing.expectEqual(@as(u64, 1), result.missing_bucket_docs);
    try std.testing.expectEqual(@as(usize, 2), result.buckets.len);
    const first = result.buckets[0];
    try std.testing.expectEqualStrings("a", first.key);
    try std.testing.expectEqual(@as(u64, 2), first.doc_count);
    try std.testing.expectEqual(@as(u64, 1), first.stats.missing_docs);
    try std.testing.expectEqual(@as(u64, 2), first.stats.count);
    try std.testing.expectEqual(@as(u128, 10), first.stats.sum.unsigned);
    try std.testing.expectEqual(@as(u64, 1), result.buckets[1].doc_count);
    try std.testing.expectEqual(@as(u128, 10), result.buckets[1].stats.sum.unsigned);
}
