const support = @import("support.zig");
const allocation_test_mod = support.allocation_test_mod;
const zs = support.zs;
const std = support.std;
const TestIndex = support.TestIndex;
const Query = support.Query;
const Node = support.Node;
const gpa = support.gpa;
const io = support.io;
const add = support.add;
const term = support.term;
const sameHits = support.sameHits;

test "highlight actual positive matches phrase slop spans Unicode escaping budgets and lifetimes" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .offsets = true });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "Alpha beta alpha gap beta <tag> 검색");
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    const address = zs.explanation.Address{ .segment_ord = 0, .doc_id = 0 };
    var exact = try reader.highlight(gpa, .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } } }, address, 0, .{});
    defer exact.deinit();
    try std.testing.expect(exact.matched);
    try std.testing.expectEqualSlices(zs.highlight.Range, &.{.{ .start = 0, .end = 10 }}, exact.ranges);
    try std.testing.expectEqualStrings("<mark>Alpha beta</mark> alpha gap beta &lt;tag&gt; 검색", exact.passages[0].html);
    var slop = try reader.highlight(gpa, .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" }, .slop = 1 } } }, address, 0, .{});
    defer slop.deinit();
    try std.testing.expectEqualSlices(zs.highlight.Range, &.{ .{ .start = 0, .end = 10 }, .{ .start = 11, .end = 25 } }, slop.ranges);
    const children = [_]zs.spans.Source{ .{ .term = "alpha" }, .{ .term = "beta" } };
    var span = try reader.highlight(gpa, .{ .root = .{ .span = .{ .field = 0, .source = .{ .near = .{ .sources = &children, .slop = 1 } } } } }, address, 0, .{});
    defer span.deinit();
    try std.testing.expectEqualSlices(zs.highlight.Range, slop.ranges, span.ranges);
    var gap = try reader.highlight(gpa, .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" }, .positions = &.{ 0, 2 } } } }, address, 0, .{});
    defer gap.deinit();
    try std.testing.expectEqualSlices(zs.highlight.Range, &.{.{ .start = 11, .end = 25 }}, gap.ranges);
    var interval = try reader.highlight(gpa, .{ .root = .{ .interval = .{ .field = 0, .source = .{ .phrase = &children } } } }, address, 0, .{});
    defer interval.deinit();
    try std.testing.expectEqualSlices(zs.highlight.Range, exact.ranges, interval.ranges);
    const alpha = term("alpha").root;
    for ([_]Node{
        .{ .boost = .{ .query = &alpha, .factor = 0 } },
        .{ .constant_score = &alpha },
        .{ .disjunction_max = .{ .queries = &.{ alpha, term("absent").root } } },
        .{ .blended_terms = .{ .field = 0, .terms = &.{.{ .term = "alpha" }} } },
        .{ .multi_term = .{ .field = 0, .kind = .prefix, .text = "alph" } },
    }) |node| {
        var result = try reader.highlight(gpa, .{ .root = node }, address, 0, .{});
        defer result.deinit();
        try std.testing.expectEqualSlices(zs.highlight.Range, &.{ .{ .start = 0, .end = 5 }, .{ .start = 11, .end = 16 } }, result.ranges);
    }
    var korean = try reader.highlight(gpa, term("검색"), address, 0, .{ .passage_chars = 3 });
    defer korean.deinit();
    try std.testing.expectEqualStrings("<mark>검색</mark>", korean.passages[0].html);
    const boolean = Query{ .root = .{ .boolean = .{ .musts = &.{term("alpha").root}, .shoulds = &.{.{ .phrase = .{ .field = 0, .terms = &.{ "beta", "absent" } } }}, .must_nots = &.{term("absent").root} } } };
    var positive = try reader.highlight(gpa, boolean, address, 0, .{});
    defer positive.deinit();
    try std.testing.expectEqualSlices(zs.highlight.Range, &.{ .{ .start = 0, .end = 5 }, .{ .start = 11, .end = 16 } }, positive.ranges);
    var excluded = try reader.highlight(gpa, .{ .root = .{ .boolean = .{ .musts = &.{term("alpha").root}, .must_nots = &.{term("beta").root} } } }, address, 0, .{});
    defer excluded.deinit();
    try std.testing.expect(!excluded.matched and excluded.ranges.len == 0);
    try std.testing.expectError(error.QueryTooComplex, reader.highlight(gpa, term("alpha"), address, 0, .{ .max_bytes = 1 }));
    try std.testing.expectError(error.QueryTooComplex, reader.highlight(gpa, term("alpha"), address, 0, .{ .max_work = 1 }));
    try std.testing.expectError(error.QueryTooComplex, reader.highlight(gpa, term("alpha"), address, 0, .{ .max_ranges = 1 }));
    const AllocationCase = struct {
        fn run(a: std.mem.Allocator, r: *zs.IndexReader, q: Query) !void {
            var result = try r.highlight(a, q, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, AllocationCase.run, .{ &reader, boolean });
    try allocation_test_mod.checkAllFailures(gpa, AllocationCase.run, .{ &reader, Query{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" }, .slop = 1 } } } });
    var prepared = try reader.prepare(gpa, boolean);
    defer prepared.deinit();
    var stable = try reader.highlightPrepared(gpa, &prepared, address, 0, .{});
    defer stable.deinit();
    try std.testing.expectEqualSlices(zs.highlight.Range, positive.ranges, stable.ranges);
    _ = try writer.deleteExactTerm("body", "alpha");
    try writer.commit();
    _ = try reader.refresh();
    try std.testing.expectError(error.StalePreparedQuery, reader.highlightPrepared(gpa, &prepared, address, 0, .{}));
    var deleted = try reader.highlight(gpa, term("alpha"), address, 0, .{});
    defer deleted.deinit();
    try std.testing.expect(!deleted.matched and deleted.ranges.len == 0);
    try std.testing.expectEqualStrings("Alpha beta alpha gap beta <tag> 검색", exact.text);
}

test "highlight field scopes and owned output after reader close" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .offsets = true });
    _ = try schema.addField(.{ .name = "key", .type = .string, .offsets = true });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "alpha beta" }, .{ .field_id = 1, .value = "alpha" } } });
    try writer.commit();
    var output: zs.highlight.Result = undefined;
    {
        var reader = try zs.IndexReader.open(gpa, io, path);
        defer reader.deinit();
        const address = zs.explanation.Address{ .segment_ord = 0, .doc_id = 0 };
        var scoped = try reader.highlight(gpa, .{ .root = .{ .phrase = .{ .terms = &.{"alpha"} } } }, address, 1, .{});
        defer scoped.deinit();
        try std.testing.expect(scoped.matched and scoped.ranges.len == 0);
        output = try reader.highlight(gpa, .{ .root = .{ .term = .{ .term = "alpha" } } }, address, 1, .{});
    }
    defer output.deinit();
    try std.testing.expectEqualStrings("alpha", output.text);
    try std.testing.expectEqualStrings("<mark>alpha</mark>", output.passages[0].html);
}

