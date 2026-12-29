//! Independent row enumeration/formula checks through public vector/rank APIs.
const zs = @import("../../root.zig");
const test_index = @import("../../testing/index.zig");
const allocations = @import("../../testing/allocations.zig");
const execution = @import("../../runtime/execution.zig");
const std = @import("std");
const a = std.testing.allocator;
const Sparse = zs.vector_search.Sparse;
const query = Sparse{ .indices = &.{ 2, 9, 15, 99 }, .values = &.{ 1, -2, 0.5, 4 } };

fn create(path: []const u8) !zs.IndexWriter {
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "id", .type = .string });
    _ = try schema.addField(.{ .name = "s", .type = .vector, .vector_kind = .sparse, .metric = .dot, .sparse_modifier = .idf });
    _ = try schema.addField(.{ .name = "plain", .type = .vector, .vector_kind = .sparse, .metric = .dot });
    var writer = try zs.IndexWriter.create(a, std.testing.io, path, &schema);
    errdefer writer.deinit();
    const rows = [_]?Sparse{
        .{ .indices = &.{ 2, 9 }, .values = &.{ 1, 2 } },
        .{ .indices = &.{2}, .values = &.{3} },
        .{ .indices = &.{9}, .values = &.{-2} },
        .{ .indices = &.{}, .values = &.{} },
        null,
        .{ .indices = &.{ 9, 15 }, .values = &.{ 0, 4 } },
        .{ .indices = &.{ 2, 15 }, .values = &.{ -1, 5 } },
    };
    for (rows, 0..) |row, id| {
        var bytes: [20]u8 = undefined;
        const fields = [_]zs.schema.DocField{.{ .field_id = 0, .value = try std.fmt.bufPrint(&bytes, "{d}", .{id}) }};
        const vectors = if (row) |s| &[_]zs.schema.SparseVectorField{
            .{ .field_id = 1, .indices = s.indices, .values = s.values },
            .{ .field_id = 2, .indices = s.indices, .values = s.values },
        } else &.{};
        try writer.addEncodedDocument(.{ .fields = &fields, .sparse_vectors = vectors });
        if (id == 2) try writer.flushSegment();
    }
    try writer.commit();
    return writer;
}

fn term(id: []const u8) zs.search.Query {
    return .{ .root = .{ .term = .{ .field = 0, .term = id } } };
}

// Deliberately use materialized public values and nested dimension comparisons,
// not posting metadata, live counts, transform(), or the production collector.
fn oracle(reader: *zs.IndexReader, arena: std.mem.Allocator, input: Sparse, field: u16) ![]zs.search.Hit {
    return oracleInCorpus(reader, arena, input, field, null);
}

fn oracleInCorpus(reader: *zs.IndexReader, arena: std.mem.Allocator, input: Sparse, field: u16, ids: ?[]const []const u8) ![]zs.search.Hit {
    const Entry = struct { hit: zs.search.Hit, value: Sparse };
    var entries: std.ArrayList(Entry) = .empty;
    const df = try arena.alloc(u64, input.indices.len);
    @memset(df, 0);
    var documents: u64 = 0;
    for (reader.segments, 0..) |seg, ord| for (0..seg.meta.num_docs) |doc| {
        const hit = zs.search.Hit{ .segment_ord = @intCast(ord), .doc_id = @intCast(doc), .score = 0 };
        var owned = try reader.vectorValuesOwned(a, .{ .segment_ord = hit.segment_ord, .doc_id = hit.doc_id }, field);
        defer owned.deinit();
        if (owned.value) |value| {
            const copied = Sparse{ .indices = try arena.dupe(u32, value.sparse.indices), .values = try arena.dupe(f32, value.sparse.values) };
            try entries.append(arena, .{ .hit = hit, .value = copied });
            if (ids) |selected| {
                const names = try reader.storedFieldsEncoded(arena, hit);
                var included = false;
                for (selected) |id| for (names) |name| {
                    if (name.field_id == 0 and std.mem.eql(u8, id, name.value)) included = true;
                };
                if (!included) continue;
            }
            documents += 1;
            for (input.indices, df) |dimension, *frequency| for (copied.indices) |candidate| {
                if (dimension == candidate) frequency.* += 1;
            };
        }
    };
    const hits = try arena.alloc(zs.search.Hit, entries.items.len);
    for (entries.items, hits) |entry, *hit| {
        var score: f64 = 0;
        for (input.indices, input.values, df) |dimension, weight, frequency| {
            const n: f64 = @floatFromInt(documents);
            const d: f64 = @floatFromInt(frequency);
            const idf = if (field == 1) @log((n + 1) / (d + 0.5)) else 1;
            for (entry.value.indices, entry.value.values) |candidate, value| if (dimension == candidate) {
                score += @as(f64, weight) * idf * value;
            };
        }
        hit.* = entry.hit;
        hit.score = @floatCast(score);
    }
    std.mem.sort(zs.search.Hit, hits, {}, struct {
        fn less(_: void, lhs: zs.search.Hit, rhs: zs.search.Hit) bool {
            if (lhs.score != rhs.score) return lhs.score > rhs.score;
            if (lhs.segment_ord != rhs.segment_ord) return lhs.segment_ord < rhs.segment_ord;
            return lhs.doc_id < rhs.doc_id;
        }
    }.less);
    return hits;
}

