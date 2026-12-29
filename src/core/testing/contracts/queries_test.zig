const support = @import("support.zig");
const allocation_test_mod = support.allocation_test_mod;
const zs = support.zs;
const similarity_mod = support.similarity_mod;
const execution_mod = support.execution_mod;
const query_memory_mod = support.query_memory_mod;
const std = support.std;
const TestIndex = support.TestIndex;
const Query = support.Query;
const Node = support.Node;
const gpa = support.gpa;
const io = support.io;
const add = support.add;
const term = support.term;
const inspectQuery = support.inspectQuery;
const sameHits = support.sameHits;
const expectHitIds = support.expectHitIds;
const pageSchema = support.pageSchema;
const pagingAllocationTrial = support.pagingAllocationTrial;
const assertRegexPhase = support.assertRegexPhase;
const fuzzyPolicy = support.fuzzyPolicy;
const fuzzyState = support.fuzzyState;
const allocatedFuzzyPolicies = support.allocatedFuzzyPolicies;

test "multi term rewrite aggregate budget covers all Boolean branches" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..2048) |i| {
        var buf: [32]u8 = undefined;
        try text.appendSlice(gpa, try std.fmt.bufPrint(&buf, "alpha{d} ", .{i}));
    }
    try add(&w, text.items);
    try w.commit();
    var r = try w.reader();
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const leaf = Node{ .multi_term = .{ .field = 0, .kind = .prefix, .text = "alpha", .max_expansions = 4096 } };
    try std.testing.expectEqual(@as(u64, 1), try r.count(a, .{ .root = leaf }));
    const branches = [_]Node{ leaf, leaf };
    const query = Query{ .root = .{ .boolean = .{ .shoulds = &branches } } };
    try std.testing.expectError(error.QueryTooComplex, r.count(a, query));
    try std.testing.expectError(error.QueryTooComplex, r.search(a, query, 1));
    try std.testing.expectEqual(@as(u64, 1), try r.count(a, term("alpha0")));
    // Failed expansions still consume the shared FST budget across Boolean leaves.
    const missing_pattern = try a.alloc(u8, 129);
    @memset(missing_pattern, 'z');
    missing_pattern[0] = '*';
    const missing = Node{ .multi_term = .{ .field = 0, .kind = .wildcard, .text = missing_pattern } };
    try std.testing.expectEqual(@as(u64, 0), try r.count(a, .{ .root = missing }));
    const missing_branches = try a.alloc(Node, 32);
    @memset(missing_branches, missing);
    try std.testing.expectError(error.QueryTooComplex, r.count(a, .{ .root = .{ .boolean = .{ .shoulds = missing_branches } } }));
    const long = try a.alloc(u8, zs.formats.max_term_len);
    @memset(long, 'a');
    const explicit = try a.alloc(Node, 513);
    for (explicit) |*out| out.* = .{ .term = .{ .field = 0, .term = long } };
    try std.testing.expectEqual(@as(usize, 0), (try r.search(a, .{ .root = .{ .boolean = .{ .shoulds = explicit[0..512] } } }, 0)).len);
    try std.testing.expectError(error.QueryTooComplex, r.search(a, .{ .root = .{ .boolean = .{ .shoulds = explicit } } }, 0));
    const repeated_terms = try a.alloc([]const u8, 64);
    @memset(repeated_terms, long);
    const phrases = try a.alloc(Node, 9);
    for (phrases) |*out| out.* = .{ .phrase = .{ .field = 0, .terms = repeated_terms } };
    try std.testing.expectError(error.QueryTooComplex, r.count(a, .{ .root = .{ .boolean = .{ .shoulds = phrases } } }));
}

test "four term sloppy windows use maximum adjusted position distance" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "a b x x c d");
    try add(&writer, "a b c d");
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const q = Query{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "a", "b", "c", "d" }, .slop = 2 } } };
    try std.testing.expectEqual(@as(u64, 2), try reader.count(arena.allocator(), q));
    try sameHits(try reader.search(arena.allocator(), q, 2), try reader.searchExhaustive(arena.allocator(), q, 2));
}

test "phrase order, repeated terms, position gaps, optional scores and minimum matches" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    for ([_][]const u8{ "alpha beta", "beta alpha", "alpha filler", "alpha", "alpha alpha", "alpha gap beta" }) |text| try add(&w, text);
    try w.commit();
    var r = try zs.IndexReader.open(gpa, io, path);
    defer r.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const phrase = Query{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } } };
    const p = try r.search(arena, phrase, 10);
    try std.testing.expectEqual(@as(usize, 1), p.len);
    try std.testing.expectEqual(@as(u32, 0), p[0].doc_id);
    const repeat = Query{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "alpha" } } } };
    try std.testing.expectEqual(@as(u32, 4), (try r.search(arena, repeat, 10))[0].doc_id);
    const gap = Query{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" }, .positions = &.{ 0, 2 } } } };
    try std.testing.expectEqual(@as(u32, 5), (try r.search(arena, gap, 10))[0].doc_id);
    const optional = Query{ .root = .{ .boolean = .{ .musts = &.{term("alpha").root}, .shoulds = &.{term("beta").root} } } };
    const hits = try r.search(arena, optional, 10);
    try std.testing.expect(hits[0].doc_id == 0 or hits[0].doc_id == 1);
    try std.testing.expect(hits[0].score > hits[hits.len - 1].score);
    const minimum = Query{ .root = .{ .boolean = .{ .shoulds = &.{ term("alpha").root, term("beta").root, term("gap").root }, .minimum_should_match = 3 } } };
    try std.testing.expectEqual(@as(u64, 1), try r.count(arena, minimum));
    const alpha = term("alpha").root;
    const boost = Query{ .root = .{ .boost = .{ .query = &alpha, .factor = 3 } } };
    const base = try r.search(arena, term("alpha"), 10);
    const boosted = try r.search(arena, boost, 10);
    try std.testing.expectApproxEqAbs(base[0].score * 3, boosted[0].score, 0.000001);
}

test "multi term rewrite caps unique terms across the entire snapshot and preserves constant score" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    try add(&w, "alpha alpha");
    try w.commit();
    try add(&w, "alpha");
    try w.commit();
    var before = try w.reader();
    defer before.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const q = Query{ .root = .{ .multi_term = .{ .field = 0, .kind = .prefix, .text = "alph", .max_expansions = 1 } } };
    const hits = try before.search(a, q, 10);
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    for (hits) |hit| try std.testing.expectEqual(@as(f32, 1), hit.score);
    try sameHits(hits, try before.searchExhaustive(a, q, 10));
    // Expanded metadata remains snapshot-owned, including cursor replay/count;
    // callers cannot inject physical segment offsets as an input query.
    var prepared = try before.prepare(gpa, q);
    defer prepared.deinit();
    try sameHits(hits, try before.searchPrepared(a, &prepared, 10));
    const inspected = try inspectQuery(&before, a, q);
    try std.testing.expect(inspected.root == .constant_terms);
    try std.testing.expectEqual(@as(usize, 1), inspected.root.constant_terms.terms.len);
    const candidate = inspected.root.constant_terms.terms[0];
    try std.testing.expectEqual(@as(u64, 2), candidate.doc_freq);
    try std.testing.expect(candidate.source(0) != null and candidate.source(1) != null);
    try std.testing.expectError(error.InvalidQuery, before.search(a, .{ .root = inspected.root }, 1));
    const first = try before.searchPage(a, q, &.{}, 1, null);
    const second = try before.searchPage(a, q, &.{}, 1, first.next);
    try std.testing.expectEqual(@as(usize, 1), first.hits.len);
    try std.testing.expectEqual(@as(usize, 1), second.hits.len);
    try std.testing.expect(first.hits[0].segment_ord != second.hits[0].segment_ord);
    try add(&w, "alphabet");
    try w.commit();
    var after = try w.reader();
    defer after.deinit();
    try std.testing.expectError(error.TooManyTerms, after.count(a, q));
    try std.testing.expectError(error.TooManyTerms, after.search(a, q, 1));
    try w.optimize();
    var merged = try w.reader();
    defer merged.deinit();
    try std.testing.expectError(error.TooManyTerms, merged.count(a, q));
    try std.testing.expectEqual(@as(u64, 2), try before.count(a, q));
}

test "invalid query validation is independent of empty or populated snapshots" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2 });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const invalid = [_]Node{
        .{ .term = .{ .field = 2, .term = "alpha" } },
        .{ .term = .{ .field = 0, .term = "\xff" } },
        .{ .exists = 2 },
        .{ .range = .{ .field = 0, .min = 0, .max = 1 } },
        .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" }, .positions = &.{ 1, 1 } } },
        .{ .phrase = .{ .field = 0, .terms = &.{}, .positions = &.{1} } },
    };
    for (0..2) |_| {
        var r = try w.reader();
        defer r.deinit();
        for (invalid) |node| {
            try std.testing.expectError(error.InvalidQuery, r.count(arena.allocator(), .{ .root = node }));
            try std.testing.expectError(error.InvalidQuery, r.search(arena.allocator(), .{ .root = node }, 1));
            try std.testing.expectError(error.InvalidQuery, r.search(arena.allocator(), .{ .root = node }, 0));
            try std.testing.expectError(error.InvalidQuery, r.searchExhaustive(arena.allocator(), .{ .root = node }, 0));
            try std.testing.expectError(error.InvalidQuery, r.searchFiltered(arena.allocator(), .{ .root = .match_all }, 0, .{ .root = node }));
            try std.testing.expectError(error.InvalidQuery, r.knn(arena.allocator(), 1, &.{ 1, 0 }, 0, .{ .root = node }));
            try std.testing.expectError(error.InvalidQuery, r.hybrid(arena.allocator(), .{ .root = node }, 1, &.{ 1, 0 }, 0, null, .{}));
        }
        try add(&w, "alpha beta");
    }
}

test "searchAfter top one uses bounded working memory for ten thousand matches" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = try pageSchema();
    defer schema.deinit();
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    for (0..10000) |i| {
        var value: [32]u8 = undefined;
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "alpha" }, .{ .field_id = 2, .value = try std.fmt.bufPrint(&value, "{d}", .{10000 - i}) }, .{ .field_id = 3, .value = "1" }, .{ .field_id = 4, .value = "-1.5" } } });
    }
    try w.commit();
    var r = try w.reader();
    defer r.deinit();
    var memory: [32 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&memory);
    const sorts = [_]zs.search.SortSpec{ .{ .field = 2 }, .{ .field = 3 }, .{ .field = 4 } };
    const result = try r.searchPage(fba.allocator(), .{ .root = .match_all }, &sorts, 1, null);
    try std.testing.expectEqual(@as(usize, 1), result.hits.len);
    try std.testing.expectEqual(@as(u32, 9999), result.hits[0].doc_id);
    const next = try r.searchPage(fba.allocator(), .{ .root = .match_all }, &sorts, 1, result.next);
    try std.testing.expectEqual(@as(u32, 9998), next.hits[0].doc_id);
}

test "query core bundle preserves SpanOr frequency and owns prepared positional input" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "a a b");
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var prepared: zs.PreparedQuery = undefined;
    {
        var input = std.heap.ArenaAllocator.init(gpa);
        defer input.deinit();
        const text = try input.allocator().dupe(u8, "a");
        const children = try input.allocator().alloc(zs.spans.Source, 2);
        children[0] = .{ .term = text };
        children[1] = children[0];
        prepared = try reader.prepare(gpa, .{ .root = .{ .span = .{ .field = 0, .source = .{ .or_sources = children } } } });
        text[0] = 'x';
        children[0] = .none;
        children[1] = .none;
    }
    defer prepared.deinit();
    const hits = try reader.searchPrepared(arena, &prepared, 1);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    const ranges = try reader.matchingIntervalsPrepared(arena, &prepared, hits[0]);
    try std.testing.expectEqual(@as(usize, 4), ranges.len);
    try std.testing.expectEqual(@as(u32, 0), ranges[0].start);
    try std.testing.expectEqual(@as(u32, 0), ranges[1].start);
    try std.testing.expectEqual(@as(u32, 1), ranges[2].start);
    try std.testing.expectEqual(@as(u32, 1), ranges[3].start);
    const expected = zs.search.bm25Idf(1, 1) * (zs.similarity.BM25{}).tf(4, 3, 3);
    try std.testing.expectApproxEqRel(expected, hits[0].score, 0.00001);
    const leaf = zs.spans.Source{ .term = "a" };
    const pair = [_]zs.spans.Source{ leaf, .{ .term = "b" } };
    const alternatives = [_]zs.spans.Source{ leaf, .{ .near = .{ .sources = &pair, .slop = std.math.maxInt(u32) } } };
    const minimal = try reader.matchingIntervals(arena, .{ .root = .{ .interval = .{ .field = 0, .source = .{ .or_sources = &alternatives } } } }, hits[0]);
    try std.testing.expectEqual(@as(usize, 2), minimal.len);
    try std.testing.expectEqual(@as(u32, 1), minimal[0].end);
    try std.testing.expectEqual(@as(u32, 2), minimal[1].end);
}