test "multivalue highlight default and configured offset gaps preserve lifecycle" {
    const Case = struct { gap: ?u32, starts: [5]u32, text: []const u8 };
    for ([_]Case{
        .{ .gap = null, .starts = .{ 0, 6, 11, 18, 23 }, .text = "alpha <x>\n\n검색 beta\ngamma" },
        .{ .gap = 3, .starts = .{ 0, 6, 15, 22, 29 }, .text = "alpha <x>\n\n\n\n\n\n검색 beta\n\n\ngamma" },
    }) |case| {
        errdefer std.debug.print("offset gap case: {?d}\n", .{case.gap});
        var index_fixture = try TestIndex.init();
        defer index_fixture.deinit();
        const path = index_fixture.path();
        var schema = zs.schema.Schema.init(gpa);
        defer schema.deinit();
        var field = zs.schema.FieldDef{ .name = "body", .type = .text, .multi_valued = true, .stored = true, .offsets = true, .analyzer = "whitespace", .position_gap = 2 };
        if (case.gap) |gap| field.offset_gap = gap;
        _ = try schema.addField(field);
        var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "alpha <x>" }, .{ .field_id = 0, .value = "" }, .{ .field_id = 0, .value = "검색 beta" }, .{ .field_id = 0, .value = "gamma" } } });
        try writer.commit();
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "alpha" }, .{ .field_id = 0, .value = "beta" } } });
        var reader = try writer.reader();
        defer reader.deinit();
        var offsets = try reader.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
        defer offsets.deinit();
        const positions = [_]u32{ 0, 1, 6, 7, 10 };
        for (offsets.entries, positions, case.starts) |entry, position, start| {
            try std.testing.expectEqual(position, entry.position);
            try std.testing.expectEqual(start, entry.start);
        }
        var result = try reader.highlight(gpa, term("beta"), .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
        defer result.deinit();
        try std.testing.expectEqualStrings(case.text, result.text);
        try std.testing.expectEqual(@as(usize, 4), result.values.len);
        try std.testing.expectEqual(result.values[1].start, result.values[1].end);
        try std.testing.expectEqual(@as(usize, 1), result.passages.len);
        try std.testing.expectEqualStrings("검색 <mark>beta</mark>", result.passages[0].html);
        const phrase = Query{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" }, .slop = 2 } } };
        var cross = try reader.highlight(gpa, phrase, .{ .segment_ord = 1, .doc_id = 0 }, 0, .{});
        defer cross.deinit();
        try std.testing.expect(cross.matched);
        try std.testing.expectEqual(@as(usize, 2), cross.ranges.len);
        try std.testing.expectEqual(@as(usize, 2), cross.passages.len);
        try std.testing.expectEqualStrings("<mark>alpha</mark>", cross.passages[0].html);
        try std.testing.expectEqualStrings("<mark>beta</mark>", cross.passages[1].html);
        var exact = try reader.highlight(gpa, .{ .root = .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } } }, .{ .segment_ord = 1, .doc_id = 0 }, 0, .{});
        defer exact.deinit();
        try std.testing.expect(!exact.matched);
        const Failure = struct {
            fn run(a: std.mem.Allocator, r: *zs.IndexReader) !void {
                var value = try r.highlight(a, term("beta"), .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
                defer value.deinit();
            }
        };
        try allocation_test_mod.checkAllFailures(gpa, Failure.run, .{&reader});
        try writer.commit();
        try zs.integrity.checkIndex(gpa, io, path);
        try writer.optimize();
        try zs.integrity.checkIndex(gpa, io, path);
        var merged = try zs.IndexReader.open(gpa, io, path);
        var owned = try merged.highlight(gpa, term("beta"), .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
        defer owned.deinit();
        merged.deinit();
        try std.testing.expectEqualStrings(result.text, owned.text);
        try std.testing.expectEqualStrings(result.passages[0].html, owned.passages[0].html);
    }
}