fn expectHits(expected: []const zs.search.Hit, actual: []const zs.search.Hit) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        try std.testing.expectEqual(want.segment_ord, got.segment_ord);
        try std.testing.expectEqual(want.doc_id, got.doc_id);
        try std.testing.expectApproxEqAbs(want.score, got.score, 0.00001);
    }
}

fn verify(reader: *zs.IndexReader) !void {
    var storage = std.heap.ArenaAllocator.init(a);
    defer storage.deinit();
    const arena = storage.allocator();
    const inputs = [_]Sparse{ query, .{ .indices = &.{99}, .values = &.{1} }, .{ .indices = &.{9}, .values = &.{0} }, .{ .indices = &.{}, .values = &.{} } };
    for (inputs) |input| for ([_]u16{ 1, 2 }) |field| {
        const expected = try oracle(reader, arena, input, field);
        for ([_]usize{ 0, 1, 3, 20 }) |k| {
            const result = try reader.vectorSearch(arena, field, .{ .sparse = input }, k, null, .{});
            try expectHits(expected[0..@min(k, expected.len)], result.hits);
        }
    };
}

test "sparse IDF persisted field contract and independent global scores" {
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var writer = try create(fixture.path());
    defer writer.deinit();
    var reader = try zs.IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    try std.testing.expectEqual(zs.vector_config.SparseModifier.idf, reader.schema.field(1).sparse_modifier);
    try std.testing.expectEqual(zs.vector_config.SparseModifier.none, reader.schema.field(2).sparse_modifier);
    try std.testing.expectEqual(@as(u32, 3), try reader.segments[0].liveVectorCount(1));
    try std.testing.expectEqual(@as(u32, 3), try reader.segments[1].liveVectorCount(1));
    try verify(&reader);
    try zs.integrity.checkIndex(a, std.testing.io, fixture.path());
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try std.testing.expectError(error.InvalidSparseModifier, schema.addField(.{ .name = "bad", .type = .text, .sparse_modifier = .idf }));
    try std.testing.expectError(error.InvalidSparseModifier, schema.addField(.{ .name = "bad", .type = .vector, .dimensions = 2, .sparse_modifier = .idf }));
}

test "sparse IDF result filter does not change corpus and rank pages use weighted source" {
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var writer = try create(fixture.path());
    defer writer.deinit();
    var reader = try writer.reader();
    defer reader.deinit();
    var storage = std.heap.ArenaAllocator.init(a);
    defer storage.deinit();
    const arena = storage.allocator();
    const expected = try oracle(&reader, arena, query, 1);
    const filter = term("2");
    var prepared = try reader.prepare(a, filter);
    defer prepared.deinit();
    const raw = try reader.vectorSearch(arena, 1, .{ .sparse = query }, 2, filter, .{});
    const compiled = try reader.vectorSearchPrepared(arena, 1, .{ .sparse = query }, 2, &prepared, .{});
    try std.testing.expectEqual(@as(usize, 1), raw.hits.len);
    try expectHits(raw.hits, compiled.hits);
    try std.testing.expectApproxEqAbs(expected[0].score, raw.hits[0].score, 0.00001);
    try std.testing.expectEqual(@as(u32, 2), raw.hits[0].doc_id);
    try std.testing.expectEqualSlices(f32, &.{ 1, -2, 0.5, 4 }, query.values);
}

