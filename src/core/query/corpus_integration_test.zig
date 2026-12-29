//! Public-API integration of native summaries, live lexical corpus and sparse weights.
const std = @import("std");
const zs = @import("../root.zig");
const corpus_mod = @import("corpus.zig");
const vector = @import("../vector/search.zig");
const A = std.mem.Allocator;
const a = std.testing.allocator;
const Document = zs.schema.Document;

fn document(arena: A, entity_key: []const u8, body: []const u8, value: u64, changed_vector: bool) !Document {
    const fields = try arena.alloc(zs.schema.DocField, 3);
    fields[0] = .{ .field_id = 0, .value = entity_key };
    fields[1] = .{ .field_id = 1, .value = body };
    fields[2] = .{ .field_id = 2, .value = try std.fmt.allocPrint(arena, "{d}", .{value}) };
    return .{ .fields = fields, .sparse_vectors = if (changed_vector) &.{.{ .field_id = 3, .indices = &.{ 1, 2 }, .values = &.{ 2, 1 } }} else &.{.{ .field_id = 3, .indices = &.{ 0, 1 }, .values = &.{ 1, 1 } }} };
}

// Test-only summation of one bounded native summary at a time. The independently
// built live-only index supplies the search oracle, not this accumulator.
fn liveCorpus(native: *zs.NativeSchema, documents: []const Document, rewrite: zs.multiterm.Query) !*zs.PreparedCorpus {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const Counters = struct { df: u64, ttf: u64 };
    const maps = try arena.alloc(std.StringHashMapUnmanaged(Counters), native.borrow().numFields());
    @memset(maps, .empty);
    const fields = try arena.alloc(corpus_mod.Field, maps.len);
    @memset(fields, .{ .documents = 0, .tokens = 0, .sum_doc_freq = 0 });
    for (documents) |doc| {
        var summary = try zs.DocumentStats.analyzeEncoded(a, native, doc);
        defer summary.deinit();
        for (summary.fields(), maps, fields) |field, *map, *counter| {
            counter.documents += @intFromBool(field.tokens != 0);
            counter.tokens += field.tokens;
            counter.sum_doc_freq += field.terms.len;
            for (field.terms) |term| {
                const entry = try map.getOrPut(arena, term.text);
                if (!entry.found_existing) {
                    entry.key_ptr.* = try arena.dupe(u8, term.text);
                    entry.value_ptr.* = .{ .df = 0, .ttf = 0 };
                }
                entry.value_ptr.df += 1;
                entry.value_ptr.ttf += term.frequency;
            }
        }
    }
    var terms: std.ArrayList(corpus_mod.Term) = .empty;
    for (maps, 0..) |*map, fid| {
        var it = map.iterator();
        while (it.next()) |entry| try terms.append(arena, .{ .field = @intCast(fid), .text = entry.key_ptr.*, .df = entry.value_ptr.df, .ttf = entry.value_ptr.ttf });
    }
    std.mem.sort(corpus_mod.Term, terms.items, {}, struct {
        fn less(_: void, lhs: corpus_mod.Term, rhs: corpus_mod.Term) bool {
            return lhs.field < rhs.field or (lhs.field == rhs.field and std.mem.order(u8, lhs.text, rhs.text) == .lt);
        }
    }.less);
    return zs.PreparedCorpus.create(a, native, .{ .binding = @splat(9), .live_documents = documents.len, .fields = fields, .terms = terms.items, .rewrites = &.{.{ .key = zs.corpusRewriteKey(rewrite), .terms = &.{ "alpha", "beta", "gamma" } }} });
}
fn key(reader: *const zs.IndexReader, arena: A, hit: zs.search.Hit) ![]const u8 {
    for (try reader.storedFieldsEncoded(arena, hit)) |field| if (field.field_id == 0) return field.value;
    return error.MissingTestKey;
}
fn sameScores(arena: A, oracle: *const zs.IndexReader, expected: []const zs.search.Hit, reader: *const zs.IndexReader, actual: []const zs.search.Hit) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    var by_key: std.StringHashMapUnmanaged(f32) = .empty;
    for (expected) |hit| try by_key.put(arena, try key(oracle, arena, hit), hit.score);
    for (actual) |hit| {
        const entry = by_key.fetchRemove(try key(reader, arena, hit)) orelse return error.UnexpectedTestKey;
        try std.testing.expectEqual(entry.value, hit.score);
    }
    try std.testing.expectEqual(@as(usize, 0), by_key.count());
}

