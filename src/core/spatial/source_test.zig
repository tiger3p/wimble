const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");

// Test-only module dependencies.
const zs = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const A = std.mem.Allocator;
const TileExpectation = struct { key: []const u8, docs: u64, values: u64, sum: u128 };
fn expectTileBuckets(output: zs.aggregation_tree.Output, matched: u64, missing: u64, expected: []const TileExpectation) !void {
    try std.testing.expectEqual(matched, output.matched_docs);
    try std.testing.expectEqual(missing, output.missing_docs);
    try std.testing.expectEqual(expected.len, output.buckets.len);
    for (output.buckets, expected) |bucket, want| {
        try std.testing.expectEqualStrings(want.key, bucket.key.term);
        try std.testing.expectEqual(want.docs, bucket.doc_count);
        try std.testing.expectEqual(want.values, bucket.value_count);
        try std.testing.expectEqual(want.sum, bucket.children[0].stats.?.sum.unsigned);
    }
}

test "geotile source terms composite lifecycle independent buckets and bounded ownership" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    const path = fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "p", .type = .geo_point, .multi_valued = true });
    _ = try schema.addField(.{ .name = "weight", .type = .u64 });
    _ = try schema.addField(.{ .name = "id", .type = .string });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for ([_][]const u8{ "[91,0]", "[0,181]", "[1e999,0]", "[0,\"x\"]", "[NaN,0]" }) |invalid| {
        try std.testing.expectError(error.InvalidGeo, writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = invalid }} }));
    }
    const points = [_][]const []const u8{
        &.{ "[45,-90]", "[45,-90]", "[-45,90]" },
        &.{"[60,-100]"},
        &.{ "[0,-180]", "[0,180]", "[90,180]", "[-90,-180]" },
        &.{},
        &.{"[10,10]"},
    };
    for (points, 0..) |row, doc| {
        var fields: std.ArrayList(zs.schema.DocField) = .empty;
        defer fields.deinit(a);
        for (row) |value| try fields.append(a, .{ .field_id = 0, .value = value });
        var id: [8]u8 = undefined;
        var weight: [8]u8 = undefined;
        try fields.append(a, .{ .field_id = 2, .value = try std.fmt.bufPrint(&id, "{d}", .{doc}) });
        try fields.append(a, .{ .field_id = 1, .value = try std.fmt.bufPrint(&weight, "{d}", .{(doc + 1) * 10}) });
        try writer.addEncodedDocument(.{ .fields = fields.items });
        if (doc == 0 or doc == 2) try writer.flushSegment();
    }
    try writer.commit();
    var old = try zs.IndexReader.open(a, io, path);
    var old_open = true;
    defer if (old_open) old.deinit();
    const tree = zs.aggregation_tree;
    const all: zs.search.Query = .{ .root = .match_all };
    const children = [_]tree.Request{.{ .name = "weight", .field = 1, .kind = .{ .stats = .{} } }};
    const requests = [_]tree.Request{
        .{ .name = "tiles", .field = 0, .spatial = .{ .geotile = 1 }, .kind = .{ .terms = .{ .order = .key_asc } }, .children = &children },
        .{ .name = "world", .field = 0, .spatial = .{ .geotile = 0 }, .kind = .{ .terms = .{} }, .children = &children },
    };
    // Independent world-quadrant expectations, including repeated values in one
    // document and multiple different tiles in the same document. Child metrics
    // visit a matching document once per bucket, not once per point.
    const expected = [_]TileExpectation{
        .{ .key = "1/0/0", .docs = 2, .values = 3, .sum = 30 },
        .{ .key = "1/0/1", .docs = 1, .values = 2, .sum = 30 },
        .{ .key = "1/1/0", .docs = 2, .values = 2, .sum = 80 },
        .{ .key = "1/1/1", .docs = 2, .values = 2, .sum = 40 },
    };
    var retained = try old.aggregateTree(a, all, &requests, .{});
    defer retained.deinit();
    try expectTileBuckets(retained.aggregations[0], 5, 1, &expected);
    try expectTileBuckets(retained.aggregations[1], 5, 1, &.{.{ .key = "0/0/0", .docs = 4, .values = 9, .sum = 110 }});
    var high_zoom_request = requests[0];
    high_zoom_request.spatial = .{ .geotile = 29 };
    const extremes: zs.search.Query = .{ .root = .{ .term = .{ .field = 2, .term = "2" } } };
    var high_zoom = try old.aggregateTree(a, extremes, &.{high_zoom_request}, .{});
    defer high_zoom.deinit();
    try expectTileBuckets(high_zoom.aggregations[0], 1, 0, &.{
        .{ .key = "29/0/268435456", .docs = 1, .values = 1, .sum = 30 },
        .{ .key = "29/0/536870911", .docs = 1, .values = 1, .sum = 30 },
        .{ .key = "29/536870911/0", .docs = 1, .values = 1, .sum = 30 },
        .{ .key = "29/536870911/268435456", .docs = 1, .values = 1, .sum = 30 },
    });
    for ([_]tree.Options{ .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |options| {
        var result = try old.aggregateTree(a, all, &requests, options);
        defer result.deinit();
        try expectTileBuckets(result.aggregations[0], 5, 1, &expected);
    }
    const sources = [_]tree.Tuples.Source{.{ .field = 0, .spatial = .{ .geotile = 1 } }};
    var pages = [_]tree.Request{.{ .name = "pages", .kind = .{ .composite = .{ .sources = &sources, .size = 2 } } }};
    var first = try old.aggregateTree(a, all, &pages, .{ .streaming_composite = true });
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 2), first.aggregations[0].buckets.len);
    pages[0].kind.composite.after = first.aggregations[0].next;
    try std.testing.expect(pages[0].kind.composite.after != null);
    var second = try old.aggregateTree(a, all, &pages, .{ .streaming_composite = true });
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 2), second.aggregations[0].buckets.len);
    var at: usize = 0;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    for ([_]tree.Output{ first.aggregations[0], second.aggregations[0] }) |page| {
        for (page.buckets) |bucket| {
            const decoded = try tree.Tuples.decode(scratch.allocator(), &old.schema, &sources, bucket.key.tuple);
            try std.testing.expectEqualStrings(expected[at].key, decoded[0].text);
            try std.testing.expectEqual(expected[at].docs, bucket.doc_count);
            at += 1;
        }
    }
    try std.testing.expectEqual(expected.len, at);
    var changed_sources = sources;
    changed_sources[0].spatial = .{ .geotile = 2 };
    pages[0].kind.composite.sources = &changed_sources;
    try std.testing.expectError(error.StaleCursor, old.aggregateTree(a, all, &pages, .{}));
    pages[0].kind.composite.sources = &sources;

    try std.testing.expectError(error.InvalidSpatialSource, zs.value_source.field(&schema, 1, null, .{ .geotile = 1 }));
    try std.testing.expectError(error.InvalidSpatialSource, zs.value_source.field(&schema, 0, null, .{ .geotile = 30 }));
    try std.testing.expectError(error.InvalidQuery, zs.value_source.field(&schema, 0, .{ .path = &.{"p"}, .type = .string }, .{ .geotile = 1 }));
    var invalid_request = requests[0];
    invalid_request.spatial = .{ .geotile = 255 };
    try std.testing.expectError(error.InvalidSpatialSource, old.aggregateTree(a, all, &.{invalid_request}, .{}));
    try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &requests, .{ .max_work = 1 }));
    try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &requests, .{ .max_bytes = 64 }));
    const Cancel = struct {
        pub fn charge(_: @This(), _: usize) !void {
            return error.SearchCancelled;
        }
    };
    const source_plan_mod = @import("../values/source_plan.zig");
    const geotile_plan = try source_plan_mod.prepare(scratch.allocator(), &old.schema, 0, null, .{ .geotile = 1 }, zs.json_source.ExecutionBudget{});
    var iterator = try geotile_plan.iterator(scratch.allocator(), &old.segments[0], 0, zs.json_source.ExecutionBudget{});
    try std.testing.expectError(error.SearchCancelled, iterator.next(Cancel{}));
    const Allocation = struct {
        fn run(allocator: A, reader: *zs.IndexReader, request: tree.Request) !void {
            var result = try reader.aggregateTree(allocator, .{ .root = .match_all }, &.{request}, .{});
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Allocation.run, .{ &old, requests[0] });

    const change: zs.search.Query = .{ .root = .{ .term = .{ .field = 2, .term = "1" } } };
    const clear: zs.search.Query = .{ .root = .{ .term = .{ .field = 2, .term = "4" } } };
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteQuery(change));
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "[-45,-90]" }, .{ .field_id = 1, .value = "20" }, .{ .field_id = 2, .value = "1" } } });
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteQuery(clear));
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 1, .value = "50" }, .{ .field_id = 2, .value = "4" } } });
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteQuery(.{ .root = .{ .term = .{ .field = 2, .term = "0" } } }));
    var nrt = try writer.reader();
    defer nrt.deinit();
    const after_expected = [_]TileExpectation{
        .{ .key = "1/0/1", .docs = 2, .values = 3, .sum = 50 },
        .{ .key = "1/1/0", .docs = 1, .values = 1, .sum = 30 },
        .{ .key = "1/1/1", .docs = 1, .values = 1, .sum = 30 },
    };
    var updated = try nrt.aggregateTree(a, all, requests[0..1], .{});
    defer updated.deinit();
    try expectTileBuckets(updated.aggregations[0], 4, 2, &after_expected);
    try std.testing.expectError(error.StaleCursor, nrt.aggregateTree(a, all, &pages, .{}));
    try writer.optimize();
    try writer.commit();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    var result = try merged.aggregateTree(a, all, requests[0..1], .{});
    defer result.deinit();
    try expectTileBuckets(result.aggregations[0], 4, 2, &after_expected);
    var pinned = try old.aggregateTree(a, all, requests[0..1], .{});
    defer pinned.deinit();
    try expectTileBuckets(pinned.aggregations[0], 5, 1, &expected);
    old.deinit();
    old_open = false;
    try expectTileBuckets(retained.aggregations[0], 5, 1, &expected);
    try zs.integrity.checkIndex(a, io, path);
}