test "sparse IDF composite query weights every reference with raw and prepared corpus" {
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var writer = try create(fixture.path());
    defer writer.deinit();
    var reader = try writer.reader();
    defer reader.deinit();
    var storage = std.heap.ArenaAllocator.init(a);
    defer storage.deinit();
    const arena = storage.allocator();
    const positive_sparse = Sparse{ .indices = &.{2}, .values = &.{1} };
    const negative_sparse = Sparse{ .indices = &.{9}, .values = &.{1} };
    const positives = [_]zs.vector_search.Input{.{ .sparse = positive_sparse }};
    const negatives = [_]zs.vector_search.Input{.{ .sparse = negative_sparse }};
    const scoring: zs.vector_search.ScoringQuery = .{ .recommend_sum_scores = .{ .positives = &positives, .negatives = &negatives } };

    const Oracle = struct {
        fn combine(allocator: std.mem.Allocator, positive: []const zs.search.Hit, negative: []const zs.search.Hit) ![]zs.search.Hit {
            const result = try allocator.alloc(zs.search.Hit, positive.len);
            for (positive, result) |hit, *combined| {
                var negative_score: ?f32 = null;
                for (negative) |candidate| if (candidate.segment_ord == hit.segment_ord and candidate.doc_id == hit.doc_id) {
                    negative_score = candidate.score;
                    break;
                };
                combined.* = hit;
                combined.score -= negative_score orelse return error.TestExpectedEqual;
            }
            std.mem.sort(zs.search.Hit, result, {}, struct {
                fn less(_: void, left: zs.search.Hit, right: zs.search.Hit) bool {
                    if (left.score != right.score) return left.score > right.score;
                    if (left.segment_ord != right.segment_ord) return left.segment_ord < right.segment_ord;
                    return left.doc_id < right.doc_id;
                }
            }.less);
            return result;
        }
    };

    const expected = try Oracle.combine(arena, try oracle(&reader, arena, positive_sparse, 1), try oracle(&reader, arena, negative_sparse, 1));
    const global = try reader.vectorQuery(arena, 1, scoring, 20, null, .{});
    try expectHits(expected, global.hits);

    const corpus_nodes = [_]zs.search.Node{ .{ .term = .{ .field = 0, .term = "0" } }, .{ .term = .{ .field = 0, .term = "1" } }, .{ .term = .{ .field = 0, .term = "3" } } };
    const corpus: zs.search.Query = .{ .root = .{ .boolean = .{ .shoulds = &corpus_nodes } } };
    const ids = [_][]const u8{ "0", "1", "3" };
    const scoped_expected = try Oracle.combine(arena, try oracleInCorpus(&reader, arena, positive_sparse, 1, &ids), try oracleInCorpus(&reader, arena, negative_sparse, 1, &ids));
    const scoped = try reader.vectorQueryWithFilters(arena, 1, scoring, 20, .{ .idf_corpus = corpus }, .{});
    try expectHits(scoped_expected, scoped.hits);
    var prepared_corpus = try reader.prepare(a, corpus);
    defer prepared_corpus.deinit();
    const prepared = try reader.vectorQueryPreparedWithScratch(arena, a, 1, scoring, 20, .{ .idf_corpus = &prepared_corpus }, .{});
    try expectHits(scoped.hits, prepared.hits);

    const Run = struct {
        fn run(backing: std.mem.Allocator, r: *zs.IndexReader, query_value: zs.vector_search.ScoringQuery) !void {
            var output = std.heap.ArenaAllocator.init(backing);
            defer output.deinit();
            const result = try r.vectorQueryPreparedWithScratch(output.allocator(), backing, 1, query_value, 3, .{}, .{});
            try std.testing.expectEqual(@as(usize, 3), result.hits.len);
        }
    };
    try allocations.checkAllFailures(a, Run.run, .{ &reader, scoring });
    try std.testing.expectError(error.QueryTooComplex, reader.vectorQueryPreparedWithScratch(arena, a, 1, scoring, 3, .{}, .{ .max_workspace_bytes = 1 }));
}

