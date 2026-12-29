const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const zs = @import("../root.zig");
const geo = @import("geo.zig");

// Test-only module dependencies.
const vector_index_mod = @import("../vector/index.zig");
const execution_mod = @import("../runtime/execution.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const A = std.mem.Allocator;
fn point(csv: []const u8) !geo.Point {
    var cells = std.mem.splitScalar(u8, csv, ',');
    return .{ .lat = try std.fmt.parseFloat(f64, cells.next().?), .lon = try std.fmt.parseFloat(f64, cells.next().?) };
}
fn ring(a: A, csv: []const u8) !geo.Ring {
    var rows = std.mem.tokenizeScalar(u8, csv, ';');
    var result: std.ArrayList(geo.Point) = .empty;
    while (rows.next()) |row| try result.append(a, try point(row));
    return result.toOwnedSlice(a);
}

test "geo point canonical encoding boxes dateline radius and polygon results" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "p", .type = .geo_point, .multi_valued = true });
    try std.testing.expectEqual(@as(u16, 2), schema.field(0).dimensions);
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
        var values = std.mem.tokenizeScalar(u8, cells.next().?, ';');
        var fields: std.ArrayList(zs.schema.DocField) = .empty;
        while (values.next()) |v| try fields.append(arena, .{ .field_id = 0, .value = try std.fmt.allocPrint(arena, "[{s}]", .{v}) });
        try writer.addEncodedDocument(.{ .fields = fields.items });
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    const fixture = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/fixtures/lucene_geo.tsv", arena, .limited(1 << 20));
    rows = std.mem.tokenizeScalar(u8, fixture, '\n');
    var checked: usize = 0;
    while (rows.next()) |row| {
        var cells = std.mem.splitScalar(u8, row, '\t');
        if (std.mem.eql(u8, cells.next().?, "E")) {
            const encoded = try geo.encode(try point(cells.next().?));
            var expected: [8]u8 = undefined;
            _ = try std.fmt.hexToBytes(&expected, cells.next().?);
            try std.testing.expectEqualSlices(u8, &expected, &encoded);
            const decoded = geo.decode(&encoded);
            try std.testing.expectEqual(try std.fmt.parseFloat(f64, cells.next().?), decoded.lat);
            try std.testing.expectEqual(try std.fmt.parseFloat(f64, cells.next().?), decoded.lon);
            continue;
        }
        const kind = cells.next().?;
        const query: zs.search.Query = if (std.mem.eql(u8, kind, "B")) .{ .root = .{ .geo_box = .{
            .field = 0,
            .min_lat = try std.fmt.parseFloat(f64, cells.next().?),
            .max_lat = try std.fmt.parseFloat(f64, cells.next().?),
            .min_lon = try std.fmt.parseFloat(f64, cells.next().?),
            .max_lon = try std.fmt.parseFloat(f64, cells.next().?),
        } } } else if (std.mem.eql(u8, kind, "D")) .{ .root = .{ .geo_distance = .{
            .field = 0,
            .lat = try std.fmt.parseFloat(f64, cells.next().?),
            .lon = try std.fmt.parseFloat(f64, cells.next().?),
            .radius = try std.fmt.parseFloat(f64, cells.next().?),
        } } } else blk: {
            var polygons: std.ArrayList(geo.Polygon) = .empty;
            if (std.mem.eql(u8, kind, "P")) {
                const shell = try ring(arena, cells.next().?);
                const hole = cells.next().?;
                try polygons.append(arena, .{ .shell = shell, .holes = if (hole.len != 0) &.{try ring(arena, hole)} else &.{} });
            } else {
                var parts = std.mem.tokenizeScalar(u8, cells.next().?, '|');
                while (parts.next()) |v| try polygons.append(arena, .{ .shell = try ring(arena, v) });
            }
            break :blk .{ .root = .{ .geo_polygons = .{ .field = 0, .polygons = polygons.items } } };
        };
        const hits = try reader.search(arena, query, 1100);
        try std.testing.expectEqualSlices(zs.search.Hit, hits, try reader.searchExhaustive(arena, query, 1100));
        if (query.root == .geo_distance) {
            // Scan every stored-grid point independently of the tree candidate
            // box. Native distance approximations are not the result contract.
            const distance = query.root.geo_distance;
            var documents = std.mem.tokenizeScalar(u8, docs, '\n');
            var hit_at: usize = 0;
            while (documents.next()) |document| {
                var columns = std.mem.splitScalar(u8, document, '\t');
                const doc_id = try std.fmt.parseInt(u32, columns.next().?, 10);
                var values = std.mem.tokenizeScalar(u8, columns.next().?, ';');
                var matched = false;
                while (values.next()) |v| {
                    const encoded = try geo.encode(try point(v));
                    const p = geo.decode(&encoded);
                    if (zs.geo_math.distance(distance.lat, distance.lon, p.lat, p.lon) <= distance.radius) matched = true;
                }
                if (!matched) continue;
                try std.testing.expect(hit_at < hits.len);
                try std.testing.expectEqual(doc_id, hits[hit_at].doc_id);
                hit_at += 1;
            }
            try std.testing.expectEqual(hits.len, hit_at);
        } else {
            // Encoding, box and polygon reference semantics remain useful.
            var ids = std.mem.tokenizeScalar(u8, cells.next().?, ',');
            for (hits) |hit| try std.testing.expectEqual(try std.fmt.parseInt(u32, ids.next() orelse return error.MissingNativeHit, 10), hit.doc_id);
            try std.testing.expect(ids.next() == null);
        }
        for (hits) |hit| {
            try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
            try std.testing.expectEqual(@as(f32, 1), hit.score);
        }
        try std.testing.expectEqual(@as(u64, hits.len), try reader.count(arena, query));
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 85), checked);
}

