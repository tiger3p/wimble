const support = @import("support.zig");
const zs = support.zs;
const std = support.std;
const TestIndex = support.TestIndex;
const Query = support.Query;
const gpa = support.gpa;
const io = support.io;
const term = support.term;
const sameHits = support.sameHits;
const expectIds = support.expectIds;
const expectHitIds = support.expectHitIds;
const prefixState = support.prefixState;

test "finite double columns preserve range order zero missing vectors deletion and merge" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "id", .type = .string });
    _ = try schema.addField(.{ .name = "price", .type = .f64 });
    _ = try schema.addField(.{ .name = "embedding", .type = .vector, .dimensions = 2, .metric = .cosine });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    const numbers = [_][]const u8{ "-1e308", "-2.5", "-5e-324", "-0.0", "0", "5e-324", "1e-30", "1.25", "1e308" };
    const names = [_][]const u8{ "A", "B", "C", "D", "E", "F", "G", "H", "I" };
    for (numbers, names, 0..) |value, id, i| {
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "alpha" }, .{ .field_id = 1, .value = id }, .{ .field_id = 2, .value = value } }, .vectors = &.{.{ .field_id = 3, .values = &.{ 1, 0 } }} });
        if (i == 3) try w.commit();
    }
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "alpha" }, .{ .field_id = 1, .value = "Z" } }, .vectors = &.{.{ .field_id = 3, .values = &.{ 1, 0 } }} });
    for ([_][]const u8{ "nan", "inf", "-inf", "1e999", "bad" }) |bad| {
        try std.testing.expectError(error.InvalidNumber, w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 2, .value = bad }} }));
    }
    try std.testing.expectError(error.InvalidNumber, w.updateEncodedDocument("id", "A", .{ .fields = &.{.{ .field_id = 2, .value = "nan" }} }));
    try std.testing.expect(!w.failed);
    try w.commit();
    var r = try zs.IndexReader.open(gpa, io, path);
    defer r.deinit();
    try std.testing.expectEqual(zs.schema.FieldType.f64, r.schema.field(2).type);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inclusive = try zs.query_parser.parse(arena, &r.schema, "price:[-2.5 TO 1.25]");
    const exclusive = try zs.query_parser.parse(arena, &r.schema, "price:{-2.5 TO 1.25}");
    const zero = try zs.query_parser.parse(arena, &r.schema, "price:[-0.0 TO 0]");
    const below_zero = try zs.query_parser.parse(arena, &r.schema, "price:{* TO 0}");
    try expectHitIds(&r, arena, try r.searchExhaustive(arena, inclusive, 100), &.{ "B", "C", "D", "E", "F", "G", "H" });
    try expectHitIds(&r, arena, try r.searchExhaustive(arena, exclusive, 100), &.{ "C", "D", "E", "F", "G" });
    try expectHitIds(&r, arena, try r.searchExhaustive(arena, zero, 100), &.{ "D", "E" });
    try expectHitIds(&r, arena, try r.searchExhaustive(arena, below_zero, 100), &.{ "A", "B", "C" });
    const asc = try r.searchSorted(arena, .{ .root = .match_all }, .{ .field = 2 }, 100);
    const descending = try r.searchSorted(arena, .{ .root = .match_all }, .{ .field = 2, .desc = true }, 100);
    const asc_order = [_][]const u8{ "A", "B", "C", "D", "E", "F", "G", "H", "I", "Z" };
    const desc_order = [_][]const u8{ "I", "H", "G", "F", "D", "E", "C", "B", "A", "Z" };
    for ([_][]const zs.search.Hit{ asc, descending }, [_][]const []const u8{ &asc_order, &desc_order }) |hits, expected| {
        try std.testing.expectEqual(expected.len, hits.len);
        for (hits, expected) |hit, name| {
            try expectHitIds(&r, arena, &.{hit}, &.{name});
        }
    }
    const missing_first = try r.searchSorted(arena, .{ .root = .match_all }, .{ .field = 2, .missing_first = true }, 1);
    try expectHitIds(&r, arena, missing_first, &.{"Z"});
    const zero_hits = try r.searchExhaustive(arena, zero, 10);
    var zero_value: ?[]const u8 = null;
    for (try r.storedFieldsEncoded(arena, zero_hits[0])) |field| if (field.field_id == 2) {
        try std.testing.expect(zero_value == null);
        zero_value = field.value;
    };
    try std.testing.expectEqualStrings("-0.0", zero_value orelse return error.TestUnexpectedResult);
    try sameHits(try r.search(arena, inclusive, 100), try r.searchExhaustive(arena, inclusive, 100));
    try expectHitIds(&r, arena, try r.searchFiltered(arena, term("alpha"), 100, exclusive), &.{ "C", "D", "E", "F", "G" });
    try expectHitIds(&r, arena, try r.knn(arena, 3, &.{ 1, 0 }, 100, exclusive), &.{ "C", "D", "E", "F", "G" });
    try expectHitIds(&r, arena, try r.hybrid(arena, term("alpha"), 3, &.{ 1, 0 }, 100, exclusive, .{}), &.{ "C", "D", "E", "F", "G" });
    const delete = try zs.query_parser.parse(arena, &r.schema, "price:[* TO -2.5]");
    try std.testing.expectEqual(@as(usize, 2), try w.deleteQuery(delete));
    try w.optimize();
    var merged = try zs.IndexReader.open(gpa, io, path);
    defer merged.deinit();
    try expectIds(&merged, arena, &.{ "C", "D", "E", "F", "G", "H", "I", "Z" });
    try expectHitIds(&merged, arena, try merged.searchExhaustive(arena, zero, 100), &.{ "D", "E" });
    try zs.integrity.checkIndex(gpa, io, path);
}