test "sparse IDF deletion rollback reopen merge preserve pinned corpus" {
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var writer = try create(fixture.path());
    defer writer.deinit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    _ = try writer.deleteQuery(term("5"));
    var current = try writer.reader();
    defer current.deinit();
    try verify(&current);
    try verify(&pinned);
    var stale = try pinned.prepare(a, term("0"));
    defer stale.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectError(error.StalePreparedQuery, current.vectorSearchPrepared(arena.allocator(), 1, .{ .sparse = query }, 2, &stale, .{}));
    try writer.rollback();
    var reverted = try writer.reader();
    defer reverted.deinit();
    try verify(&reverted);
    try verify(&current);
    _ = try writer.deleteQuery(term("2"));
    try writer.commit();
    var reopened = try zs.IndexReader.open(a, std.testing.io, fixture.path());
    defer reopened.deinit();
    try verify(&reopened);
    try writer.optimize();
    try writer.commit();
    var merged = try zs.IndexReader.open(a, std.testing.io, fixture.path());
    defer merged.deinit();
    try verify(&merged);
    try verify(&pinned);
    try zs.integrity.checkIndex(a, std.testing.io, fixture.path());
}

test "sparse IDF failures cancellation workspace overflow and exact work boundary" {
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var writer = try create(fixture.path());
    defer writer.deinit();
    var reader = try writer.reader();
    defer reader.deinit();
    const Run = struct {
        fn run(backing: std.mem.Allocator, r: *zs.IndexReader, options: zs.vector_search.Options) !void {
            var arena = std.heap.ArenaAllocator.init(backing);
            defer arena.deinit();
            const result = try r.vectorSearchPreparedWithScratch(arena.allocator(), backing, 1, .{ .sparse = query }, 3, null, options);
            try std.testing.expectEqual(@as(usize, 3), result.hits.len);
        }
    };
    try allocations.checkAllFailures(a, Run.run, .{ &reader, zs.vector_search.Options{} });
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, Run.run(a, &reader, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.QueryTooComplex, Run.run(a, &reader, .{ .max_workspace_bytes = 1 }));
    try std.testing.expectError(error.QueryTooComplex, Run.run(a, &reader, .{ .max_distance_evaluations = 0 }));
    var scope = execution.Scope{ .max_work = std.math.maxInt(usize), .cancelled = null };
    scope.enter();
    defer scope.leave();
    try Run.run(a, &reader, .{});
    const work = scope.work.load(.monotonic);
    scope.work.store(0, .monotonic);
    try Run.run(a, &reader, .{ .max_work = work });
    try std.testing.expectEqual(work, scope.work.load(.monotonic));
    scope.work.store(0, .monotonic);
    try std.testing.expectError(error.QueryTooComplex, Run.run(a, &reader, .{ .max_work = work - 1 }));
    scope.work.store(0, .monotonic);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidVector, reader.vectorSearch(arena.allocator(), 1, .{ .sparse = .{ .indices = &.{99}, .values = &.{std.math.floatMax(f32)} } }, 3, null, .{}));
}