fn parseGeo(a: A, s: *const zs.schema.Schema, text: []const u8) !zs.search.Query {
    const quoted = try std.json.Stringify.valueAlloc(a, text, .{});
    return zs.query_parser.parse(a, s, try std.fmt.allocPrint(a, "p:{s}", .{quoted}));
}

test "geo point ownership update NRT merge queue deletion ANN hybrid and bounded failures" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try std.testing.expectError(error.InvalidDimensions, schema.addField(.{ .name = "bad", .type = .geo_point, .dimensions = 3 }));
    _ = try schema.addField(.{ .name = "p", .type = .geo_point, .multi_valued = true, .stored = true });
    _ = try schema.addField(.{ .name = "v", .type = .vector, .dimensions = 2, .metric = .l2 });
    _ = try schema.addField(.{ .name = "body", .type = .text, .stored = true, .offsets = true });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const points = [_][]const []const u8{ &.{"[0,179.9999]"}, &.{"[0,-179.9999]"}, &.{"[0,0]"}, &.{ "[2,0]", "[0,2]" }, &.{} };
    const vectors = [_][2]f32{ .{ 100, 0 }, .{ 101, 0 }, .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 } };
    for (points, vectors, 0..) |values, vector, doc| {
        var fields: std.ArrayList(zs.schema.DocField) = .empty;
        for (values) |value| try fields.append(arena, .{ .field_id = 0, .value = value });
        try fields.append(arena, .{ .field_id = 2, .value = "alpha beta" });
        try w.addEncodedDocument(.{ .fields = fields.items, .vectors = &.{.{ .field_id = 1, .values = &vector }} });
        if (doc == 0 or doc == 3) try w.flushSegment();
    }
    try w.commit();
    var old = try zs.IndexReader.open(a, io, path);
    var old_live = true;
    defer if (old_live) old.deinit();
    const box = try zs.query_parser.parse(arena, &old.schema, "p:[-1,179 TO 1,-179]");
    const exact = try parseGeo(arena, &old.schema, "0,179.9999");
    const distance = try parseGeo(arena, &old.schema, "distance:0,179.9999,100");
    try std.testing.expectEqual(@as(u64, 2), try old.count(arena, distance));
    for ([_]struct { text: []const u8, count: u64 }{
        .{ .text = "p:[* TO *]", .count = 4 },
        .{ .text = "p:[-1,-1 TO 1,1]", .count = 1 },
        .{ .text = "p:[90,0 TO 90,180]", .count = 0 },
    }) |case| try std.testing.expectEqual(case.count, try old.count(arena, try zs.query_parser.parse(arena, &old.schema, case.text)));
    const polygon_text = "polygon:{\"shell\":[[-1,179],[-1,180],[1,180],[1,179],[-1,179]]}";
    const parsed_polygon = try parseGeo(arena, &old.schema, polygon_text);
    try std.testing.expectEqual(@as(u64, 1), try old.count(arena, parsed_polygon));
    var shell = [_]geo.Point{ .{ .lat = -1, .lon = 179 }, .{ .lat = -1, .lon = 180 }, .{ .lat = 1, .lon = 180 }, .{ .lat = 1, .lon = 179 }, .{ .lat = -1, .lon = 179 } };
    const polygon: zs.search.Query = .{ .root = .{ .geo_polygons = .{ .field = 0, .polygons = &.{.{ .shell = &shell }} } } };
    var prepared = try old.prepare(a, polygon);
    defer prepared.deinit();
    @memset(&shell, .{ .lat = 0, .lon = 0 });
    try std.testing.expectEqual(@as(u64, 1), try old.countPrepared(arena, &prepared));
    var values = try old.typedValues(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer values.deinit();
    const decoded = geo.decode(values.items[0]);
    try std.testing.expectEqual(@as(f64, 0), decoded.lat);
    try std.testing.expect(decoded.lon < 180 and decoded.lon > 179.99);
    var page = try old.searchOwned(a, box, &.{}, 1, null, .{});
    defer page.deinit();
    try std.testing.expect(page.page.next != null);
    try std.testing.expectError(error.InvalidCursor, old.searchOwned(a, exact, &.{}, 1, page.page.next, .{}));
    const allocation_check = struct {
        fn run(allocator: A, r: *zs.IndexReader, q: zs.search.Query) !void {
            var p = try r.prepare(allocator, q);
            defer p.deinit();
            var hits = try r.searchOwnedPrepared(allocator, &p, &.{}, 2, null, .{});
            defer hits.deinit();
            try std.testing.expectEqual(@as(usize, 1), hits.page.hits.len);
        }
    };
    try allocation_test_mod.checkAllFailures(a, allocation_check.run, .{ &old, parsed_polygon });
    try std.testing.expectError(error.QueryTooComplex, old.searchOwned(a, distance, &.{}, 2, null, .{ .max_work = 2 }));
    try std.testing.expectError(error.QueryTooComplex, old.searchOwned(a, parsed_polygon, &.{}, 2, null, .{ .max_bytes = 64 }));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, old.searchOwned(a, box, &.{}, 2, null, .{ .cancelled = &cancelled }));
    var filtered = try old.prepare(a, box);
    defer filtered.deinit();
    const lexical = try zs.query_parser.parse(arena, &old.schema, "body:alpha");
    for ([_]vector_index_mod.Options{ .{ .mode = .exact }, .{ .mode = .ann, .visit_limit = 1 } }) |options| {
        const hits = try old.knnSearchPrepared(arena, 1, &.{ 0, 0 }, 1, &filtered, options);
        try std.testing.expectEqual(@as(usize, 1), hits.hits.len);
        try std.testing.expectEqual(@as(u32, 0), hits.hits[0].segment_ord);
        try std.testing.expectEqual(@as(u32, 0), hits.hits[0].doc_id);
        const hybrid = try old.hybridSearch(arena, lexical, 1, &.{ 0, 0 }, 1, box, .{ .lexical_candidates = 1, .vector_candidates = 1, .vector_search = options });
        try std.testing.expectEqual(@as(usize, 1), hybrid.hits.len);
        try std.testing.expectEqual(@as(u32, 0), hybrid.hits[0].segment_ord);
    }
    var explanation = try old.explain(a, distance, .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer explanation.deinit();
    try std.testing.expect(explanation.root.matched);
    try std.testing.expectEqual(@as(f32, 1), explanation.root.value);
    var highlight = try old.highlight(a, box, .{ .segment_ord = 0, .doc_id = 0 }, 2, .{});
    defer highlight.deinit();
    try std.testing.expect(highlight.matched);
    try std.testing.expectEqual(@as(usize, 0), highlight.ranges.len);
    const origin = try parseGeo(arena, &old.schema, "0,0");
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(origin));
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "[0,179.9999]" }}, .vectors = &.{.{ .field_id = 1, .values = &.{ 1, 0 } }} });
    var nrt = try w.reader();
    defer nrt.deinit();
    try std.testing.expectEqual(@as(u64, 3), try nrt.count(arena, box));
    try std.testing.expectEqual(@as(u64, 2), try old.count(arena, box));
    try std.testing.expectError(error.StalePreparedQuery, nrt.countPrepared(arena, &prepared));
    try std.testing.expectError(error.StaleCursor, nrt.searchOwned(a, box, &.{}, 1, page.page.next, .{}));
    try w.optimize();
    try w.commit();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    try std.testing.expectEqual(@as(u64, 3), try merged.count(arena, box));
    try std.testing.expectEqual(@as(usize, 2), try w.deleteQuery(parsed_polygon));
    try w.commit();
    var deleted = try w.reader();
    defer deleted.deinit();
    try std.testing.expectEqual(@as(u64, 1), try deleted.count(arena, box));
    for ([_]vector_index_mod.Options{ .{ .mode = .exact }, .{ .mode = .ann, .visit_limit = 1 } }) |options| {
        const hits = try deleted.knnSearch(arena, 1, &.{ 0, 0 }, 1, box, options);
        try std.testing.expectEqual(@as(usize, 1), hits.hits.len);
        try std.testing.expectEqual(@as(u32, 1), hits.hits[0].doc_id);
    }
    try std.testing.expectEqual(@as(u64, 3), try merged.count(arena, box));
    try w.optimize();
    try w.commit();
    try zs.integrity.checkIndex(a, io, path);
    old.deinit();
    old_live = false;
    try std.testing.expectEqual(decoded, geo.decode(values.items[0]));
    try std.testing.expectEqual(@as(usize, 1), page.page.hits.len);
    const manifest_path = try std.fmt.allocPrint(arena, "{s}/meta.json", .{path});
    const manifest = try std.Io.Dir.cwd().readFileAlloc(io, manifest_path, arena, .limited(1 << 20));
    const invalid_dimensions = try std.mem.replaceOwned(u8, arena, manifest, "\"dimensions\":2", "\"dimensions\":0");
    try std.testing.expect(!std.mem.eql(u8, manifest, invalid_dimensions));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest_path, .data = invalid_dimensions });
    // A parsed current manifest propagates schema validation errors unchanged.
    try std.testing.expectError(error.InvalidDimensions, zs.IndexReader.open(a, io, path));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest_path, .data = manifest });
}