test "query core bundle nested interval disjunction keeps physical width for gap filters" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "a a c a c");
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const repeats = [_]zs.spans.Source{ .{ .term = "a" }, .{ .term = "a" } };
    const alternatives = [_]zs.spans.Source{ .{ .term = "missing" }, zs.intervals.ordered(&repeats) };
    const sequence = [_]zs.spans.Source{ .{ .or_sources = &alternatives }, .{ .term = "c" } };
    const inner = zs.intervals.ordered(&sequence);
    const q = Query{ .root = .{ .interval = .{ .field = 0, .source = zs.intervals.maxGaps(&inner, 0) } } };
    const hits = try reader.search(arena, q, 10);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    const ranges = try reader.matchingIntervals(arena, q, hits[0]);
    try std.testing.expectEqual(@as(usize, 2), ranges.len);
    try std.testing.expectEqual(@as(u32, 0), ranges[0].start);
    try std.testing.expectEqual(@as(u32, 3), ranges[0].end);
    try std.testing.expectEqual(@as(u32, 1), ranges[1].start);
    try std.testing.expectEqual(@as(u32, 5), ranges[1].end);
    try std.testing.expectEqual(@as(i64, 0), ranges[0].gaps);
    try std.testing.expectEqual(@as(i64, 0), ranges[1].gaps);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0 / 11.0), hits[0].score, 0.00001);
}

test "query core bundle interval disjunction rewrite is bounded before candidate collection" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "a b c");
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const pair = [_]zs.spans.Source{ .{ .term = "b" }, .{ .term = "c" } };
    const alternatives = [_]zs.spans.Source{ .{ .term = "a" }, zs.intervals.ordered(&pair) };
    const sequence = [_]zs.spans.Source{ .{ .or_sources = &alternatives }, .{ .term = "a" } };
    const inner = zs.intervals.ordered(&sequence);
    const q = Query{ .root = .{ .interval = .{ .field = 0, .source = zs.intervals.maxGaps(&inner, 0) } } };
    // The short OR alternative hides the wider gap-free alternative until the filter is pulled up.
    try add(&writer, "b a c a a");
    try writer.commit();
    _ = try reader.refresh();
    const hits = try reader.search(arena, q, 10);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    const ranges = try reader.matchingIntervals(arena, q, hits[0]);
    try std.testing.expectEqual(@as(usize, 2), ranges.len);
    try std.testing.expectEqual(@as(u32, 0), ranges[0].start);
    try std.testing.expectEqual(@as(u32, 4), ranges[0].end);
    try std.testing.expectEqual(@as(u32, 3), ranges[1].start);
    try std.testing.expectEqual(@as(u32, 5), ranges[1].end);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0 / 7.0), hits[0].score, 0.00001);
    const direct = Query{ .root = .{ .interval = .{ .field = 0, .source = .{ .near = .{ .sources = &sequence, .ordered = true, .slop = 0 } } } } };
    try sameHits(hits, try reader.search(arena, direct, 10));
    const empty_alternatives = zs.spans.Source{ .or_sources = &.{} };
    const empty_sequence = [_]zs.spans.Source{ empty_alternatives, .{ .term = "a" } };
    const empty_inner = zs.intervals.ordered(&empty_sequence);
    const empty_query = Query{ .root = .{ .interval = .{ .field = 0, .source = zs.intervals.maxGaps(&empty_inner, 0) } } };
    try std.testing.expectEqual(@as(u64, 0), try reader.count(arena, empty_query));
    const many = try arena.alloc(zs.spans.Source, 16);
    for (many, 0..) |*source, i| {
        const options = try arena.alloc(zs.spans.Source, 2);
        options[0] = .{ .term = try std.fmt.allocPrint(arena, "a{d}", .{i}) };
        options[1] = zs.intervals.ordered(&pair);
        source.* = .{ .or_sources = options };
    }
    const exponential = zs.intervals.ordered(many);
    const too_large = Query{ .root = .{ .interval = .{ .field = 0, .source = zs.intervals.maxGaps(&exponential, 0) } } };
    try std.testing.expectError(error.QueryTooComplex, reader.search(arena, too_large, 0));
}

test "BM25 configurable scoring preserves pruning prepared queries filters and cursor identity" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .positions = true });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..600) |i| {
        try add(&writer, switch (i % 4) {
            0 => "alpha beta",
            1 => "alpha alpha beta",
            2 => "beta alpha beta alpha beta",
            else => "alpha beta gamma delta epsilon zeta",
        });
        if (i == 299) try writer.commit();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const BM25 = similarity_mod.BM25;
    const queries = [_]Query{ term("alpha"), .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } } } };
    for ([_]BM25{ .{}, .{ .k1 = 0 }, .{ .k1 = 3, .b = 0 }, .{ .k1 = 0.1, .b = 1 }, .{ .k1 = 2, .b = 0.4 } }) |profile| {
        for (queries) |base| {
            var query = base;
            query.similarity = profile;
            const expected = try reader.searchExhaustive(arena, query, 17);
            try sameHits(expected, try reader.search(arena, query, 17));
            var prepared = try reader.prepare(gpa, query);
            defer prepared.deinit();
            query.similarity = .{ .k1 = 9 };
            try sameHits(expected, try reader.searchPrepared(arena, &prepared, 17));
            var original = base;
            original.similarity = profile;
            try sameHits(expected, try reader.searchFiltered(arena, original, 17, .{ .root = .match_all }));
        }
    }
    var invalid = term("alpha");
    invalid.similarity.k1 = std.math.inf(f32);
    try std.testing.expectError(error.InvalidQuery, reader.search(arena, invalid, 0));
    const page = try reader.searchPage(arena, term("alpha"), &.{.{ .kind = .score, .desc = true }}, 3, null);
    var oracle_cursor_query = term("alpha");
    oracle_cursor_query.similarity.k1 = 2;
    try std.testing.expectError(error.InvalidCursor, reader.searchPage(arena, oracle_cursor_query, &.{.{ .kind = .score, .desc = true }}, 3, page.next));
    // Independent N=600, df=600, tf=1, length=2, average=4 calculation.
    // k1=2, b=0 removes dependence on lossy norms while exercising real postings.
    var oracle_query = term("alpha");
    oracle_query.similarity = .{ .k1 = 2, .b = 0 };
    const oracle_hits = try reader.search(arena, oracle_query, 600);
    try std.testing.expectEqual(@as(usize, 600), oracle_hits.len);
    const independent_idf: f64 = @log(1.0 + 0.5 / 600.5);
    for (oracle_hits) |hit| {
        const frequency: f64 = if (hit.doc_id % 4 == 1 or hit.doc_id % 4 == 2) 2 else 1;
        const expected: f32 = @floatCast(independent_idf * frequency * 3 / (frequency + 2));
        try std.testing.expectApproxEqAbs(expected, hit.score, 0.000001);
    }
}

test "explanation trees match all lexical node scores preserve zero matches and own storage" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "other", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "number", .type = .u64 });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for ([_][]const u8{ "alpha beta", "alpha alpha beta", "beta gamma", "gamma" }, 0..) |body, i| {
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = body }, .{ .field_id = 1, .value = "beta" }, .{ .field_id = 2, .value = if (i % 2 == 0) "2" else "8" } } });
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const alpha = term("alpha").root;
    const beta = term("beta").root;
    const gamma = term("gamma").root;
    const span_terms = [_]zs.spans.Source{ .{ .term = "alpha" }, .{ .term = "beta" } };
    const nodes = [_]Node{
        alpha,                                                                                                        .{ .term = .{ .term = "beta" } },
        .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" }, .slop = 1 } },                                    .{ .phrase = .{ .terms = &.{"beta"} } },
        .{ .boolean = .{ .musts = &.{beta}, .shoulds = &.{alpha}, .must_nots = &.{gamma} } },                         .{ .boolean = .{ .shoulds = &.{ alpha, gamma }, .minimum_should_match = 2 } },
        .{ .boost = .{ .query = &alpha, .factor = 0 } },                                                              .{ .boost = .{ .query = &beta, .factor = 3 } },
        .{ .constant_score = &alpha },                                                                                .{ .disjunction_max = .{ .queries = &.{ alpha, beta }, .tie_breaker = 0.3 } },
        .{ .blended_terms = .{ .field = 0, .terms = &.{ .{ .term = "alpha", .boost = 2 }, .{ .term = "gamma" } } } }, .{ .span = .{ .field = 0, .source = .{ .near = .{ .sources = &span_terms, .slop = 1 } } } },
        .{ .interval = .{ .field = 0, .source = zs.intervals.ordered(&span_terms), .pivot = 2, .exponent = 2 } },     .{ .range = .{ .field = 2, .min = 0, .max = 3 } },
        .{ .exists = 2 },                                                                                             .match_all,
        .match_none,
    };
    for (nodes) |node| {
        const query = Query{ .root = node, .similarity = .{ .k1 = 2, .b = 0.3 } };
        const hits = try reader.searchExhaustive(arena, query, 10);
        var prepared = try reader.prepare(gpa, query);
        defer prepared.deinit();
        for (0..4) |doc| {
            var tree = try reader.explainPrepared(gpa, &prepared, .{ .segment_ord = 0, .doc_id = @intCast(doc) }, .{});
            defer tree.deinit();
            var expected: ?f32 = null;
            for (hits) |hit| if (hit.doc_id == doc) {
                expected = hit.score;
            };
            try std.testing.expectEqual(expected != null, tree.root.matched);
            try std.testing.expectEqual(expected orelse 0, tree.root.value);
            if (node == .term and node.term.field != null and expected != null) {
                try std.testing.expectApproxEqAbs(tree.root.value, tree.root.details[0].value * tree.root.details[1].value, 0.000001);
            }
            if (node == .boost and node.boost.factor == 0 and expected != null) {
                try std.testing.expect(tree.root.matched);
                try std.testing.expectEqual(@as(f32, 0), tree.root.value);
            }
        }
    }
    var pinned_tree = try reader.explain(gpa, term("alpha"), .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer pinned_tree.deinit();
    try std.testing.expect(std.mem.indexOf(u8, pinned_tree.root.description, "term=alpha") != null);
    try std.testing.expectError(error.InvalidDocument, reader.explain(gpa, term("alpha"), .{ .segment_ord = 0, .doc_id = 4 }, .{}));
    try std.testing.expectError(error.QueryTooComplex, reader.explain(gpa, term("alpha"), .{ .segment_ord = 0, .doc_id = 0 }, .{ .max_bytes = 1 }));
    try std.testing.expectError(error.QueryTooComplex, reader.explain(gpa, term("alpha"), .{ .segment_ord = 0, .doc_id = 0 }, .{ .max_nodes = 1 }));
    var prepared = try reader.prepare(gpa, term("alpha"));
    defer prepared.deinit();
    _ = try writer.deleteExactTerm("body", "alpha");
    try writer.commit();
    _ = try reader.refresh();
    try std.testing.expectError(error.StalePreparedQuery, reader.explainPrepared(gpa, &prepared, .{ .segment_ord = 0, .doc_id = 0 }, .{}));
    var deleted = try reader.explain(gpa, term("alpha"), .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer deleted.deinit();
    try std.testing.expect(!deleted.root.matched);
    try std.testing.expectEqualStrings("document deleted in this snapshot", deleted.root.description);
    try std.testing.expect(pinned_tree.root.matched);
    const AllocationCase = struct {
        fn run(allocator: std.mem.Allocator, r: *zs.IndexReader) !void {
            var tree = try r.explain(allocator, term("gamma"), .{ .segment_ord = 0, .doc_id = 3 }, .{});
            defer tree.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, AllocationCase.run, .{&reader});
}

test "constant query scores compose with BM25 while prefilters remain score neutral" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "number", .type = .u64 });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..300) |i| {
        var number: [20]u8 = undefined;
        const fields = [_]zs.schema.DocField{ .{ .field_id = 0, .value = if (i % 3 == 0) "beta" else "alpha" }, .{ .field_id = 1, .value = try std.fmt.bufPrint(&number, "{d}", .{i}) } };
        try writer.addEncodedDocument(.{ .fields = fields[0..(if (i % 5 == 0) @as(usize, 1) else 2)] });
        if (i == 149) try writer.commit();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const range = Node{ .range = .{ .field = 1, .min = 0, .max = 199 } };
    const alpha = term("alpha").root;
    const conjunction = Query{ .root = .{ .boolean = .{ .musts = &.{ alpha, range } } } };
    const disjunction = Query{ .root = .{ .boolean = .{ .shoulds = &.{ alpha, range } } } };
    for ([_]Node{ .match_all, .{ .exists = 1 }, range }) |node| {
        const hits = try reader.search(a, .{ .root = node }, 300);
        for (hits) |hit| try std.testing.expectEqual(@as(f32, 1), hit.score);
        var tree = try reader.explain(gpa, .{ .root = node }, .{ .segment_ord = hits[0].segment_ord, .doc_id = hits[0].doc_id }, .{});
        defer tree.deinit();
        try std.testing.expectEqual(@as(f32, 1), tree.root.value);
    }
    const lexical = try reader.search(a, term("alpha"), 300);
    const filtered = try reader.searchFiltered(a, term("alpha"), 300, .{ .root = range });
    const scored = try reader.search(a, conjunction, 300);
    try std.testing.expectEqual(filtered.len, scored.len);
    for (filtered, scored) |f, s| {
        try std.testing.expectEqual(f.doc_id, s.doc_id);
        try std.testing.expectEqual(f.segment_ord, s.segment_ord);
        try std.testing.expectApproxEqAbs(f.score + 1, s.score, 0.000001);
        try std.testing.expectEqual(lexical[0].score, f.score);
    }
    const union_hits = try reader.search(a, disjunction, 300);
    for (union_hits) |hit| {
        const id = hit.doc_id + hit.segment_ord * 150;
        const eligible = id < 200 and id % 5 != 0;
        const alpha_match = id % 3 != 0;
        const expected = (if (eligible) @as(f32, 1) else 0) + (if (alpha_match) lexical[0].score else 0);
        try std.testing.expectApproxEqAbs(expected, hit.score, 0.000001);
    }
    for ([_]Query{ conjunction, disjunction, .{ .root = .{ .boost = .{ .query = &range, .factor = 3 } } } }) |query| {
        try sameHits(try reader.searchExhaustive(a, query, 19), try reader.search(a, query, 19));
        const first = try reader.searchPage(a, query, &.{.{ .kind = .score, .desc = true }}, 19, null);
        const second = try reader.searchPage(a, query, &.{.{ .kind = .score, .desc = true }}, 19, first.next);
        const all = try reader.searchExhaustive(a, query, 38);
        try sameHits(all[0..19], first.hits);
        try sameHits(all[19..], second.hits);
    }
    _ = try writer.deleteExactTerm("body", "beta");
    try writer.commit();
    try writer.optimize();
    var merged = try zs.IndexReader.open(gpa, io, path);
    defer merged.deinit();
    try sameHits(try merged.searchExhaustive(a, disjunction, 300), try merged.search(a, disjunction, 300));
    try sameHits(union_hits, try reader.search(a, disjunction, 300));
    for (try merged.search(a, .{ .root = .match_all }, 300)) |hit| try std.testing.expectEqual(@as(f32, 1), hit.score);
}