test "configured stop words persist end positions query symmetry and reader lifetime" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .multi_valued = true, .offsets = true, .position_gap = 1, .offset_gap = 3, .stop_words = &.{"the"} });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "alpha the" }, .{ .field_id = 0, .value = "the" }, .{ .field_id = 0, .value = "beta" } } });
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    try std.testing.expectEqualStrings("the", reader.schema.field(0).stop_words[0]);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const phrase = try zs.query_parser.parse(a, &reader.schema, "body:\"alpha the the the the beta\"");
    try std.testing.expectEqual(@as(usize, 1), (try reader.search(a, phrase, 10)).len);
    try sameHits(try reader.search(a, phrase, 10), try reader.searchExhaustive(a, phrase, 10));
    const adjacent = try zs.query_parser.parse(a, &reader.schema, "body:\"alpha beta\"");
    try std.testing.expectEqual(@as(usize, 0), (try reader.search(a, adjacent, 10)).len);
    const stopped = try zs.query_parser.parse(a, &reader.schema, "THE");
    try std.testing.expectEqual(@as(usize, 0), (try reader.search(a, stopped, 10)).len);
    var offsets = try reader.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer offsets.deinit();
    try std.testing.expectEqual(@as(usize, 2), offsets.entries.len);
    try std.testing.expectEqual(@as(u32, 5), offsets.entries[1].position);
    try std.testing.expectEqual(@as(u32, 18), offsets.entries[1].start);
    var highlighted = try reader.highlight(gpa, phrase, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer highlighted.deinit();
    try std.testing.expect(highlighted.matched);
    try std.testing.expectEqualStrings("alpha the\n\n\nthe\n\n\nbeta", highlighted.text);
    try zs.integrity.checkIndex(gpa, io, path);
    try add(&writer, "alpha beta");
    try writer.commit();
    try writer.optimize();
    try zs.integrity.checkIndex(gpa, io, path);
    try std.testing.expectEqual(@as(usize, 1), (try reader.search(a, phrase, 10)).len);
    var merged = try zs.IndexReader.open(gpa, io, path);
    defer merged.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try merged.search(a, phrase, 10)).len);
    try std.testing.expectEqual(@as(usize, 1), (try merged.search(a, adjacent, 10)).len);
    const Failure = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var s = zs.schema.Schema.init(allocator);
            defer s.deinit();
            _ = try s.addField(.{ .name = "body", .type = .text, .stop_words = &.{ "the", "and" } });
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, Failure.run, .{});
}

test "ordered analysis chains persist filter order and multiterm normalization" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "lower_first", .type = .text, .offsets = true, .stop_words = &.{"the"}, .analysis_chain = .{ .tokenizer = .whitespace, .filters = &.{ .ascii_lowercase, .stop } } });
    _ = try schema.addField(.{ .name = "stop_first", .type = .text, .offsets = true, .stop_words = &.{"the"}, .analysis_chain = .{ .tokenizer = .whitespace, .filters = &.{ .stop, .ascii_lowercase } } });
    _ = try schema.addField(.{ .name = "raw", .type = .text, .offsets = true, .analysis_chain = .{ .tokenizer = .keyword } });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "THE Alpha" }, .{ .field_id = 1, .value = "THE Alpha" }, .{ .field_id = 2, .value = "MiXeD" } } });
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { input: []const u8, count: usize }{
        .{ .input = "lower_first:THE", .count = 0 },
        .{ .input = "stop_first:THE", .count = 1 },
        .{ .input = "lower_first:ALPHA", .count = 1 },
        .{ .input = "lower_first:AL*", .count = 1 },
        .{ .input = "raw:MiXeD", .count = 1 },
        .{ .input = "raw:mixed", .count = 0 },
        .{ .input = "raw:MiX*", .count = 1 },
        .{ .input = "raw:mix*", .count = 0 },
        .{ .input = "raw:/MiX.*/", .count = 1 },
        .{ .input = "raw:[MiA TO MiZ]", .count = 1 },
    }) |case| {
        const query = try zs.query_parser.parse(a, &reader.schema, case.input);
        try std.testing.expectEqual(case.count, (try reader.search(a, query, 10)).len);
        try sameHits(try reader.search(a, query, 10), try reader.searchExhaustive(a, query, 10));
    }
    try zs.integrity.checkIndex(gpa, io, path);
    const Failure = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var s = zs.schema.Schema.init(allocator);
            defer s.deinit();
            _ = try s.addField(.{ .name = "body", .type = .text, .stop_words = &.{"the"}, .analysis_chain = .{ .tokenizer = .standard, .filters = &.{ .cjk_bigram, .ascii_lowercase, .stop } } });
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, Failure.run, .{});
    try std.testing.expectError(error.InvalidAnalyzerConfig, schema.addField(.{ .name = "bad", .type = .text, .stop_words = &.{"the"}, .analysis_chain = .{ .tokenizer = .keyword } }));
}