test "stored fields exceed old fixed limits and retain typed vectors" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const fields = try alloc.alloc(zs.schema.DocField, 300);
    for (fields, 0..) |*field, i| {
        const id = try schema.addField(.{ .name = try std.fmt.allocPrint(alloc, "f{d}", .{i}), .type = .string, .indexed = false });
        field.* = .{ .field_id = id, .value = "원문 \"quote\" \\ slash\tline\n" };
    }
    const vector_id = try schema.addField(.{ .name = "embedding", .type = .vector, .dimensions = 2 });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = fields, .vectors = &.{.{ .field_id = vector_id, .values = &.{ 1, 0 } }} });
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    const hits = try reader.knn(alloc, vector_id, &.{ 1, 0 }, 1, null);
    const stored = try reader.storedFieldsEncoded(alloc, hits[0]);
    try std.testing.expectEqual(@as(usize, 301), stored.len);
    for (stored[0..300], fields) |actual, expected| {
        try std.testing.expectEqual(expected.field_id, actual.field_id);
        try std.testing.expectEqualStrings(expected.value, actual.value);
    }
    try std.testing.expectEqual(vector_id, stored[300].field_id);
    const vector = try zs.vectors.parseJson(alloc, stored[300].value, 2, .cosine);
    try std.testing.expectEqualSlices(f32, &.{ 1, 0 }, vector);
}

test "persistent vectors and hybrid prefilters retain eligible candidates before top K" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "tenant", .type = .string });
    _ = try schema.addField(.{ .name = "embedding", .type = .vector, .dimensions = 2, .metric = .cosine });
    _ = try schema.addField(.{ .name = "price", .type = .i64 });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    for (0..4) |i| {
        try w.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = if (i == 0) "alpha alpha alpha" else "alpha beta" },
            .{ .field_id = 1, .value = if (i == 0) "blocked" else "allowed" },
            .{ .field_id = 3, .value = if (i == 0) "-5" else "10" },
        }, .vectors = &.{.{ .field_id = 2, .values = if (i == 0) &.{ 1, 0 } else &.{ 0, 1 } }} });
        try w.commit();
    }
    try std.testing.expectError(error.InvalidVector, w.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 2, .values = &.{1} }} }));
    var r = try zs.IndexReader.open(gpa, io, path);
    defer r.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const filter = Query{ .root = .{ .term = .{ .field = 1, .term = "allowed" } } };
    const knn = try r.knn(arena, 2, &.{ 1, 0 }, 3, filter);
    try std.testing.expectEqual(@as(usize, 3), knn.len);
    for (knn) |hit| try std.testing.expect(hit.segment_ord > 0);
    const hybrid = try r.hybrid(arena, term("alpha"), 2, &.{ 1, 0 }, 2, filter, .{ .lexical_candidates = 2, .vector_candidates = 2 });
    try std.testing.expectEqual(@as(usize, 2), hybrid.len);
    for (hybrid) |hit| try std.testing.expect(hit.segment_ord > 0);
    const empty = Query{ .root = .{ .term = .{ .field = 1, .term = "absent" } } };
    try std.testing.expectEqual(@as(usize, 0), (try r.hybrid(arena, term("alpha"), 2, &.{ 1, 0 }, 2, empty, .{})).len);
    const sorted = try r.searchSorted(arena, .{ .root = .match_all }, .{ .field = 3 }, 4);
    try std.testing.expectEqual(@as(u32, 0), sorted[0].segment_ord);
    _ = try w.deleteTerm("tenant", "blocked");
    try w.optimize();
    var merged = try zs.IndexReader.open(gpa, io, path);
    defer merged.deinit();
    try std.testing.expectEqual(@as(usize, 3), (try merged.knn(arena, 2, &.{ 1, 0 }, 10, filter)).len);
    try std.testing.expectEqual(@as(u64, 3), try merged.count(arena, .{ .root = .match_all }));
    try std.testing.expectEqualStrings("whitespace", merged.schema.field(0).analyzer);
}