// A few posting blocks suffice to exercise optimized/exhaustive collection;
// this is a correctness fixture, not a throughput or distributed test.
test "live corpus integration survives deletion replacement RAM values and native merge" {
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const arena = memory.allocator();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "id", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "value", .type = .u64, .filter_index = true });
    _ = try schema.addField(.{ .name = "sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot, .sparse_modifier = .idf });
    var fixture = try @import("../testing/index.zig").Index.init();
    defer fixture.deinit();
    var oracle_fixture = try @import("../testing/index.zig").Index.init();
    defer oracle_fixture.deinit();
    var writer = try zs.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    const initial = try arena.alloc(Document, 264);
    initial[0] = try document(arena, "a", "alpha beta", 1, false);
    initial[1] = try document(arena, "b", "alpha alpha", 2, false);
    initial[2] = try document(arena, "c", "beta gamma", 3, false);
    initial[3] = try document(arena, "d", "alpha beta", 4, false);
    for (initial[4..], 0..) |*doc, i| doc.* = try document(arena, try std.fmt.allocPrint(arena, "p{d:0>3}", .{i}), if (i % 2 == 0) "alpha beta" else "gamma gamma gamma gamma", 5, false);
    for (initial, 0..) |doc, i| {
        try writer.addEncodedDocument(doc);
        // Keep 130 postings per padding term together, crossing the 128-row block.
        if (i == 3) try writer.flushSegment();
    }
    try writer.commit();
    var original = try zs.IndexReader.open(a, std.testing.io, fixture.path());
    defer original.deinit();
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteExactTerm("id", "b"));
    const replacement = try document(arena, "c", "alpha gamma gamma", 3, true);
    try std.testing.expectEqual(@as(usize, 1), try writer.updateEncodedDocument("id", "c", replacement));
    try writer.commit();
    var reader = try zs.IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    const live = try arena.alloc(Document, 263);
    live[0] = initial[0];
    live[1] = replacement;
    @memcpy(live[2..], initial[3..]);
    var oracle_writer = try zs.IndexWriter.create(a, std.testing.io, oracle_fixture.path(), &schema);
    defer oracle_writer.deinit();
    for (live) |doc| try oracle_writer.addEncodedDocument(doc);
    try oracle_writer.commit();
    var oracle = try zs.IndexReader.open(a, std.testing.io, oracle_fixture.path());
    defer oracle.deinit();
    const native = try zs.NativeSchema.copy(a, &schema);
    defer native.release();
    const rewrite = zs.multiterm.Query{ .field = 1, .kind = .wildcard, .text = "*", .max_expansions = 3, .rewrite = .top_terms_blended };
    const corpus = try liveCorpus(native, live, rewrite);
    defer corpus.destroy();
    try std.testing.expectEqual(@as(u64, 787), corpus.fieldStats()[1].tokens);
    try std.testing.expectEqual(@as(u64, 133), corpus.term(1, "alpha").?.df);
    try std.testing.expectEqual(@as(u64, 522), corpus.term(1, "gamma").?.ttf);
    const vector_query = vector.ScoringQuery{ .nearest = .{ .sparse = .{ .indices = &.{ 0, 1, 2 }, .values = &.{ 1, 1, 1 } } } };
    const weights = try zs.PreparedSparseQuery.create(a, native, 3, vector_query, .{ .binding = @splat(9), .documents = 263, .dimensions = &.{ .{ .dimension = 0, .documents = 262 }, .{ .dimension = 1, .documents = 263 }, .{ .dimension = 2, .documents = 1 } } }, .{});
    defer weights.destroy();
    const queries = [_]zs.search.Query{
        .{ .root = .{ .term = .{ .field = 1, .term = "alpha" } } },
        .{ .root = .{ .boolean = .{ .shoulds = &.{ .{ .term = .{ .field = 1, .term = "alpha" } }, .{ .term = .{ .field = 1, .term = "beta" } }, .{ .term = .{ .field = 1, .term = "gamma" } } } } } },
        .{ .root = .{ .phrase = .{ .field = 1, .terms = &.{ "alpha", "beta" } } } },
        .{ .root = .{ .multi_term = rewrite } },
    };
    // Capture the pre-merge prepared query, including physical posting evidence.
    var before = try reader.prepareWithCorpus(a, queries[1], corpus);
    defer before.deinit();
    const old_fingerprint = before.fingerprint();
    const vector_expected = try oracle.vectorQuery(arena, 3, vector_query, 263, null, .{ .mode = .exact });
    const sorts = [_]zs.search.SortSpec{ .{ .kind = .score, .desc = true }, .{ .kind = .string, .field = 0 } };
    var phase: usize = 0;
    while (phase < 2) : (phase += 1) {
        var current = if (phase == 0) try zs.IndexReader.open(a, std.testing.io, fixture.path()) else merged: {
            try writer.optimize();
            try writer.commit();
            break :merged try zs.IndexReader.open(a, std.testing.io, fixture.path());
        };
        defer current.deinit();
        for (queries) |query| {
            var prepared = try current.prepareWithCorpus(a, query, corpus);
            defer prepared.deinit();
            const expected = try oracle.search(arena, query, 264);
            const actual = try current.searchPrepared(arena, &prepared, 264);
            try sameScores(arena, &oracle, expected, &current, actual);
            try std.testing.expectEqual(@as(u64, expected.len), try current.countPrepared(arena, &prepared));
            try std.testing.expectEqualSlices(zs.search.Hit, try current.searchExhaustivePrepared(arena, &prepared, 7), try current.searchPrepared(arena, &prepared, 7));
            var clean = try oracle.prepare(a, query);
            defer clean.deinit();
            const expected_page = try oracle.searchPagePrepared(arena, &clean, &sorts, 2, null);
            const actual_page = try current.searchPagePrepared(arena, &prepared, &sorts, 2, null);
            for (expected_page.hits, actual_page.hits) |lhs, rhs| {
                try std.testing.expectEqualStrings(try key(&oracle, arena, lhs), try key(&current, arena, rhs));
                try std.testing.expectEqual(lhs.score, rhs.score);
            }
            const expected_next = try oracle.searchPagePrepared(arena, &clean, &sorts, 2, expected_page.next);
            const actual_next = try current.searchPagePrepared(arena, &prepared, &sorts, 2, actual_page.next);
            for (expected_next.hits, actual_next.hits) |lhs, rhs| try std.testing.expectEqualStrings(try key(&oracle, arena, lhs), try key(&current, arena, rhs));
        }
        try sameScores(arena, &oracle, vector_expected.hits, &current, (try current.vectorQueryWithSparseWeights(arena, weights, 263, null, .{ .mode = .exact })).hits);
        if (phase == 1) {
            try std.testing.expectError(error.StalePreparedQuery, current.countPrepared(arena, &before));
            var rebound = try current.prepareWithCorpus(a, queries[1], corpus);
            defer rebound.deinit();
            try std.testing.expectEqualSlices(u8, &old_fingerprint, &rebound.fingerprint());
            try sameScores(arena, &oracle, try oracle.search(arena, queries[1], 264), &reader, try reader.searchPrepared(arena, &before, 264));
        }
    }
    try std.testing.expectEqual(@as(u64, 264), try original.count(arena, .{ .root = .match_all }));
    // Value-only RAM changes reuse both corpus objects, but native queries rebind.
    const base = try reader.captureBase();
    defer base.release();
    const values = try zs.ValueImage.empty(a, base);
    defer values.release();
    const living = try zs.LiveImage.baseLiveness(a, base);
    defer living.release();
    const value = try zs.PreparedRow.prepare(a, native, 2, &.{.{ .field = 2, .value = .{ .u64 = 999 } }});
    defer value.release();
    const selected_ids = try reader.search(arena, .{ .root = .{ .boolean = .{ .shoulds = &.{ .{ .term = .{ .field = 0, .term = "a" } }, .{ .term = .{ .field = 0, .term = "d" } } } } } }, 2);
    try std.testing.expectEqual(@as(usize, 2), selected_ids.len);
    const a_hit = (try reader.search(arena, .{ .root = .{ .term = .{ .field = 0, .term = "a" } } }, 1))[0];
    const changed = try values.withRows(a, &.{.{ .address = .{ .segment = a_hit.segment_ord, .doc = a_hit.doc_id }, .field = 2, .row = value }});
    defer changed.release();
    const snapshot = try zs.Snapshot.derive(a, base, changed, living);
    defer snapshot.release();
    const ram = snapshot.reader();
    try std.testing.expectError(error.StalePreparedQuery, ram.countPrepared(arena, &before));
    const domains = try arena.alloc(@import("membership.zig").Input, reader.segments.len);
    for (reader.segments, domains, 0..) |segment, *input, ordinal| {
        const ids = try arena.alloc(u32, selected_ids.len);
        var count: usize = 0;
        for (selected_ids) |hit| if (hit.segment_ord == ordinal) {
            ids[count] = hit.doc_id;
            count += 1;
        };
        std.mem.sort(u32, ids[0..count], {}, std.sort.asc(u32));
        input.* = .{ .docs = segment.meta.num_docs, .values = .{ .ids = ids[0..count] } };
    }
    var domain: ?zs.OwnedDomain = try zs.OwnedDomain.create(a, domains);
    defer if (domain) |*owned| owned.deinit();
    const membership = try ram.adoptMembership(a, &domain);
    defer membership.release();
    const filtered = zs.search.Query{ .root = .{ .boolean = .{ .musts = &.{ queries[1].root, .{ .range = .{ .field = 2, .min = 900, .max = 1000 } } } } } };
    var prepared = try ram.prepareWith(a, filtered, .{ .corpus = corpus, .membership = membership });
    defer prepared.deinit();
    try std.testing.expectEqual(@as(u64, 1), try ram.countPrepared(arena, &prepared));
    try std.testing.expectEqual(@as(u128, 999), (try ram.aggregateStatsPrepared(a, &prepared, 2, .{})).sum.unsigned);
    const lexical = try ram.searchPrepared(arena, &prepared, 7);
    try std.testing.expectEqualStrings("a", try key(ram, arena, lexical[0]));
    const sparse = try ram.vectorQueryWithSparseWeights(arena, weights, 7, &prepared, .{ .mode = .exact });
    try std.testing.expectEqual(@as(usize, 1), sparse.hits.len);
    for (vector_expected.hits) |hit| if (std.mem.eql(u8, try key(&oracle, arena, hit), "a")) try std.testing.expectEqual(hit.score, sparse.hits[0].score);
}