test "Unicode lowercase engine term patterns and original highlight offsets" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .offsets = true, .analysis_chain = .{ .tokenizer = .whitespace, .filters = &.{ .unicode_simple_lowercase_16, .ascii_lowercase } } });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "Ⱥ ÄΣİ𐐀");
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "body:Ⱥ", "body:ⱥ", "body:ÄΣİ𐐀", "body:Ä*", "body:/Ä.*/", "body:[Ä TO ӿ]", "body:ÄΣİ𐐀~1" }) |input| {
        const query = try zs.query_parser.parse(a, &reader.schema, input);
        try std.testing.expectEqual(@as(usize, 1), (try reader.search(a, query, 10)).len);
    }
    var offsets = try reader.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer offsets.deinit();
    try std.testing.expectEqualStrings("ⱥ", offsets.entries[0].term);
    try std.testing.expectEqual(@as(u32, 2), offsets.entries[0].end);
    try std.testing.expectEqual(@as(u32, 3), offsets.entries[1].start);
    const query = try zs.query_parser.parse(a, &reader.schema, "body:Ⱥ");
    var highlighted = try reader.highlight(gpa, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer highlighted.deinit();
    try std.testing.expectEqualStrings("Ⱥ ÄΣİ𐐀", highlighted.text);
    try std.testing.expectEqual(@as(u32, 2), highlighted.ranges[0].end);
    try zs.integrity.checkIndex(gpa, io, path);
}

test "normalization engine preserves literal wildcard characters and original offsets" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .offsets = true, .analysis_chain = .{ .tokenizer = .keyword, .filters = &.{.nfkc_16} } });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "Ａ＊tail");
    try add(&writer, "Atail");
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const wildcard = try zs.query_parser.parse(a, &reader.schema, "body:Ａ＊*");
    try std.testing.expectEqual(@as(usize, 1), (try reader.search(a, wildcard, 10)).len);
    const wide = try zs.query_parser.parse(a, &reader.schema, "body:Ａ*");
    try std.testing.expectEqual(@as(usize, 2), (try reader.search(a, wide, 10)).len);
    const exact = try zs.query_parser.parse(a, &reader.schema, "body:Ａ＊tail");
    try std.testing.expectEqual(@as(usize, 1), (try reader.search(a, exact, 10)).len);
    var offsets = try reader.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer offsets.deinit();
    try std.testing.expectEqualStrings("A*tail", offsets.entries[0].term);
    try std.testing.expectEqual(@as(u32, "Ａ＊tail".len), offsets.entries[0].end);
    try zs.integrity.checkIndex(gpa, io, path);
    const regex = try zs.query_parser.parse(a, &reader.schema, "body:/Ａ.*/");
    try std.testing.expectEqual(@as(usize, 2), (try reader.search(a, regex, 10)).len);
}

test "parsed normalized regex owns analyzer configuration after schema release" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const query = blk: {
        var schema = zs.schema.Schema.init(gpa);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "body", .type = .text, .analysis_chain = .{ .tokenizer = .keyword, .filters = &.{.nfkc_16} } });
        const parsed = try zs.query_parser.parse(arena.allocator(), &schema, "body:/Ａ+/");
        const filters = parsed.root.multi_term.regex_options.normalization_chain.?.filters;
        try std.testing.expect(filters.ptr != schema.field(0).analysis_chain.?.filters.ptr);
        break :blk parsed;
    };
    var engine = try zs.regex.Engine.init(gpa, query.root.multi_term.text, query.root.multi_term.regex_options, 100000);
    defer engine.deinit();
    try std.testing.expect(engine.options.normalization_chain.?.filters.ptr != query.root.multi_term.regex_options.normalization_chain.?.filters.ptr);
    var state = engine.root;
    state = try engine.advance(state, 'A');
    state = try engine.advance(state, 'A');
    try std.testing.expect(engine.accept(state));
}

test "full case folding engine shares query semantics and persisted analyzer" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .offsets = true, .analysis_chain = .{ .tokenizer = .keyword, .filters = &.{.unicode_full_casefold_16} } });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "Straße");
    try add(&writer, "STRASSE");
    try add(&writer, "elsewhere");
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "body:Straße", "body:STRAẞ*", "body:/STRAẞE/", "body:Straße~0", "body:[Straße TO Straße]" }) |text| {
        const query = try zs.query_parser.parse(a, &reader.schema, text);
        const hits = try reader.search(a, query, 10);
        try std.testing.expectEqual(@as(usize, 2), hits.len);
        for (hits) |hit| try std.testing.expect(hit.doc_id < 2);
    }
    var offsets = try reader.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer offsets.deinit();
    try std.testing.expectEqualStrings("strasse", offsets.entries[0].term);
    try std.testing.expectEqual(@as(u32, "Straße".len), offsets.entries[0].end);
}