test "fuzzy prefix language prefilters lexical vector hybrid and retains snapshots through update merge" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "id", .type = .string });
    _ = try schema.addField(.{ .name = "tag", .type = .string });
    _ = try schema.addField(.{ .name = "embedding", .type = .vector, .dimensions = 2, .metric = .dot });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    const bodies = [_][]const u8{ "alpha", "alhpa", "alphabeta", "alhpabet", "alphaextra", "zeta" };
    for (bodies, 0..) |body, i| {
        const id = ([_][]const u8{ "A", "B", "C", "D", "E", "F" })[i];
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = body }, .{ .field_id = 1, .value = id }, .{ .field_id = 2, .value = if (i == 2 or i == 3 or i == 5) "Allowed" else "Denied" } }, .vectors = &.{.{ .field_id = 3, .values = &.{ if (i == 2) 1 else if (i == 3) 2 else 100, 0 } }} });
        if (i == 2) try writer.commit();
    }
    try writer.commit();
    var old = try zs.IndexReader.open(gpa, io, path);
    defer old.deinit();
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const prefix = Query{ .root = .{ .multi_term = .{ .field = 0, .kind = .fuzzy_prefix, .text = "alpha", .max_edits = 1 } } };
    try prefixState(&old, arena, prefix, &.{ "A", "B", "C", "D", "E" });
    const parsed = try zs.query_parser.parseWithOptions(arena, &schema, "body:alpha~1", .{ .fuzzy_starts_with = true });
    try sameHits(try old.search(arena, prefix, 100), try old.search(arena, parsed, 100));
    const allowed = Query{ .root = .{ .term = .{ .field = 2, .term = "Allowed" } } };
    const filter = Query{ .root = .{ .boolean = .{ .musts = &.{ prefix.root, allowed.root } } } };
    try expectHitIds(&old, arena, try old.searchFiltered(arena, prefix, 1, filter), &.{"C"});
    try expectHitIds(&old, arena, try old.knn(arena, 3, &.{ 1, 0 }, 1, filter), &.{"D"});
    try std.testing.expectError(error.InvalidQuery, old.hybrid(arena, prefix, 3, &.{ 1, 0 }, 2, filter, .{ .lexical_candidates = 1, .vector_candidates = 1 }));
    try expectHitIds(&old, arena, try old.hybrid(arena, prefix, 3, &.{ 1, 0 }, 1, filter, .{ .lexical_candidates = 1, .vector_candidates = 1 }), &.{"C"});
    try expectHitIds(&old, arena, try old.hybrid(arena, prefix, 3, &.{ 1, 0 }, 2, filter, .{ .lexical_candidates = 2, .vector_candidates = 2 }), &.{ "C", "D" });
    var capped = prefix;
    capped.root.multi_term.max_expansions = 1;
    try std.testing.expectError(error.TooManyTerms, old.search(arena, capped, 0));
    var invalid = prefix;
    invalid.root.multi_term.max_edits = 3;
    try std.testing.expectError(error.InvalidQuery, old.search(arena, invalid, 0));
    _ = try writer.deleteExactTerm("id", "A");
    var nrt = try writer.reader();
    defer nrt.deinit();
    try prefixState(&nrt, arena, prefix, &.{ "B", "C", "D", "E" });
    _ = try writer.updateEncodedDocument("id", "B", .{ .fields = &.{ .{ .field_id = 0, .value = "beta" }, .{ .field_id = 1, .value = "B" } } });
    try writer.commit();
    var newer = try zs.IndexReader.open(gpa, io, path);
    defer newer.deinit();
    try prefixState(&newer, arena, prefix, &.{ "C", "D", "E" });
    try writer.optimize();
    try std.testing.expect(try newer.refresh());
    try prefixState(&newer, arena, prefix, &.{ "C", "D", "E" });
    try prefixState(&old, arena, prefix, &.{ "A", "B", "C", "D", "E" });
    try prefixState(&nrt, arena, prefix, &.{ "B", "C", "D", "E" });
    try zs.integrity.checkIndex(gpa, io, path);
}

