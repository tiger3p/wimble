const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const zs = @import("../root.zig");

// Test-only module dependencies.
const execution_mod = @import("../runtime/execution.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const a = std.testing.allocator;
const io = std.testing.io;
const all: zs.search.Query = .{ .root = .match_all };

test "JSON date projection calendar tuples script sort top hits stored source quotas and ownership" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "meta", .type = .json });
    _ = try schema.addField(.{ .name = "id", .type = .u64 });
    _ = try schema.addField(.{ .name = "body", .type = .text });
    _ = try schema.addField(.{ .name = "blob", .type = .binary, .indexed = false });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2 });
    const docs = [_][]const u8{
        "{\"date\":[\"1969-12-31T23:59:59.999999Z\",\"1970-01-02T00:00:00Z\",\"1970-01-01T09:00:00+09:00\"],\"tags\":[\"z\",\"a\",\"z\"]}",
        "{\"date\":0,\"tags\":[\"a\",\"a\"]}",
        "{\"date\":[\"1970-01-02T00:00:00Z\",true,1.5],\"tags\":\"\"}",
        "{\"date\":18446744073709551615,\"tags\":\"é\"}",
        "{}",
    };
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for (docs, 0..) |doc, i| {
        var id: [20]u8 = undefined;
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = doc }, .{ .field_id = 1, .value = try std.fmt.bufPrint(&id, "{d}", .{i}) }, .{ .field_id = 2, .value = "Stored BODY" }, .{ .field_id = 3, .value = "\xff\x00" } }, .vectors = &.{.{ .field_id = 4, .values = &.{ 1, 0 } }} });
        if (i < 2) try writer.flushSegment();
    }
    try writer.commit();
    var date_name = [_]u8{ 'd', 'a', 't', 'e' };
    const date = zs.json_source.Binding{ .path = &.{&date_name}, .type = .date };
    const tags = zs.json_source.Binding{ .path = &.{"tags"}, .type = .string };
    const sorts = [_]zs.search.SortSpec{ .{ .field = 0, .json = date }, .{ .field = 1 } };
    const projections = [_]zs.top_hits.Projection{
        .{ .field = 0, .json = date },   .{ .field = 0, .json = tags },
        .{ .field = 0, .stored = true }, .{ .field = 2, .stored = true },
        .{ .field = 3, .stored = true }, .{ .field = 4, .stored = true },
    };
    const tree = zs.aggregation_tree;
    const requests = [_]tree.Request{
        .{ .name = "date", .field = 0, .json = date, .kind = .{ .stats = .{} } },
        .{ .name = "calendar", .field = 0, .json = date, .kind = .{ .histogram = .{ .interval = .{ .calendar = .{ .unit = .day } } } } },
        .{ .name = "pairs", .kind = .{ .composite = .{ .sources = &.{.{ .field = 0, .json = date, .transform = .{ .histogram = .{ .calendar = .{ .unit = .day } } } }}, .size = 2 } } },
        .{ .name = "script", .kind = .{ .stats = .{ .script = .{ .inputs = &.{.{ .field = 0, .json = date }}, .program = .{ .code = &.{.{ .input = 0 }} } } } } },
        .{ .name = "top", .kind = .{ .top_hits = .{ .sorts = &sorts, .fields = &.{1}, .projections = &projections, .size = 5 } } },
    };
    var retained: tree.Result = undefined;
    {
        var old = try zs.IndexReader.open(a, io, path);
        defer old.deinit();
        retained = try old.aggregateTree(a, all, &requests, .{});
        errdefer retained.deinit();
        for ([_]tree.Options{ .{ .segment_partials = true }, .{ .parallel_workers = 2 }, .{ .streaming_composite = true } }) |options| {
            var result = try old.aggregateTree(a, all, &requests, options);
            defer result.deinit();
            for (retained.aggregations, result.aggregations, 0..) |expected, actual, i| {
                if (i != 2) try std.testing.expectEqualDeep(expected, actual) else {
                    // Streaming publishes an inexact omitted-doc count by contract.
                    try std.testing.expectEqual(!options.streaming_composite, actual.other_docs_exact);
                    try std.testing.expectEqualDeep(expected.buckets, actual.buckets);
                    try std.testing.expectEqualDeep(expected.next, actual.next);
                    try std.testing.expectEqual(expected.missing_docs, actual.missing_docs);
                }
            }
        }
        const outputs = retained.aggregations;
        try std.testing.expectEqual(@as(u64, 5), outputs[0].stats.?.count);
        try std.testing.expectEqual(@as(i128, 172799999999), outputs[0].stats.?.sum.signed);
        try std.testing.expectEqual(@as(usize, 3), outputs[1].buckets.len);
        for (outputs[1].buckets, [_]i128{ -86400000000, 0, 86400000000 }, [_]u64{ 1, 2, 2 }) |bucket, key, count| {
            try std.testing.expectEqual(key, bucket.key.histogram.integer);
            try std.testing.expectEqual(count, bucket.doc_count);
        }
        try std.testing.expectEqual(@as(f64, 86399999999), outputs[3].stats.?.sum.float);
        const top = outputs[4].top_hits.?;
        try std.testing.expectEqual(@as(usize, 5), top.len);
        for (top, 0..) |hit, id| try std.testing.expectEqual(@as(u64, @intCast(id)), hit.fields[0].values[0].numeric);
        const first = top[0];
        try std.testing.expectEqual(@as(usize, 3), first.fields[1].values.len);
        const stamp = try date.numeric(.{ .i64 = -1 });
        try std.testing.expectEqual(stamp.?, first.fields[1].values[0].numeric);
        try std.testing.expectEqualStrings("z", first.fields[2].values[0].text);
        try std.testing.expectEqual(@as(usize, 3), first.fields[2].values.len);
        try std.testing.expectEqualStrings("a", first.fields[2].values[1].text);
        try std.testing.expectEqualStrings("z", first.fields[2].values[2].text);
        try std.testing.expectEqualStrings(docs[0], first.fields[3].values[0].text);
        try std.testing.expectEqualStrings("Stored BODY", first.fields[4].values[0].text);
        try std.testing.expectEqualStrings("\xff\x00", first.fields[5].values[0].binary);
        try std.testing.expectEqualStrings("[1,0]", first.fields[6].values[0].text);
        try std.testing.expectEqual(@as(usize, 0), top[4].fields[1].values.len);
        var page = try old.searchOwned(a, all, &sorts, 2, null, .{});
        defer page.deinit();
        var next = try old.searchOwned(a, all, &sorts, 10, page.page.next, .{});
        defer next.deinit();
        try std.testing.expectEqual(@as(usize, 3), next.page.hits.len);
        const Check = struct {
            fn run(allocator: std.mem.Allocator, reader: *zs.IndexReader, request: tree.Request) !void {
                var result = try reader.aggregateTree(allocator, all, &.{request}, .{});
                defer result.deinit();
            }
        };
        try allocation_test_mod.checkAllFailures(a, Check.run, .{ &old, requests[4] });
        try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &requests, .{ .max_bytes = 1000 }));
        try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &requests, .{ .max_work = 100 }));
        {
            var cancelled = std.atomic.Value(bool).init(true);
            var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 100_000 };
            scope.enter();
            defer scope.leave();
            try std.testing.expectError(error.SearchCancelled, old.aggregateTree(a, all, requests[4..5], .{}));
        }
        const id_query: zs.search.Query = .{ .root = .{ .range = .{ .field = 1, .min = 0, .max = 0 } } };
        _ = try writer.deleteQuery(id_query);
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "{\"date\":10,\"tags\":[\"b\"]}" }, .{ .field_id = 1, .value = "0" } } });
        var nrt = try writer.reader();
        defer nrt.deinit();
        try std.testing.expectError(error.StaleCursor, nrt.searchOwned(a, all, &sorts, 2, page.page.next, .{}));
        var updated = try nrt.aggregateTree(a, id_query, requests[4..5], .{});
        defer updated.deinit();
        const current = updated.aggregations[0].top_hits.?[0];
        try std.testing.expectEqual((try date.numeric(.{ .i64 = 10 })).?, current.fields[1].values[0].numeric);
        try std.testing.expectEqualStrings("b", current.fields[2].values[0].text);
        _ = try writer.deleteQuery(.{ .root = .{ .range = .{ .field = 1, .min = 2, .max = 2 } } });
        try writer.optimize();
        try writer.commit();
        var merged = try zs.IndexReader.open(a, io, path);
        defer merged.deinit();
        var result = try merged.aggregateTree(a, all, requests[0..1], .{});
        defer result.deinit();
        try std.testing.expectEqual(@as(i128, 10), result.aggregations[0].stats.?.sum.signed);
        try zs.integrity.checkIndex(a, io, path);
    }
    defer retained.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "{\"date\":\"not a date\"}" }, .{ .field_id = 1, .value = "5" } } });
    try writer.commit();
    var invalid = try zs.IndexReader.open(a, io, path);
    defer invalid.deinit();
    for ([_]tree.Options{ .{}, .{ .parallel_workers = 2 }, .{ .segment_partials = true } }) |options| try std.testing.expectError(error.InvalidDate, invalid.aggregateTree(a, all, requests[0..1], options));
    const late_error = tree.Request{ .name = "late", .kind = .{ .top_hits = .{ .sorts = &.{.{ .field = 1 }}, .projections = &.{projections[0]}, .size = 10 } } };
    try std.testing.expectError(error.InvalidDate, invalid.aggregateTree(a, all, &.{late_error}, .{}));
    date_name[0] = 'x';
    try std.testing.expectEqualStrings("date", retained.aggregations[4].top_hits.?[0].fields[1].json.?.path[0]);
    try std.testing.expectEqualStrings(docs[0], retained.aggregations[4].top_hits.?[0].fields[3].values[0].text);
    for ([_][]const u8{ "bad", "2000-01-01T00:00:00.1234567Z" }) |text| try std.testing.expectError(error.InvalidDate, date.numeric(.{ .string = text }));
    try std.testing.expectEqual(@as(?u64, null), try date.numeric(.{ .f64 = 1.0 }));
    try std.testing.expectEqual(@as(?u64, null), try date.numeric(.{ .u64 = std.math.maxInt(u64) }));
    for ([_]i64{ std.math.minInt(i64), -1, 0, std.math.maxInt(i64) }) |value| try std.testing.expectEqual(@as(u64, @bitCast(value)) ^ (@as(u64, 1) << 63), (try date.numeric(.{ .i64 = value })).?);
}