test "geo point invalid domains parser polygon kernel cancellation and corrupt width" {
    const a = std.testing.allocator;
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "p", .type = .geo_point });
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Preserve the stored32 grid and closed endpoint encoding without depending
    // on a language runtime's out-of-range integer cast behavior.
    const maximum = geo.decode(&(try geo.encode(.{ .lat = 90, .lon = 180 })));
    const minimum = geo.decode(&(try geo.encode(.{ .lat = -90, .lon = -180 })));
    try std.testing.expect(maximum.lat < 90 and maximum.lon < 180);
    try std.testing.expectEqual(@as(f64, -90), minimum.lat);
    try std.testing.expectEqual(@as(f64, -180), minimum.lon);
    const boundary = geo.decode(&(try geo.encode(.{ .lat = 0, .lon = 1 })));
    const radius = zs.geo_math.distance(0, 0, boundary.lat, boundary.lon);
    const distance = geo.Distance{ .field = 0, .lat = 0, .lon = 0, .radius = radius };
    try std.testing.expect(geo.within(distance, boundary));
    try std.testing.expect(geo.within(.{ .field = 0, .lat = 0, .lon = 0, .radius = zs.geo_math.max_distance_meters }, .{ .lat = 0, .lon = 180 }));
    for ([_][]const u8{ "[90.0000001,0]", "[0,180.000001]", "[-91,0]", "[0,-181]", "[0]", "[0,0,0]", "[\"0\",0]", "null", "[1e999,0]" }) |text| try std.testing.expectError(error.InvalidGeo, geo.encodeText(arena, text));
    try std.testing.expectError(error.InvalidGeo, geo.encode(.{ .lat = std.math.nan(f64), .lon = 0 }));
    try std.testing.expectError(error.InvalidGeo, geo.encode(.{ .lat = 0, .lon = std.math.inf(f64) }));
    try std.testing.expectError(error.CorruptFile, zs.typed_fields.validate(schema.field(0), &.{ 0, 0 }));
    for ([_][]const u8{ "p:1,2,3", "p:1", "p:{0,0 TO 1,1}", "p:0,*" }) |text| try std.testing.expectError(error.InvalidQuery, zs.query_parser.parse(arena, &schema, text));
    try std.testing.expectError(error.InvalidGeo, parseGeo(arena, &schema, "distance:0,0,-1"));
    try std.testing.expectError(error.InvalidQuery, parseGeo(arena, &schema, "polygon:{}"));
    try std.testing.expectError(error.InvalidGeo, parseGeo(arena, &schema, "polygon:{\"shell\":[[0,0],[0,1],[1,0]]}"));
    const shell = [_]geo.Point{ .{ .lat = 0, .lon = 0 }, .{ .lat = 0, .lon = 8 }, .{ .lat = 8, .lon = 8 }, .{ .lat = 8, .lon = 0 }, .{ .lat = 0, .lon = 0 } };
    const hole = [_]geo.Point{ .{ .lat = 2, .lon = 2 }, .{ .lat = 2, .lon = 4 }, .{ .lat = 4, .lon = 4 }, .{ .lat = 4, .lon = 2 }, .{ .lat = 2, .lon = 2 } };
    const query = geo.Polygons{ .field = 0, .polygons = &.{.{ .shell = &shell, .holes = &.{&hole} }} };
    try geo.validate(query);
    for ([_]struct { p: geo.Point, inside: bool }{
        .{ .p = .{ .lat = 0, .lon = 0 }, .inside = true },
        .{ .p = .{ .lat = 0, .lon = 4 }, .inside = true },
        .{ .p = .{ .lat = 2, .lon = 3 }, .inside = false },
        .{ .p = .{ .lat = 3, .lon = 3 }, .inside = false },
        .{ .p = .{ .lat = 5, .lon = 5 }, .inside = true },
        .{ .p = .{ .lat = -1, .lon = 0 }, .inside = false },
    }) |case| try std.testing.expectEqual(case.inside, try geo.contains(query, case.p));
    {
        var scope = execution_mod.Scope{ .cancelled = null, .max_work = 1 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.QueryTooComplex, geo.contains(query, .{ .lat = 5, .lon = 5 }));
    }
    var flag = std.atomic.Value(bool).init(true);
    var cancelled = execution_mod.Scope{ .cancelled = &flag, .max_work = 100 };
    cancelled.enter();
    defer cancelled.leave();
    try std.testing.expectError(error.SearchCancelled, geo.validate(query));
}