test "ANN bundle persists HNSW with prefilter fallback hybrid and snapshot lifetimes" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "embedding", .type = .vector, .dimensions = 8, .metric = .l2 });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    var random_state = std.Random.DefaultPrng.init(0x123456);
    const random = random_state.random();
    var first_query: [8]f32 = undefined;
    for (0..768) |i| {
        var vector: [8]f32 = undefined;
        for (&vector) |*value| value.* = random.float(f32) * 2 - 1;
        if (i == 1) first_query = vector;
        const body: []const u8 = if (i % 17 == 0) "keep common" else "drop common";
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = body }}, .vectors = if (i % 19 == 0) &.{} else &.{.{ .field_id = 1, .values = &vector }} });
        if (i == 383) try writer.commit();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    try zs.integrity.checkIndex(gpa, io, path);
    const exact = try reader.knn(arena, 1, &first_query, 10, null);
    const approximate = try reader.knnSearch(arena, 1, &first_query, 10, null, .{ .mode = .ann, .ef_search = 64 });
    try std.testing.expectEqual(@as(u32, 2), approximate.stats.ann_segments);
    try std.testing.expectEqual(@as(u32, 0), approximate.stats.fallback_segments);
    try std.testing.expectEqual(@as(usize, 10), approximate.hits.len);
    var overlap: usize = 0;
    for (approximate.hits) |hit| for (exact) |reference| {
        if (hit.segment_ord == reference.segment_ord and hit.doc_id == reference.doc_id) {
            overlap += 1;
            break;
        }
    };
    try std.testing.expect(overlap >= 9);
    const keep = term("keep");
    const filtered_exact = try reader.knn(arena, 1, &first_query, 10, keep);
    const filtered = try reader.knnSearch(arena, 1, &first_query, 10, keep, .{ .mode = .ann, .ef_search = 64 });
    try sameHits(filtered_exact, filtered.hits);
    try std.testing.expectEqual(@as(u32, 2), filtered.stats.ann_segments);
    try std.testing.expectEqual(@as(u32, 0), filtered.stats.fallback_segments);
    const planned = try reader.knnSearch(arena, 1, &first_query, 10, keep, .{});
    try sameHits(filtered_exact, planned.hits);
    try std.testing.expectEqual(@as(u32, 2), planned.stats.small_filter_segments);
    const limited = try reader.knnSearch(arena, 1, &first_query, 10, keep, .{ .mode = .ann, .visit_limit = 1 });
    try sameHits(filtered_exact, limited.hits);
    try std.testing.expectEqual(@as(u32, 2), limited.stats.visit_limit_segments);
    try std.testing.expectEqual(@as(u32, 2), limited.stats.fallback_segments);
    var prepared = try reader.prepare(gpa, keep);
    defer prepared.deinit();
    const reused = try reader.knnSearchPrepared(arena, 1, &first_query, 10, &prepared, .{ .mode = .ann });
    try sameHits(filtered_exact, reused.hits);
    const hybrid = try reader.hybridSearch(arena, term("common"), 1, &first_query, 10, keep, .{ .lexical_candidates = 30, .vector_candidates = 30, .vector_search = .{ .mode = .ann } });
    const hybrid_exact = try reader.hybrid(arena, term("common"), 1, &first_query, 10, keep, .{ .lexical_candidates = 30, .vector_candidates = 30 });
    try sameHits(hybrid_exact, hybrid.hits);
    try std.testing.expectEqual(@as(u32, 2), hybrid.vector_stats.ann_segments);
    _ = try writer.deleteExactTerm("body", "drop");
    try writer.commit();
    // Old snapshots still navigate and rank their own graph plus deletion generation.
    try sameHits(exact, try reader.knn(arena, 1, &first_query, 10, null));
    var deleted = try zs.IndexReader.open(gpa, io, path);
    defer deleted.deinit();
    const deleted_hits = try deleted.knnSearch(arena, 1, &first_query, 10, null, .{ .mode = .ann });
    try sameHits(filtered_exact, deleted_hits.hits);
    try writer.optimize();
    var merged = try zs.IndexReader.open(gpa, io, path);
    defer merged.deinit();
    const merged_exact = try merged.knn(arena, 1, &first_query, 10, null);
    const merged_ann = try merged.knnSearch(arena, 1, &first_query, 10, null, .{ .mode = .ann });
    try sameHits(merged_exact, merged_ann.hits);
    try std.testing.expectEqual(@as(u32, 1), merged_ann.stats.ann_segments);
    try sameHits(filtered_exact, (try deleted.knnSearch(arena, 1, &first_query, 10, null, .{ .mode = .ann })).hits);
    try zs.integrity.checkIndex(gpa, io, path);
    _ = try reader.refresh();
    try std.testing.expectError(error.StalePreparedQuery, reader.knnSearchPrepared(arena, 1, &first_query, 0, &prepared, .{}));
    try std.testing.expectError(error.InvalidQuery, reader.knnSearch(arena, 1, &first_query, 0, null, .{ .ef_search = 0 }));
    try std.testing.expectError(error.QueryTooComplex, reader.knnSearch(arena, 1, &first_query, 10, null, .{ .mode = .ann, .max_workspace_bytes = 1 }));
}