test "custom similarity owns context disables unsafe pruning and supplies TTF across lifecycle" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "embedding", .type = .vector, .dimensions = 2, .metric = .dot, .vector_index = .{ .algorithm = .flat } });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..399) |i| {
        try add(&writer, "alpha alpha beta");
        if (i == 198) try writer.commit();
    }
    try add(&writer, "alpha " ++ &@as([6 * 100:0]u8, comptime repeat: {
        @setEvalBranchQuota(1400);
        var bytes: [6 * 100:0]u8 = undefined;
        for (0..100) |i| @memcpy(bytes[i * 6 ..][0..6], "gamma ");
        bytes[6 * 100] = 0;
        break :repeat bytes;
    }));
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Custom = struct {
        fn score(context: []const u8, input: zs.similarity.Inputs) f32 {
            if (input.field != 0 or input.terms.len == 0 or input.max_doc != input.documents or input.sum_doc_freq == null) return std.math.nan(f32);
            var total: u64 = 0;
            for (input.terms) |t| total += t.total_term_freq orelse return std.math.nan(f32);
            // Favors long documents, violating BM25's decreasing-length assumption.
            return @as(f32, @floatFromInt(input.length)) * @as(f32, @floatFromInt(context[0])) + @as(f32, @floatFromInt(total)) / 10000 + @as(f32, @floatFromInt(@backingInt(input.kind))) / 100;
        }
        fn withoutTtf(_: []const u8, input: zs.similarity.Inputs) f32 {
            for (input.terms) |t| if (t.total_term_freq != null) return std.math.nan(f32);
            return input.frequency;
        }
        fn invalid(_: []const u8, _: zs.similarity.Inputs) f32 {
            return -1;
        }
    };
    var context = [_]u8{2};
    var name = [_]u8{ 'c', 'u', 's', 't', 'o', 'm' };
    var query = term("alpha");
    query.similarity.provider = .{ .name = &name, .context = &context, .requires_ttf = true, .requires_collection_stats = true, .score = Custom.score };
    var prepared = try reader.prepare(gpa, query);
    defer prepared.deinit();
    const inspected = try inspectQuery(&reader, a, query);
    try std.testing.expectEqual(@as(u64, 2), inspected.statistics.ttf_cache_hits);
    try std.testing.expectEqual(@as(?u64, 800), inspected.statistics.fields[0].sum_doc_freq);
    const hits = try reader.search(a, query, 10);
    try std.testing.expectEqual(@as(u32, 1), hits[0].segment_ord);
    try std.testing.expectEqual(@as(u32, 200), hits[0].doc_id);
    try sameHits(try reader.searchExhaustive(a, query, 10), hits);
    // 399 * 2 + 1 occurrences, and the first document decodes to length 3.
    var tree = try reader.explain(gpa, query, .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer tree.deinit();
    try std.testing.expectApproxEqAbs(@as(f32, 6.0799), tree.root.value, 0.000001);
    try std.testing.expect(std.mem.indexOf(u8, tree.root.details[0].description, "pruning disabled") != null);
    try std.testing.expectEqual(@as(f32, 799), tree.root.details[0].details[8].details[1].value);
    try std.testing.expectEqual(@as(f32, 400), tree.root.details[0].details[4].value);
    try std.testing.expectEqual(@as(f32, 1298), tree.root.details[0].details[5].value);
    try std.testing.expectEqual(@as(f32, 400), tree.root.details[0].details[8].details[0].value);
    var no_ttf = query;
    no_ttf.similarity.provider.?.requires_ttf = false;
    no_ttf.similarity.provider.?.score = Custom.withoutTtf;
    const raw_tf = try reader.search(a, no_ttf, 1);
    try std.testing.expectEqual(@as(f32, 2), raw_tf[0].score);
    context[0] = 9;
    name[0] = 'X';
    try sameHits(hits, try reader.searchPrepared(a, &prepared, 10));
    var owned_tree = try reader.explainPrepared(gpa, &prepared, .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer owned_tree.deinit();
    try std.testing.expectApproxEqAbs(tree.root.value, owned_tree.root.value, 0.000001);
    context[0] = 2;
    name[0] = 'c';
    const page = try reader.searchPage(a, query, &.{.{ .kind = .score, .desc = true }}, 3, null);
    query.similarity.provider.?.version = 2;
    try std.testing.expectError(error.InvalidCursor, reader.searchPage(a, query, &.{.{ .kind = .score, .desc = true }}, 3, page.next));
    query.similarity.provider.?.version = 1;
    try sameHits(hits, try reader.searchFiltered(a, query, 10, .{ .root = .match_all }));
    const hybrid = try reader.hybrid(a, query, 1, &.{ 1, 1 }, 10, .{ .root = .match_all }, .{ .lexical_candidates = 10, .vector_weight = 0 });
    for (hits, hybrid) |expected, result| {
        try std.testing.expectEqual(expected.doc_id, result.doc_id);
        try std.testing.expectEqual(expected.segment_ord, result.segment_ord);
    }
    query.similarity.provider.?.context = &.{3};
    try std.testing.expectError(error.InvalidCursor, reader.searchPage(a, query, &.{.{ .kind = .score, .desc = true }}, 3, page.next));
    query.similarity.provider.?.context = &context;

    const span_terms = [_]zs.spans.Source{ .{ .term = "alpha" }, .{ .term = "beta" } };
    for ([_]Node{
        .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } },
        .{ .span = .{ .field = 0, .source = .{ .near = .{ .sources = &span_terms } } } },
        .{ .blended_terms = .{ .field = 0, .terms = &.{ .{ .term = "alpha" }, .{ .term = "beta", .boost = 2 } } } },
    }) |node| {
        var positional = query;
        positional.root = node;
        const expected = try reader.searchExhaustive(a, positional, 10);
        try sameHits(expected, try reader.search(a, positional, 10));
        var explanation = try reader.explain(gpa, positional, .{ .segment_ord = expected[0].segment_ord, .doc_id = expected[0].doc_id }, .{});
        defer explanation.deinit();
        try std.testing.expectEqual(expected[0].score, explanation.root.value);
        if (node == .phrase) try std.testing.expectApproxEqAbs(@as(f32, 6.1298), explanation.root.value, 0.000001);
        if (node == .span) try std.testing.expectApproxEqAbs(@as(f32, 6.1398), explanation.root.value, 0.000001);
    }
    var bad = query;
    bad.similarity.provider.?.score = Custom.invalid;
    try std.testing.expectError(error.InvalidScore, reader.search(a, bad, 10));
    try std.testing.expectError(error.InvalidScore, reader.explain(gpa, bad, .{ .segment_ord = 0, .doc_id = 0 }, .{}));
    _ = try writer.deleteExactTerm("body", "gamma");
    try writer.commit();
    _ = try reader.refresh();
    try std.testing.expectError(error.StalePreparedQuery, reader.searchPrepared(a, &prepared, 1));
    var before_merge = try reader.explain(gpa, query, .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer before_merge.deinit();
    try std.testing.expectEqual(@as(f32, 799), before_merge.root.details[0].details[8].details[1].value);
    try writer.optimize();
    _ = try reader.refresh();
    var after_merge = try reader.explain(gpa, query, .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer after_merge.deinit();
    try std.testing.expectEqual(@as(f32, 798), after_merge.root.details[0].details[8].details[1].value);
    try std.testing.expectApproxEqAbs(@as(f32, 6.0798), after_merge.root.value, 0.000001);
    const AllocationCase = struct {
        fn run(allocator: std.mem.Allocator, r: *zs.IndexReader, q: Query) !void {
            var owned = try r.prepare(allocator, q);
            defer owned.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, AllocationCase.run, .{ &reader, query });
}

test "count membership omits score-only branches but preserves required optional exclusions and wrappers" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "title", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "ordinal", .type = .u64 });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..1025) |i| {
        var text_buffer: [64]u8 = undefined;
        var ordinal_buffer: [24]u8 = undefined;
        const body = try std.fmt.bufPrint(&text_buffer, "{s} {s} {s} {s}", .{
            if (i % 2 == 0) "common" else "other",
            if (i % 5 == 0) "rare" else "",
            if (i % 7 == 0) "peer" else "",
            if (i % 11 == 0) "kill" else "",
        });
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = body },
            .{ .field_id = 1, .value = if (i % 3 == 0) "common" else "other" },
            .{ .field_id = 2, .value = try std.fmt.bufPrint(&ordinal_buffer, "{d}", .{i}) },
        } });
        if (i == 511) try writer.flushSegment();
    }
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    const common = Node{ .boolean = .{ .shoulds = &.{ term("common").root, .{ .term = .{ .field = 1, .term = "common" } } } } };
    const rare = term("rare").root;
    const peer = term("peer").root;
    const kill = term("kill").root;
    const absent = term("absent").root;
    const absent_fields = Node{ .boolean = .{ .shoulds = &.{ absent, .{ .term = .{ .field = 1, .term = "absent" } } } } };
    const mixed = Node{ .boolean = .{ .musts = &.{common}, .shoulds = &.{ rare, peer }, .minimum_should_match = 0 } };
    const range = Node{ .range = .{ .field = 2, .min = 100, .max = 700 } };
    const inner_excluded = Node{ .boolean = .{ .musts = &.{peer}, .must_nots = &.{rare} } };
    const pure_negative = Node{ .boolean = .{ .must_nots = &.{common} } };
    const excluded_union = Node{ .disjunction_max = .{ .queries = &.{ peer, .{ .boost = .{ .query = &kill, .factor = 0 } }, .match_none, pure_negative } } };
    const direct_excluded = Node{ .boolean = .{ .musts = &.{common}, .must_nots = &.{.{ .constant_score = &excluded_union }} } };
    const Oracle = enum { single_common, single_rare, common, required_one, required_two, duplicate, any, both, filtered, excluded, nested, complement, double_excluded, union_excluded, appended_union, compound, all, none };
    const Case = struct { node: Node, oracle: Oracle };
    const cases = [_]Case{
        .{ .node = mixed, .oracle = .common },
        .{ .node = .{ .boolean = .{ .musts = &.{common}, .shoulds = &.{ rare, peer }, .minimum_should_match = 1 } }, .oracle = .required_one },
        .{ .node = .{ .boolean = .{ .musts = &.{common}, .shoulds = &.{ rare, peer }, .minimum_should_match = 2 } }, .oracle = .required_two },
        .{ .node = .{ .boolean = .{ .musts = &.{common}, .shoulds = &.{ rare, rare }, .minimum_should_match = 2 } }, .oracle = .duplicate },
        .{ .node = .{ .boolean = .{ .shoulds = &.{ rare, peer }, .minimum_should_match = 0 } }, .oracle = .any },
        .{ .node = .{ .boolean = .{ .shoulds = &.{ rare, peer }, .minimum_should_match = 2 } }, .oracle = .both },
        .{ .node = .{ .boolean = .{ .musts = &.{ mixed, range }, .shoulds = &.{peer} } }, .oracle = .filtered },
        .{ .node = .{ .boolean = .{ .musts = &.{mixed}, .must_nots = &.{kill}, .shoulds = &.{peer} } }, .oracle = .excluded },
        .{ .node = .{ .boolean = .{ .shoulds = &.{ mixed, peer } } }, .oracle = .nested },
        .{ .node = .{ .boost = .{ .query = &mixed, .factor = 0 } }, .oracle = .common },
        .{ .node = .{ .constant_score = &mixed }, .oracle = .common },
        .{ .node = .{ .disjunction_max = .{ .queries = &.{ mixed, peer }, .tie_breaker = 0.25 } }, .oracle = .nested },
        .{ .node = .{ .boolean = .{ .musts = &.{absent}, .shoulds = &.{common} } }, .oracle = .none },
        .{ .node = absent_fields, .oracle = .none },
        .{ .node = .{ .boolean = .{ .musts = &.{absent_fields}, .shoulds = &.{common} } }, .oracle = .none },
        .{ .node = .{ .boolean = .{ .musts = &.{common}, .shoulds = &.{absent}, .minimum_should_match = 1 } }, .oracle = .none },
        .{ .node = .{ .boolean = .{ .must_nots = &.{kill} } }, .oracle = .none },
        .{ .node = .{ .boolean = .{ .musts = &.{.match_all}, .must_nots = &.{ peer, kill } } }, .oracle = .complement },
        .{ .node = .{ .boolean = .{ .musts = &.{common}, .must_nots = &.{inner_excluded} } }, .oracle = .double_excluded },
        .{ .node = direct_excluded, .oracle = .union_excluded },
        .{ .node = .{ .disjunction_max = .{ .queries = &.{ inner_excluded, common, kill } } }, .oracle = .appended_union },
        .{ .node = .{ .disjunction_max = .{ .queries = &.{ .match_none, pure_negative, common } } }, .oracle = .common },
        .{ .node = .{ .disjunction_max = .{ .queries = &.{ .match_all, common } } }, .oracle = .all },
        .{ .node = .{ .boolean = .{ .musts = &.{
            .{ .boolean = .{ .shoulds = &.{ common, peer } } },
            .{ .boolean = .{ .shoulds = &.{ rare, kill } } },
        } } }, .oracle = .compound },
        .{ .node = term("common").root, .oracle = .single_common },
        .{ .node = rare, .oracle = .single_rare },
        .{ .node = .{ .boolean = .{ .musts = &.{rare}, .shoulds = &.{peer} } }, .oracle = .single_rare },
    };
    const Check = struct {
        fn expected(oracle: Oracle, deleted: bool) u64 {
            var count: u64 = 0;
            for (0..1025) |i| {
                if (deleted and i % 11 == 0) continue;
                const c = i % 2 == 0 or i % 3 == 0;
                const r = i % 5 == 0;
                const p = i % 7 == 0;
                const matches = switch (oracle) {
                    .single_common => i % 2 == 0,
                    .single_rare => r,
                    .common => c,
                    .required_one => c and (r or p),
                    .required_two => c and r and p,
                    .duplicate => c and r,
                    .any => r or p,
                    .both => r and p,
                    .filtered => c and i >= 100 and i <= 700,
                    .excluded => c and i % 11 != 0,
                    .nested => c or p,
                    .complement => !p and i % 11 != 0,
                    .double_excluded => c and (!p or r),
                    .union_excluded => c and !p and i % 11 != 0,
                    .appended_union => (p and !r) or c or i % 11 == 0,
                    .compound => (c or p) and (r or i % 11 == 0),
                    .all => true,
                    .none => false,
                };
                count += @intFromBool(matches);
            }
            return count;
        }
        fn run(reader: *zs.IndexReader, inputs: []const Case, deleted: bool) !void {
            for (inputs) |case| {
                var scratch = std.heap.ArenaAllocator.init(gpa);
                defer scratch.deinit();
                const query = Query{ .root = case.node };
                const want = expected(case.oracle, deleted);
                try std.testing.expectEqual(want, try reader.count(scratch.allocator(), query));
                var prepared = try reader.prepare(gpa, query);
                defer prepared.deinit();
                try std.testing.expectEqual(want, try reader.countPrepared(scratch.allocator(), &prepared));
                var owned = try reader.searchOwnedPrepared(gpa, &prepared, &.{}, 0, null, .{ .exact_count = true });
                defer owned.deinit();
                try std.testing.expectEqual(want, owned.total_hits.?);
                if (case.oracle == .single_common or case.oracle == .single_rare) {
                    var bounded = try reader.searchOwnedPrepared(gpa, &prepared, &.{}, 0, null, .{ .exact_count = true, .max_work = owned.work });
                    defer bounded.deinit();
                    try std.testing.expectEqual(want, bounded.total_hits.?);
                    try std.testing.expectError(error.QueryTooComplex, reader.searchOwnedPrepared(gpa, &prepared, &.{}, 0, null, .{ .exact_count = true, .max_work = owned.work - 1 }));
                }
            }
        }
        fn measured(reader: *zs.IndexReader, prepared: *const zs.PreparedQuery, max_work: usize, cancelled: ?*const std.atomic.Value(bool)) !usize {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            var scope = execution_mod.Scope{ .cancelled = cancelled, .max_work = max_work };
            scope.enter();
            defer scope.leave();
            try std.testing.expectEqual(expected(.common, false), try reader.countPrepared(scratch.allocator(), prepared));
            return scope.work.load(.monotonic);
        }
        fn allocationFailure(allocator: std.mem.Allocator, reader: *zs.IndexReader, query: Query, oracle: Oracle) !void {
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            try std.testing.expectEqual(expected(oracle, false), try reader.count(scratch.allocator(), query));
        }
        fn nestedWork(reader: *zs.IndexReader, prepared: *const zs.PreparedQuery, parent_work: usize, child_work: usize, cancelled: ?*const std.atomic.Value(bool)) !usize {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            var parent = execution_mod.Scope{ .cancelled = cancelled, .max_work = parent_work };
            parent.enter();
            defer parent.leave();
            var child = execution_mod.Scope{ .cancelled = null, .max_work = child_work };
            child.enter();
            defer child.leave();
            try std.testing.expectEqual(expected(.union_excluded, false), try reader.countPrepared(scratch.allocator(), prepared));
            try std.testing.expectEqual(parent.work.load(.monotonic), child.work.load(.monotonic));
            return child.work.load(.monotonic);
        }
        fn boundedDecode(reader: *zs.IndexReader, inputs: []const Case, deleted: bool) !void {
            for (inputs) |case| {
                var prepared = try reader.prepare(gpa, .{ .root = case.node });
                defer prepared.deinit();
                // The union shares one 512-byte docs-only decode buffer.
                // Compound set composition retains its existing larger workspace.
                const decoder_bytes: usize = if (case.oracle == .common) 512 else 1024;
                const max_bytes: usize = if (case.oracle == .common) 600 else 1200;
                var memory = query_memory_mod.Budget{ .backing = gpa, .max_bytes = max_bytes, .refund = true };
                try std.testing.expectEqual(expected(case.oracle, deleted), try reader.countPrepared(memory.allocator(), &prepared));
                try std.testing.expectEqual(@as(usize, 0), memory.requested);
                try std.testing.expect(memory.peak_bytes > decoder_bytes and memory.peak_bytes <= max_bytes);
                memory.max_bytes = decoder_bytes;
                try std.testing.expectError(error.OutOfMemory, reader.countPrepared(memory.allocator(), &prepared));
                try std.testing.expectEqual(@as(usize, 0), memory.requested);
                memory.max_bytes = max_bytes;
                try std.testing.expectEqual(expected(case.oracle, deleted), try reader.countPrepared(memory.allocator(), &prepared));
                try std.testing.expectEqual(@as(usize, 0), memory.requested);
            }
        }
    };
    try Check.run(&pinned, &cases, false);
    var repeated_union: [32]Node = undefined;
    var repeated_excluded: [32]Node = undefined;
    for (&repeated_union, &repeated_excluded, 0..) |*positive, *negative, i| {
        positive.* = if (i % 2 == 0) term("common").root else .{ .term = .{ .field = 1, .term = "common" } };
        negative.* = if (i % 2 == 0) peer else kill;
    }
    repeated_union[0] = absent;
    const bounded_cases = [_]Case{
        .{ .node = .{ .boolean = .{ .shoulds = &repeated_union } }, .oracle = .common },
        .{ .node = .{ .boolean = .{ .musts = &.{common}, .must_nots = &repeated_excluded } }, .oracle = .union_excluded },
    };
    try Check.boundedDecode(&pinned, &bounded_cases, false);
    {
        var empty_prepared = try pinned.prepare(gpa, .{ .root = .{ .boolean = .{ .musts = &.{absent_fields}, .shoulds = &.{common} } } });
        defer empty_prepared.deinit();
        // Physical absence was already established over the pinned snapshot.
        // No segment-sized bitmap or scorer storage is needed for this count.
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        try std.testing.expectEqual(@as(u64, 0), try pinned.countPrepared(failing.allocator(), &empty_prepared));
        var cancelled_empty = std.atomic.Value(bool).init(true);
        var scope = execution_mod.Scope{ .cancelled = &cancelled_empty, .max_work = std.math.maxInt(usize) };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.SearchCancelled, pinned.countPrepared(failing.allocator(), &empty_prepared));
    }
    var required_prepared = try pinned.prepare(gpa, .{ .root = common });
    defer required_prepared.deinit();
    var mixed_prepared = try pinned.prepare(gpa, .{ .root = mixed });
    defer mixed_prepared.deinit();
    const required_work = try Check.measured(&pinned, &required_prepared, std.math.maxInt(usize), null);
    // Both count requests must reach the same existing posting batches. Merely
    // retaining a scalar singleton conjunction would still cost more here.
    try std.testing.expectEqual(required_work, try Check.measured(&pinned, &mixed_prepared, required_work, null));
    try std.testing.expectError(error.QueryTooComplex, Check.measured(&pinned, &mixed_prepared, required_work - 1, null));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, Check.measured(&pinned, &mixed_prepared, required_work, &cancelled));
    cancelled.store(false, .release);
    _ = try Check.measured(&pinned, &mixed_prepared, required_work, &cancelled);
    try allocation_test_mod.checkAllFailures(gpa, Check.allocationFailure, .{ &pinned, Query{ .root = cases[7].node }, Oracle.excluded });
    try allocation_test_mod.checkAllFailures(gpa, Check.allocationFailure, .{ &pinned, Query{ .root = direct_excluded }, Oracle.union_excluded });
    var excluded_prepared = try pinned.prepare(gpa, .{ .root = direct_excluded });
    defer excluded_prepared.deinit();
    const excluded_work = try Check.nestedWork(&pinned, &excluded_prepared, std.math.maxInt(usize), std.math.maxInt(usize), null);
    // A work failure after composing physical sets must discard request-local
    // storage. Both parent and child limits still apply to the direct clear path.
    try std.testing.expectError(error.QueryTooComplex, Check.nestedWork(&pinned, &excluded_prepared, excluded_work - 1, excluded_work, null));
    try std.testing.expectError(error.QueryTooComplex, Check.nestedWork(&pinned, &excluded_prepared, excluded_work, excluded_work - 1, null));
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, Check.nestedWork(&pinned, &excluded_prepared, excluded_work, excluded_work, &cancelled));
    cancelled.store(false, .release);
    _ = try Check.nestedWork(&pinned, &excluded_prepared, excluded_work, excluded_work, &cancelled);

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const invalid_optional = Query{ .root = .{ .boolean = .{ .musts = &.{common}, .shoulds = &.{.{ .term = .{ .field = 999, .term = "bad" } }}, .minimum_should_match = 0 } } };
    try std.testing.expectError(error.InvalidQuery, pinned.count(scratch.allocator(), invalid_optional));
    const Provider = struct {
        var calls: usize = 0;
        fn score(_: []const u8, _: zs.similarity.Inputs) f32 {
            calls += 1;
            return 1;
        }
    };
    Provider.calls = 0;
    const custom = Query{ .root = mixed, .similarity = .{ .provider = .{ .name = "count-membership", .requires_ttf = true, .requires_collection_stats = true, .score = Provider.score } } };
    try std.testing.expectEqual(Check.expected(.common, false), try pinned.count(scratch.allocator(), custom));
    try std.testing.expectEqual(@as(usize, 0), Provider.calls);
    var scored = try pinned.searchOwned(gpa, custom, &.{}, 1, null, .{});
    defer scored.deinit();
    try std.testing.expectEqual(@as(f32, 4), scored.page.hits[0].score);
    try std.testing.expect(Provider.calls > 0);

    _ = try writer.deleteQuery(term("kill"));
    try writer.commit();
    var deleted = try writer.reader();
    defer deleted.deinit();
    try Check.run(&deleted, &cases, true);
    try Check.boundedDecode(&deleted, &bounded_cases, true);
    try Check.boundedDecode(&pinned, &bounded_cases, false);
    _ = try Check.measured(&pinned, &mixed_prepared, required_work, null);
    _ = try Check.nestedWork(&pinned, &excluded_prepared, excluded_work, excluded_work, null);
}