test "spatial source nearest geo distance sorted meters and missing" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "p", .type = .geo_point, .multi_valued = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/fixtures/geo_docs.tsv", arena, .limited(1 << 20));
    var rows = std.mem.tokenizeScalar(u8, docs, '\n');
    while (rows.next()) |row| {
        var cells = std.mem.splitScalar(u8, row, '\t');
        _ = cells.next();
        var points = std.mem.tokenizeScalar(u8, cells.next().?, ';');
        var fields: std.ArrayList(zs.schema.DocField) = .empty;
        while (points.next()) |p| try fields.append(arena, .{ .field_id = 0, .value = try std.fmt.allocPrint(arena, "[{s}]", .{p}) });
        try writer.addEncodedDocument(.{ .fields = fields.items });
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    for ([_]zs.geo.Point{ .{ .lat = 0, .lon = 0 }, .{ .lat = 37.5665, .lon = 126.978 }, .{ .lat = 0, .lon = 180 } }) |origin| {
        const sorts = [_]zs.search.SortSpec{.{ .field = 0, .spatial = .{ .distance = origin } }};
        var result = try reader.searchOwned(a, .{ .root = .match_all }, &sorts, 1057, null, .{});
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 1057), result.page.hits.len);
        var previous: ?f64 = null;
        var previous_doc: u32 = 0;
        var missing_seen = false;
        var seen = @as([1057]bool, @splat(false));
        // Read authoritative stored-grid tuples separately from the virtual
        // source and check each nearest value and the complete sort ordering.
        for (result.page.hits) |hit| {
            try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
            try std.testing.expect(hit.doc_id < seen.len);
            try std.testing.expect(!seen[hit.doc_id]);
            seen[hit.doc_id] = true;
            var values = try reader.typedValues(a, .{ .segment_ord = hit.segment_ord, .doc_id = hit.doc_id }, 0, .{});
            defer values.deinit();
            var expected: ?f64 = null;
            for (values.items) |bytes| {
                const p = zs.geo.decode(bytes);
                const measured = zs.geo_math.distance(origin.lat, origin.lon, p.lat, p.lon);
                expected = if (expected) |nearest| @min(nearest, measured) else measured;
            }
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            const sort_plan = try @import("../values/source_plan.zig").prepare(scratch.allocator(), &reader.schema, sorts[0].field, sorts[0].json, sorts[0].spatial, zs.json_source.ExecutionBudget{});
            const value = try sort_plan.sortValue(scratch.allocator(), &reader.segments[0], hit.doc_id, sorts[0], zs.json_source.ExecutionBudget{});
            if (expected == null) {
                try std.testing.expect(!value.present);
                missing_seen = true;
            } else {
                try std.testing.expect(value.present);
                try std.testing.expect(!missing_seen);
                const measured = zs.float_numeric.decode(value.encoded);
                try std.testing.expect(std.math.isFinite(measured) and measured >= 0 and measured <= zs.geo_math.max_distance_meters);
                try std.testing.expectEqual(expected.?, measured);
                if (previous) |before| {
                    try std.testing.expect(before <= measured);
                    if (before == measured) try std.testing.expect(previous_doc < hit.doc_id);
                }
                previous = measured;
                previous_doc = hit.doc_id;
            }
        }
    }
}