test "vector backend field selection persists mixed flat HNSW through filter merge and snapshots" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "flat", .type = .vector, .dimensions = 2, .metric = .l2, .vector_index = .{ .algorithm = .flat } });
    _ = try schema.addField(.{ .name = "graph", .type = .vector, .dimensions = 2, .metric = .l2, .vector_index = .{ .algorithm = .hnsw, .hnsw = .{ .m = 4, .ef_construction = 32, .seed = 17 } } });
    try std.testing.expectError(error.InvalidAnnOptions, schema.addField(.{ .name = "bad", .type = .vector, .dimensions = 2, .vector_index = .{ .hnsw = .{ .m = 1 } } }));
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..80) |i| {
        const value = [_]f32{ @floatFromInt(i), 1 };
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = if (i % 4 == 0) "keep" else "drop" }}, .vectors = &.{ .{ .field_id = 1, .values = &value }, .{ .field_id = 2, .values = &value } } });
        if (i == 39) try writer.commit();
    }
    try writer.commit();
    var pinned = try zs.IndexReader.open(gpa, io, path);
    defer pinned.deinit();
    try std.testing.expectEqual(zs.vector_config.Algorithm.flat, pinned.schema.field(1).vector_index.algorithm);
    try std.testing.expectEqual(@as(u8, 4), pinned.schema.field(2).vector_index.hnsw.m);
    try std.testing.expectEqual(@as(u64, 17), pinned.schema.field(2).vector_index.hnsw.seed);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const query = [_]f32{ 37, 1 };
    const expected = try pinned.knn(a, 1, &query, 7, term("keep"));
    const flat = try pinned.knnSearch(a, 1, &query, 7, term("keep"), .{ .mode = .ann });
    const graph = try pinned.knnSearch(a, 2, &query, 7, term("keep"), .{ .mode = .ann, .ef_search = 80 });
    try sameHits(expected, flat.hits);
    try sameHits(expected, graph.hits);
    try std.testing.expectEqual(@as(u32, 2), flat.stats.flat_segments);
    try std.testing.expectEqual(@as(u32, 0), flat.stats.fallback_segments);
    try std.testing.expectEqual(@as(u32, 2), graph.stats.ann_segments);
    const lexical = term("keep");
    try sameHits(try pinned.hybrid(a, lexical, 1, &query, 7, term("keep"), .{}), try pinned.hybrid(a, lexical, 2, &query, 7, term("keep"), .{ .vector_search = .{ .mode = .ann, .ef_search = 80 } }));
    _ = try writer.deleteExactTerm("body", "drop");
    try writer.commit();
    try writer.optimize();
    var merged = try zs.IndexReader.open(gpa, io, path);
    defer merged.deinit();
    const merged_flat = try merged.knnSearch(a, 1, &query, 7, null, .{ .mode = .ann });
    const merged_graph = try merged.knnSearch(a, 2, &query, 7, null, .{ .mode = .ann, .ef_search = 80 });
    try sameHits(merged_flat.hits, merged_graph.hits);
    try std.testing.expectEqual(@as(u32, 1), merged_flat.stats.flat_segments);
    try std.testing.expectEqual(@as(u32, 1), merged_graph.stats.ann_segments);
    try sameHits(expected, (try pinned.knnSearch(a, 2, &query, 7, term("keep"), .{ .mode = .ann, .ef_search = 80 })).hits);
    try zs.integrity.checkIndex(gpa, io, path);
}