test "prefix rewrite supplies complete physical DF across segments and retains TTF fallback" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "alpha alpha");
    try add(&writer, "beta");
    try writer.commit();
    try add(&writer, "alpha alphabet");
    try add(&writer, "beta");
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    const prefix = Node{ .multi_term = .{ .field = 0, .kind = .prefix, .text = "alp" } };
    const query = Query{ .root = .{ .boolean = .{ .shoulds = &.{ prefix, term("alpha").root, prefix } } } };
    const Check = struct {
        fn run(a: std.mem.Allocator, r: *zs.IndexReader, q: Query) !void {
            var p = try r.prepare(a, q);
            defer p.deinit();
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            try std.testing.expectEqual(@as(u64, 2), try r.countPrepared(scratch.allocator(), &p));
            const stats = (try inspectQuery(r, scratch.allocator(), q)).statistics;
            try std.testing.expectEqual(@as(u64, 2), stats.terms.get(.{ .field = 0, .term = "alpha" }).?.doc_freq);
            try std.testing.expectEqual(@as(u64, 1), stats.terms.get(.{ .field = 0, .term = "alphabet" }).?.doc_freq);
            try std.testing.expectEqual(@as(u64, 4), stats.fields[0].documents);
        }
        fn score(_: []const u8, inputs: zs.similarity.Inputs) f32 {
            return if (inputs.terms[0].total_term_freq != null) 1 else 0;
        }
    };
    try Check.run(gpa, &reader, query);
    try allocation_test_mod.checkAllFailures(gpa, Check.run, .{ &reader, query });
    var custom = query;
    custom.similarity.provider = .{ .name = "prefix-ttf", .context = "", .requires_ttf = true, .score = Check.score };
    var ttf = try reader.prepare(gpa, custom);
    defer ttf.deinit();
    var inspected_storage = std.heap.ArenaAllocator.init(gpa);
    defer inspected_storage.deinit();
    const inspected_ttf = try inspectQuery(&reader, inspected_storage.allocator(), custom);
    try std.testing.expectEqual(@as(?u64, 3), inspected_ttf.statistics.terms.get(.{ .field = 0, .term = "alpha" }).?.scoring.terms[0].total_term_freq);
    try std.testing.expectEqual(@as(u64, 3), inspected_ttf.statistics.ttf_cache_hits);
    try std.testing.expectEqual(@as(u64, 2), try reader.countPrepared(inspected_storage.allocator(), &ttf));
    try add(&writer, "alpha");
    try writer.commit();
    try Check.run(gpa, &reader, query);
    var current = try zs.IndexReader.open(gpa, io, path);
    defer current.deinit();
    var latest = try current.prepare(gpa, query);
    defer latest.deinit();
    const inspected_latest = try inspectQuery(&current, inspected_storage.allocator(), query);
    try std.testing.expectEqual(@as(u64, 3), inspected_latest.statistics.terms.get(.{ .field = 0, .term = "alpha" }).?.doc_freq);
    try std.testing.expectEqual(@as(u64, 3), try current.countPrepared(inspected_storage.allocator(), &latest));
}