test "top hits projection exact names Unicode glob duplicate bindings and fail fast validation" {
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "한국어", .type = .text });
    _ = try schema.addField(.{ .name = "한*어", .type = .text });
    _ = try schema.addField(.{ .name = "json", .type = .json });
    _ = try schema.addField(.{ .name = "unstored", .type = .u64, .stored = false });
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fields: std.ArrayList(zs.top_hits.Projection) = .empty;
    try zs.top_hits.expandFields(alloc, &schema, &fields, "한?어", null, true);
    try std.testing.expectEqual(@as(usize, 2), fields.items.len);
    try std.testing.expectEqual(@as(u16, 0), fields.items[0].field);
    try std.testing.expectEqual(@as(u16, 1), fields.items[1].field);
    fields.clearRetainingCapacity();
    // An exact schema name wins over wildcard interpretation.
    try zs.top_hits.expandFields(alloc, &schema, &fields, "한*어", null, true);
    try std.testing.expectEqual(@as(usize, 1), fields.items.len);
    try std.testing.expectEqual(@as(u16, 1), fields.items[0].field);
    try (zs.top_hits.Options{ .sorts = &.{.{ .field = 3 }}, .projections = fields.items }).validate(&schema);
    try std.testing.expectError(error.UnknownField, zs.top_hits.expandFields(alloc, &schema, &fields, "not*", null, true));
    try std.testing.expectError(error.InvalidQuery, zs.top_hits.expandFields(alloc, &schema, &fields, "bad\\", null, true));
    try std.testing.expectError(error.InvalidQuery, (zs.top_hits.Options{ .sorts = &.{.{ .field = 3 }}, .projections = &.{.{ .field = 3, .stored = true }} }).validate(&schema));
    var key = [_]u8{'a'};
    const one = zs.top_hits.Projection{ .field = 2, .json = .{ .path = &.{"a"}, .type = .u64 } };
    const two = zs.top_hits.Projection{ .field = 2, .json = .{ .path = &.{&key}, .type = .u64 } };
    try std.testing.expectError(error.InvalidQuery, (zs.top_hits.Options{ .sorts = &.{.{ .field = 3 }}, .projections = &.{ one, two } }).validate(&schema));
    var stored_path = one;
    stored_path.stored = true;
    try std.testing.expectError(error.InvalidQuery, (zs.top_hits.Options{ .sorts = &.{.{ .field = 3 }}, .projections = &.{stored_path} }).validate(&schema));
}