test "spatial source exact axes IP nested metrics tuple script top hits streaming and lifetime" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "p", .type = .u64_point, .dimensions = 2, .multi_valued = true });
    _ = try schema.addField(.{ .name = "ip", .type = .ip, .multi_valued = true });
    _ = try schema.addField(.{ .name = "g", .type = .geo_point, .multi_valued = true });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    const points = [_][]const []const u8{ &.{ "[18446744073709551615,1]", "[18446744073709551615,1]", "[2,9]" }, &.{"[3,8]"}, &.{"[4,7]"}, &.{} };
    const ips = [_][]const []const u8{ &.{ "192.0.2.1", "::ffff:192.0.2.1" }, &.{"2001:db8::1"}, &.{"192.0.2.1"}, &.{} };
    const geos = [_][]const []const u8{ &.{ "[0,0]", "[0,2]" }, &.{"[0,1]"}, &.{"[0,3]"}, &.{} };
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (points, ips, geos, 0..) |ps, addresses, locations, doc| {
        var fields: std.ArrayList(zs.schema.DocField) = .empty;
        for (ps) |p| try fields.append(arena, .{ .field_id = 0, .value = p });
        for (addresses) |p| try fields.append(arena, .{ .field_id = 1, .value = p });
        for (locations) |p| try fields.append(arena, .{ .field_id = 2, .value = p });
        try w.addEncodedDocument(.{ .fields = fields.items });
        if (doc < 2) try w.flushSegment();
    }
    try w.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    const all: zs.search.Query = .{ .root = .match_all };
    const sorts = [_]zs.search.SortSpec{.{ .field = 0, .spatial = .{ .axis = 0 } }};
    var page = try old.searchOwned(a, all, &sorts, 1, null, .{});
    defer page.deinit();
    try std.testing.expectEqual(@as(u32, 0), page.page.hits[0].segment_ord);
    try std.testing.expectEqual(@as(u64, 2), page.page.next.?.values[0].encoded);
    var next = try old.searchOwned(a, all, &sorts, 3, page.page.next, .{});
    defer next.deinit();
    try std.testing.expectEqual(@as(u32, 1), next.page.hits[0].segment_ord);
    var wrong_sort = sorts;
    wrong_sort[0].spatial = .{ .axis = 1 };
    try std.testing.expectError(error.InvalidCursor, old.searchOwned(a, all, &wrong_sort, 1, page.page.next, .{}));
    const tree = zs.aggregation_tree;
    const sources = [_]tree.Tuples.Source{ .{ .field = 0, .spatial = .{ .axis = 0 }, .missing_bucket = true }, .{ .field = 1, .spatial = .ip, .missing_bucket = true } };
    const projections = [_]tree.TopHits.Projection{ .{ .field = 0, .spatial = .{ .axis = 0 } }, .{ .field = 1, .spatial = .ip }, .{ .field = 2, .spatial = .{ .distance = .{ .lat = 0, .lon = 0 } } } };
    const children = [_]tree.Request{.{ .name = "sum", .field = 0, .spatial = .{ .axis = 0 }, .kind = .{ .stats = .{} } }};
    const pipelines = [_]tree.Pipeline.Request{
        .{ .name = "min_axis", .source = .{ .metric = .{ .child = "sum", .metric = .min } }, .operation = .min_bucket },
        .{ .name = "max_axis", .source = .{ .metric = .{ .child = "sum", .metric = .max } }, .operation = .max_bucket },
    };
    var requests = [_]tree.Request{
        .{ .name = "sum", .field = 0, .spatial = .{ .axis = 0 }, .kind = .{ .stats = .{} } },
        .{ .name = "ip", .field = 1, .spatial = .ip, .kind = .{ .terms = .{ .order = .key_asc } }, .children = &children, .pipelines = &pipelines },
        .{ .name = "tuple", .kind = .{ .composite = .{ .sources = &sources, .size = 10 } } },
        .{ .name = "cardinality", .field = 0, .spatial = .{ .axis = 0 }, .kind = .{ .cardinality = .{} } },
        .{ .name = "script", .kind = .{ .stats = .{ .script = .{ .program = .{ .code = &.{.{ .input = 0 }} }, .inputs = &.{.{ .field = 0, .spatial = .{ .axis = 0 } }} } } } },
        .{ .name = "hits", .kind = .{ .top_hits = .{ .sorts = &sorts, .projections = &projections, .size = 4 } } },
        .{ .name = "geo_tuples", .field = 2, .spatial = .tuple, .kind = .{ .terms = .{ .order = .key_asc } } },
    };
    var retained = try old.aggregateTree(a, all, &requests, .{});
    defer retained.deinit();
    const expected_sum: u128 = @as(u128, std.math.maxInt(u64)) * 2 + 9;
    try std.testing.expectEqual(expected_sum, retained.aggregations[0].stats.?.sum.unsigned);
    try std.testing.expectEqual(@as(u64, 2), retained.aggregations[1].buckets[0].doc_count);
    try std.testing.expectEqual(@as(f128, 2), retained.aggregations[1].pipelines[0].value.?);
    try std.testing.expectEqual(@as(f128, @floatFromInt(std.math.maxInt(u64))), retained.aggregations[1].pipelines[1].value.?);
    try std.testing.expectEqual(@as(usize, 5), retained.aggregations[2].buckets.len);
    try std.testing.expectEqual(@as(u64, 4), retained.aggregations[3].cardinality.?);
    try std.testing.expectEqual(@as(f64, 9), retained.aggregations[4].stats.?.sum.float);
    try std.testing.expectEqual(@as(usize, 4), retained.aggregations[6].buckets.len);
    for (retained.aggregations[6].buckets) |bucket| try std.testing.expectEqual(@as(u64, 1), bucket.doc_count);
    const hits = retained.aggregations[5].top_hits.?;
    try std.testing.expectEqual(@as(usize, 4), hits.len);
    try std.testing.expectEqual(std.math.maxInt(u64), hits[0].fields[0].values[0].numeric);
    try std.testing.expectEqualStrings("0000:0000:0000:0000:0000:ffff:c000:0201", hits[0].fields[1].values[0].text);
    for ([_]tree.Options{ .{ .segment_partials = true }, .{ .parallel_workers = 2 }, .{ .streaming_composite = true } }) |options| {
        var result = try old.aggregateTree(a, all, &requests, options);
        defer result.deinit();
        try std.testing.expectEqual(expected_sum, result.aggregations[0].stats.?.sum.unsigned);
        try std.testing.expectEqual(@as(usize, 5), result.aggregations[2].buckets.len);
        try std.testing.expectEqual(@as(u64, 2), result.aggregations[1].buckets[0].doc_count);
        try std.testing.expectEqual(@as(f128, 2), result.aggregations[1].pipelines[0].value.?);
        try std.testing.expectEqual(@as(f128, @floatFromInt(std.math.maxInt(u64))), result.aggregations[1].pipelines[1].value.?);
    }
    const Allocation = struct {
        fn run(allocator: A, r: *zs.IndexReader, req: []const tree.Request) !void {
            var result = try r.aggregateTree(allocator, .{ .root = .match_all }, req, .{});
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Allocation.run, .{ &old, requests[1..3] });
    try allocation_test_mod.checkAllFailures(a, Allocation.run, .{ &old, requests[5..6] });
    try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &requests, .{ .max_work = 1 }));
    try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &requests, .{ .max_bytes = 64 }));
    try std.testing.expectError(error.InvalidSpatialSource, zs.value_source.field(&old.schema, 0, null, .{ .axis = 2 }));
    try std.testing.expectError(error.InvalidSpatialSource, zs.value_source.field(&old.schema, 0, null, .{ .distance = .{ .lat = 0, .lon = 0 } }));
    try std.testing.expectError(error.InvalidQuery, zs.value_source.field(&old.schema, 0, .{ .path = &.{"n"}, .type = .u64 }, .{ .axis = 0 }));
    requests[2].kind.composite.size = 2;
    var first = try old.aggregateTree(a, all, requests[2..3], .{ .streaming_composite = true });
    defer first.deinit();
    requests[2].kind.composite.after = first.aggregations[0].next;
    var changed = sources;
    changed[0].spatial = .{ .axis = 1 };
    requests[2].kind.composite.sources = &changed;
    try std.testing.expectError(error.StaleCursor, old.aggregateTree(a, all, requests[2..3], .{}));
    requests[2].kind.composite.sources = &sources;
    const target: zs.search.Query = .{ .root = .{ .u64_point_range = .{ .field = 0, .min = &.{ 3, 8 }, .max = &.{ 3, 8 } } } };
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(target));
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "[5,8]" }} });
    var nrt = try w.reader();
    defer nrt.deinit();
    var updated = try nrt.aggregateTree(a, all, requests[0..1], .{});
    defer updated.deinit();
    try std.testing.expectEqual(expected_sum + 2, updated.aggregations[0].stats.?.sum.unsigned);
    try std.testing.expectError(error.StaleCursor, nrt.searchOwned(a, all, &sorts, 1, page.page.next, .{}));
    try w.optimize();
    try w.commit();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    var after = try merged.aggregateTree(a, all, requests[0..1], .{});
    defer after.deinit();
    try std.testing.expectEqual(expected_sum + 2, after.aggregations[0].stats.?.sum.unsigned);
    try std.testing.expectEqual(expected_sum, retained.aggregations[0].stats.?.sum.unsigned);
    try zs.integrity.checkIndex(a, io, path);
}