test "buffered union hands rare competitive tails to WAND without losing page ties" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "title", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..1025) |i| {
        const text = if (i % 257 == 0 or i == 1024) "common rare rare rare" else "common";
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = text }, .{ .field_id = 1, .value = text } } });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const query = Query{ .root = .{ .boolean = .{ .shoulds = &.{ .{ .term = .{ .term = "common" } }, .{ .term = .{ .term = "rare" } } } } } };
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    const expected = try reader.searchExhaustive(storage.allocator(), query, 1025);
    for ([_]usize{ 1, 10, 100 }) |k| {
        var first = try reader.searchOwned(gpa, query, &.{}, k, null, .{});
        defer first.deinit();
        try sameHits(expected[0..k], first.page.hits);
        var second = try reader.searchOwned(gpa, query, &.{}, k, first.page.next, .{});
        defer second.deinit();
        try sameHits(expected[k .. 2 * k], second.page.hits);
        for (expected[0..k], first.page.hits) |want, got| try std.testing.expectEqual(@as(u32, @bitCast(want.score)), @as(u32, @bitCast(got.score)));
    }
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(gpa, query, &.{}, 1, null, .{ .max_matches = 1 }));
    var recovered = try reader.searchOwned(gpa, query, &.{}, 1, null, .{});
    defer recovered.deinit();
    try sameHits(expected[0..1], recovered.page.hits);
}

test "explain preserves target child facts before AND movement and highlight gates projection" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .offsets = true });
    var writer = try zs.IndexWriter.create(gpa, io, fixture.path(), &schema);
    defer writer.deinit();
    try add(&writer, "alpha alpha beta");
    try add(&writer, "beta gamma");
    try add(&writer, "alpha gamma");
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, fixture.path());
    defer reader.deinit();
    const address = zs.explanation.Address{ .segment_ord = 0, .doc_id = 0 };
    const alpha = term("alpha").root;
    const gamma = term("gamma").root;
    for ([_]Query{
        .{ .root = .{ .boolean = .{ .musts = &.{ alpha, gamma } } } },
        .{ .root = .{ .boolean = .{ .musts = &.{ term("absent").root, alpha } } } },
        .{ .root = .{ .boolean = .{ .shoulds = &.{ alpha, gamma }, .minimum_should_match = 2 } } },
        .{ .root = .{ .boolean = .{ .musts = &.{term("beta").root}, .must_nots = &.{alpha} } } },
    }, 0..) |query, index| {
        var tree = try reader.explain(gpa, query, address, .{});
        defer tree.deinit();
        try std.testing.expect(!tree.root.matched);
        const child = tree.root.details[if (index == 1 or index == 3) @as(usize, 1) else 0];
        try std.testing.expect(child.matched and child.value > 0);
        // alpha has frequency two at the target, one at a later AND match.
        try std.testing.expectEqual(@as(f32, 2), child.details[1].details[0].value);
        var projected = try reader.highlight(gpa, query, address, 0, .{ .max_ranges = 1 });
        defer projected.deinit();
        try std.testing.expect(!projected.matched and projected.ranges.len == 0);
    }
    const optional = Node{ .boolean = .{ .musts = &.{alpha}, .shoulds = &.{term("beta").root} } };
    for ([_]Node{
        optional,
        .{ .constant_score = &optional },
        .{ .boost = .{ .query = &optional, .factor = 0 } },
        .{ .disjunction_max = .{ .queries = &.{ alpha, gamma }, .tie_breaker = 0.2 } },
        .{ .blended_terms = .{ .field = 0, .terms = &.{ .{ .term = "alpha", .boost = 2 }, .{ .term = "absent" }, .{ .term = "beta" } } } },
    }) |node| {
        const query = Query{ .root = node };
        var tree = try reader.explain(gpa, query, address, .{});
        defer tree.deinit();
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const hits = try reader.searchExhaustive(arena.allocator(), query, 10);
        var found = false;
        for (hits) |hit| if (hit.doc_id == 0) {
            found = true;
            try std.testing.expect(tree.root.matched);
            try std.testing.expectApproxEqAbs(hit.score, tree.root.value, 0.00001);
        };
        try std.testing.expect(found);
    }
    const phrase = Node{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "alpha" } } };
    var excluded = try reader.highlight(gpa, .{ .root = .{ .boolean = .{ .musts = &.{phrase}, .must_nots = &.{term("beta").root} } } }, address, 0, .{ .max_ranges = 1 });
    defer excluded.deinit();
    try std.testing.expect(!excluded.matched and excluded.ranges.len == 0);
}

test "paged collection cleans up every allocation failure including continuation validation" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = try pageSchema();
    defer schema.deinit();
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    for (0..3) |i| {
        var value: [20]u8 = undefined;
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "alpha" }, .{ .field_id = 2, .value = try std.fmt.bufPrint(&value, "{d}", .{i}) }, .{ .field_id = 3, .value = "1" }, .{ .field_id = 4, .value = "-1.5" } } });
    }
    try w.commit();
    try allocation_test_mod.checkAllFailures(gpa, pagingAllocationTrial, .{path});
}

test "regex query/parser exact ordering, prefilters, deletion update NRT merge and immutable snapshots" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "id", .type = .string });
    _ = try schema.addField(.{ .name = "tag", .type = .string });
    _ = try schema.addField(.{ .name = "embedding", .type = .vector, .dimensions = 2, .metric = .dot });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    for ([_][]const u8{ "alpha common", "alpine common", "가나 common", "beta common", "alpha common" }, 0..) |body, i| {
        const ids = [_][]const u8{ "A", "B", "C", "D", "E" };
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = body }, .{ .field_id = 1, .value = ids[i] }, .{ .field_id = 2, .value = if (i < 2) "Denied" else "Allowed" } }, .vectors = &.{.{ .field_id = 3, .values = &.{ if (i < 2) 100 else 1, 0 } }} });
        if (i == 1) try w.commit();
    }
    try w.commit();
    var old = try zs.IndexReader.open(gpa, io, path);
    defer old.deinit();
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    try assertRegexPhase(&old, arena, &.{ "A", "B", "C", "E" });
    const filter = try zs.query_parser.parse(arena, &schema, "tag:/Allow.*/");
    try expectHitIds(&old, arena, try old.searchFiltered(arena, term("common"), 2, filter), &.{ "C", "D" });
    try expectHitIds(&old, arena, try old.knn(arena, 3, &.{ 1, 0 }, 2, filter), &.{ "C", "D" });
    try expectHitIds(&old, arena, try old.hybrid(arena, term("common"), 3, &.{ 1, 0 }, 2, filter, .{ .lexical_candidates = 2, .vector_candidates = 2 }), &.{ "C", "D" });
    const malformed = Query{ .root = .{ .multi_term = .{ .field = 0, .kind = .regex, .text = "[z-a]" } } };
    try std.testing.expectError(error.InvalidQuery, old.search(arena, malformed, 0));
    try std.testing.expectError(error.InvalidQuery, old.knn(arena, 3, &.{ 1, 0 }, 0, malformed));
    try std.testing.expectError(error.InvalidQuery, old.hybrid(arena, malformed, 3, &.{ 1, 0 }, 0, filter, .{}));
    const lowcap = Query{ .root = .{ .multi_term = .{ .field = 0, .kind = .regex, .text = ".*", .max_expansions = 1 } } };
    try std.testing.expectError(error.TooManyTerms, old.search(arena, lowcap, 0));
    const invalid_parser = [_][]const u8{ "body:/alpha", "embedding:/x/", "no_field:/a/" };
    for (invalid_parser) |raw| {
        _ = zs.query_parser.parse(arena, &schema, raw) catch continue;
        return error.AcceptedInvalidRegexParser;
    }
    const boost = try zs.query_parser.parse(arena, &schema, "body:/alpha/^2");
    for (try old.search(arena, boost, 10)) |hit| try std.testing.expectEqual(@as(f32, 2), hit.score);
    const predefined = try zs.query_parser.parse(arena, &schema, "body:/\\D/");
    try std.testing.expectEqualStrings("\\D", predefined.root.multi_term.text);
    const quoted_slash = try zs.query_parser.parse(arena, &schema, "body:/\"A/B\"/");
    try std.testing.expectEqualStrings("\"a/b\"", quoted_slash.root.multi_term.text);
    const quoted_escape = try zs.query_parser.parse(arena, &schema, "body:/\"\\D\"/");
    try std.testing.expectEqualStrings("\"\\d\"", quoted_escape.root.multi_term.text);
    const deleted = try zs.query_parser.parse(arena, &schema, "id:/A/");
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(deleted));
    var nrt = try w.reader();
    defer nrt.deinit();
    try assertRegexPhase(&nrt, arena, &.{ "B", "C", "E" });
    try assertRegexPhase(&old, arena, &.{ "A", "B", "C", "E" });
    try std.testing.expectEqual(@as(usize, 1), try w.updateEncodedDocument("id", "B", .{ .fields = &.{ .{ .field_id = 0, .value = "beta common" }, .{ .field_id = 1, .value = "B" }, .{ .field_id = 2, .value = "Allowed" } }, .vectors = &.{.{ .field_id = 3, .values = &.{ 1, 0 } }} }));
    try w.commit();
    var newer = try zs.IndexReader.open(gpa, io, path);
    defer newer.deinit();
    try assertRegexPhase(&newer, arena, &.{ "C", "E" });
    try w.optimize();
    try std.testing.expect(try newer.refresh());
    try assertRegexPhase(&newer, arena, &.{ "C", "E" });
    try assertRegexPhase(&nrt, arena, &.{ "B", "C", "E" });
    try zs.integrity.checkIndex(gpa, io, path);
}

