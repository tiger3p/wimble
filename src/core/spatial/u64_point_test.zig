const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");

// Test-only module dependencies.
const zs = @import("../root.zig");
const vector_index_mod = @import("../vector/index.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const A = std.mem.Allocator;
fn pair(csv: []const u8) ![2]u64 {
    var cells = std.mem.splitScalar(u8, csv, ',');
    const x = try std.fmt.parseInt(u64, cells.next().?, 10);
    const y = try std.fmt.parseInt(u64, cells.next().?, 10);
    if (cells.next() != null) return error.InvalidPoint;
    return .{ x, y };
}
test "u64 point pinned mapped Lucene bytes full domain independent boxes and native order" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "p", .type = .u64_point, .dimensions = 2, .multi_valued = true });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/fixtures/u64_point_docs.tsv", arena, .limited(1 << 20));
    var rows = std.mem.tokenizeScalar(u8, docs, '\n');
    var oracle: std.ArrayList([]const [2]u64) = .empty;
    while (rows.next()) |row| {
        var cells = std.mem.splitScalar(u8, row, '\t');
        _ = cells.next();
        var points = std.mem.tokenizeScalar(u8, cells.next().?, ';');
        var fields: std.ArrayList(zs.schema.DocField) = .empty;
        var values: std.ArrayList([2]u64) = .empty;
        while (points.next()) |p| {
            try fields.append(arena, .{ .field_id = 0, .value = try std.fmt.allocPrint(arena, "[{s}]", .{p}) });
            try values.append(arena, try pair(p));
        }
        try w.addEncodedDocument(.{ .fields = fields.items });
        try oracle.append(arena, values.items);
    }
    try w.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    const fixture = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/fixtures/lucene_u64_point.tsv", arena, .limited(1 << 20));
    rows = std.mem.tokenizeScalar(u8, fixture, '\n');
    var checked: usize = 0;
    while (rows.next()) |row| {
        var cells = std.mem.splitScalar(u8, row, '\t');
        if (std.mem.eql(u8, cells.next().?, "E")) {
            const csv = cells.next().?;
            const value = try zs.typed_fields.encode(arena, schema.field(0), try std.fmt.allocPrint(arena, "[{s}]", .{csv}));
            var expected: [16]u8 = undefined;
            _ = try std.fmt.hexToBytes(&expected, cells.next().?);
            try std.testing.expectEqualSlices(u8, &expected, value);
            const raw = try pair(csv);
            for (raw, 0..) |v, axis| try std.testing.expectEqual(v, zs.typed_fields.unsignedCoordinate(value, axis));
            continue;
        }
        const min = try pair(cells.next().?);
        const max = try pair(cells.next().?);
        const query: zs.search.Query = .{ .root = if (min[0] > max[0] or min[1] > max[1]) .match_none else .{ .u64_point_range = .{ .field = 0, .min = &min, .max = &max } } };
        const hits = try reader.search(arena, query, 400);
        try std.testing.expectEqualSlices(zs.search.Hit, hits, try reader.searchExhaustive(arena, query, 400));
        var native = std.mem.tokenizeScalar(u8, cells.next().?, ',');
        var at: usize = 0;
        for (oracle.items, 0..) |values, doc| {
            var matched = false;
            for (values) |v| if (v[0] >= min[0] and v[0] <= max[0] and v[1] >= min[1] and v[1] <= max[1]) {
                matched = true;
                break;
            };
            if (!matched) continue;
            try std.testing.expect(at < hits.len);
            try std.testing.expectEqual(@as(u32, @intCast(doc)), hits[at].doc_id);
            try std.testing.expectEqual(try std.fmt.parseInt(u32, native.next().?, 10), hits[at].doc_id);
            try std.testing.expectEqual(@as(u32, 0), hits[at].segment_ord);
            try std.testing.expectEqual(@as(f32, 1), hits[at].score);
            at += 1;
        }
        try std.testing.expectEqual(at, hits.len);
        try std.testing.expect(native.next() == null);
        try std.testing.expectEqual(@as(u64, at), try reader.count(arena, query));
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 362), oracle.items.len);
    try std.testing.expectEqual(@as(usize, 48), checked);
}