test "token graph phrase search rejects mixed synonym paths" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for ([_][]const u8{ "ny city", "new york city", "ny york city", "new city", "new york busy city" }) |text| try add(&writer, text);
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const tokens = [_]zs.analysis.PositionedToken{
        .{ .text = "ny", .pos = 0, .position_length = 2, .start = 0, .end = 8 },
        .{ .text = "new", .pos = 0, .start = 0, .end = 3 },
        .{ .text = "york", .pos = 1, .start = 4, .end = 8 },
        .{ .text = "city", .pos = 2, .start = 9, .end = 13 },
    };
    const query: zs.search.Query = .{ .root = try zs.token_graph.phrase(a, 0, &tokens, 0, .{}) };
    const hits = try reader.search(a, query, 10);
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    for (hits) |hit| try std.testing.expect(hit.doc_id < 2);
    const parsed = try zs.query_parser.parse(a, &reader.schema, "body:\"new york city\"~1");
    const loose = try reader.search(a, parsed, 10);
    try std.testing.expectEqual(@as(usize, 2), loose.len);
    for (loose) |hit| try std.testing.expect(hit.doc_id == 1 or hit.doc_id == 4);
}

test "synonym expansion parser matches only complete replacement paths" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for ([_][]const u8{ "ny city", "new york city", "big apple city", "new apple city", "big york city" }) |text| try add(&writer, text);
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const query = blk: {
        var map = try zs.query_parser.analyzeSynonyms(gpa, &reader.schema, 0, &.{
            .{ .input = "NEW YORK", .output = "NY" },
            .{ .input = "New York", .output = "Big Apple" },
        }, .{});
        defer map.deinit();
        break :blk try zs.query_parser.parseWithOptions(a, &reader.schema, "body:\"new york city\"", .{ .synonyms = &.{.{ .field = 0, .map = &map }} });
    };
    // Query terms remain valid after the synonym map is released.
    const hits = try reader.search(a, query, 10);
    try std.testing.expectEqual(@as(usize, 3), hits.len);
    for (hits) |hit| try std.testing.expect(hit.doc_id < 3);
}

test "query analyzer separates indexing normalization and synonym compilation" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    try schema.registerAnalyzer(.{ .name = "folded_query", .chain = .{ .tokenizer = .whitespace, .filters = &.{.unicode_full_casefold_16} } });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .query_analyzer = "folded_query", .offsets = true, .query_synonyms = &.{.{ .input = "Straße", .output = "NY" }}, .synonym_keep_original = false });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "ny city");
    try add(&writer, "strasse city");
    try add(&writer, "Straße city");
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    try std.testing.expectEqualStrings("folded_query", reader.schema.field(0).query_analyzer.?);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const phrase = try zs.query_parser.parse(a, &reader.schema, "body:\"STRASSE CITY\"");
    const hits = try reader.search(a, phrase, 10);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqual(@as(u32, 0), hits[0].doc_id);
    for ([_][]const u8{ "body:STRAß*", "body:/STRAßE/", "body:STRAßE~0", "body:[STRAßE TO STRAßE]" }) |query_text| {
        const query = try zs.query_parser.parse(a, &reader.schema, query_text);
        const found = try reader.search(a, query, 10);
        try std.testing.expectEqual(@as(usize, 1), found.len);
        try std.testing.expectEqual(@as(u32, 1), found[0].doc_id);
    }
    var offsets = try reader.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 2 }, 0, .{});
    defer offsets.deinit();
    var retained = false;
    for (offsets.entries) |entry| if (std.mem.eql(u8, entry.term, "straße")) {
        retained = true;
    };
    try std.testing.expect(retained);
    try std.testing.expectError(error.UnknownAnalyzer, schema.addField(.{ .name = "bad", .type = .text, .query_analyzer = "missing" }));
}

test "persisted token offsets own storage survive snapshots deletion merge and resource errors" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .offsets = true });
    _ = try schema.addField(.{ .name = "plain", .type = .text });
    try std.testing.expectError(error.InvalidOffsetsField, schema.addField(.{ .name = "bad", .type = .u64, .offsets = true }));
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try add(&writer, "Alpha 검색 beta");
    try add(&writer, "");
    try writer.commit();
    var pinned = try zs.IndexReader.open(gpa, io, path);
    defer pinned.deinit();
    var owned = try pinned.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer owned.deinit();
    try std.testing.expectEqual(@as(usize, 3), owned.entries.len);
    try std.testing.expectEqualStrings("alpha", owned.entries[0].term);
    try std.testing.expectEqual(@as(u32, 6), owned.entries[1].start);
    try std.testing.expectEqual(@as(u32, 12), owned.entries[1].end);
    try std.testing.expectEqual(@as(u32, 2), owned.entries[2].position);
    var empty = try pinned.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 1 }, 0, .{});
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.entries.len);
    try std.testing.expectError(error.OffsetsNotIndexed, pinned.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 1, .{}));
    try std.testing.expectError(error.QueryTooComplex, pinned.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{ .max_entries = 1 }));
    try std.testing.expectError(error.QueryTooComplex, pinned.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{ .max_bytes = 1 }));
    const AllocationCase = struct {
        fn run(a: std.mem.Allocator, r: *zs.IndexReader) !void {
            var result = try r.termOffsets(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, AllocationCase.run, .{&pinned});
    try add(&writer, "Other 검색");
    var nrt = try writer.reader();
    defer nrt.deinit();
    var uncommitted = try nrt.termOffsets(gpa, .{ .segment_ord = 1, .doc_id = 0 }, 0, .{});
    defer uncommitted.deinit();
    try std.testing.expectEqualStrings("other", uncommitted.entries[0].term);
    try writer.commit();
    _ = try writer.deleteExactTerm("body", "alpha");
    try writer.commit();
    var latest = try zs.IndexReader.open(gpa, io, path);
    defer latest.deinit();
    var deleted = try latest.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer deleted.deinit();
    try std.testing.expectEqual(@as(usize, 0), deleted.entries.len);
    try writer.optimize();
    _ = try latest.refresh();
    try std.testing.expect(latest.schema.field(0).offsets);
    var compacted = try latest.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 1 }, 0, .{});
    defer compacted.deinit();
    try std.testing.expectEqualStrings("other", compacted.entries[0].term);
    var old = try pinned.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer old.deinit();
    try std.testing.expectEqualStrings("alpha", old.entries[0].term);
    try std.testing.expectEqualStrings("검색", owned.entries[1].term);
    try zs.integrity.checkIndex(gpa, io, path);
}