test "fuzzy top-term rewrites blend global stats, filter and preserve delete update NRT merge" {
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
    const bodies = [_][]const u8{ "alpha alpha alpha", "alpha alhpa", "alphb", "alhpa alhpa", "alpha alphc", "abc", "ab" };
    const names = [_][]const u8{ "A", "B", "C", "D", "E", "F", "G" };
    for (bodies, names, 0..) |body, id, i| {
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = body }, .{ .field_id = 1, .value = id }, .{ .field_id = 2, .value = if (i < 2) "Denied" else "Allowed" } }, .vectors = &.{.{ .field_id = 3, .values = &.{ if (i < 2) 100 else 1, 0 } }} });
        if (i == 2) try writer.commit();
    }
    try writer.commit();
    var old = try zs.IndexReader.open(gpa, io, path);
    defer old.deinit();
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    try fuzzyState(&old, arena);
    var parser_options = zs.query_parser.Options{ .fuzzy_rewrite = .top_terms_blended };
    parser_options.fuzzy_max_expansions = 3;
    const parsed = try zs.query_parser.parseWithOptions(arena, &schema, "body:alpha~1", parser_options);
    try sameHits(try old.search(arena, fuzzyPolicy(.top_terms_blended, 3), 100), try old.search(arena, parsed, 100));
    parser_options.fuzzy_max_expansions = 0;
    try std.testing.expectError(error.QueryTooComplex, zs.query_parser.parseWithOptions(arena, &schema, "body:alpha~1", parser_options));
    const blended = fuzzyPolicy(.top_terms_blended, 3);
    const filter = try zs.query_parser.parse(arena, &schema, "tag:Allowed");
    // Blending gives all three terms df=3 over 7 docs / 12 body tokens.
    // E's exact alpha has weight 1; D/C's fuzzy variants have weight 0.5.
    // Independent BM25 arithmetic makes E > D > C, even after filtering.
    const allowed = try old.searchFiltered(arena, blended, 3, filter);
    try std.testing.expectEqual(@as(usize, 3), allowed.len);
    const expected_ids = [_][]const u8{ "E", "D", "C" };
    const frequencies = [_]f32{ 1, 2, 1 };
    const lengths = [_]f32{ 2, 2, 1 };
    const weights = [_]f32{ 1, 0.5, 0.5 };
    const idf: f32 = @log(@as(f32, 1) + @as(f32, 4.5) / 3.5);
    for (allowed, expected_ids, frequencies, lengths, weights) |hit, id, frequency, length, weight| {
        try expectHitIds(&old, arena, &.{hit}, &.{id});
        const tf = frequency * 2.2 / (frequency + 1.2 * (0.25 + 0.75 * length / (@as(f32, 12) / 7)));
        try std.testing.expectApproxEqAbs(idf * tf * weight, hit.score, 0.00001);
    }
    try expectHitIds(&old, arena, try old.searchFiltered(arena, blended, 2, filter), &.{ "D", "E" });

    const lexicalOnly = Query{ .root = .{ .boolean = .{ .musts = &.{ blended.root, .{ .boost = .{ .query = &filter.root, .factor = 0 } } } } } };
    try sameHits(try old.searchFiltered(arena, blended, 2, filter), try old.search(arena, lexicalOnly, 2));
    const hybrid = try old.hybrid(arena, blended, 3, &.{ 1, 0 }, 2, filter, .{ .lexical_candidates = 2, .vector_candidates = 2 });
    try std.testing.expectEqual(@as(usize, 2), hybrid.len);
    for (hybrid) |hit| {
        var tags: usize = 0;
        for (try old.storedFieldsEncoded(arena, hit)) |field| if (field.field_id == 2) {
            tags += 1;
            try std.testing.expectEqualStrings("Allowed", field.value);
        };
        try std.testing.expectEqual(@as(usize, 1), tags);
    }
    const zero = Query{ .root = .{ .multi_term = .{ .field = 0, .kind = .fuzzy, .text = "abcd", .max_edits = 2, .rewrite = .top_terms_blended, .max_expansions = 10 } } };
    const zeros = try old.search(arena, zero, 100);
    try expectHitIds(&old, arena, zeros, &.{ "F", "G" });
    for (zeros) |hit| for (try old.storedFieldsEncoded(arena, hit)) |field| if (field.field_id == 1 and std.mem.eql(u8, field.value, "G")) try std.testing.expect(hit.score > 0);
    _ = try writer.deleteExactTerm("id", "A");
    var nrt = try writer.reader();
    defer nrt.deinit();
    try fuzzyState(&nrt, arena);
    try fuzzyState(&old, arena);
    _ = try writer.updateEncodedDocument("id", "B", .{ .fields = &.{ .{ .field_id = 0, .value = "beta" }, .{ .field_id = 1, .value = "B" }, .{ .field_id = 2, .value = "Allowed" } }, .vectors = &.{.{ .field_id = 3, .values = &.{ 1, 0 } }} });
    try writer.commit();
    var newer = try zs.IndexReader.open(gpa, io, path);
    defer newer.deinit();
    try fuzzyState(&newer, arena);
    try writer.optimize();
    _ = try newer.refresh();
    try fuzzyState(&newer, arena);
    try fuzzyState(&old, arena);
    try fuzzyState(&nrt, arena);
    const invalid = [_]Node{ .{ .blended_terms = .{ .field = 99, .terms = &.{} } }, .{ .blended_terms = .{ .field = 0, .terms = &.{.{ .term = "alpha", .boost = -1 }} } }, .{ .blended_terms = .{ .field = 0, .terms = &.{.{ .term = "alpha", .boost = std.math.inf(f32) }} } }, .{ .blended_terms = .{ .field = 0, .terms = &.{.{ .term = "\xff" }} } }, .{ .blended_terms = .{ .field = 0, .terms = &.{.{ .term = "alpha" }}, .prepared = .{ .doc_freq = 1, .documents = 1, .total_tokens = 1 } } } };
    for (invalid) |node| try std.testing.expectError(error.InvalidQuery, newer.search(arena, .{ .root = node }, 0));
    try zs.integrity.checkIndex(gpa, io, path);
}

test "fuzzy rewrite candidate replacement and scorer allocation failures retain reader ownership" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "alhpa");
    try writer.commit();
    try add(&writer, "alpha");
    try writer.commit();
    try allocation_test_mod.checkAllFailures(gpa, allocatedFuzzyPolicies, .{path});
}

test "query core bundle prepared allocation failure releases owned storage" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "a a b");
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    const Operation = struct {
        fn run(allocator: std.mem.Allocator, r: *zs.IndexReader) !void {
            const terms = [_]zs.spans.Source{ .{ .term = "a" }, .{ .term = "b" } };
            const branches = [_]Node{
                .{ .interval = .{ .field = 0, .source = zs.intervals.ordered(&terms) } },
                .{ .span = .{ .field = 0, .source = .{ .near = .{ .sources = &terms, .slop = 1 } } } },
                term("a").root,
            };
            var prepared = try r.prepare(allocator, .{ .root = .{ .disjunction_max = .{ .queries = &branches, .tie_breaker = 0.2 } } });
            defer prepared.deinit();
            var state = std.heap.ArenaAllocator.init(allocator);
            defer state.deinit();
            const hits = try r.searchPrepared(state.allocator(), &prepared, 1);
            try std.testing.expectEqual(@as(usize, 1), hits.len);
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, Operation.run, .{&reader});
}

test "constant term union preserves duplicate membership pages deletion snapshots and allocation failure" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..520) |i| {
        try add(&writer, switch (i % 4) {
            0 => "alpha beta kill",
            1 => "alpha",
            2 => "beta",
            else => "other",
        });
        if (i == 259) try writer.commit();
    }
    try writer.commit();
    var before = try writer.reader();
    defer before.deinit();
    const alpha = term("alpha").root;
    const beta = term("beta").root;
    const either = Node{ .boolean = .{ .shoulds = &.{ alpha, beta, alpha } } };
    const query = Query{ .root = .{ .constant_score = &either } };
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    const a = storage.allocator();
    try std.testing.expectEqual(@as(u64, 390), try before.count(a, query));
    const nested = Query{ .root = .{ .boolean = .{ .shoulds = &.{
        either, .{ .boost = .{ .query = &alpha, .factor = 0 } }, .{ .constant_score = &beta },
    } } } };
    var prepared_union = try before.prepare(gpa, nested);
    defer prepared_union.deinit();
    try std.testing.expectEqual(@as(u64, 390), try before.countPrepared(a, &prepared_union));
    const nested_constant = Query{ .root = .{ .constant_score = &nested.root } };
    const nested_hits = try before.search(a, nested_constant, 17);
    try std.testing.expectEqual(@as(usize, 17), nested_hits.len);
    for (nested_hits) |hit| try std.testing.expectEqual(@as(f32, 1), hit.score);
    const CountAllocationCase = struct {
        fn run(allocator: std.mem.Allocator, reader: *zs.IndexReader, q: Query) !void {
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            try std.testing.expectEqual(@as(u64, 390), try reader.count(scratch.allocator(), q));
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, CountAllocationCase.run, .{ &before, nested });
    const both_terms = Query{ .root = .{ .boolean = .{ .shoulds = &.{ alpha, beta }, .minimum_should_match = 2 } } };
    try std.testing.expectEqual(@as(u64, 130), try before.count(a, both_terms));
    var bounded = try before.searchOwned(gpa, query, &.{}, 17, null, .{ .max_matches = 40 });
    defer bounded.deinit();
    try std.testing.expectEqual(@as(usize, 17), bounded.page.hits.len);
    var bounded_next = try before.searchOwned(gpa, query, &.{}, 17, bounded.page.next, .{ .max_matches = 40 });
    defer bounded_next.deinit();
    try std.testing.expectEqual(@as(u32, 22), bounded_next.page.hits[0].doc_id);

    var after_cursor: ?zs.search.PageCursor = null;
    var seen: usize = 0;
    while (true) {
        const page = try before.searchPage(a, query, &.{}, 17, after_cursor);
        for (page.hits) |hit| {
            const expected = seen + seen / 3;
            try std.testing.expectEqual(@as(u32, @intCast(expected / 260)), hit.segment_ord);
            try std.testing.expectEqual(@as(u32, @intCast(expected % 260)), hit.doc_id);
            try std.testing.expectEqual(@as(f32, 1), hit.score);
            seen += 1;
        }
        if (page.hits.len < 17 or page.next == null) break;
        after_cursor = page.next;
    }
    try std.testing.expectEqual(@as(usize, 390), seen);
    const AllocationCase = struct {
        fn run(allocator: std.mem.Allocator, reader: *zs.IndexReader, q: Query) !void {
            var result = try reader.searchOwned(allocator, q, &.{}, 17, null, .{ .max_bytes = 64 * 1024 });
            defer result.deinit();
            try std.testing.expectEqual(@as(usize, 17), result.page.hits.len);
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, AllocationCase.run, .{ &before, query });
    try std.testing.expectEqual(@as(usize, 130), try writer.deleteQuery(term("kill")));
    try writer.commit();
    var deleted = try writer.reader();
    defer deleted.deinit();
    try std.testing.expectEqual(@as(u64, 260), try deleted.count(a, query));
    try std.testing.expectEqual(@as(u64, 260), try deleted.count(a, nested));
    try std.testing.expectEqual(@as(u64, 390), try before.countPrepared(a, &prepared_union));
    try std.testing.expectEqual(@as(u64, 390), try before.count(a, query));
    try writer.optimize();
    var merged = try writer.reader();
    defer merged.deinit();
    try std.testing.expectEqual(@as(u64, 260), try merged.count(a, query));
}

test "nested term unions preserve grouped scores boundaries deletion and failure" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..521) |i| {
        try add(&writer, if (i % 7 == 0) "alpha alpha beta kill" else if (i % 3 == 0) "beta gamma" else "alpha filler");
        if (i == 256) try writer.commit();
    }
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    const alpha = term("alpha").root;
    const beta = term("beta").root;
    const gamma = term("gamma").root;
    const left = Node{ .boolean = .{ .shoulds = &.{ alpha, beta } } };
    const right = Node{ .boolean = .{ .shoulds = &.{ beta, gamma } } };
    const Check = struct {
        fn run(allocator: std.mem.Allocator, reader: *zs.IndexReader, l: Node, r: Node) !void {
            var storage = std.heap.ArenaAllocator.init(allocator);
            defer storage.deinit();
            const a = storage.allocator();
            const lh = try reader.searchExhaustive(a, .{ .root = l }, 600);
            const rh = try reader.searchExhaustive(a, .{ .root = r }, 600);
            for ([_]u32{ 1, 2 }) |minimum| {
                const query = Query{ .root = .{ .boolean = .{ .shoulds = &.{ l, r }, .minimum_should_match = minimum } } };
                var oracle = zs.search.TopKCollector.init(a, 600);
                for (lh) |hit| {
                    var expected = hit;
                    var found = false;
                    for (rh) |other| if (hit.segment_ord == other.segment_ord and hit.doc_id == other.doc_id) {
                        expected.score += other.score;
                        found = true;
                        break;
                    };
                    if (minimum == 1 or found) try oracle.push(expected);
                }
                if (minimum == 1) for (rh) |hit| {
                    var found = false;
                    for (lh) |other| if (hit.segment_ord == other.segment_ord and hit.doc_id == other.doc_id) {
                        found = true;
                        break;
                    };
                    if (!found) try oracle.push(hit);
                };
                const expected = try oracle.results();
                for ([_]usize{ 1, 10, 129, 600 }) |k| {
                    var result = try reader.searchOwned(allocator, query, &.{}, k, null, .{});
                    defer result.deinit();
                    const want = expected[0..@min(k, expected.len)];
                    try std.testing.expectEqual(want.len, result.page.hits.len);
                    for (want, result.page.hits) |w, got| {
                        try std.testing.expectEqual(w.doc_id, got.doc_id);
                        try std.testing.expectEqual(w.segment_ord, got.segment_ord);
                        try std.testing.expectEqual(@as(u32, @bitCast(w.score)), @as(u32, @bitCast(got.score)));
                    }
                }
            }
        }
    };
    try Check.run(gpa, &pinned, left, right);
    // Continue across multiple accumulation windows with a minimum group count.
    // A retained cursor must produce exactly the remaining exhaustive ranking.
    {
        const query = Query{ .root = .{ .boolean = .{ .shoulds = &.{ left, right }, .minimum_should_match = 2 } } };
        var storage = std.heap.ArenaAllocator.init(gpa);
        defer storage.deinit();
        const expected = try pinned.searchExhaustive(storage.allocator(), query, 600);
        var previous: ?zs.collection.Result = null;
        defer if (previous) |*result| result.deinit();
        var offset: usize = 0;
        while (true) {
            const result = try pinned.searchOwned(gpa, query, &.{}, 37, if (previous) |value| value.page.next else null, .{});
            if (previous) |*old| old.deinit();
            previous = result;
            const want = expected[offset..@min(offset + 37, expected.len)];
            try sameHits(want, result.page.hits);
            for (want, result.page.hits) |w, got| try std.testing.expectEqual(@as(u32, @bitCast(w.score)), @as(u32, @bitCast(got.score)));
            offset += want.len;
            if (want.len < 37) break;
        }
        try std.testing.expectEqual(expected.len, offset);
        try std.testing.expectError(error.QueryTooComplex, pinned.searchOwned(gpa, query, &.{}, 37, null, .{ .max_work = 1 }));
        var cancelled = std.atomic.Value(bool).init(true);
        try std.testing.expectError(error.SearchCancelled, pinned.searchOwned(gpa, query, &.{}, 37, null, .{ .cancelled = &cancelled }));
    }

    // Exercise importing an already flattened group and the larger pivot-order
    // path while retaining an independently collected group-score oracle.
    const repeated = @as([20]Node, @splat(left));
    const deep = Node{ .boolean = .{ .shoulds = &repeated } };
    try Check.run(gpa, &pinned, deep, right);

    try allocation_test_mod.checkAllFailures(gpa, Check.run, .{ &pinned, left, right });
    _ = try writer.deleteQuery(term("kill"));
    try writer.commit();
    var deleted = try writer.reader();
    defer deleted.deinit();
    try Check.run(gpa, &deleted, left, right);
    try Check.run(gpa, &pinned, left, right);
}