test "ZS-363 PreparedCorpus SpanOr retains global IDF for locally-absent terms and lexical field guards exclude spatial/json" {
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const arena = memory.allocator();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .positions = true });
    _ = try schema.addField(.{ .name = "loc", .type = .geo_point });
    _ = try schema.addField(.{ .name = "ip", .type = .ip });
    _ = try schema.addField(.{ .name = "meta", .type = .json });
    var fixture = try @import("../testing/index.zig").Index.init();
    defer fixture.deinit();
    var writer = try zs.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "alpha" },
        .{ .field_id = 1, .value = "[37.5, 127.0]" },
        .{ .field_id = 2, .value = "127.0.0.1" },
        .{ .field_id = 3, .value = "{\"k\":\"v\"}" },
    } });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();

    // 1. Non-lexical fields rejected on multi_term / blended_terms / span / interval.
    try std.testing.expectError(error.InvalidQuery, reader.prepare(a, .{ .root = .{ .multi_term = .{ .field = 1, .kind = .prefix, .text = "a" } } }));
    try std.testing.expectError(error.InvalidQuery, reader.prepare(a, .{ .root = .{ .blended_terms = .{ .field = 2, .terms = &.{.{ .term = "a" }} } } }));
    try std.testing.expectError(error.InvalidQuery, reader.prepare(a, .{ .root = .{ .span = .{ .field = 1, .source = .{ .term = "a" } } } }));
    try std.testing.expectError(error.InvalidQuery, reader.prepare(a, .{ .root = .{ .interval = .{ .field = 2, .source = .{ .term = "a" } } } }));

    // 2. explain on .json field with unqualified term (including leading '@') does not fail with CorruptFile.
    var exp_json = try reader.explain(a, .{ .root = .{ .term = .{ .field = 3, .term = "unqualified" } } }, .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer exp_json.deinit();
    try std.testing.expect(!exp_json.root.matched);
    var exp_at = try reader.explain(a, .{ .root = .{ .term = .{ .field = 3, .term = "@user" } } }, .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer exp_at.deinit();
    try std.testing.expect(!exp_at.root.matched);

    // 3. PreparedCorpus with global term "beta" absent locally:
    //    (a) Fieldless term query skips .geo_point/.ip/.json so it doesn't fail with InvalidCorpus.
    //    (b) SpanOr(alpha, beta) retains beta's global corpus IDF even though local DF(beta) == 0.
    const native = try zs.NativeSchema.copy(a, &schema);
    defer native.release();
    const corpus = try zs.PreparedCorpus.create(a, native, .{
        .binding = @splat(7),
        .live_documents = 10,
        .fields = &.{
            .{ .documents = 10, .tokens = 20, .sum_doc_freq = 12 },
            .{ .documents = 0, .tokens = 0, .sum_doc_freq = 0 },
            .{ .documents = 0, .tokens = 0, .sum_doc_freq = 0 },
            .{ .documents = 0, .tokens = 0, .sum_doc_freq = 0 },
        },
        .terms = &.{
            .{ .field = 0, .text = "alpha", .df = 4, .ttf = 4 },
            .{ .field = 0, .text = "beta", .df = 2, .ttf = 2 },
        },
        .rewrites = &.{},
    });
    defer corpus.destroy();

    var fieldless = try reader.prepareWithCorpus(a, .{ .root = .{ .term = .{ .field = null, .term = "alpha" } } }, corpus);
    defer fieldless.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try reader.searchPrepared(arena, &fieldless, 5)).len);

    const or_sources = [_]zs.spans.Source{ .{ .term = "alpha" }, .{ .term = "beta" } };
    var span_or = try reader.prepareWithCorpus(a, .{ .root = .{ .span = .{ .field = 0, .source = .{ .or_sources = &or_sources } } } }, corpus);
    defer span_or.deinit();
    var span_single = try reader.prepareWithCorpus(a, .{ .root = .{ .span = .{ .field = 0, .source = .{ .term = "alpha" } } } }, corpus);
    defer span_single.deinit();
    const or_hits = try reader.searchPrepared(arena, &span_or, 5);
    const single_hits = try reader.searchPrepared(arena, &span_single, 5);
    try std.testing.expectEqual(@as(usize, 1), or_hits.len);
    // SpanOr IDF = IDF(alpha) + IDF(beta) > IDF(alpha) alone.
    try std.testing.expect(or_hits[0].score > single_hits[0].score);
    var exp_span = try reader.explainPrepared(a, &span_or, .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer exp_span.deinit();
    try std.testing.expectApproxEqAbs(or_hits[0].score, exp_span.root.value, 1e-5);
}