test "registered analysis chains clone reopen and reject redefinition" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    try schema.registerAnalyzer(.{ .name = "shared_lower", .chain = .{ .tokenizer = .whitespace, .filters = &.{ .ascii_lowercase, .stop } }, .stop_words = &.{"the"} });
    try std.testing.expectError(error.DuplicateAnalyzer, schema.registerAnalyzer(.{ .name = "shared_lower", .chain = .{ .tokenizer = .keyword } }));
    try std.testing.expectError(error.DuplicateAnalyzer, schema.registerAnalyzer(.{ .name = "default", .chain = .{ .tokenizer = .keyword } }));
    _ = try schema.addField(.{ .name = "lower_first", .type = .text, .offsets = true, .analyzer = "shared_lower" });
    _ = try schema.addField(.{ .name = "stop_first", .type = .text, .offsets = true, .stop_words = &.{"the"}, .analysis_chain = .{ .tokenizer = .whitespace, .filters = &.{ .stop, .ascii_lowercase } } });
    _ = try schema.addField(.{ .name = "raw", .type = .text, .offsets = true, .analysis_chain = .{ .tokenizer = .keyword } });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "THE Alpha" }, .{ .field_id = 1, .value = "THE Alpha" }, .{ .field_id = 2, .value = "MiXeD" } } });
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { input: []const u8, count: usize }{
        .{ .input = "lower_first:THE", .count = 0 },
        .{ .input = "stop_first:THE", .count = 1 },
        .{ .input = "lower_first:ALPHA", .count = 1 },
        .{ .input = "lower_first:AL*", .count = 1 },
        .{ .input = "raw:MiXeD", .count = 1 },
        .{ .input = "raw:mixed", .count = 0 },
        .{ .input = "raw:MiX*", .count = 1 },
        .{ .input = "raw:mix*", .count = 0 },
        .{ .input = "raw:/MiX.*/", .count = 1 },
        .{ .input = "raw:[MiA TO MiZ]", .count = 1 },
    }) |case| {
        const query = try zs.query_parser.parse(a, &reader.schema, case.input);
        try std.testing.expectEqual(case.count, (try reader.search(a, query, 10)).len);
        try sameHits(try reader.search(a, query, 10), try reader.searchExhaustive(a, query, 10));
    }
    try zs.integrity.checkIndex(gpa, io, path);
    const Failure = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var s = zs.schema.Schema.init(allocator);
            defer s.deinit();
            try s.registerAnalyzer(.{ .name = "owned", .chain = .{ .tokenizer = .standard, .filters = &.{ .cjk_bigram, .ascii_lowercase, .stop } }, .stop_words = &.{"the"} });
            _ = try s.addField(.{ .name = "body", .type = .text, .analyzer = "owned" });
            var clone = try s.clone(allocator);
            defer clone.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, Failure.run, .{});
    try std.testing.expectError(error.InvalidAnalyzerConfig, schema.addField(.{ .name = "bad", .type = .text, .stop_words = &.{"the"}, .analysis_chain = .{ .tokenizer = .keyword } }));
}

test "persisted query synonyms survive schema clone reopen and query ownership" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .query_synonyms = &.{.{ .input = "NEW YORK", .output = "NY" }} });
    var copy = try schema.clone(gpa);
    defer copy.deinit();
    try std.testing.expectEqual(@as(?u16, 0), copy.fieldByName("body"));
    try std.testing.expectEqual(@as(?u16, null), copy.fieldByName("missing"));
    try std.testing.expect(copy.synonymMap(0).? != schema.synonymMap(0).?);
    var writer = try zs.IndexWriter.create(gpa, io, path, &copy);
    defer writer.deinit();
    try add(&writer, "ny city");
    try add(&writer, "new york city");
    try add(&writer, "new city");
    try writer.commit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const query = blk: {
        var first = try zs.IndexReader.open(gpa, io, path);
        defer first.deinit();
        try std.testing.expectEqualStrings("NEW YORK", first.schema.field(0).query_synonyms[0].input);
        break :blk try zs.query_parser.parse(a, &first.schema, "body:\"new york city\"");
    };
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    const hits = try reader.search(a, query, 10);
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    for (hits) |hit| try std.testing.expect(hit.doc_id < 2);
    const Failure = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var s = zs.schema.Schema.init(allocator);
            defer s.deinit();
            _ = try s.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .query_synonyms = &.{.{ .input = "NEW YORK", .output = "NY" }} });
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, Failure.run, .{});
}