test "two field block bounds retain required intersections and rare contributors" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "title", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..1025) |i| {
        const body = if (i < 8 or i % 3 == 0) "common shared" else "common filler";
        const title = if (i % 129 == 0) "common shared" else if (i < 8 or i % 3 == 1) "filler shared" else "filler filler";
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = body }, .{ .field_id = 1, .value = title } } });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    for ([_][]const u8{ "common", "shared" }) |text| {
        const query = Query{ .root = .{ .term = .{ .term = text } } };
        const expected = try reader.searchExhaustive(storage.allocator(), query, 1025);
        try std.testing.expectEqual(@as(usize, if (std.mem.eql(u8, text, "common")) 1025 else 686), expected.len);
        for ([_]usize{ 1, 10, 100 }) |k| {
            var first = try reader.searchOwned(gpa, query, &.{}, k, null, .{ .exact_count = true });
            defer first.deinit();
            try sameHits(expected[0..k], first.page.hits);
            try std.testing.expectEqual(@as(u64, expected.len), first.total_hits.?);
            // Exact count consumes every match; competitive skipping belongs
            // to the separate top-only request, not this complete collector.
            try std.testing.expectEqual(expected.len, first.matches);
            if (k == 1) {
                var top = try reader.searchOwned(gpa, query, &.{}, k, null, .{});
                defer top.deinit();
                try sameHits(expected[0..k], top.page.hits);
                try std.testing.expectEqual(@as(u32, @bitCast(expected[0].score)), @as(u32, @bitCast(top.page.hits[0].score)));
                try std.testing.expect(top.matches < expected.len / 2);
            }
            var second = try reader.searchOwned(gpa, query, &.{}, k, first.page.next, .{});
            defer second.deinit();
            try sameHits(expected[k .. 2 * k], second.page.hits);
            for (expected[0..k], first.page.hits) |want, got| try std.testing.expectEqual(@as(u32, @bitCast(want.score)), @as(u32, @bitCast(got.score)));
            for (expected[k .. 2 * k], second.page.hits) |want, got| try std.testing.expectEqual(@as(u32, @bitCast(want.score)), @as(u32, @bitCast(got.score)));
        }
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(gpa, query, &.{}, 1, null, .{ .max_work = 1 }));
        var recovered = try reader.searchOwned(gpa, query, &.{}, 1, null, .{});
        defer recovered.deinit();
        try sameHits(expected[0..1], recovered.page.hits);
    }
}

test "count union runs preserve overlaps block boundaries deletions and snapshots" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, fixture.path(), &schema);
    defer writer.deinit();
    // The segment bitmap exceeds two leaf states, selecting the public merge
    // path. Long exclusive runs alternate with shared rows and empty tails.
    var expected: u64 = 0;
    var removed: u64 = 0;
    for (0..40000) |id| {
        const alpha = id < 257 or (id >= 600 and id < 850);
        const beta = (id >= 128 and id < 600) or id == 849 or id == 10000;
        const kill = id % 7 == 0;
        const body = if (alpha and beta)
            (if (kill) "alpha beta kill" else "alpha beta")
        else if (alpha)
            (if (kill) "alpha kill" else "alpha")
        else if (beta)
            (if (kill) "beta kill" else "beta")
        else
            "other";
        try add(&writer, body);
        if (alpha or beta) {
            expected += 1;
            removed += @intFromBool(kill);
        }
    }
    try writer.commit();
    var before = try writer.reader();
    defer before.deinit();
    const query = Query{ .root = .{ .boolean = .{ .shoulds = &.{ term("alpha").root, term("beta").root } } } };
    var memory = std.heap.ArenaAllocator.init(gpa);
    defer memory.deinit();
    try std.testing.expectEqual(expected, try before.count(memory.allocator(), query));
    _ = try writer.deleteQuery(term("kill"));
    try writer.commit();
    var after = try writer.reader();
    defer after.deinit();
    try std.testing.expectEqual(expected - removed, try after.count(memory.allocator(), query));
    try std.testing.expectEqual(expected, try before.count(memory.allocator(), query));
}

test "parser groups, slop, wildcard, fuzzy, ranges and missing field semantics" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "price", .type = .i64 });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    for ([_][]const u8{ "alpha beta", "beta alpha", "alpha gap beta", "gamma" }, 0..) |text, i| {
        if (i == 3) {
            try add(&w, text);
            continue;
        }
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = text }, .{ .field_id = 1, .value = if (i == 0) "-5" else "0" } } });
    }
    try w.commit();
    var r = try zs.IndexReader.open(gpa, io, path);
    defer r.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { input: []const u8, ids: []const u32 };
    for ([_]Case{
        .{ .input = "body:(alpha AND beta) OR gamma", .ids = &.{ 0, 1, 2, 3 } },
        .{ .input = "alpha AND NOT gap", .ids = &.{ 0, 1 } },
        .{ .input = "+alpha beta", .ids = &.{ 0, 1, 2 } },
        .{ .input = "body:\"alpha beta\"", .ids = &.{0} },
        .{ .input = "body:\"alpha beta\"~1", .ids = &.{ 0, 2 } },
        .{ .input = "body:\"alpha beta\"~2", .ids = &.{ 0, 1, 2 } },
        .{ .input = "body:alp*", .ids = &.{ 0, 1, 2 } },
        .{ .input = "body:alhpa~1", .ids = &.{ 0, 1, 2 } },
        .{ .input = "body:[alpha TO beta]", .ids = &.{ 0, 1, 2 } },
        .{ .input = "price:[-5 TO 0]", .ids = &.{ 0, 1, 2 } },
        .{ .input = "price:{-5 TO 1}", .ids = &.{ 1, 2 } },
        .{ .input = "price:*", .ids = &.{ 0, 1, 2 } },
        .{ .input = "price:[0 TO 0]", .ids = &.{ 1, 2 } },
        .{ .input = "*:*", .ids = &.{ 0, 1, 2, 3 } },
    }) |case| {
        const q = try zs.query_parser.parse(arena, &r.schema, case.input);
        try std.testing.expectEqual(@as(u64, @intCast(case.ids.len)), try r.count(arena, q));
        const found = try r.search(arena, q, 10);
        try sameHits(found, try r.searchExhaustive(arena, q, 10));
        try std.testing.expectEqual(case.ids.len, found.len);
        var ids: [4]u32 = undefined;
        for (found, 0..) |hit, i| {
            try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
            ids[i] = hit.doc_id;
        }
        std.mem.sort(u32, ids[0..found.len], {}, std.sort.asc(u32));
        try std.testing.expectEqualSlices(u32, case.ids, ids[0..found.len]);
    }
    const boosted = try zs.query_parser.parse(arena, &r.schema, "body:alpha^3");
    const base = try zs.query_parser.parse(arena, &r.schema, "body:alpha");
    try std.testing.expectApproxEqAbs((try r.search(arena, base, 10))[0].score * 3, (try r.search(arena, boosted, 10))[0].score, 0.000001);
    try std.testing.expectError(error.InvalidQuery, zs.query_parser.parse(arena, &r.schema, "alpha AND"));
    try std.testing.expectError(error.InvalidQuery, zs.query_parser.parse(arena, &r.schema, "(alpha"));
    try std.testing.expectError(error.UnknownField, zs.query_parser.parse(arena, &r.schema, "unknown:alpha"));
    const sorted = try r.searchSorted(arena, .{ .root = .match_all }, .{ .field = 1 }, 10);
    try std.testing.expectEqual(@as(u32, 0), sorted[0].doc_id);
    try std.testing.expectEqual(@as(u32, 3), sorted[3].doc_id);
}

test "parser escaped wildcard scoring range normalization and invalid UTF8 are explicit" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "key", .type = .text, .analyzer = "keyword" });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "A*B A?B" }, .{ .field_id = 1, .value = "A*B" } } });
    try w.commit();
    var r = try w.reader();
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "body:A\\*B", "body:A\\?B" }) |input| {
        const query = try zs.query_parser.parse(a, &r.schema, input);
        try std.testing.expect(query.root == .term);
        try sameHits(try r.search(a, query, 10), try r.search(a, .{ .root = .{ .term = query.root.term } }, 10));
    }
    const range = try zs.query_parser.parse(a, &r.schema, "body:[A\\*B TO ZZZ]");
    try std.testing.expectEqualStrings("a*b", range.root.multi_term.text);
    try std.testing.expectEqualStrings("zzz", range.root.multi_term.upper);
    try std.testing.expectEqual(@as(u64, 1), try r.count(a, range));
    const keyword = try zs.query_parser.parse(a, &r.schema, "key:[A\\*B TO ZZZ]");
    try std.testing.expectEqualStrings("A*B", keyword.root.multi_term.text);
    try std.testing.expectEqualStrings("ZZZ", keyword.root.multi_term.upper);
    try std.testing.expectEqual(@as(u64, 1), try r.count(a, keyword));
    try std.testing.expectError(error.InvalidUtf8, zs.query_parser.parse(a, &r.schema, "\xffalpha"));
}

test "quoted single tokens match keyword and positionless fields and mixed ranges preserve endpoints" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .string, .positions = false });
    _ = try schema.addField(.{ .name = "body", .type = .text, .positions = false });
    _ = try schema.addField(.{ .name = "number", .type = .i64 });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    for ([_][]const u8{ "-1", "0", "1" }) |value| try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "Allowed" }, .{ .field_id = 1, .value = "ALPHA" }, .{ .field_id = 2, .value = value } } });
    try w.commit();
    var r = try w.reader();
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "key:\"Allowed\"", "body:\"ALPHA\"", "key:\"Allowed\"~2" }) |text| {
        const query = try zs.query_parser.parse(a, &r.schema, text);
        try std.testing.expectEqual(@as(u64, 3), try r.count(a, query));
        try std.testing.expect(query.root == .term);
    }
    try std.testing.expectEqual(@as(u64, 3), try r.count(a, .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{"Allowed"} } } }));
    try std.testing.expectEqual(@as(u64, 0), try r.count(a, .{ .root = .{ .phrase = .{ .terms = &.{"Allowed"} } } }));
    try std.testing.expectEqual(@as(u64, 3), try r.count(a, .{ .root = .{ .phrase = .{ .terms = &.{"alpha"} } } }));
    try std.testing.expectEqual(@as(u64, 2), try r.count(a, try zs.query_parser.parse(a, &r.schema, "number:[-1 TO 1}")));
    try std.testing.expectEqual(@as(u64, 2), try r.count(a, try zs.query_parser.parse(a, &r.schema, "number:{-1 TO 1]")));
    try std.testing.expectEqual(@as(u64, 0), try r.count(a, try zs.query_parser.parse(a, &r.schema, "number:{9223372036854775807 TO *]")));
}