test "u64 point precision lifetime update clear NRT merge ANN queue and manifest guards" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try std.testing.expectError(error.InvalidDimensions, schema.addField(.{ .name = "bad", .type = .u64_point }));
    _ = try schema.addField(.{ .name = "p", .type = .u64_point, .dimensions = 2, .multi_valued = true });
    _ = try schema.addField(.{ .name = "v", .type = .vector, .dimensions = 2, .metric = .l2 });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    for ([_][]const u8{ "[18446744073709551615,0]", "[18446744073709551614,0]", "[9223372036854775808,1]" }, 0..) |p, i| {
        const v = [2]f32{ @floatFromInt(2 - i), 0 };
        try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = p }}, .vectors = &.{.{ .field_id = 1, .values = &v }} });
        if (i == 0) try w.flushSegment();
    }
    try w.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exact = try zs.query_parser.parse(arena, &old.schema, "p:18446744073709551615,0");
    for ([_][]const u8{ "p:-0,0", "p:1_0,0", "p:18446744073709551616,0", "p:1,2,3", "p:1.0,0" }) |text| try std.testing.expectError(error.InvalidQuery, zs.query_parser.parse(arena, &old.schema, text));
    var low = [_]u64{ std.math.maxInt(u64), 0 };
    var high = low;
    var prepared = try old.prepare(a, .{ .root = .{ .u64_point_range = .{ .field = 0, .min = &low, .max = &high } } });
    defer prepared.deinit();
    @memset(&low, 0);
    @memset(&high, 0);
    try std.testing.expectEqual(@as(u64, 1), try old.countPrepared(arena, &prepared));
    for ([_]struct { text: []const u8, count: u64 }{
        .{ .text = "p:[* TO *]", .count = 3 },
        .{ .text = "p:{18446744073709551614,-1 TO *]", .count = 0 },
        .{ .text = "p:{18446744073709551615,0 TO *]", .count = 0 },
        .{ .text = "p:[* TO 0,0}", .count = 0 },
        .{ .text = "p:{18446744073709551613,0 TO 18446744073709551615,2]", .count = 0 },
        .{ .text = "p:[9223372036854775808,0 TO *]", .count = 3 },
        .{ .text = "p:[18446744073709551614,0 TO 18446744073709551615,0]", .count = 2 },
    }) |case| {
        if (std.mem.indexOfScalar(u8, case.text, '-')) |_| {
            try std.testing.expectError(error.InvalidQuery, zs.query_parser.parse(arena, &old.schema, case.text));
        } else try std.testing.expectEqual(case.count, try old.count(arena, try zs.query_parser.parse(arena, &old.schema, case.text)));
    }
    var values = try old.typedValues(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer values.deinit();
    try std.testing.expectEqual(std.math.maxInt(u64), zs.typed_fields.unsignedCoordinate(values.items[0], 0));
    var page = try old.searchOwned(a, .{ .root = .match_all }, &.{}, 1, null, .{});
    defer page.deinit();
    try std.testing.expectError(error.InvalidCursor, old.searchOwned(a, exact, &.{}, 1, page.page.next, .{}));
    const Allocation = struct {
        fn run(allocator: A, r: *zs.IndexReader, q: zs.search.Query) !void {
            var p = try r.prepare(allocator, q);
            defer p.deinit();
            var result = try r.searchOwnedPrepared(allocator, &p, &.{}, 1, null, .{});
            defer result.deinit();
            try std.testing.expectEqual(@as(usize, 1), result.page.hits.len);
        }
    };
    try allocation_test_mod.checkAllFailures(a, Allocation.run, .{ &old, exact });
    try std.testing.expectError(error.QueryTooComplex, old.searchOwned(a, exact, &.{}, 1, null, .{ .max_work = 1 }));
    try std.testing.expectError(error.QueryTooComplex, old.searchOwned(a, exact, &.{}, 1, null, .{ .max_bytes = 64 }));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, old.searchOwned(a, exact, &.{}, 1, null, .{ .cancelled = &cancelled }));
    for ([_]vector_index_mod.Options{ .{ .mode = .exact }, .{ .mode = .ann, .visit_limit = 1 } }) |options| {
        const hits = try old.knnSearchPrepared(arena, 1, &.{ 0, 0 }, 1, &prepared, options);
        try std.testing.expectEqual(@as(usize, 1), hits.hits.len);
        try std.testing.expectEqual(@as(u32, 0), hits.hits[0].segment_ord);
    }
    var explanation = try old.explain(a, exact, .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer explanation.deinit();
    try std.testing.expect(explanation.root.matched);
    try std.testing.expectEqual(@as(f32, 1), explanation.root.value);
    const before = try zs.query_parser.parse(arena, &old.schema, "p:18446744073709551614,0");
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(before));
    try w.addEncodedDocument(.{
        .fields = &.{ .{ .field_id = 0, .value = "[18446744073709551615,0]" }, .{ .field_id = 0, .value = "[18446744073709551615,0]" } },
        .vectors = &.{.{ .field_id = 1, .values = &.{ 0, 0 } }},
    });
    var nrt = try w.reader();
    defer nrt.deinit();
    try std.testing.expectEqual(@as(u64, 2), try nrt.count(arena, exact));
    try std.testing.expectEqual(@as(u64, 1), try old.count(arena, exact));
    try std.testing.expectError(error.StalePreparedQuery, nrt.countPrepared(arena, &prepared));
    try std.testing.expectError(error.StaleCursor, nrt.searchOwned(a, .{ .root = .match_all }, &.{}, 1, page.page.next, .{}));
    const third = try zs.query_parser.parse(arena, &old.schema, "p:9223372036854775808,1");
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(third));
    try w.optimize();
    try w.commit();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    try std.testing.expectEqual(@as(u64, 2), try merged.count(arena, exact));
    try std.testing.expectEqual(@as(usize, 2), try w.deleteQuery(exact));
    var clear = try w.reader();
    defer clear.deinit();
    try std.testing.expectEqual(@as(u64, 0), try clear.count(arena, exact));
    try std.testing.expectEqual(@as(u64, 2), try merged.count(arena, exact));
    try zs.integrity.checkIndex(a, io, path);
}