test "spatial source signed float geo axes precision and cancellation inside heap comparisons" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "s", .type = .i64_point, .dimensions = 2, .multi_valued = true });
    _ = try schema.addField(.{ .name = "f", .type = .point, .dimensions = 2, .multi_valued = true });
    _ = try schema.addField(.{ .name = "g", .type = .geo_point });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "[-9223372036854775808,9007199254740993]" }, .{ .field_id = 0, .value = "[9223372036854775807,-1]" }, .{ .field_id = 1, .value = "[-1.25,3.5]" }, .{ .field_id = 1, .value = "[2.75,-4.5]" }, .{ .field_id = 2, .value = "[90,180]" } } });
    try w.commit();
    var r = try zs.IndexReader.open(a, io, path);
    defer r.deinit();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Budget = zs.json_source.ExecutionBudget;
    const source_plan_mod = @import("../values/source_plan.zig");
    const p0a0 = try source_plan_mod.prepare(arena, &schema, 0, null, .{ .axis = 0 }, Budget{});
    const signed_min = (try p0a0.selectNumeric(arena, &r.segments[0], 0, .min, Budget{})).?;
    try std.testing.expectEqual(@as(u64, 0), signed_min);
    const p0a1 = try source_plan_mod.prepare(arena, &schema, 0, null, .{ .axis = 1 }, Budget{});
    const signed_exact = (try p0a1.selectNumeric(arena, &r.segments[0], 0, .max, Budget{})).?;
    try std.testing.expectEqual(@as(i64, 9007199254740993), @as(i64, @bitCast(signed_exact ^ (@as(u64, 1) << 63))));
    const p1a0 = try source_plan_mod.prepare(arena, &schema, 1, null, .{ .axis = 0 }, Budget{});
    const float_min = (try p1a0.selectNumeric(arena, &r.segments[0], 0, .min, Budget{})).?;
    try std.testing.expectEqual(@as(f64, -1.25), zs.float_numeric.decode(float_min));
    const p2a0 = try source_plan_mod.prepare(arena, &schema, 2, null, .{ .axis = 0 }, Budget{});
    const latitude = (try p2a0.selectNumeric(arena, &r.segments[0], 0, .min, Budget{})).?;
    try std.testing.expectEqual(zs.geo.decode(&(try zs.geo.encode(.{ .lat = 90, .lon = 180 }))).lat, zs.float_numeric.decode(latitude));
    const tree = zs.aggregation_tree;
    const metrics = [_]tree.Request{
        .{ .name = "signed", .field = 0, .spatial = .{ .axis = 0 }, .kind = .{ .stats = .{} } },
        .{ .name = "precise", .field = 0, .spatial = .{ .axis = 1 }, .kind = .{ .stats = .{} } },
        .{ .name = "float", .field = 1, .spatial = .{ .axis = 0 }, .kind = .{ .stats = .{} } },
        .{ .name = "distance", .field = 2, .spatial = .{ .distance = .{ .lat = 0, .lon = 0 } }, .kind = .{ .stats = .{} } },
    };
    const pipelines = [_]tree.Pipeline.Request{
        .{ .name = "signed_min", .source = .{ .metric = .{ .child = "signed", .metric = .min } }, .operation = .min_bucket },
        .{ .name = "precise_max", .source = .{ .metric = .{ .child = "precise", .metric = .max } }, .operation = .max_bucket },
        .{ .name = "float_min", .source = .{ .metric = .{ .child = "float", .metric = .min } }, .operation = .min_bucket },
        .{ .name = "distance_max", .source = .{ .metric = .{ .child = "distance", .metric = .max } }, .operation = .max_bucket },
    };
    const scope = [_]tree.Request{.{ .name = "all", .kind = .{ .filters = &.{.{ .name = "all", .query = .{ .root = .match_all } }} }, .children = &metrics, .pipelines = &pipelines }};
    var result = try r.aggregateTree(a, .{ .root = .match_all }, &scope, .{});
    defer result.deinit();
    const pipeline_values = result.aggregations[0].pipelines;
    try std.testing.expectEqual(@as(f128, @floatFromInt(std.math.minInt(i64))), pipeline_values[0].value.?);
    try std.testing.expectEqual(@as(f128, 9007199254740993), pipeline_values[1].value.?);
    try std.testing.expectEqual(@as(f128, -1.25), pipeline_values[2].value.?);
    const point = zs.geo.decode(&(try zs.geo.encode(.{ .lat = 90, .lon = 180 })));
    try std.testing.expectEqual(@as(f128, zs.geo_math.distance(0, 0, point.lat, point.lon)), pipeline_values[3].value.?);
    const Cancel = struct {
        comparisons: usize = 0,
        pub fn charge(b: *@This(), _: usize) !void {
            b.comparisons += 1;
            if (b.comparisons == 5) return error.SearchCancelled;
        }
    };
    var cancel: Cancel = .{};
    var values = [_]u64{ 7, 5, 9, 1, 3, 8, 4, 0 };
    try std.testing.expectError(error.SearchCancelled, zs.value_source.sort(u64, &values, &cancel));
    try std.testing.expectEqual(@as(usize, 5), cancel.comparisons);
    try zs.value_source.sort(u64, &values, Budget{});
    try std.testing.expectEqualSlices(u64, &.{ 0, 1, 3, 4, 5, 7, 8, 9 }, &values);
}