test "JSON date projection pinned native input order sorted numeric and raw string distinction" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const date = zs.json_source.Binding{ .path = &.{"date"}, .type = .date };
    const expected = [_][]const i64{ &.{ -1, 86400000000, 0 }, &.{0}, &.{86400000000}, &.{}, &.{} };
    for ([_][]const u8{ "testdata/fixtures/tantivy_json_projection.tsv", "testdata/fixtures/lucene_json_projection.tsv" }, 0..) |file, oracle| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, file, alloc, .limited(10_000));
        var rows = std.mem.tokenizeScalar(u8, bytes, '\n');
        var count: usize = 0;
        while (rows.next()) |row| {
            var parts = std.mem.splitScalar(u8, row, '\t');
            const id = parts.next().?;
            const values = parts.next().?;
            if (std.mem.eql(u8, id, "raw.string.date")) {
                try std.testing.expectEqualStrings("false", values);
                continue;
            }
            if (std.mem.eql(u8, id, "min.sort")) {
                try std.testing.expectEqualStrings("0,1,2,3,4", values);
                continue;
            }
            const numeric_id = try std.fmt.parseInt(usize, id, 10);
            const wanted = try alloc.dupe(i64, expected[numeric_id]);
            if (oracle == 1) std.mem.sort(i64, wanted, {}, std.sort.asc(i64));
            var actual = std.mem.tokenizeScalar(u8, values, ',');
            for (wanted) |micros| {
                const native = try std.fmt.parseInt(i64, actual.next() orelse return error.TestExpectedEqual, 10);
                try std.testing.expectEqual((try date.numeric(.{ .i64 = micros })).?, (try date.numeric(.{ .i64 = native })).?);
            }
            try std.testing.expect(actual.next() == null);
            count += 1;
        }
        try std.testing.expectEqual(@as(usize, 5), count);
    }
}