test "query core bundle smoke connects prepared stats dismax spans minimal intervals and matching ranges" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "a a b");
    try writer.commit();
    try add(&writer, "a b a b");
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const a = term("a");
    var prepared = try reader.prepare(gpa, a);
    defer prepared.deinit();
    try sameHits(try reader.search(arena, a, 10), try reader.searchPrepared(arena, &prepared, 10));
    try std.testing.expectEqual(@as(u64, 2), try reader.countPrepared(arena, &prepared));
    try sameHits(try reader.searchPrepared(arena, &prepared, 10), try reader.searchExhaustivePrepared(arena, &prepared, 10));
    try std.testing.expectEqual(@as(usize, 1), (try reader.searchPagePrepared(arena, &prepared, &.{}, 1, null)).hits.len);
    const children = [_]Node{ a.root, term("b").root };
    const dismax = Query{ .root = .{ .disjunction_max = .{ .queries = &children, .tie_breaker = 0.5 } } };
    try std.testing.expectEqual(@as(usize, 2), (try reader.search(arena, dismax, 10)).len);
    const sources = [_]zs.spans.Source{ .{ .term = "a" }, .{ .term = "b" } };
    const span = Query{ .root = .{ .span = .{ .field = 0, .source = .{ .near = .{ .sources = &sources, .ordered = true, .slop = 1 } } } } };
    const span_ranges = try reader.matchingIntervals(arena, span, .{ .segment_ord = 0, .doc_id = 0, .score = 0 });
    try std.testing.expectEqual(@as(usize, 2), span_ranges.len);
    const interval = Query{ .root = .{ .interval = .{ .field = 0, .source = zs.intervals.ordered(&sources) } } };
    const ranges = try reader.matchingIntervals(arena, interval, .{ .segment_ord = 0, .doc_id = 0, .score = 0 });
    try std.testing.expectEqual(@as(usize, 1), ranges.len);
    try std.testing.expectEqual(@as(u32, 1), ranges[0].start);
    try std.testing.expectEqual(@as(u32, 3), ranges[0].end);
    const repeated = [_]zs.spans.Source{ .{ .term = "a" }, .{ .term = "a" } };
    const repeat_query = Query{ .root = .{ .interval = .{ .field = 0, .source = zs.intervals.unordered(&repeated) } } };
    try std.testing.expectEqual(@as(u64, 2), try reader.count(arena, repeat_query));
    const byte_limited = Query{ .root = .{ .span = .{ .field = 0, .source = sources[0], .max_bytes = 1 } } };
    try std.testing.expectError(error.QueryTooComplex, reader.search(arena, byte_limited, 1));
    _ = try writer.deleteExactTerm("body", "a");
    try writer.commit();
    try std.testing.expect(try reader.refresh());
    try std.testing.expectError(error.StalePreparedQuery, reader.searchPrepared(arena, &prepared, 0));
}

test "phrase intersection skips disjoint lead ranges within a work budget" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..5000) |i| try add(&writer, if (i == 4000) "alpha beta" else if (i < 1000) "alpha filler" else if (i >= 2000) "beta filler" else "filler");
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const query = Query{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } } };
    var result = try reader.searchOwned(gpa, query, &.{}, 10, null, .{ .max_work = 1500 });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.page.hits.len);
    try std.testing.expectEqual(@as(u32, 4000), result.page.hits[0].doc_id);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    try std.testing.expectEqual(@as(u64, 1), try reader.count(scratch.allocator(), query));
}

test "global BM25 and safe pruning across segments, later high score blocks and sparse fields" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "title", .type = .text, .analyzer = "whitespace" });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    for (0..300) |i| {
        try add(&w, if (i < 260) "alpha beta filler filler filler filler" else "alpha alpha alpha beta");
    }
    try w.commit();
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "alpha" }, .{ .field_id = 1, .value = "alpha" } } });
    try w.commit();
    var r = try zs.IndexReader.open(gpa, io, path);
    defer r.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]Query{ term("alpha"), .{ .root = .{ .term = .{ .term = "alpha" } } }, .{ .root = .{ .phrase = .{ .terms = &.{ "alpha", "beta" } } } } }) |q| {
        for ([_]usize{ 0, 1, 10, 128, 300, 500 }) |k| try sameHits(try r.search(arena, q, k), try r.searchExhaustive(arena, q, k));
    }
    const before = try r.searchExhaustive(arena, term("alpha"), 500);
    try std.testing.expectEqual(@as(usize, 301), before.len);
    const scores = try arena.alloc(f32, 301);
    var seen = @as([301]bool, @splat(false));
    for (before) |hit| {
        try std.testing.expect(hit.segment_ord < 2);
        try std.testing.expect(hit.doc_id < (if (hit.segment_ord == 0) @as(u32, 300) else 1));
        const id = if (hit.segment_ord == 0) hit.doc_id else 300;
        try std.testing.expect(!seen[id]);
        seen[id] = true;
        scores[id] = hit.score;
    }
    try w.optimize();
    var merged = try zs.IndexReader.open(gpa, io, path);
    defer merged.deinit();
    const after = try merged.search(arena, term("alpha"), 500);
    try std.testing.expectEqual(before.len, after.len);
    for (after) |hit| {
        try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
        try std.testing.expect(hit.doc_id < seen.len and seen[hit.doc_id]);
        seen[hit.doc_id] = false;
        try std.testing.expectApproxEqAbs(scores[hit.doc_id], hit.score, 0.000001);
    }
    try std.testing.expectEqual(@as(u64, 1), try merged.count(arena, .{ .root = .{ .term = .{ .field = 1, .term = "alpha" } } }));
}

test "compound competitive bounds preserve exhaustive ties sparse blocks and later winners" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..1025) |i| {
        try add(&writer, if (i == 0 or i == 901) "alpha alpha alpha alpha beta beta gamma" else if (i % 17 == 0) "alpha gamma" else if (i % 3 == 0) "beta filler filler filler filler filler" else "alpha beta filler filler filler filler filler filler");
        if (i == 512) try writer.flushSegment();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    const a = storage.allocator();
    const alpha = term("alpha").root;
    const beta = term("beta").root;
    const gamma = term("gamma").root;
    const both: zs.search.Node = .{ .boolean = .{ .musts = &.{ alpha, beta } } };
    const either: zs.search.Node = .{ .boolean = .{ .shoulds = &.{ alpha, beta, gamma } } };
    const queries = [_]Query{
        .{ .root = both },
        .{ .root = either },
        .{ .root = .{ .boolean = .{ .musts = &.{alpha}, .shoulds = &.{ beta, gamma } } } },
        .{ .root = .{ .boolean = .{ .shoulds = &.{ alpha, beta, gamma }, .minimum_should_match = 2 } } },
        .{ .root = .{ .boolean = .{ .musts = &.{either}, .must_nots = &.{gamma} } } },
        .{ .root = .{ .disjunction_max = .{ .queries = &.{ alpha, beta, gamma }, .tie_breaker = 0.3 } } },
        .{ .root = .{ .boost = .{ .query = &either, .factor = 0 } } },
        .{ .root = .{ .boost = .{ .query = &both, .factor = 0.03125 } } },
        .{ .root = .{ .boost = .{ .query = &either, .factor = 13.25 } } },
        .{ .root = .{ .constant_score = &either } },
    };
    for (queries) |query| for ([_]usize{ 1, 3, 129, 1200 }) |k| {
        try sameHits(try reader.search(a, query, k), try reader.searchExhaustive(a, query, k));
    };
    const Custom = struct {
        fn score(_: []const u8, input: similarity_mod.Inputs) f32 {
            // Opposite length preference from BM25; no declared monotone bound.
            return @floatFromInt(input.length);
        }
    };
    const custom = Query{ .root = either, .similarity = .{ .provider = .{ .name = "length-only", .score = Custom.score } } };
    try sameHits(try reader.search(a, custom, 3), try reader.searchExhaustive(a, custom, 3));
    var prepared = try reader.prepare(gpa, .{ .root = either });
    defer prepared.deinit();
    var pruned_work: usize = 0;
    {
        var scope = execution_mod.Scope{ .cancelled = null, .max_work = 1_000_000 };
        scope.enter();
        defer scope.leave();
        _ = try reader.searchPrepared(a, &prepared, 1);
        pruned_work = scope.work.load(.monotonic);
    }
    {
        var scope = execution_mod.Scope{ .cancelled = null, .max_work = 1_000_000 };
        scope.enter();
        defer scope.leave();
        _ = try reader.searchExhaustivePrepared(a, &prepared, 1);
        try std.testing.expect(pruned_work < scope.work.load(.monotonic));
    }
}

test "exact phrase sparse anchors retain field frequencies captures snapshots and owned failures" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .offsets = true });
    _ = try schema.addField(.{ .name = "title", .type = .text, .analyzer = "whitespace", .offsets = true });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    const bodies = [_][]const u8{ "a a b a a b a a", "a b a b a", "a x b a", "a b a" };
    const titles = [_][]const u8{ "a b a", "a a", "a b", "b b a b b" };
    for (bodies, titles) |body, title| try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = body }, .{ .field_id = 1, .value = title },
    } });
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    const Check = struct {
        fn score(_: []const u8, inputs: zs.similarity.Inputs) f32 {
            return inputs.frequency;
        }
        fn run(a: std.mem.Allocator, r: *zs.IndexReader, q: Query) !void {
            var result = try r.searchOwned(a, q, &.{}, 10, null, .{ .exact_count = true });
            defer result.deinit();
            // Body occurrences 2/2/0/1 plus title occurrences 1/0/0/0.
            try std.testing.expectEqual(@as(?u64, 3), result.total_hits);
            try std.testing.expectEqual(@as(usize, 3), result.page.hits.len);
            for (result.page.hits, [_]u32{ 0, 1, 3 }, [_]f32{ 3, 2, 1 }) |hit, id, score_value| {
                try std.testing.expectEqual(id, hit.doc_id);
                try std.testing.expectEqual(score_value, hit.score);
            }
        }
    };
    const query = Query{
        .root = .{ .phrase = .{ .terms = &.{ "a", "b", "a" } } },
        .similarity = .{ .provider = .{ .name = "phrase-frequency", .score = Check.score } },
    };
    try Check.run(gpa, &pinned, query);
    try allocation_test_mod.checkAllFailures(gpa, Check.run, .{ &pinned, query });
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    try std.testing.expectEqual(@as(u64, 3), try pinned.count(scratch.allocator(), query));
    var exact = try pinned.highlight(gpa, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer exact.deinit();
    try std.testing.expectEqualSlices(zs.highlight.Range, &.{ .{ .start = 2, .end = 7 }, .{ .start = 8, .end = 13 } }, exact.ranges);
    var overlap = try pinned.highlight(gpa, query, .{ .segment_ord = 0, .doc_id = 1 }, 0, .{});
    defer overlap.deinit();
    try std.testing.expectEqualSlices(zs.highlight.Range, &.{.{ .start = 0, .end = 9 }}, overlap.ranges);
    var holes = query;
    holes.root.phrase.positions = &.{ 11, 13, 14 };
    var hole_result = try pinned.searchOwned(gpa, holes, &.{}, 10, null, .{});
    defer hole_result.deinit();
    try std.testing.expectEqual(@as(usize, 2), hole_result.page.hits.len);
    for (hole_result.page.hits, [_]u32{ 0, 2 }, [_]f32{ 2, 1 }) |hit, id, score_value| {
        try std.testing.expectEqual(id, hit.doc_id);
        try std.testing.expectEqual(score_value, hit.score);
    }
    var highlighted_holes = try pinned.highlight(gpa, holes, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer highlighted_holes.deinit();
    try std.testing.expectEqualSlices(zs.highlight.Range, &.{.{ .start = 0, .end = 13 }}, highlighted_holes.ranges);
    try std.testing.expectError(error.QueryTooComplex, pinned.searchOwned(gpa, query, &.{}, 10, null, .{ .max_work = 1 }));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, pinned.searchOwned(gpa, query, &.{}, 10, null, .{ .cancelled = &cancelled }));
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteExactTerm("body", "x"));
    try writer.commit();
    var current = try writer.reader();
    defer current.deinit();
    try std.testing.expectEqual(@as(u64, 2), try pinned.count(scratch.allocator(), holes));
    try std.testing.expectEqual(@as(u64, 1), try current.count(scratch.allocator(), holes));
}

test "two field block merge preserves sparse starts exhausted tails deletion and cursor bits" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "title", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..521) |i| {
        const body = if (i == 520) "alpha alpha alpha alpha" else if (i % 21 == 0) "alpha alpha kill" else if (i % 3 == 0) "alpha alpha" else "beta";
        const title = if (i < 384) "" else if (i < 500 and i % 5 == 0) "alpha" else "beta";
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = body }, .{ .field_id = 1, .value = title } } });
    }
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    const Check = struct {
        fn run(allocator: std.mem.Allocator, reader: *zs.IndexReader) !void {
            var storage = std.heap.ArenaAllocator.init(allocator);
            defer storage.deinit();
            const query = Query{ .root = .{ .term = .{ .term = "alpha" } } };
            const expected = try reader.searchExhaustive(storage.allocator(), query, 600);
            for ([_]usize{ 1, 17, 100 }) |k| {
                var previous: ?zs.collection.Result = null;
                defer if (previous) |*result| result.deinit();
                var offset: usize = 0;
                for (0..2) |_| {
                    const result = try reader.searchOwned(allocator, query, &.{}, k, if (previous) |value| value.page.next else null, .{});
                    if (previous) |*old| old.deinit();
                    previous = result;
                    const want = expected[offset..@min(offset + k, expected.len)];
                    try sameHits(want, result.page.hits);
                    for (want, result.page.hits) |w, got| try std.testing.expectEqual(@as(u32, @bitCast(w.score)), @as(u32, @bitCast(got.score)));
                    offset += want.len;
                }
            }
        }
    };
    try Check.run(gpa, &pinned);
    try allocation_test_mod.checkAllFailures(gpa, Check.run, .{&pinned});
    _ = try writer.deleteQuery(term("kill"));
    try writer.commit();
    var deleted = try writer.reader();
    defer deleted.deinit();
    try Check.run(gpa, &deleted);
    try Check.run(gpa, &pinned);
}