test "spatial string paging owns competitive heap keys with bounded replacement memory" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "ip", .type = .ip });
    _ = try schema.addField(.{ .name = "tuple", .type = .u64_point, .dimensions = 2 });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const count = 1024;
    for (0..count) |i| {
        const n = count - i;
        var ip_buffer: [48]u8 = undefined;
        var point_buffer: [48]u8 = undefined;
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = try std.fmt.bufPrint(&ip_buffer, "2001:db8::{x}", .{n}) },
            .{ .field_id = 1, .value = try std.fmt.bufPrint(&point_buffer, "[{d},{d}]", .{ n, n }) },
        } });
    }
    try writer.commit();
    const all: zs.search.Query = .{ .root = .match_all };
    const specs = [_]zs.search.SortSpec{
        .{ .kind = .string, .field = 0, .spatial = .ip },
        .{ .kind = .string, .field = 1, .spatial = .tuple },
    };
    const expected_keys = [_][]const u8{
        "2001:0db8:0000:0000:0000:0000:0000:0003",
        "00000000000000030000000000000003",
    };
    for (specs, expected_keys) |spec, key| {
        var retained: zs.collection.Result = undefined;
        {
            var reader = try zs.IndexReader.open(a, io, path);
            defer reader.deinit();
            try std.testing.expectEqual(@as(usize, 1), reader.segments.len);
            // Every later document replaces a retained key. Keeping all old
            // copies in the result arena would exceed this request allowance.
            retained = try reader.searchOwned(a, all, &.{spec}, 3, null, .{ .max_bytes = 32 * 1024 });
            errdefer retained.deinit();
            try std.testing.expectEqual(@as(usize, 3), retained.page.hits.len);
            for (retained.page.hits, 0..) |hit, i| try std.testing.expectEqual(@as(u32, @intCast(count - 1 - i)), hit.doc_id);
        }
        defer retained.deinit();
        try std.testing.expectEqualStrings(key, retained.page.next.?.values[0].text);
        var reader = try zs.IndexReader.open(a, io, path);
        defer reader.deinit();
        var next = try reader.searchOwned(a, all, &.{spec}, 1, retained.page.next, .{ .max_bytes = 32 * 1024 });
        defer next.deinit();
        try std.testing.expectEqual(@as(u32, count - 4), next.page.hits[0].doc_id);
        const Allocation = struct {
            fn run(allocator: A, r: *zs.IndexReader, sort: zs.search.SortSpec) !void {
                const query: zs.search.Query = .{ .root = .{ .u64_point_range = .{ .field = 1, .min = &.{ 1, 1 }, .max = &.{ 4, 4 } } } };
                var result = try r.searchOwned(allocator, query, &.{sort}, 2, null, .{});
                defer result.deinit();
                try std.testing.expectEqual(@as(usize, 2), result.page.hits.len);
            }
        };
        try allocation_test_mod.checkAllFailures(a, Allocation.run, .{ &reader, spec });
    }
}