test "sparse IDF corpus stays separate from results and owns prepared rank snapshot" {
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var writer = try create(fixture.path());
    defer writer.deinit();
    var reader = try writer.reader();
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var nodes = [_]zs.search.Node{ term("0").root, term("3").root, term("5").root };
    const corpus = zs.search.Query{ .root = .{ .boolean = .{ .shoulds = &nodes, .minimum_should_match = 1 } } };
    const expected = try oracleInCorpus(&reader, alloc, query, 1, &.{ "0", "3", "5" });
    const raw = try reader.vectorSearchWithFilters(alloc, 1, .{ .sparse = query }, 20, .{ .idf_corpus = corpus }, .{});
    try expectHits(expected, raw.hits);
    var prepared = try reader.prepare(a, corpus);
    defer prepared.deinit();
    const outside = term("2");
    var result_filter = try reader.prepare(a, outside);
    defer result_filter.deinit();
    const selected = try reader.vectorSearchPreparedFiltersWithScratch(alloc, a, 1, .{ .sparse = query }, 20, .{ .result = &result_filter, .idf_corpus = &prepared }, .{});
    try std.testing.expectEqual(@as(usize, 1), selected.hits.len);
    for (expected) |hit| if (hit.segment_ord == selected.hits[0].segment_ord and hit.doc_id == selected.hits[0].doc_id) {
        try expectHits(&.{hit}, selected.hits);
    };
    const empty = try reader.vectorSearchWithFilters(alloc, 1, .{ .sparse = query }, 20, .{ .idf_corpus = .{ .root = .match_none } }, .{});
    try expectHits(try oracleInCorpus(&reader, alloc, query, 1, &.{}), empty.hits);
    try std.testing.expectError(error.InvalidQuery, reader.vectorSearchWithFilters(alloc, 2, .{ .sparse = query }, 20, .{ .idf_corpus = corpus }, .{}));
    const unmutated = try reader.vectorSearchPreparedFiltersWithScratch(alloc, a, 1, .{ .sparse = query }, 20, .{ .idf_corpus = &prepared }, .{});
    try expectHits(expected, unmutated.hits);
    _ = try writer.deleteQuery(term("0"));
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "0" }}, .sparse_vectors = &.{.{ .field_id = 1, .indices = &.{9}, .values = &.{3} }} });
    var updated = try writer.reader();
    defer updated.deinit();
    try std.testing.expectError(error.StalePreparedQuery, updated.vectorSearchPreparedFiltersWithScratch(alloc, a, 1, .{ .sparse = query }, 20, .{ .idf_corpus = &prepared }, .{}));
    const changed = try updated.vectorSearchWithFilters(alloc, 1, .{ .sparse = query }, 20, .{ .idf_corpus = corpus }, .{});
    try expectHits(try oracleInCorpus(&updated, alloc, query, 1, &.{ "0", "3", "5" }), changed.hits);
    const pinned = try reader.vectorSearchPreparedFiltersWithScratch(alloc, a, 1, .{ .sparse = query }, 20, .{ .idf_corpus = &prepared }, .{});
    try expectHits(expected, pinned.hits);
    const Failure = struct {
        fn run(backing: std.mem.Allocator, r: *zs.IndexReader, p: *zs.PreparedQuery, options: zs.vector_search.Options) !void {
            var storage = std.heap.ArenaAllocator.init(backing);
            defer storage.deinit();
            const result = try r.vectorSearchPreparedFiltersWithScratch(storage.allocator(), backing, 1, .{ .sparse = query }, 3, .{ .idf_corpus = p }, options);
            try std.testing.expectEqual(@as(usize, 3), result.hits.len);
        }
    };
    try allocations.checkAllFailures(a, Failure.run, .{ &reader, &prepared, zs.vector_search.Options{} });
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, Failure.run(a, &reader, &prepared, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.QueryTooComplex, Failure.run(a, &reader, &prepared, .{ .max_workspace_bytes = 1 }));
    var scope = execution.Scope{ .max_work = std.math.maxInt(usize), .cancelled = null };
    scope.enter();
    defer scope.leave();
    try Failure.run(a, &reader, &prepared, .{});
    const work = scope.work.load(.monotonic);
    scope.work.store(0, .monotonic);
    try Failure.run(a, &reader, &prepared, .{ .max_work = work });
    scope.work.store(0, .monotonic);
    try std.testing.expectError(error.QueryTooComplex, Failure.run(a, &reader, &prepared, .{ .max_work = work - 1 }));
}