test "u64 point strict input corruption sixteen axes and allocator recovery" {
    const a = std.testing.allocator;
    const def: zs.schema.FieldDef = .{ .name = "p", .type = .u64_point, .dimensions = 2 };
    for ([_][]const u8{ "[-1,0]", "[-0,0]", "[18446744073709551616,0]", "[1.0,0]", "[1e0,0]", "[0]", "[0,0,0]", "[true,0]", "[\"0\",0]" }) |v| try std.testing.expectError(error.InvalidPoint, zs.typed_fields.encode(a, def, v));
    try std.testing.expectError(error.CorruptFile, zs.typed_fields.validate(def, &.{0}));
    const Allocation = struct {
        fn run(allocator: A) !void {
            const bytes = try zs.typed_fields.encode(allocator, def, "[18446744073709551615,9223372036854775808]");
            defer allocator.free(bytes);
            try std.testing.expectEqual(std.math.maxInt(u64), zs.typed_fields.unsignedCoordinate(bytes, 0));
        }
    };
    try allocation_test_mod.checkAllFailures(a, Allocation.run, .{});
    var tuple: [128]u8 = undefined;
    for (0..16) |axis| std.mem.writeInt(u64, tuple[axis * 8 ..][0..8], if (axis % 2 == 0) 0 else std.math.maxInt(u64), .big);
    const wide: zs.schema.FieldDef = .{ .name = "wide", .type = .u64_point, .dimensions = 16 };
    try zs.typed_fields.validate(wide, &tuple);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(a);
    var sink = zs.formats.ListSink{ .list = &output, .gpa = a };
    var writer = try zs.binary_values.Writer.init(sink.sink(), 1, 1);
    try writer.fieldIndexed(a, 0, &.{&.{&tuple}}, wide);
    try writer.finish();
    const tree = (try (try zs.binary_values.Reader.init(output.items)).field(0)).?.tree.?;
    var bits: [1]u8 = .{0};
    try tree.intersect(&tuple, &tuple, &bits);
    try std.testing.expectEqual(@as(u8, 1), bits[0]);
}