test "vector backend flat-only omits graph and reopens writer with persisted configuration" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "v", .type = .vector, .dimensions = 2, .metric = .dot, .vector_index = .{ .algorithm = .flat } });
    {
        var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 0, .values = &.{ 1, 2 } }} });
        try writer.commit();
        try std.testing.expect(!writer.mn.segments.items[0].has_vector_graph);
    }
    {
        var writer = try zs.IndexWriter.open(gpa, io, path);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 0, .values = &.{ 3, 4 } }} });
        try writer.commit();
        try writer.optimize();
        try std.testing.expect(!writer.mn.segments.items[0].has_vector_graph);
        try std.testing.expectError(error.FileNotFound, writer.dir.mapSegmentFile(writer.mn.segments.items[0].idSlice(), zs.directory.ext_graph));
    }
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const result = try reader.knnSearch(arena.allocator(), 0, &.{ 1, 1 }, 2, null, .{ .mode = .ann });
    try std.testing.expectEqual(@as(usize, 2), result.hits.len);
    try std.testing.expectEqual(@as(f32, 7), result.hits[0].score);
    try std.testing.expectEqual(@as(u32, 1), result.stats.flat_segments);
    try std.testing.expectEqual(@as(u32, 0), result.stats.fallback_segments);
    try zs.integrity.checkIndex(gpa, io, path);
}

test "ZS-455 deferred vector graph omits .graph on small flush, falls back cleanly to exact, and builds graph on optimize" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "v", .type = .vector, .dimensions = 2, .metric = .dot, .vector_index = .{ .algorithm = .hnsw } });
    {
        var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
        defer writer.deinit();
        writer.defer_vector_graph_below_docs = 16;
        try writer.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 0, .values = &.{ 1, 2 } }} });
        try writer.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 0, .values = &.{ 3, 4 } }} });
        try writer.commit();
        try std.testing.expect(!writer.mn.segments.items[0].has_vector_graph);
    }
    {
        var reader = try zs.IndexReader.open(gpa, io, path);
        defer reader.deinit();
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const ann_res = try reader.knnSearch(arena.allocator(), 0, &.{ 1, 1 }, 2, null, .{ .mode = .ann });
        try std.testing.expectEqual(@as(usize, 2), ann_res.hits.len);
        try std.testing.expectEqual(@as(f32, 7), ann_res.hits[0].score);
        try std.testing.expectEqual(@as(u32, 1), ann_res.stats.missing_graph_segments);
        try std.testing.expectEqual(@as(u32, 1), ann_res.stats.fallback_segments);
        const exact_res = try reader.knnSearch(arena.allocator(), 0, &.{ 1, 1 }, 2, null, .{ .mode = .exact });
        try std.testing.expectEqual(@as(usize, 2), exact_res.hits.len);
        try std.testing.expectEqual(@as(f32, 7), exact_res.hits[0].score);
    }
    try zs.integrity.checkIndex(gpa, io, path);
    {
        var writer = try zs.IndexWriter.open(gpa, io, path);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 0, .values = &.{ 5, 6 } }} });
        try writer.commit();
        try writer.optimize();
        try std.testing.expect(writer.mn.segments.items[0].has_vector_graph);
    }
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const after = try reader.knnSearch(arena.allocator(), 0, &.{ 1, 1 }, 3, null, .{ .mode = .ann });
    try std.testing.expectEqual(@as(usize, 3), after.hits.len);
    try std.testing.expectEqual(@as(u32, 1), after.stats.ann_segments);
    try std.testing.expectEqual(@as(u32, 0), after.stats.missing_graph_segments);
}
