const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const zs = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const a = std.testing.allocator;
const io = std.testing.io;
const all: zs.search.Query = .{ .root = .match_all };
fn expectIds(reader: *zs.IndexReader, hits: []const zs.search.Hit, expected: []const u64) !void {
    try std.testing.expectEqual(expected.len, hits.len);
    for (hits, expected) |hit, id| try std.testing.expectEqual(id, try reader.segments[hit.segment_ord].columnValue(1, hit.doc_id));
}
test "JSON sorts numeric multiset string set compound cursor ownership quotas and top hits" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "meta", .type = .json });
    _ = try schema.addField(.{ .name = "id", .type = .u64 });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    const docs = [_][]const u8{
        "{\"n\":[3,1,3,2],\"s\":[\"z\",\"a\",\"a\",\"b\"],\"x\":9007199254740993,\"signed\":-2,\"float\":-1.5,\"bool\":true}",
        "{\"n\":2,\"s\":[\"c\",\"b\"],\"x\":9007199254740992,\"signed\":-3,\"float\":2,\"bool\":false}",
        "{\"n\":[\"2\",true],\"s\":\"\",\"x\":18446744073709551615,\"signed\":9223372036854775807,\"float\":0}",
        "{}",
        "{\"n\":[-1,2.5],\"s\":\"😀\",\"x\":0,\"signed\":-9223372036854775808,\"float\":-0.0,\"bool\":true}",
        "{\"n\":[5,4],\"s\":[\"d\",\"d\",\"c\"],\"x\":9223372036854775807,\"signed\":0,\"float\":1e300}",
        "{\"n\":0,\"s\":[\"b\",\"a\"],\"x\":42,\"signed\":7,\"float\":-1e300}",
        "{\"n\":1,\"s\":[\"b\",\"a\",\"b\",\"c\"],\"x\":7,\"signed\":1,\"float\":1.5}",
    };
    for (docs, 0..) |value, i| {
        var buffer: [20]u8 = undefined;
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = value }, .{ .field_id = 1, .value = try std.fmt.bufPrint(&buffer, "{d}", .{i}) } } });
        if (i % 2 == 1) try w.flushSegment();
    }
    try w.commit();
    var r = try zs.IndexReader.open(a, io, path);
    defer r.deinit();
    const numeric = zs.search.SortSpec{ .json = .{ .path = &.{"n"}, .type = .u64 } };
    const text = zs.search.SortSpec{ .kind = .string, .json = .{ .path = &.{"s"}, .type = .string } };
    const selectors = [_]@FieldType(zs.search.SortSpec, "selector"){ .min, .max, .middle_min, .middle_max };
    const numeric_ids = [_][8]u64{ .{ 6, 0, 7, 1, 5, 2, 3, 4 }, .{ 6, 7, 1, 0, 5, 2, 3, 4 }, .{ 6, 7, 0, 1, 5, 2, 3, 4 }, .{ 6, 7, 1, 0, 5, 2, 3, 4 } };
    const text_ids = [_][8]u64{ .{ 2, 0, 6, 7, 1, 5, 4, 3 }, .{ 2, 6, 1, 7, 5, 0, 4, 3 }, .{ 2, 6, 0, 1, 7, 5, 4, 3 }, .{ 2, 0, 6, 7, 1, 5, 4, 3 } };
    for ([_]zs.search.SortSpec{ numeric, text }, [_][4][8]u64{ numeric_ids, text_ids }) |base, expected_modes| {
        for (selectors, expected_modes) |selector, expected| {
            var spec = base;
            spec.selector = selector;
            var complete = try r.searchOwned(a, all, &.{spec}, 20, null, .{});
            defer complete.deinit();
            try expectIds(&r, complete.page.hits, &expected);
            var first = try r.searchOwned(a, all, &.{spec}, 2, null, .{});
            defer first.deinit();
            try expectIds(&r, first.page.hits, expected[0..2]);
            // JSON roundtrip gives distinct pointers: cursor equality is by contents.
            const bytes = try std.json.Stringify.valueAlloc(a, first.page.next.?, .{});
            defer a.free(bytes);
            const parsed = try std.json.parseFromSlice(zs.search.PageCursor, a, bytes, .{});
            defer parsed.deinit();
            var next = try r.searchOwned(a, all, &.{spec}, 20, parsed.value, .{});
            defer next.deinit();
            try expectIds(&r, next.page.hits, expected[2..]);
        }
    }
    const cases = [_]struct { path: []const u8, type: @FieldType(zs.json_source.Binding, "type"), ids: [8]u64 }{
        .{ .path = "x", .type = .u64, .ids = .{ 4, 7, 6, 1, 0, 5, 2, 3 } },
        .{ .path = "signed", .type = .i64, .ids = .{ 4, 1, 0, 5, 7, 6, 2, 3 } },
        .{ .path = "float", .type = .f64, .ids = .{ 6, 0, 2, 4, 7, 1, 5, 3 } },
        .{ .path = "bool", .type = .boolean, .ids = .{ 1, 0, 4, 2, 3, 5, 6, 7 } },
    };
    for (cases) |case| {
        const spec = zs.search.SortSpec{ .json = .{ .path = &.{case.path}, .type = case.type } };
        var result = try r.searchOwned(a, all, &.{spec}, 20, null, .{});
        defer result.deinit();
        try expectIds(&r, result.page.hits, &case.ids);
    }
    var reverse = numeric;
    reverse.desc = true;
    reverse.missing_first = true;
    var reversed = try r.searchOwned(a, all, &.{reverse}, 20, null, .{});
    defer reversed.deinit();
    try expectIds(&r, reversed.page.hits, &.{ 2, 3, 4, 5, 1, 0, 7, 6 });
    const compound = [_]zs.search.SortSpec{ numeric, .{ .field = 1, .desc = true } };
    var combined = try r.searchOwned(a, all, &compound, 20, null, .{});
    defer combined.deinit();
    try expectIds(&r, combined.page.hits, &.{ 6, 7, 0, 1, 5, 4, 3, 2 });
    const req = zs.aggregation_tree.Request{ .name = "top", .kind = .{ .top_hits = .{ .sorts = &compound, .fields = &.{1}, .size = 4, .from = 1 } } };
    for ([_]zs.aggregation_tree.Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |options| {
        var result = try r.aggregateTree(a, all, &.{req}, options);
        defer result.deinit();
        const hits = result.aggregations[0].top_hits.?;
        try std.testing.expectEqual(@as(usize, 4), hits.len);
        for (hits, [_]u64{ 7, 0, 1, 5 }) |hit, id| try std.testing.expectEqual(id, hit.fields[0].values[0].numeric);
    }
    var first = try r.searchOwned(a, all, &.{text}, 2, null, .{});
    defer first.deinit();
    var forged = first.page.next.?;
    const forged_values = try a.dupe(zs.search.SortValue, forged.values);
    defer a.free(forged_values);
    forged_values[0].text = "wrong";
    forged.values = forged_values;
    try std.testing.expectError(error.InvalidCursor, r.searchOwned(a, all, &.{text}, 0, forged, .{}));
    var different = text;
    different.json.?.path = &.{"other"};
    try std.testing.expectError(error.InvalidCursor, r.searchOwned(a, all, &.{different}, 1, first.page.next, .{}));
    var precision = numeric;
    precision.json = .{ .path = &.{"x"}, .type = .f64 };
    try std.testing.expectError(error.JsonNumericPrecisionLoss, r.searchOwned(a, all, &.{precision}, 1, null, .{}));
    try std.testing.expectError(error.QueryTooComplex, r.searchOwned(a, all, &.{text}, 1, null, .{ .max_bytes = 1024 }));
    try std.testing.expectError(error.QueryTooComplex, r.searchOwned(a, all, &.{text}, 1, null, .{ .max_work = 20 }));
    var score = numeric;
    score.kind = .score;
    try std.testing.expectError(error.InvalidQuery, r.searchOwned(a, all, &.{score}, 0, null, .{}));
    var wrong_field = numeric;
    wrong_field.field = 1;
    try std.testing.expectError(error.InvalidQuery, r.searchOwned(a, all, &.{wrong_field}, 0, null, .{}));
    const AllocationCheck = struct {
        fn run(allocator: std.mem.Allocator, reader: *zs.IndexReader, spec: zs.search.SortSpec, after: ?zs.search.PageCursor) !void {
            var result = try reader.searchOwned(allocator, all, &.{spec}, 3, after, .{});
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, AllocationCheck.run, .{ &r, text, first.page.next });
    var retained: zs.collection.Result = undefined;
    {
        var reader = try zs.IndexReader.open(a, io, path);
        defer reader.deinit();
        var source_path: [1][]const u8 = .{"s"};
        var source_name = [_]u8{'s'};
        source_path[0] = &source_name;
        var spec = text;
        spec.json.?.path = &source_path;
        retained = try reader.searchOwned(a, all, &.{spec}, 2, null, .{});
        errdefer retained.deinit();
        source_name[0] = 'x';
        source_path[0] = "n";
    }
    defer retained.deinit();
    try std.testing.expectEqualStrings("a", retained.page.next.?.values[0].text);
    try std.testing.expectEqualStrings("s", retained.page.next.?.sorts[0].json.?.path[0]);
    var continuation = try r.searchOwned(a, all, &.{text}, 20, retained.page.next, .{});
    defer continuation.deinit();
    try expectIds(&r, continuation.page.hits, text_ids[0][2..]);
    const target: zs.search.Query = .{ .root = .{ .json_path = .{ .field = 0, .path = &.{"x"}, .predicate = .{ .equal = .{ .u64 = 9007199254740993 } } } } };
    _ = try w.deleteQuery(target);
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "{\"n\":9,\"s\":\"after\"}" }, .{ .field_id = 1, .value = "0" } } });
    var nrt = try w.reader();
    defer nrt.deinit();
    try std.testing.expectError(error.StaleCursor, nrt.searchOwned(a, all, &.{text}, 1, first.page.next, .{}));
    var updated = try nrt.searchOwned(a, all, &.{numeric}, 20, null, .{});
    defer updated.deinit();
    try expectIds(&nrt, updated.page.hits, &.{ 6, 7, 1, 5, 0, 2, 3, 4 });
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(.{ .root = .{ .json_path = .{ .field = 0, .path = &.{"x"}, .predicate = .{ .equal = .{ .u64 = std.math.maxInt(u64) } } } } }));
    try w.optimize();
    try w.commit();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    var merged_page = try merged.searchOwned(a, all, &.{numeric}, 20, null, .{});
    defer merged_page.deinit();
    try expectIds(&merged, merged_page.page.hits, &.{ 6, 7, 1, 5, 0, 3, 4 });
    var old = try r.searchOwned(a, all, &.{numeric}, 20, null, .{});
    defer old.deinit();
    try expectIds(&r, old.page.hits, &numeric_ids[0]);
    for (0..128) |i| {
        var buffer: [20]u8 = undefined;
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "{\"s\":[\"z\",\"a\",\"a\",\"b\"]}" }, .{ .field_id = 1, .value = try std.fmt.bufPrint(&buffer, "{d}", .{8 + i}) } } });
    }
    try w.commit();
    var many = try zs.IndexReader.open(a, io, path);
    defer many.deinit();
    var middle = text;
    middle.selector = .middle_min;
    var bounded = try many.searchOwned(a, all, &.{middle}, 1, null, .{ .max_bytes = 512 * 1024 });
    defer bounded.deinit();
    try expectIds(&many, bounded.page.hits, &.{6});
}