test "token offsets default analyzer keyword and unstored fields" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .offsets = true });
    _ = try schema.addField(.{ .name = "key", .type = .string, .offsets = true, .stored = false });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 1, .value = "<검색>" }, .{ .field_id = 0, .value = "The quick 검색엔진 and FOX" } } });
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var offsets = try reader.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer offsets.deinit();
    try std.testing.expect(offsets.entries.len > 2);
    var keyword = try reader.termOffsets(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 1, .{});
    defer keyword.deinit();
    try std.testing.expectEqualStrings("<검색>", keyword.entries[0].term);
    try std.testing.expectEqual(@as(u32, 8), keyword.entries[0].end);
    try zs.integrity.checkIndex(gpa, io, path);
}

test "ZS-323 ngram edge_ngram word_delimiter asymmetric query_analyzer highlight manifest and backward compatibility" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();

    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();

    // Validation: parameterized config without matching FilterKind MUST fail closed.
    try std.testing.expectError(error.InvalidAnalyzerConfig, schema.registerAnalyzer(.{
        .name = "bad_ngram",
        .chain = .{ .tokenizer = .standard, .filters = &.{.ascii_lowercase}, .ngram = .{ .min_gram = 2, .max_gram = 3 } },
    }));
    try std.testing.expectError(error.InvalidAnalyzerConfig, schema.registerAnalyzer(.{
        .name = "bad_edge",
        .chain = .{ .tokenizer = .standard, .filters = &.{.ascii_lowercase}, .edge_ngram = .{ .min_gram = 2, .max_gram = 4 } },
    }));
    try std.testing.expectError(error.InvalidAnalyzerConfig, schema.registerAnalyzer(.{
        .name = "bad_wd",
        .chain = .{ .tokenizer = .standard, .filters = &.{.ascii_lowercase}, .word_delimiter = .{} },
    }));

    // 1. Asymmetric autocomplete: edge_ngram(2..8) at index time, plain standard+lowercase at query time!
    try schema.registerAnalyzer(.{
        .name = "ac_index",
        .chain = .{
            .tokenizer = .standard,
            .filters = &.{ .ascii_lowercase, .edge_ngram },
            .edge_ngram = .{ .min_gram = 2, .max_gram = 8 },
        },
    });
    try schema.registerAnalyzer(.{
        .name = "ac_query",
        .chain = .{
            .tokenizer = .standard,
            .filters = &.{.ascii_lowercase},
        },
    });
    // 2. UTF-8 partial match ngram(2..3)
    try schema.registerAnalyzer(.{
        .name = "utf8_ngram",
        .chain = .{
            .tokenizer = .whitespace,
            .filters = &.{ .ascii_lowercase, .ngram },
            .ngram = .{ .min_gram = 2, .max_gram = 3 },
        },
    });
    // 3. Code / SKU word_delimiter (camelCase + numeric + catenate_words + flatten graph)
    try schema.registerAnalyzer(.{
        .name = "sku_wd",
        .chain = .{
            .tokenizer = .whitespace,
            .filters = &.{ .word_delimiter, .ascii_lowercase },
            .word_delimiter = .{ .catenate_words = true, .preserve_original = false },
        },
    });

    _ = try schema.addField(.{
        .name = "title",
        .type = .text,
        .offsets = true,
        .analyzer = "ac_index",
        .query_analyzer = "ac_query",
    });
    _ = try schema.addField(.{
        .name = "notes",
        .type = .text,
        .offsets = true,
        .analyzer = "utf8_ngram",
        .query_analyzer = "ac_query",
    });
    _ = try schema.addField(.{
        .name = "sku",
        .type = .text,
        .offsets = true,
        .analyzer = "sku_wd",
        .query_analyzer = "ac_query",
        .index_graph = .{ .mode = .flatten },
    });

    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "Wimble Engine" },
        .{ .field_id = 1, .value = "빠른 검색엔진" },
        .{ .field_id = 2, .value = "PowerShot2000 Wi-Fi-7" },
    } });
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "Zebra Database" },
        .{ .field_id = 1, .value = "other" },
        .{ .field_id = 2, .value = "XMLHttpRequest" },
    } });
    try writer.commit();

    // Reopen from persisted ManifestJson (`meta.json`) to verify full serialization round-trip!
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Asymmetric autocomplete: "wim" matches doc 0 ONLY (does NOT match "Zebra"!)
    const q_wim = try zs.query_parser.parse(a, &reader.schema, "title:wim");
    const h_wim = try reader.search(a, q_wim, 10);
    try std.testing.expectEqual(@as(usize, 1), h_wim.len);
    try std.testing.expectEqual(@as(u32, 0), h_wim[0].doc_id);
    // Exact byte-offset passage highlight on edge_ngram prefix!
    var hl_wim = try reader.highlight(gpa, q_wim, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer hl_wim.deinit();
    try std.testing.expect(hl_wim.matched);
    try std.testing.expectEqualStrings("<mark>Wim</mark>ble Engine", hl_wim.passages[0].html);

    // UTF-8 Korean ngram substring match + highlight ("색엔" inside "검색엔진")!
    const q_kor = try zs.query_parser.parse(a, &reader.schema, "notes:색엔");
    const h_kor = try reader.search(a, q_kor, 10);
    try std.testing.expectEqual(@as(usize, 1), h_kor.len);
    var hl_kor = try reader.highlight(gpa, q_kor, .{ .segment_ord = 0, .doc_id = 0 }, 1, .{});
    defer hl_kor.deinit();
    try std.testing.expectEqualStrings("빠른 검<mark>색엔</mark>진", hl_kor.passages[0].html);

    // word_delimiter camelCase, numeric, acronym, AND catenate_words ("wifi", "powershot", "shot", "2000", "xml", "http")
    for ([_]struct { q: []const u8, doc: u32 }{
        .{ .q = "sku:shot", .doc = 0 },
        .{ .q = "sku:2000", .doc = 0 },
        .{ .q = "sku:powershot", .doc = 0 },
        .{ .q = "sku:wifi", .doc = 0 },
        .{ .q = "sku:xml", .doc = 1 },
        .{ .q = "sku:http", .doc = 1 },
        .{ .q = "sku:request", .doc = 1 },
    }) |tc| {
        const q = try zs.query_parser.parse(a, &reader.schema, tc.q);
        const hits = try reader.search(a, q, 10);
        try std.testing.expectEqual(@as(usize, 1), hits.len);
        try std.testing.expectEqual(tc.doc, hits[0].doc_id);
    }
    const q_shot = try zs.query_parser.parse(a, &reader.schema, "sku:shot");
    var hl_shot = try reader.highlight(gpa, q_shot, .{ .segment_ord = 0, .doc_id = 0 }, 2, .{});
    defer hl_shot.deinit();
    try std.testing.expectEqualStrings("Power<mark>Shot</mark>2000 Wi-Fi-7", hl_shot.passages[0].html);

    // Snapshot fingerprint MUST distinguish parameter changes (min_gram 2 vs 3)!
    var s1 = zs.schema.Schema.init(gpa);
    defer s1.deinit();
    _ = try s1.addField(.{ .name = "t", .type = .text, .analysis_chain = .{ .tokenizer = .standard, .filters = &.{.edge_ngram}, .edge_ngram = .{ .min_gram = 2, .max_gram = 6 } } });
    var s2 = zs.schema.Schema.init(gpa);
    defer s2.deinit();
    _ = try s2.addField(.{ .name = "t", .type = .text, .analysis_chain = .{ .tokenizer = .standard, .filters = &.{.edge_ngram}, .edge_ngram = .{ .min_gram = 3, .max_gram = 6 } } });
    const snap_mod = @import("../../index/catalog/snapshot.zig");
    try std.testing.expect(!std.mem.eql(u8, &snap_mod.snapshot(&s1, &.{}), &snap_mod.snapshot(&s2, &.{})));

    // Backward compatibility: pre-ZS-323 manifest JSON omitting ngram/edge_ngram/word_delimiter decodes identically!
    var legacy_schema = zs.schema.Schema.init(gpa);
    defer legacy_schema.deinit();
    _ = try legacy_schema.addField(.{ .name = "body", .type = .text, .analysis_chain = .{ .tokenizer = .standard, .filters = &.{.ascii_lowercase} } });
    const legacy_encoded = try zs.manifest.encodeView(gpa, .{ .schema = &legacy_schema, .segments = &.{} });
    defer gpa.free(legacy_encoded);
    // Strip the three optional null fields to simulate a pre-ZS-323 serialized manifest on disk.
    var stripped: std.ArrayList(u8) = .empty;
    defer stripped.deinit(gpa);
    var rem: []const u8 = legacy_encoded;
    for ([_][]const u8{ ",\"ngram\":null", ",\"edge_ngram\":null", ",\"word_delimiter\":null" }) |needle| {
        if (std.mem.indexOf(u8, rem, needle)) |pos| {
            try stripped.appendSlice(gpa, rem[0..pos]);
            rem = rem[pos + needle.len ..];
        }
    }
    try stripped.appendSlice(gpa, rem);
    var decoded_legacy = try zs.manifest.decode(gpa, stripped.items, &.{});
    defer decoded_legacy.deinit();
    try std.testing.expectEqual(@as(usize, 1), decoded_legacy.schema.numFields());

    try zs.integrity.checkIndex(gpa, io, path);

    // OOM safety across all three new filters
    const OomCase = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var ar = std.heap.ArenaAllocator.init(allocator);
            defer ar.deinit();
            const aa = ar.allocator();
            const an = try zs.analysis.configured(aa, "default", false, &.{}, .{
                .tokenizer = .whitespace,
                .filters = &.{ .word_delimiter, .ascii_lowercase, .edge_ngram },
                .word_delimiter = .{ .catenate_words = true },
                .edge_ngram = .{ .min_gram = 2, .max_gram = 4 },
            });
            _ = try zs.analysis.tokenizeAll(aa, &an, "PowerShot2000 검색엔진");
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, OomCase.run, .{});
}
