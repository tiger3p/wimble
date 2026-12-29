const support = @import("support.zig");
const allocation_test_mod = support.allocation_test_mod;
const zs = support.zs;
const execution_mod = support.execution_mod;
const query_memory_mod = support.query_memory_mod;
const lowering_mod = support.lowering_mod;
const std = support.std;
const TestIndex = support.TestIndex;
const Query = support.Query;
const Node = support.Node;
const gpa = support.gpa;
const io = support.io;
const corruptSegment = support.corruptSegment;
const term = support.term;
const inspectQuery = support.inspectQuery;
const sameHits = support.sameHits;
const renewTestLedger = support.renewTestLedger;
const PageRow = support.PageRow;
const PageOracle = support.PageOracle;
const pageSchema = support.pageSchema;
const verifyPages = support.verifyPages;

test "numeric range and top K sort use bounded query memory with missing values" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "price", .type = .i64 });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    var value: [32]u8 = undefined;
    for (0..5000) |i| {
        if (i % 13 == 0) {
            try w.addEncodedDocument(.{ .fields = &.{} });
        } else {
            try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = try std.fmt.bufPrint(&value, "{d}", .{5000 - i}) }} });
        }
    }
    try w.commit();
    var r = try w.reader();
    defer r.deinit();
    var memory: [64 * 1024]u8 = undefined;
    var bounded = std.heap.FixedBufferAllocator.init(&memory);
    const hits = try r.searchSorted(bounded.allocator(), .{ .root = .match_all }, .{ .field = 0 }, 3);
    try std.testing.expectEqual(@as(usize, 3), hits.len);
    for (hits, [_]u32{ 4999, 4998, 4997 }) |hit, doc| try std.testing.expectEqual(doc, hit.doc_id);
    bounded.reset();
    const missing = try r.searchSorted(bounded.allocator(), .{ .root = .match_all }, .{ .field = 0, .missing_first = true }, 3);
    for (missing, [_]u32{ 0, 13, 26 }) |hit, doc| try std.testing.expectEqual(doc, hit.doc_id);
    bounded.reset();
    const min = try zs.writer.parseNumeric(.i64, "1");
    const max = try zs.writer.parseNumeric(.i64, "100");
    var expected: u64 = 0;
    for (4900..5000) |i| if (i % 13 != 0) {
        expected += 1;
    };
    try std.testing.expectEqual(expected, try r.count(bounded.allocator(), .{ .root = .{ .range = .{ .field = 0, .min = min, .max = max } } }));
}

test "multi-sort and bounded searchAfter obey independent missing extreme order and snapshot lifetime" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = try pageSchema();
    defer schema.deinit();
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    var rows: [257]PageRow = undefined;
    var input = std.heap.ArenaAllocator.init(gpa);
    defer input.deinit();
    const a = input.allocator();
    for (&rows, 0..) |*row, i| {
        row.* = .{ .ordinal = @intCast(i), .first = if (i % 7 == 0) null else if (i == 1) std.math.minInt(i64) else if (i == 2) std.math.maxInt(i64) else @as(i64, @intCast(i % 11)) - 5, .second = if (i % 9 == 0) null else if (i == 2) std.math.maxInt(u64) else i % 13, .third = if (i % 5 == 0) null else if (i == 1) -std.math.floatMax(f64) else if (i == 2) std.math.floatMax(f64) else @as(f64, @floatFromInt(i % 17)) / 2 - 4 };
        var fields: std.ArrayList(zs.schema.DocField) = .empty;
        try fields.appendSlice(a, &.{ .{ .field_id = 0, .value = if (i % 3 == 0) "beta" else if (i % 2 == 0) "alpha alpha beta" else "alpha beta" }, .{ .field_id = 1, .value = try std.fmt.allocPrint(a, "d{d:0>4}", .{i}) } });
        if (row.first) |v| try fields.append(a, .{ .field_id = 2, .value = try std.fmt.allocPrint(a, "{d}", .{v}) });
        if (row.second) |v| try fields.append(a, .{ .field_id = 3, .value = try std.fmt.allocPrint(a, "{d}", .{v}) });
        if (row.third) |v| try fields.append(a, .{ .field_id = 4, .value = try std.fmt.allocPrint(a, "{e}", .{v}) });
        try w.addEncodedDocument(.{ .fields = fields.items });
        if (i % 64 == 63) try w.commit();
    }
    try w.commit();
    var old = try w.reader();
    defer old.deinit();
    const all = Query{ .root = .match_all };
    const sorts = [_]zs.search.SortSpec{ .{ .field = 2 }, .{ .field = 3, .desc = true }, .{ .field = 4 } };
    const reversed = [_]zs.search.SortSpec{ .{ .field = 4, .desc = true, .missing_first = true }, .{ .field = 3, .missing_first = true }, .{ .field = 2, .desc = true } };
    try verifyPages(&old, all, &sorts, &rows);
    try verifyPages(&old, all, &reversed, &rows);
    var subset: std.ArrayList(PageRow) = .empty;
    defer subset.deinit(gpa);
    for (rows) |row| if (row.ordinal % 3 != 0) try subset.append(gpa, row);
    const clause = Node{ .term = .{ .field = 0, .term = "alpha" } };
    const constant = Query{ .root = .{ .constant_score = &clause } };
    try verifyPages(&old, constant, &sorts, subset.items);
    try verifyPages(&old, constant, &.{}, subset.items);
    const relevance = Query{ .root = clause };
    const exhaustive = try old.searchExhaustive(a, relevance, 1000);
    var after: ?zs.search.PageCursor = null;
    var offset: usize = 0;
    while (true) {
        const result = try old.searchPage(a, relevance, &.{}, 7, after);
        try sameHits(result.hits, exhaustive[offset .. offset + result.hits.len]);
        offset += result.hits.len;
        if (result.next == null) break;
        after = result.next;
    }
    try std.testing.expectEqual(exhaustive.len, offset);
    // Explicit score sort is identical to relevance order and works without numeric columns.
    const score_sort = [_]zs.search.SortSpec{.{ .kind = .score, .desc = true }};
    try sameHits(exhaustive, try old.searchSortedMulti(a, relevance, &score_sort, 1000));
    const mixed = [_]zs.search.SortSpec{ .{ .field = 3, .desc = true }, .{ .kind = .score, .desc = true }, .{ .field = 2 } };
    const expected_mixed = try a.dupe(zs.search.Hit, exhaustive);
    const MixOracle = struct {
        rows: []const PageRow,
        fn less(ctx: @This(), left: zs.search.Hit, right: zs.search.Hit) bool {
            // Physical doc IDs equal input ordinals in this five-segment premerge fixture.
            const l = ctx.rows[@as(usize, left.segment_ord) * 64 + left.doc_id];
            const r = ctx.rows[@as(usize, right.segment_ord) * 64 + right.doc_id];
            const first = PageOracle.compareOptional(u64, l.second, r.second, .{ .field = 3, .desc = true });
            if (first != .eq) return first == .lt;
            if (left.score != right.score) return left.score > right.score;
            const next = PageOracle.compareOptional(i64, l.first, r.first, .{ .field = 2 });
            if (next != .eq) return next == .lt;
            return l.ordinal < r.ordinal;
        }
    };
    std.mem.sort(zs.search.Hit, expected_mixed, MixOracle{ .rows = &rows }, MixOracle.less);
    after = null;
    offset = 0;
    while (true) {
        const page = try old.searchPage(a, relevance, &mixed, 7, after);
        try sameHits(page.hits, expected_mixed[offset .. offset + page.hits.len]);
        offset += page.hits.len;
        if (page.next == null) break;
        after = page.next;
    }
    try std.testing.expectEqual(expected_mixed.len, offset);

    const cursor = (try old.searchPage(a, all, &sorts, 7, null)).next.?;
    var same = try zs.IndexReader.open(gpa, io, path);
    defer same.deinit();
    try sameHits((try old.searchPage(a, all, &sorts, 7, cursor)).hits, (try same.searchPage(a, all, &sorts, 7, cursor)).hits);
    try std.testing.expectError(error.InvalidCursor, old.searchPage(a, constant, &sorts, 0, cursor));
    try std.testing.expectError(error.InvalidCursor, old.searchPage(a, all, &reversed, 0, cursor));
    var bad = cursor;
    bad.last.doc_id = std.math.maxInt(u32);
    try std.testing.expectError(error.InvalidCursor, old.searchPage(a, all, &sorts, 0, bad));
    bad = cursor;
    bad.last.score += 1;
    try std.testing.expectError(error.InvalidCursor, old.searchPage(a, all, &sorts, 0, bad));
    bad = cursor;
    const values = try a.dupe(zs.search.SortValue, bad.values);
    values[0].encoded ^= 1;
    bad.values = values;
    try std.testing.expectError(error.InvalidCursor, old.searchPage(a, all, &sorts, 0, bad));
    _ = try w.deleteExactTerm("id", "d0001");
    try w.commit();
    var deleted = try w.reader();
    defer deleted.deinit();
    try std.testing.expectError(error.StaleCursor, deleted.searchPage(a, all, &sorts, 0, cursor));
    const live = try a.alloc(PageRow, rows.len - 1);
    live[0] = rows[0];
    @memcpy(live[1..], rows[2..]);
    try verifyPages(&old, all, &sorts, &rows);
    try verifyPages(&deleted, all, &sorts, live);
    try w.optimize();
    var merged = try w.reader();
    defer merged.deinit();
    try std.testing.expectError(error.StaleCursor, merged.searchPage(a, all, &sorts, 0, cursor));
    try verifyPages(&merged, all, &sorts, live);
    try std.testing.expect(try old.refresh());
    try std.testing.expectError(error.StaleCursor, old.searchPage(a, all, &sorts, 0, cursor));
}

test "numeric docvalues multivalue range sorting prefilter and merge lifecycle" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "n", .type = .i64, .multi_valued = true });
    _ = try schema.addField(.{ .name = "u", .type = .u64, .multi_valued = true });
    _ = try schema.addField(.{ .name = "f", .type = .f64, .multi_valued = true });
    _ = try schema.addField(.{ .name = "v", .type = .vector, .dimensions = 2, .metric = .l2, .vector_index = .{ .algorithm = .flat } });
    _ = try schema.addField(.{ .name = "single", .type = .u64 });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "keep" }, .{ .field_id = 1, .value = "-10" }, .{ .field_id = 1, .value = "10" }, .{ .field_id = 1, .value = "10" }, .{ .field_id = 2, .value = "0" }, .{ .field_id = 2, .value = "18446744073709551615" }, .{ .field_id = 3, .value = "-0" }, .{ .field_id = 3, .value = "1e300" }, .{ .field_id = 5, .value = "7" } }, .vectors = &.{.{ .field_id = 4, .values = &.{ 2, 0 } }} });
    try writer.commit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "keep" }, .{ .field_id = 1, .value = "9" }, .{ .field_id = 3, .value = "-1e300" } }, .vectors = &.{.{ .field_id = 4, .values = &.{ 3, 0 } }} });
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "keep" }, .{ .field_id = 1, .value = "50" }, .{ .field_id = 1, .value = "-50" } }, .vectors = &.{.{ .field_id = 4, .values = &.{ 0, 0 } }} });
    try writer.addEncodedDocument(.{});
    var reader = try writer.reader();
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = Query{ .root = .match_all };
    const filter = Query{ .root = .{ .range = .{ .field = 1, .min = try zs.writer.parseNumeric(.i64, "9"), .max = try zs.writer.parseNumeric(.i64, "11") } } };
    try std.testing.expectEqual(@as(u64, 2), try reader.count(a, filter));
    const exact = try reader.knn(a, 4, &.{ 0, 0 }, 1, filter);
    try std.testing.expectEqual(@as(usize, 1), exact.len);
    try std.testing.expectEqual(@as(u32, 0), exact[0].segment_ord);
    try std.testing.expectEqual(@as(u32, 0), exact[0].doc_id);
    const hybrid = try reader.hybrid(a, term("keep"), 4, &.{ 0, 0 }, 1, filter, .{});
    try std.testing.expectEqual(exact[0].segment_ord, hybrid[0].segment_ord);
    try std.testing.expectEqual(exact[0].doc_id, hybrid[0].doc_id);
    const sorts = [_]zs.search.SortSpec{.{ .field = 1, .selector = .max }};
    const hits = try reader.searchSortedMulti(a, all, &sorts, 10);
    for (hits, [_]u32{ 1, 0, 2, 3 }) |hit, wanted| try std.testing.expectEqual(wanted, hit.doc_id + if (hit.segment_ord == 0) @as(u32, 0) else 1);
    const first = try reader.searchPage(a, all, &sorts, 1, null);
    try sameHits(hits[1..2], (try reader.searchPage(a, all, &sorts, 1, first.next)).hits);
    try std.testing.expectError(error.InvalidCursor, reader.searchPage(a, all, &.{.{ .field = 1, .selector = .min }}, 1, first.next));
    var raw = try reader.numericValues(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 1, .{});
    defer raw.deinit();
    try std.testing.expectEqual(@as(usize, 3), raw.items.len);
    try std.testing.expectEqual(try zs.writer.parseNumeric(.i64, "-10"), raw.items[0]);
    try std.testing.expectEqual(try zs.writer.parseNumeric(.i64, "10"), raw.items[1]);
    try std.testing.expectEqual(raw.items[1], raw.items[2]);
    try std.testing.expectError(error.QueryTooComplex, reader.numericValues(gpa, .{ .segment_ord = 0, .doc_id = 0 }, 1, .{ .max_values = 2 }));
    try std.testing.expectError(error.MultiValuedField, reader.segments[0].columnValue(1, 0));
    const unsigned = Query{ .root = .{ .range = .{ .field = 2, .min = std.math.maxInt(u64), .max = std.math.maxInt(u64) } } };
    try std.testing.expectEqual(@as(u64, 1), try reader.count(a, unsigned));
    try writer.commit();
    try zs.integrity.checkIndex(gpa, io, path);
    try writer.optimize();
    try zs.integrity.checkIndex(gpa, io, path);
    var merged = try zs.IndexReader.open(gpa, io, path);
    defer merged.deinit();
    try std.testing.expectEqual(@as(u64, 2), try merged.count(a, filter));
    try std.testing.expectEqual(@as(usize, 3), (try (try merged.segments[0].numeric_reader.?.field(1)).?.row(0)).len());
    _ = try writer.deleteQuery(filter);
    try writer.commit();
    _ = try merged.refresh();
    try std.testing.expectEqual(@as(u64, 0), try merged.count(a, filter));
    try std.testing.expectEqual(@as(u64, 2), try reader.count(a, filter));
    try writer.optimize();
    try zs.integrity.checkIndex(gpa, io, path);
}

test "payload numeric JSON candidates match scan through delta deletion and merge" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "indexed", .type = .u64, .multi_valued = true, .filter_index = true });
    _ = try schema.addField(.{ .name = "object", .type = .json, .json_options = .{ .indexed_paths = &.{ &.{"n"}, &.{"tag"} } } });
    _ = try schema.addField(.{ .name = "id", .type = .string });
    _ = try schema.addField(.{ .name = "scanned", .type = .u64, .multi_valued = true });
    _ = try schema.addField(.{ .name = "object_scan", .type = .json });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..512) |i| {
        var number_buffer: [24]u8 = undefined;
        var json_buffer: [128]u8 = undefined;
        var id_buffer: [24]u8 = undefined;
        const number = try std.fmt.bufPrint(&number_buffer, "{d}", .{i % 64});
        const object = if (i == 0) "{\"n\":9007199254740993,\"tag\":[1,true,\"z\"]}" else if (i == 1) "{\"n\":9007199254740992.0,\"tag\":1}" else try std.fmt.bufPrint(&json_buffer, "{{\"n\":[{d},{d}.0,\"{d}\"],\"tag\":\"common\"}}", .{ i % 64, i % 64, i % 64 });
        const id = try std.fmt.bufPrint(&id_buffer, "{d}", .{i});
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = number }, .{ .field_id = 0, .value = number },
            .{ .field_id = 1, .value = object }, .{ .field_id = 2, .value = id },
            .{ .field_id = 3, .value = number }, .{ .field_id = 3, .value = number },
            .{ .field_id = 4, .value = object },
        } });
        if (i == 255) try writer.flushSegment();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const Check = struct {
        fn candidates(result: anytype, docs: u32, expected: []const u32) !void {
            try std.testing.expectEqual(expected.len, @as(usize, result.count));
            switch (result.values) {
                .ids => |ids| try std.testing.expectEqualSlices(u32, expected, ids),
                .bitmap => |bits| {
                    try std.testing.expectEqual((@as(usize, docs) + 7) / 8, bits.len);
                    for (0..docs) |doc| {
                        const got = bits[doc / 8] & (@as(u8, 1) << @as(u3, @intCast(doc % 8))) != 0;
                        try std.testing.expectEqual(std.mem.indexOfScalar(u32, expected, @intCast(doc)) != null, got);
                    }
                },
            }
        }
        fn run(r: *zs.IndexReader, alloc: std.mem.Allocator, n: u64) !void {
            const indexed = Query{ .root = .{ .range = .{ .field = 0, .min = n, .max = n } } };
            const scanned = Query{ .root = .{ .range = .{ .field = 3, .min = n, .max = n } } };
            try sameHits(try r.search(alloc, indexed, 512), try r.searchExhaustive(alloc, scanned, 512));
            const numeric: zs.json_fields.Predicate = .{ .equal = .{ .f64 = @floatFromInt(n) } };
            const j_indexed = Query{ .root = .{ .json_path = .{ .field = 1, .path = &.{"n"}, .predicate = numeric } } };
            const j_scanned = Query{ .root = .{ .json_path = .{ .field = 4, .path = &.{"n"}, .predicate = numeric } } };
            try sameHits(try r.search(alloc, j_indexed, 512), try r.searchExhaustive(alloc, j_scanned, 512));
            // Sparse predicate leads a conjunction and must support advance(target).
            const indexed_and = Query{ .root = .{ .boolean = .{ .musts = &.{ indexed.root, j_indexed.root } } } };
            const scanned_and = Query{ .root = .{ .boolean = .{ .musts = &.{ scanned.root, j_scanned.root } } } };
            try sameHits(try r.search(alloc, indexed_and, 3), try r.searchExhaustive(alloc, scanned_and, 3));
        }
    };
    try Check.run(&reader, a, 7);
    try Check.run(&reader, a, 55);
    for ([_]zs.json_fields.Predicate{ .{ .equal = .{ .u64 = 9007199254740993 } }, .{ .equal = .{ .f64 = 9007199254740992 } } }, 0..) |predicate, expected_doc| {
        const query = Query{ .root = .{ .json_path = .{ .field = 1, .path = &.{"n"}, .predicate = predicate } } };
        const oracle = Query{ .root = .{ .json_path = .{ .field = 4, .path = &.{"n"}, .predicate = predicate } } };
        const hits = try reader.search(a, query, 10);
        try sameHits(hits, try reader.searchExhaustive(a, oracle, 10));
        try std.testing.expectEqual(@as(usize, 1), hits.len);
        try std.testing.expectEqual(@as(u32, @intCast(expected_doc)), hits[0].doc_id);
    }
    const boolean_exact: zs.json_fields.Query = .{ .field = 1, .path = &.{"tag"}, .predicate = .{ .equal = .{ .boolean = true } } };
    const boolean_candidates = (try reader.segments[0].payload.json(a, boolean_exact)).?;
    try std.testing.expectEqualSlices(u32, &.{0}, boolean_candidates);
    const refined = try reader.search(a, .{ .root = .{ .json_path = boolean_exact } }, 10);
    try std.testing.expectEqual(@as(usize, 1), refined.len);
    try std.testing.expectEqual(@as(u32, 0), refined[0].doc_id);
    const boolean_range: Query = .{ .root = .{ .json_path = .{ .field = 1, .path = &.{"tag"}, .predicate = .{ .range = .{ .max = .{ .boolean = true } } } } } };
    try std.testing.expectError(error.InvalidQuery, reader.search(a, boolean_range, 10));
    const narrow = (try reader.segments[0].payload.numeric(a, 0, 7, 7, .unknown)).?;
    try Check.candidates(narrow, 256, &.{ 7, 71, 135, 199 });
    // Broad null was the former ID-materialization policy, not a different
    // result contract. Preserve the independent set and legacy DF expectation.
    const broad = (try reader.segments[0].payload.numeric(a, 0, 0, 63, .unknown)).?;
    var all_ids: [256]u32 = undefined;
    for (&all_ids, 0..) |*id, i| id.* = @intCast(i);
    try Check.candidates(broad, 256, &all_ids);
    try std.testing.expectEqual(@as(u32, 256), broad.approximate);
    try sameHits(try reader.search(a, .{ .root = .{ .range = .{ .field = 0, .min = 0, .max = 63 } } }, 512), try reader.searchExhaustive(a, .{ .root = .{ .range = .{ .field = 3, .min = 0, .max = 63 } } }, 512));
    const no_match = (try reader.segments[0].payload.numeric(a, 0, 999, 999, .unknown)).?;
    try Check.candidates(no_match, 256, &.{});
    _ = try writer.deleteExactTerm("id", "7");
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "55" },
        .{ .field_id = 1, .value = "{\"n\":55,\"tag\":true}" },
        .{ .field_id = 2, .value = "7" },
        .{ .field_id = 3, .value = "55" },
        .{ .field_id = 4, .value = "{\"n\":55,\"tag\":true}" },
    } });
    _ = try writer.deleteExactTerm("id", "71");
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 2, .value = "71" }} });
    _ = try writer.deleteExactTerm("id", "55");
    try writer.commit();
    var current = try zs.IndexReader.open(gpa, io, path);
    defer current.deinit();
    try Check.run(&current, a, 7);
    try Check.run(&current, a, 55);
    try std.testing.expectEqual(@as(u64, 1), try reader.count(a, .{ .root = .{ .json_path = boolean_exact } }));
    try std.testing.expectEqual(@as(u64, 2), try current.count(a, .{ .root = .{ .json_path = boolean_exact } }));
    try std.testing.expectEqual(@as(u64, 510), try current.count(a, .{ .root = .{ .json_path = .{ .field = 1, .path = &.{"tag"} } } }));

    const seven: Query = .{ .root = .{ .range = .{ .field = 0, .min = 7, .max = 7 } } };
    try std.testing.expectEqual(@as(u64, 8), try reader.count(a, seven));
    try std.testing.expectEqual(@as(u64, 6), try current.count(a, seven));
    try writer.optimize();
    var merged = try zs.IndexReader.open(gpa, io, path);
    defer merged.deinit();
    try Check.run(&merged, a, 7);
    try Check.run(&merged, a, 55);
    const Failures = struct {
        fn run(alloc: std.mem.Allocator, r: *zs.IndexReader, query: Query) !void {
            var result = try r.searchOwned(alloc, query, &.{}, 2, null, .{});
            defer result.deinit();
            try std.testing.expectEqual(@as(usize, 2), result.page.hits.len);
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, Failures.run, .{ &current, seven });
}

test "numeric codec bounds prune whole blocks with exact counts and continuation" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "number", .type = .u64 });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..1025) |i| {
        var bytes: [24]u8 = undefined;
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = try std.fmt.bufPrint(&bytes, "{d}", .{i}) }} });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const query = Query{ .root = .match_all };
    const sorts = [_]zs.search.SortSpec{.{ .field = 0 }};
    var first = try reader.searchOwned(gpa, query, &sorts, 10, null, .{ .max_matches = 128 });
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 10), first.page.hits.len);
    for (first.page.hits, 0..) |hit, i| try std.testing.expectEqual(@as(u32, @intCast(i)), hit.doc_id);
    try std.testing.expect(first.matches <= 128);
    var second = try reader.searchOwned(gpa, query, &sorts, 10, first.page.next, .{ .max_matches = 128 });
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 10), second.page.hits.len);
    for (second.page.hits, 10..) |hit, i| try std.testing.expectEqual(@as(u32, @intCast(i)), hit.doc_id);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expectEqual(@as(u64, 1025), try reader.count(arena.allocator(), query));
    const compound = [_]zs.search.SortSpec{ .{ .kind = .score, .desc = true }, .{ .field = 0 }, .{ .kind = .score } };
    var page = try reader.searchOwned(gpa, query, &compound, 10, null, .{ .max_matches = 128, .offset = 40 });
    defer page.deinit();
    for (page.page.hits, 40..) |hit, i| {
        try std.testing.expectEqual(@as(u32, @intCast(i)), hit.doc_id);
        try std.testing.expectEqual(@as(f32, 1), hit.score);
    }
    try std.testing.expectEqual(@as(usize, 10), page.page.hits.len);
    try std.testing.expect(page.matches <= 128);
    var counted = try reader.searchOwned(gpa, query, &compound, 10, null, .{ .exact_count = true, .offset = 40 });
    defer counted.deinit();
    try sameHits(page.page.hits, counted.page.hits);
    try std.testing.expectEqual(@as(u64, 1025), counted.matches);
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(gpa, query, &compound, 10, null, .{ .exact_count = true, .max_matches = 128 }));
    var bounded = try reader.searchOwned(gpa, query, &compound, 10, null, .{ .offset = 40, .max_work = page.work });
    defer bounded.deinit();
    try sameHits(page.page.hits, bounded.page.hits);
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(gpa, query, &compound, 10, null, .{ .offset = 40, .max_work = page.work - 1 }));
    const Failure = struct {
        fn run(allocator: std.mem.Allocator, r: *zs.IndexReader, specs: []const zs.search.SortSpec) !void {
            var result = try r.searchOwned(allocator, .{ .root = .match_all }, specs, 10, null, .{ .offset = 40 });
            defer result.deinit();
            try std.testing.expectEqual(@as(usize, 10), result.page.hits.len);
        }
    };
    try allocation_test_mod.checkAllFailures(gpa, Failure.run, .{ &reader, @as([]const zs.search.SortSpec, &compound) });
}

test "numeric codec bounds preserve independent missing extreme tie pages parallel and delta snapshots" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = try pageSchema();
    defer schema.deinit();
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    var rows: [513]PageRow = undefined;
    var input = std.heap.ArenaAllocator.init(gpa);
    defer input.deinit();
    const a = input.allocator();
    for (&rows, 0..) |*row, i| {
        const missing_block = i / 128 == 1;
        row.* = .{
            .ordinal = @intCast(i),
            .first = if (missing_block or i % 61 == 0) null else if (i == 500) std.math.minInt(i64) else if (i == 501) std.math.maxInt(i64) else @as(i64, @intCast(i / 128 * 100 + i % 7)) - 300,
            .second = if (missing_block or i % 67 == 0) null else if (i >= 500) std.math.maxInt(u64) - i % 7 else i / 128 * 100 + i % 7,
            .third = if (missing_block or i % 71 == 0) null else if (i == 510) std.math.floatMax(f64) else if (i == 511) -std.math.floatMax(f64) else @as(f64, @floatFromInt(i / 128 * 100 + i % 7)) / 2 - 150,
        };
        var fields: std.ArrayList(zs.schema.DocField) = .empty;
        try fields.appendSlice(a, &.{ .{ .field_id = 0, .value = if (i % 3 == 0) "alpha" else "beta" }, .{ .field_id = 1, .value = try std.fmt.allocPrint(a, "d{d:0>4}", .{i}) } });
        if (row.first) |v| try fields.append(a, .{ .field_id = 2, .value = try std.fmt.allocPrint(a, "{d}", .{v}) });
        if (row.second) |v| try fields.append(a, .{ .field_id = 3, .value = try std.fmt.allocPrint(a, "{d}", .{v}) });
        if (row.third) |v| try fields.append(a, .{ .field_id = 4, .value = try std.fmt.allocPrint(a, "{e}", .{v}) });
        try writer.addEncodedDocument(.{ .fields = fields.items });
        if (i == 255) try writer.commit();
    }
    try writer.commit();
    var old = try writer.reader();
    defer old.deinit();
    const query = Query{ .root = .match_all };
    for ([_]u16{ 2, 3, 4 }) |field| for ([_]bool{ false, true }) |desc| for ([_]bool{ false, true }) |missing_first| {
        const sorts = [_]zs.search.SortSpec{.{ .field = field, .desc = desc, .missing_first = missing_first }};
        try verifyPages(&old, query, &sorts, &rows);
        const compound = [_]zs.search.SortSpec{ .{ .kind = .score, .desc = !desc }, sorts[0], .{ .field = if (field == 3) 2 else 3, .desc = !desc } };
        try verifyPages(&old, query, &compound, &rows);
    };
    var subset: std.ArrayList(PageRow) = .empty;
    defer subset.deinit(gpa);
    for (rows) |row| if (row.ordinal % 3 == 0) try subset.append(gpa, row);
    const sorts = [_]zs.search.SortSpec{ .{ .field = 3, .missing_first = true }, .{ .field = 2, .desc = true } };
    try verifyPages(&old, term("alpha"), &sorts, subset.items);
    var serial = try old.searchOwned(gpa, query, &sorts, 100, null, .{});
    defer serial.deinit();
    var expected = rows;
    _ = try writer.deleteExactTerm("id", "d0512");
    {
        var fields: std.ArrayList(zs.schema.DocField) = .empty;
        try fields.appendSlice(a, &.{ .{ .field_id = 0, .value = "beta" }, .{ .field_id = 1, .value = "d0512" } });
        if (rows[512].first) |v| try fields.append(a, .{ .field_id = 2, .value = try std.fmt.allocPrint(a, "{d}", .{v}) });
        try fields.append(a, .{ .field_id = 3, .value = "42" });
        if (rows[512].third) |v| try fields.append(a, .{ .field_id = 4, .value = try std.fmt.allocPrint(a, "{e}", .{v}) });
        try writer.addEncodedDocument(.{ .fields = fields.items });
    }
    try writer.commit();
    var updated = try writer.reader();
    defer updated.deinit();
    expected[512].second = 42;
    try verifyPages(&updated, query, &sorts, &expected);
    _ = try writer.deleteExactTerm("id", "d0512");
    {
        var fields: std.ArrayList(zs.schema.DocField) = .empty;
        try fields.appendSlice(a, &.{ .{ .field_id = 0, .value = "beta" }, .{ .field_id = 1, .value = "d0512" } });
        if (rows[512].first) |v| try fields.append(a, .{ .field_id = 2, .value = try std.fmt.allocPrint(a, "{d}", .{v}) });
        if (rows[512].third) |v| try fields.append(a, .{ .field_id = 4, .value = try std.fmt.allocPrint(a, "{e}", .{v}) });
        try writer.addEncodedDocument(.{ .fields = fields.items });
    }
    _ = try writer.deleteExactTerm("id", "d0001");
    try writer.commit();
    var cleared = try writer.reader();
    defer cleared.deinit();
    expected[512].second = null;
    var surviving: std.ArrayList(PageRow) = .empty;
    defer surviving.deinit(gpa);
    for (expected) |row| if (row.ordinal != 1) try surviving.append(gpa, row);
    try verifyPages(&cleared, query, &sorts, surviving.items);
    try verifyPages(&old, query, &sorts, &rows);
}

test "numeric native batches preserve partial K deleted rows missing values and continuation" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = try pageSchema();
    defer schema.deinit();
    var writer = try zs.IndexWriter.create(gpa, io, fixture.path(), &schema);
    defer writer.deinit();
    var memory = std.heap.ArenaAllocator.init(gpa);
    defer memory.deinit();
    const a = memory.allocator();
    var rows: std.ArrayList(PageRow) = .empty;
    for (0..513) |i| {
        const member = i % 3 != 0 and (i < 191 or i >= 321);
        const dead = i % 17 == 0;
        const row = PageRow{ .ordinal = @intCast(i), .first = if (i % 13 == 0) null else @as(i64, @intCast(i * 31 % 79)) - 39, .second = 0, .third = null };
        if (member and !dead) try rows.append(a, row);
        const fields = [_]zs.schema.DocField{
            .{ .field_id = 0, .value = if (member) (if (dead) "alpha kill" else "alpha") else (if (dead) "beta kill" else "beta") },
            .{ .field_id = 1, .value = try std.fmt.allocPrint(a, "d{d}", .{i}) },
            .{ .field_id = 3, .value = "0" },
            .{ .field_id = 2, .value = if (row.first) |v| try std.fmt.allocPrint(a, "{d}", .{v}) else "" },
        };
        try writer.addEncodedDocument(.{ .fields = fields[0..if (row.first != null) 4 else 3] });
    }
    try writer.commit();
    _ = try writer.deleteExactTerm("body", "kill");
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const clause = term("alpha").root;
    const query = Query{ .root = .{ .constant_score = &clause } };
    // Every key ties, including inside the first native batch. K is an
    // adoption limit, not permission to visit/debit the rest of that borrow.
    var partial = try reader.searchOwned(gpa, query, &.{.{ .field = 3 }}, 7, null, .{ .max_matches = 7 });
    defer partial.deinit();
    try std.testing.expectEqual(@as(usize, 7), partial.matches);
    for (partial.page.hits, rows.items[0..7]) |hit, row| try std.testing.expectEqual(row.ordinal, hit.doc_id);
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(gpa, query, &.{.{ .field = 3 }}, 7, null, .{ .max_matches = 6 }));
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(gpa, query, &.{.{ .field = 3 }}, 7, null, .{ .max_work = 1 }));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, reader.searchOwned(gpa, query, &.{.{ .field = 3 }}, 7, null, .{ .cancelled = &cancelled }));
    for ([_]bool{ false, true }) |desc| {
        const sorts = [_]zs.search.SortSpec{.{ .field = 2, .desc = desc, .missing_first = desc }};
        const ordered = try a.dupe(PageRow, rows.items);
        std.mem.sort(PageRow, ordered, PageOracle{ .sorts = &sorts }, PageOracle.less);
        const expected = try a.alloc(zs.search.Hit, ordered.len);
        for (ordered, expected) |row, *hit| hit.* = .{ .segment_ord = 0, .doc_id = row.ordinal, .score = 1 };
        var previous: ?zs.collection.Result = null;
        defer if (previous) |*value| value.deinit();
        var seen: usize = 0;
        while (seen < expected.len) {
            const page = try reader.searchOwned(gpa, query, &sorts, 19, if (previous) |value| value.page.next else null, .{});
            if (previous) |*value| value.deinit();
            previous = page;
            const end = @min(seen + 19, expected.len);
            try sameHits(expected[seen..end], page.page.hits);
            seen = end;
        }
        var counted = try reader.searchOwned(gpa, query, &sorts, 71, null, .{ .exact_count = true });
        defer counted.deinit();
        try sameHits(expected[0..71], counted.page.hits);
        try std.testing.expectEqual(@as(u64, expected.len), counted.total_hits.?);
        try std.testing.expectEqual(expected.len, counted.matches);
    }
}

test "numeric pruning preserves clustered scattered and changing value order" {
    for ([_]bool{ false, true }) |phase_reversal| {
        var fixture = try TestIndex.init();
        defer fixture.deinit();
        var schema = try pageSchema();
        defer schema.deinit();
        var writer = try zs.IndexWriter.create(gpa, io, fixture.path(), &schema);
        defer writer.deinit();
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var rows: [1025]PageRow = undefined;
        for (&rows, 0..) |*row, i| {
            row.* = .{ .ordinal = @intCast(i), .first = @intCast(i / 3), .second = (rows.len - i) / 3, .third = @floatFromInt(if (phase_reversal) (if (i < 128) i else 0) else i * 317 % rows.len / 3) };
            // Include ties and missing values. The unrelated order also alternates
            // improving and losing runs inside the same native candidate borrow.
            const fields = [_]zs.schema.DocField{
                .{ .field_id = 0, .value = try std.fmt.allocPrint(a, "base {s}{s}", .{ if (i % 384 < 192) "cluster " else "", if (i % 5 == 0) "scatter " else "" }) },
                .{ .field_id = 1, .value = try std.fmt.allocPrint(a, "d{d:0>4}", .{i}) },
                .{ .field_id = 2, .value = try std.fmt.allocPrint(a, "{d}", .{row.first.?}) },
                .{ .field_id = 3, .value = try std.fmt.allocPrint(a, "{d}", .{row.second.?}) },
                .{ .field_id = 4, .value = try std.fmt.allocPrint(a, "{d}", .{row.third.?}) },
            };
            if (!phase_reversal and i % 19 == 0) row.* = .{ .ordinal = @intCast(i), .first = null, .second = null, .third = null };
            try writer.addEncodedDocument(.{ .fields = fields[0..if (!phase_reversal and i % 19 == 0) 2 else fields.len] });
        }
        try writer.commit();
        var reader = try writer.reader();
        defer reader.deinit();
        for ([_][]const u8{ "cluster", "scatter" }, 0..) |word, pattern| {
            var selected: std.ArrayList(PageRow) = .empty;
            for (rows, 0..) |row, i| if (if (pattern == 0) i % 384 < 192 else i % 5 == 0) {
                try selected.append(a, row);
            };
            const clause = term(word).root;
            const query = Query{ .root = .{ .constant_score = &clause } };
            const field_ids: []const u16 = if (phase_reversal) &.{4} else &.{ 2, 3, 4 };
            for (field_ids) |field_id| for ([_]bool{ false, true }) |desc| for ([_]bool{ false, true }) |missing_first| {
                const sorts = [_]zs.search.SortSpec{.{ .field = field_id, .desc = desc, .missing_first = missing_first }};
                const ordered = try a.dupe(PageRow, selected.items);
                std.mem.sort(PageRow, ordered, PageOracle{ .sorts = &sorts }, PageOracle.less);
                const expected = try a.alloc(zs.search.Hit, ordered.len);
                for (ordered, expected) |row, *hit| hit.* = .{ .score = 1, .segment_ord = 0, .doc_id = row.ordinal };
                for ([_]usize{ 7, 31 }) |k| {
                    var first = try reader.searchOwned(gpa, query, &sorts, k, null, .{});
                    defer first.deinit();
                    try sameHits(expected[0..k], first.page.hits);
                    var second = try reader.searchOwned(gpa, query, &sorts, k, first.page.next, .{});
                    defer second.deinit();
                    try sameHits(expected[k .. 2 * k], second.page.hits);
                }
            };
        }
    }
}

test "numeric summary lowering preserves scores identities and execution boundaries" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "all", .type = .u64 });
    _ = try schema.addField(.{ .name = "partial", .type = .u64 });
    _ = try schema.addField(.{ .name = "empty", .type = .u64 });
    var writer = try zs.IndexWriter.create(gpa, io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..7) |doc| {
        const fields = [_]zs.schema.DocField{
            .{ .field_id = 0, .value = if (doc == 6) "deleted" else "live" },
            .{ .field_id = 1, .value = "17" },
            .{ .field_id = 2, .value = "17" },
        };
        try writer.addEncodedDocument(.{ .fields = fields[0..if (doc % 2 == 0) 3 else 2] });
    }
    try writer.commit();
    _ = try writer.deleteExactTerm("body", "deleted");
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    const arena = storage.allocator();
    const all = Node{ .range = .{ .field = 1, .min = 0, .max = 100 } };
    const partial = Node{ .range = .{ .field = 2, .min = 0, .max = 100 } };
    const empty = Node{ .range = .{ .field = 3, .min = 0, .max = 100 } };
    const zero_all = Node{ .boost = .{ .query = &all, .factor = 0 } };
    const zero_partial = Node{ .boost = .{ .query = &partial, .factor = 0 } };
    const zero_empty = Node{ .boost = .{ .query = &empty, .factor = 0 } };
    const pair = Node{ .boolean = .{ .musts = &.{ all, all } } };
    const cases = [_]struct { root: Node, count: usize, score: f32, partial: bool = false }{
        .{ .root = all, .count = 6, .score = 1 },
        .{ .root = partial, .count = 3, .score = 1, .partial = true },
        .{ .root = empty, .count = 0, .score = 1 },
        .{ .root = pair, .count = 6, .score = 2 },
        .{ .root = .{ .boost = .{ .query = &all, .factor = 3 } }, .count = 6, .score = 3 },
        .{ .root = .{ .boost = .{ .query = &all, .factor = 0 } }, .count = 6, .score = 0 },
        .{ .root = .{ .constant_score = &pair }, .count = 6, .score = 1 },
        .{ .root = .{ .boolean = .{ .musts = &.{ all, partial } } }, .count = 3, .score = 2, .partial = true },
        .{ .root = .{ .boolean = .{ .musts = &.{ zero_all, zero_all } } }, .count = 6, .score = 0 },
        .{ .root = .{ .boolean = .{ .musts = &.{ zero_all, partial } } }, .count = 3, .score = 1, .partial = true },
        .{ .root = .{ .boolean = .{ .musts = &.{ zero_all, zero_partial } } }, .count = 3, .score = 0, .partial = true },
        .{ .root = .{ .boolean = .{ .musts = &.{ zero_all, zero_empty } } }, .count = 0, .score = 0 },
        .{ .root = .{ .boolean = .{ .shoulds = &.{zero_all} } }, .count = 6, .score = 0 },
        .{ .root = .{ .boolean = .{ .musts = &.{all}, .shoulds = &.{zero_all}, .minimum_should_match = 1 } }, .count = 6, .score = 1 },
        .{ .root = .{ .boolean = .{ .musts = &.{all}, .must_nots = &.{zero_all} } }, .count = 0, .score = 0 },
    };
    for (cases) |case| {
        const hits = try reader.searchExhaustive(arena, .{ .root = case.root }, 10);
        try std.testing.expectEqual(case.count, hits.len);
        for (hits, 0..) |hit, i| {
            try std.testing.expectEqual(@as(u32, @intCast(if (case.partial) i * 2 else i)), hit.doc_id);
            try std.testing.expectEqual(case.score, hit.score);
        }
        if (hits.len >= 4) {
            var first = try reader.searchOwned(gpa, .{ .root = case.root }, &.{}, 2, null, .{});
            defer first.deinit();
            var second = try reader.searchOwned(gpa, .{ .root = case.root }, &.{}, 2, first.page.next, .{});
            defer second.deinit();
            try sameHits(hits[0..2], first.page.hits);
            try sameHits(hits[2..4], second.page.hits);
        }
    }
    // Removing every scored MUST identity must retain its original universe
    // and default MSM. A zero-score SHOULD still counts as a matching clause.
    for ([_]?u32{ null, 0, 1, 2, 3 }) |minimum| {
        const query = Query{ .root = .{ .boolean = .{ .musts = &.{zero_all}, .shoulds = &.{ zero_all, zero_partial }, .minimum_should_match = minimum } } };
        const expected: []const u32 = if ((minimum orelse 0) <= 1) &.{ 0, 1, 2, 3, 4, 5 } else if (minimum == 2) &.{ 0, 2, 4 } else &.{};
        const hits = try reader.searchExhaustive(arena, query, 10);
        try std.testing.expectEqual(@as(u64, expected.len), try reader.count(arena, query));
        try std.testing.expectEqual(expected.len, hits.len);
        for (expected, hits) |doc, hit| {
            try std.testing.expectEqual(doc, hit.doc_id);
            try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(hit.score)));
        }
    }
    // With explicit positive MSM, removing the only MUST also changes which
    // union mode owns the surviving scored SHOULD children.
    for ([_]u32{ 1, 2 }) |minimum| {
        const query = Query{ .root = .{ .boolean = .{ .musts = &.{zero_all}, .shoulds = &.{ all, partial }, .minimum_should_match = minimum } } };
        const hits = try reader.searchExhaustive(arena, query, 10);
        const expected: []const u32 = if (minimum == 1) &.{ 0, 2, 4, 1, 3, 5 } else &.{ 0, 2, 4 };
        try std.testing.expectEqual(expected.len, hits.len);
        for (expected, hits) |doc, hit| {
            try std.testing.expectEqual(doc, hit.doc_id);
            const score: f32 = if (doc % 2 == 0) 2 else 1;
            try std.testing.expectEqual(@as(u32, @bitCast(score)), @as(u32, @bitCast(hit.score)));
        }
        var first = try reader.searchOwned(gpa, query, &.{}, 2, null, .{});
        defer first.deinit();
        var second = try reader.searchOwned(gpa, query, &.{}, 2, first.page.next, .{});
        defer second.deinit();
        try sameHits(hits[0..2], first.page.hits);
        try sameHits(hits[2..@min(4, hits.len)], second.page.hits);
    }
    const optional = Query{ .root = .{ .boolean = .{ .musts = &.{zero_all}, .shoulds = &.{partial} } } };
    const optional_hits = try reader.searchExhaustive(arena, optional, 10);
    try std.testing.expectEqual(@as(usize, 6), optional_hits.len);
    for (optional_hits) |hit| try std.testing.expectEqual(@as(f32, if (hit.doc_id % 2 == 0) 1 else 0), hit.score);
    const excluded = Query{ .root = .{ .boolean = .{ .musts = &.{zero_all}, .must_nots = &.{zero_partial} } } };
    const excluded_hits = try reader.searchExhaustive(arena, excluded, 10);
    try std.testing.expectEqual(@as(usize, 3), excluded_hits.len);
    for (excluded_hits, 0..) |hit, i| {
        try std.testing.expectEqual(@as(u32, @intCast(2 * i + 1)), hit.doc_id);
        try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(hit.score)));
    }
    const prepared = try inspectQuery(&reader, arena, .{ .root = .{ .boolean = .{ .musts = &.{ all, term("live").root } } } });
    const lowering = lowering_mod.Context{ .schema = &reader.schema, .segments = reader.segments };
    // The constructor identity removes all from scoreless MUST; it is not a
    // callback-address guess and does not change the scored conjunction.
    const membership = (try lowering.compileNodeMode(arena, &reader.segments[0], prepared.root, prepared.statistics, .membership)).?;
    try std.testing.expect(membership.specialization() == .membership_term);
    const scored = (try lowering.compileNodeMode(arena, &reader.segments[0], prepared.root, prepared.statistics, .scored)).?;
    try std.testing.expect(scored.specialization() == .conjunction);
    // Empty presence returns no scorer rather than an exists scan.
    try std.testing.expect(try lowering.compileNodeMode(arena, &reader.segments[0], empty, prepared.statistics, .membership) == null);
    var cancelled = std.atomic.Value(bool).init(false);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = std.math.maxInt(usize) };
    scope.enter();
    defer scope.leave();
    // Measure work in the real lowering/iterator, then use that exact boundary.
    var measured = (try lowering.compileNodeMode(arena, &reader.segments[0], all, prepared.statistics, .membership)).?;
    var count: usize = 0;
    while (try measured.next()) count += 1;
    try std.testing.expectEqual(@as(usize, 6), count);
    const work = scope.work.load(.monotonic);
    for ([_]usize{ work, work - 1 }) |limit| {
        scope.work.store(0, .monotonic);
        scope.max_work = limit;
        var cursor = (try lowering.compileNodeMode(arena, &reader.segments[0], all, prepared.statistics, .membership)).?;
        var failure: ?anyerror = null;
        while (cursor.next() catch |err| failed: {
            failure = err;
            break :failed false;
        }) {}
        if (limit == work) try std.testing.expect(failure == null) else try std.testing.expectEqual(error.QueryTooComplex, failure.?);
    }
    scope.max_work = std.math.maxInt(usize);
    var live = (try lowering.compileNodeMode(arena, &reader.segments[0], all, prepared.statistics, .membership)).?;
    try std.testing.expect(try live.next());
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, live.next());
    try std.testing.expectError(error.SearchCancelled, lowering.compileNodeMode(arena, &reader.segments[0], empty, prepared.statistics, .membership));
    cancelled.store(false, .release);
    try std.testing.expect(try live.next());
    try std.testing.expectEqual(@as(u32, 1), live.doc());
    // Deleting matching documents removes their presence in new readers while
    // the pinned reader retains its original presence snapshot.
    _ = try writer.deleteQuery(term("live"));
    try writer.commit();
    var changed = try writer.reader();
    defer changed.deinit();
    try std.testing.expectEqual(@as(u64, 0), try changed.count(arena, .{ .root = partial }));
    try std.testing.expectEqual(@as(u64, 0), try changed.count(arena, .{ .root = .{ .exists = 1 } }));
    try std.testing.expectEqual(@as(u64, 6), try reader.count(arena, .{ .root = all }));
    const filtered = Query{ .root = .{ .boolean = .{ .musts = &.{ term("live").root, zero_all } } } };
    try std.testing.expectEqual(@as(usize, 0), (try changed.searchExhaustive(arena, filtered, 10)).len);
    try std.testing.expectEqual(@as(usize, 6), (try reader.searchExhaustive(arena, filtered, 10)).len);
}

test "numeric zero score all MUST restores term blocks and preserves provider signed zero" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "number", .type = .u64 });
    var writer = try zs.IndexWriter.create(gpa, io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..257) |_| try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "live" },
        .{ .field_id = 1, .value = "17" },
    } });
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    const arena = storage.allocator();
    const all = Node{ .range = .{ .field = 1, .min = 0, .max = 100 } };
    const zero_all = Node{ .boost = .{ .query = &all, .factor = 0 } };
    const live = term("live");
    const baseline = try reader.searchExhaustive(arena, live, 300);
    try std.testing.expectEqual(@as(usize, 257), baseline.len);
    var baseline_top = try reader.searchOwned(gpa, live, &.{}, 7, null, .{});
    defer baseline_top.deinit();
    const lowering = lowering_mod.Context{ .schema = &reader.schema, .segments = reader.segments };
    for ([_]Node{
        .{ .boolean = .{ .musts = &.{ live.root, zero_all } } },
        .{ .boolean = .{ .musts = &.{ zero_all, live.root, zero_all } } },
    }) |root| {
        const query = Query{ .root = root };
        const prepared = try inspectQuery(&reader, arena, query);
        const scorer = (try lowering.compileNodeMode(arena, &reader.segments[0], prepared.root, prepared.statistics, .scored)).?;
        try std.testing.expect(scorer.specialization() == .term);
        try std.testing.expect(scorer.block_stream and scorer.streamFn != null);
        try std.testing.expectEqual(@as(u32, 257), scorer.approx_df);
        // IDs/count are independent. For finite positive BM25, adding +0 is
        // an exact identity, so the production baseline supplies score bits.
        const hits = try reader.searchExhaustive(arena, query, 300);
        try std.testing.expectEqual(@as(usize, 257), hits.len);
        for (hits, baseline, 0..) |hit, plain, doc| {
            try std.testing.expectEqual(@as(u32, @intCast(doc)), hit.doc_id);
            try std.testing.expectEqual(@as(u32, @bitCast(plain.score)), @as(u32, @bitCast(hit.score)));
        }
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(gpa, query, &.{}, 7, null, .{ .max_work = 1 }));
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(gpa, query, &.{}, 7, null, .{ .max_bytes = 1 }));
        {
            var cancelled = std.atomic.Value(bool).init(false);
            var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = std.math.maxInt(usize) };
            scope.enter();
            defer scope.leave();
            var cursor = (try lowering.compileNodeMode(arena, &reader.segments[0], prepared.root, prepared.statistics, .scored)).?;
            try std.testing.expect(try cursor.next());
            cancelled.store(true, .release);
            try std.testing.expectError(error.SearchCancelled, cursor.next());
            cancelled.store(false, .release);
            try std.testing.expect(try cursor.next());
            try std.testing.expectEqual(@as(u32, 1), cursor.doc());
        }
        var first = try reader.searchOwned(gpa, query, &.{}, 7, null, .{});
        defer first.deinit();
        var second = try reader.searchOwned(gpa, query, &.{}, 7, first.page.next, .{});
        defer second.deinit();
        try sameHits(baseline[0..7], first.page.hits);
        try sameHits(baseline[7..14], second.page.hits);
        for ([_][]const zs.search.Hit{ first.page.hits, second.page.hits }) |page| for (page) |hit| try std.testing.expectEqual(@as(u32, @bitCast(baseline[hit.doc_id].score)), @as(u32, @bitCast(hit.score)));
        // The score gate reduces offers, not this equal-score fixture's live
        // visits. Preserve the owned result's independent visitation contract.
        try std.testing.expectEqual(baseline_top.matches, first.matches);
        try std.testing.expectEqual(@as(u64, 257), first.matches);
        var counted = try reader.searchOwned(gpa, query, &.{}, 7, null, .{ .exact_count = true });
        defer counted.deinit();
        try std.testing.expectEqual(@as(?u64, 257), counted.total_hits);
        try sameHits(baseline[0..7], counted.page.hits);
        // Field collection replays retained_scored for result scores and its
        // continuation anchor. Equal numeric keys make IDs an independent order.
        var field_first = try reader.searchOwned(gpa, query, &.{.{ .field = 1 }}, 7, null, .{});
        defer field_first.deinit();
        var field_second = try reader.searchOwned(gpa, query, &.{.{ .field = 1 }}, 7, field_first.page.next, .{});
        defer field_second.deinit();
        try sameHits(baseline[0..7], field_first.page.hits);
        try sameHits(baseline[7..14], field_second.page.hits);
        for ([_][]const zs.search.Hit{ field_first.page.hits, field_second.page.hits }) |page| for (page) |hit| try std.testing.expectEqual(@as(u32, @bitCast(baseline[hit.doc_id].score)), @as(u32, @bitCast(hit.score)));
    }
    const Provider = struct {
        fn score(_: []const u8, _: zs.similarity.Inputs) f32 {
            return @bitCast(@as(u32, 0x80000000));
        }
    };
    const similarity = zs.similarity.BM25{ .provider = .{ .name = "negative-zero", .score = Provider.score } };
    const plain_provider = try reader.searchExhaustive(arena, .{ .root = live.root, .similarity = similarity }, 7);
    const provider_query = Query{ .root = .{ .boolean = .{ .musts = &.{ live.root, zero_all } } }, .similarity = similarity };
    const provider_prepared = try inspectQuery(&reader, arena, provider_query);
    const provider_scorer = (try lowering.compileNodeMode(arena, &reader.segments[0], provider_prepared.root, provider_prepared.statistics, .scored)).?;
    try std.testing.expect(provider_scorer.specialization() == .conjunction and !provider_scorer.block_stream);
    const provider_hits = try reader.searchExhaustive(arena, provider_query, 7);
    try std.testing.expectEqual(@as(usize, 7), provider_hits.len);
    for (plain_provider, provider_hits, 0..) |plain, hit, doc| {
        try std.testing.expectEqual(@as(u32, @intCast(doc)), hit.doc_id);
        try std.testing.expectEqual(@as(u32, 0x80000000), @as(u32, @bitCast(plain.score)));
        // IEEE -0 + +0 is +0. Dropping this MUST under a provider changes bits.
        try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(hit.score)));
    }
}

test "numeric summary retains indexed constant child frequency and scored sum order" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "number", .type = .u64, .filter_index = true });
    var writer = try zs.IndexWriter.create(gpa, io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..8) |doc| {
        const fields = [_]zs.schema.DocField{
            .{ .field_id = 0, .value = if (doc < 3) "a b" else if (doc == 3) "b" else "other" },
            .{ .field_id = 1, .value = "17" },
        };
        try writer.addEncodedDocument(.{ .fields = fields[0..if (doc < 2) 2 else 1] });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    const arena = storage.allocator();
    const range = Node{ .range = .{ .field = 1, .min = 0, .max = 100 } };
    const a = term("a").root;
    const b = term("b").root;
    const constant_b = Node{ .constant_score = &b };
    const query = Query{ .root = .{ .boolean = .{ .musts = &.{
        .{ .constant_score = &range },
        .{ .constant_score = &a },
        .{ .boost = .{ .query = &constant_b, .factor = 16777216 } },
    } } } };
    const prepared = try inspectQuery(&reader, arena, query);
    const lowering = lowering_mod.Context{ .schema = &reader.schema, .segments = reader.segments };
    const child = (try lowering.compileNodeMode(arena, &reader.segments[0], range, prepared.statistics, .child_membership)).?;
    try std.testing.expectEqual(@as(u32, 2), child.approx_df);
    const hits = try reader.searchExhaustive(arena, query, 10);
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    for (hits, 0..) |hit, doc| {
        try std.testing.expectEqual(@as(u32, @intCast(doc)), hit.doc_id);
        // DF2 then DF3 then DF4: (1+1)+2^24. Reordering loses two.
        try std.testing.expectEqual(@as(f32, 16777218), hit.score);
    }
}

test "numeric summary never conceals invalid present boolean storage" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "flag", .type = .boolean });
    var writer = try zs.IndexWriter.create(gpa, io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "true" }} });
    try writer.commit();
    var column: std.ArrayList(u8) = .empty;
    defer column.deinit(gpa);
    try zs.formats.writeColumns(&column, gpa, 1, &.{.{ .field_id = 0, .values = &.{2} }});
    try corruptSegment(&writer.dir, writer.mn.segments.items[0].idSlice(), "column", column.items);
    try renewTestLedger(&writer);
    var reader = try zs.IndexReader.open(gpa, io, fixture.path());
    defer reader.deinit();
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    const query = Query{ .root = .{ .range = .{ .field = 0, .min = 0, .max = 3 } } };
    try std.testing.expectError(error.CorruptFile, reader.count(storage.allocator(), query));
    try std.testing.expectError(error.CorruptFile, reader.searchExhaustive(storage.allocator(), query, 10));
    const zero = Node{ .boost = .{ .query = &query.root, .factor = 0 } };
    try std.testing.expectError(error.CorruptFile, reader.searchExhaustive(storage.allocator(), .{ .root = .{ .boolean = .{ .musts = &.{ zero, .match_all } } } }, 10));
}

test "numeric all identity preserves frequency through nested membership wrappers" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "all", .type = .u64 });
    _ = try schema.addField(.{ .name = "partial", .type = .u64 });
    var writer = try zs.IndexWriter.create(gpa, io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..8) |doc| {
        const fields = [_]zs.schema.DocField{
            .{ .field_id = 0, .value = if (doc == 1) "a b excluded" else "a b" },
            .{ .field_id = 1, .value = "17" },
            .{ .field_id = 2, .value = "17" },
        };
        try writer.addEncodedDocument(.{ .fields = fields[0..if (doc < 2) 3 else 2] });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    const arena = storage.allocator();
    const all = Node{ .range = .{ .field = 1, .min = 0, .max = 100 } };
    const exists = Node{ .exists = 2 };
    const zero_all = Node{ .boost = .{ .query = &all, .factor = 0 } };
    const a = term("a").root;
    const b = term("b").root;
    const constant_b = Node{ .constant_score = &b };
    for ([_]Node{
        .{ .boolean = .{ .musts = &.{ all, exists } } },
        .{ .boolean = .{ .musts = &.{all}, .shoulds = &.{exists}, .minimum_should_match = 1 } },
        .{ .boolean = .{ .musts = &.{ all, .match_all, exists }, .must_nots = &.{term("excluded").root} } },
        .{ .boolean = .{ .musts = &.{ zero_all, exists } } },
        .{ .boolean = .{ .musts = &.{zero_all}, .shoulds = &.{exists}, .minimum_should_match = 1 } },
    }, 0..) |inner, case_id| {
        const query = Query{ .root = .{ .boolean = .{ .musts = &.{
            .{ .constant_score = &inner },
            .{ .constant_score = &a },
            .{ .boost = .{ .query = &constant_b, .factor = 16777216 } },
        } } } };
        const prepared = try inspectQuery(&reader, arena, query);
        const lowering = lowering_mod.Context{ .schema = &reader.schema, .segments = reader.segments };
        const child = (try lowering.compileNodeMode(arena, &reader.segments[0], inner, prepared.statistics, .child_membership)).?;
        try std.testing.expectEqual(@as(u32, 8), child.approx_df);
        // EXISTS advertises maxInt DF. Removing a zero-score all MUST must
        // retain its smaller estimate even when the surviving child is scored.
        const scored_child = (try lowering.compileNodeMode(arena, &reader.segments[0], inner, prepared.statistics, .child_scored)).?;
        try std.testing.expectEqual(@as(u32, 8), scored_child.approx_df);
        const identities = Node{ .boolean = .{ .musts = &.{ all, .match_all } } };
        const identities_handle = (try lowering.compileNodeMode(arena, &reader.segments[0], identities, prepared.statistics, .child_membership)).?;
        try std.testing.expectEqual(@as(u32, 8), identities_handle.approx_df);
        const hits = try reader.searchExhaustive(arena, query, 10);
        try std.testing.expectEqual(@as(usize, if (case_id == 2) 1 else 2), hits.len);
        for (hits, 0..) |hit, doc| {
            try std.testing.expectEqual(@as(u32, @intCast(doc)), hit.doc_id);
            try std.testing.expectEqual(@as(f32, 16777218), hit.score);
        }
    }
}

test "wide numeric AND probes only sparse lead candidates within work budget" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "number", .type = .u64, .fast = true, .filter_index = true });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..4096) |i| {
        var buffer: [32]u8 = undefined;
        const number = try std.fmt.bufPrint(&buffer, "{d}", .{i});
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = if (i == 3 or i == 3500 or i == 3900) "needle" else "other" },
            .{ .field_id = 1, .value = number },
        } });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const range = Node{ .range = .{ .field = 1, .min = 2500, .max = 4096 } };
    const query = Query{ .root = .{ .boolean = .{ .musts = &.{
        term("needle").root,
        .{ .boost = .{ .query = &range, .factor = 0 } },
    } } } };
    var result = try reader.searchOwned(gpa, query, &.{}, 10, null, .{ .max_work = 1024 });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.page.hits.len);
    try std.testing.expectEqual(@as(u32, 3500), result.page.hits[0].doc_id);
    try std.testing.expectEqual(@as(u32, 3900), result.page.hits[1].doc_id);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var scope = execution_mod.Scope{ .cancelled = null, .max_work = 1024 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectEqual(@as(u64, 2), try reader.count(scratch.allocator(), query));
}

test "numeric borrowed score windows preserve partial fills boundary suffixes and sparse jumps" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    var schema = try pageSchema();
    defer schema.deinit();
    var writer = try zs.IndexWriter.create(gpa, io, index_fixture.path(), &schema);
    defer writer.deinit();
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    const a = storage.allocator();
    var expected_rows: std.ArrayList(PageRow) = .empty;
    var scores: [385]f32 = undefined;
    // All 385 documents contain body text. The independent term DFs are
    // alpha=151, beta=152, gamma=77; k1=2, b=0 makes TF independent of norms.
    const idfs = [_]f32{
        @log(@as(f32, 1) + @as(f32, 234.5) / 151.5),
        @log(@as(f32, 1) + @as(f32, 233.5) / 152.5),
        @log(@as(f32, 1) + @as(f32, 308.5) / 77.5),
    };
    for (0..scores.len) |i| {
        // Starting at 61 puts the second 64-document window at 125..188,
        // across column boundary 128. The gap after 159 makes advance jump
        // beyond that borrowed interval; 128..159 have different scores.
        const member = i >= 61 and (i < 160 or i >= 257);
        const has_alpha = member and i % 3 != 0;
        const has_beta = member and i % 3 != 1;
        const has_gamma = i % 5 == 0;
        const killed = i % 17 == 0;
        const row = PageRow{ .ordinal = @intCast(i), .first = if (i % 29 == 0) null else @as(i64, @intCast(i * 37 % 67)) - 33, .second = 0, .third = null };
        scores[i] = (if (has_alpha) idfs[0] * 1.5 else @as(f32, 0)) + (if (has_beta) idfs[1] else @as(f32, 0));
        if (has_gamma) scores[i] += 2 * (idfs[2] * 1.8);
        if (member and !killed) try expected_rows.append(a, row);
        const fields = [_]zs.schema.DocField{
            .{ .field_id = 0, .value = try std.fmt.allocPrint(a, "{s}{s}{s}{s}filler", .{ if (has_alpha) "alpha alpha " else "", if (has_beta) "beta " else "", if (has_gamma) "gamma gamma gamma " else "", if (killed) "kill " else "" }) },
            .{ .field_id = 1, .value = try std.fmt.allocPrint(a, "d{d:0>4}", .{i}) },
            .{ .field_id = 3, .value = "0" },
            .{ .field_id = 2, .value = if (row.first) |v| try std.fmt.allocPrint(a, "{d}", .{v}) else "" },
        };
        try writer.addEncodedDocument(.{ .fields = fields[0..if (row.first != null) 4 else 3] });
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    try std.testing.expectEqual(@as(usize, 214), expected_rows.items.len);
    const alpha = term("alpha").root;
    const beta = term("beta").root;
    const gamma = term("gamma").root;
    const required = [_]Node{
        .{ .boolean = .{ .shoulds = &.{ alpha, beta } } },
        .{ .boolean = .{ .shoulds = &.{ .{ .boost = .{ .query = &alpha, .factor = 1 } }, beta } } },
    };
    for (required) |required_node| {
        // The optional boost prevents deferred field scoring. The two required
        // clauses cover a scored term union and a generic scored union.
        // RequiredOptional copies their scores into its own window array,
        // which Exclusion borrows for the numeric collector.
        const query = Query{ .root = .{ .boolean = .{
            .musts = &.{required_node},
            .shoulds = &.{.{ .boost = .{ .query = &gamma, .factor = 2 } }},
            .must_nots = &.{term("kill").root},
        } }, .similarity = .{ .k1 = 2, .b = 0 } };
        // Every key ties: after the seventh accepted document the address tie
        // proves that all remaining candidates lose, including this window.
        var partial = try reader.searchOwned(gpa, query, &.{.{ .field = 3 }}, 7, null, .{ .max_matches = 7 });
        defer partial.deinit();
        try std.testing.expectEqual(@as(usize, 7), partial.matches);
        try std.testing.expectEqual(@as(usize, 7), partial.page.hits.len);
        for (partial.page.hits, 61..) |hit, doc| {
            try std.testing.expectEqual(@as(u32, @intCast(doc)), hit.doc_id);
            try std.testing.expectApproxEqAbs(scores[doc], hit.score, 0.000001);
        }
        for ([_]bool{ false, true }) |desc| {
            const sorts = [_]zs.search.SortSpec{.{ .field = 2, .desc = desc, .missing_first = desc }};
            const ordered = try a.dupe(PageRow, expected_rows.items);
            std.mem.sort(PageRow, ordered, PageOracle{ .sorts = &sorts }, PageOracle.less);
            const expected = try a.alloc(zs.search.Hit, ordered.len);
            for (ordered, expected) |row, *hit| hit.* = .{ .segment_ord = 0, .doc_id = row.ordinal, .score = scores[row.ordinal] };
            var previous: ?zs.collection.Result = null;
            defer if (previous) |*result| result.deinit();
            var seen: usize = 0;
            while (true) {
                const page = try reader.searchOwned(gpa, query, &sorts, 17, if (previous) |result| result.page.next else null, .{});
                if (previous) |*old| old.deinit();
                previous = page;
                const end = @min(seen + 17, expected.len);
                try sameHits(expected[seen..end], page.page.hits);
                seen = end;
                if (page.page.hits.len == 0) break;
                try std.testing.expect(page.page.next != null);
            }
            try std.testing.expectEqual(expected.len, seen);
            var counted = try reader.searchOwned(gpa, query, &sorts, 65, null, .{ .exact_count = true });
            defer counted.deinit();
            try sameHits(expected[0..65], counted.page.hits);
            try std.testing.expectEqual(@as(u64, 214), counted.total_hits.?);
            try std.testing.expectEqual(@as(usize, 214), counted.matches);
        }
    }
}

test "count numeric sets preserve broad range delta clear set deletion and sparse fallback" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "id", .type = .string });
    _ = try schema.addField(.{ .name = "number", .type = .u64 });
    _ = try schema.addField(.{ .name = "other", .type = .u64 });
    _ = try schema.addField(.{ .name = "flag", .type = .boolean });
    _ = try schema.addField(.{ .name = "empty", .type = .u64 });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    for (0..513) |i| {
        var number: [24]u8 = undefined;
        const text = try std.fmt.bufPrint(&number, "{d}", .{i});
        const fields = [_]zs.schema.DocField{
            .{ .field_id = 0, .value = if (i == 0) "common rare" else "common" },
            .{ .field_id = 1, .value = text },
            .{ .field_id = 3, .value = text },
            .{ .field_id = 4, .value = if (i % 2 == 0) "true" else "false" },
            .{ .field_id = 2, .value = text },
        };
        try writer.addEncodedDocument(.{ .fields = fields[0..if (i % 7 == 0) 4 else fields.len] });
    }
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    const Check = struct {
        fn select(id: []const u8) Query {
            return .{ .root = .{ .term = .{ .field = 1, .term = id } } };
        }
        fn run(r: *zs.IndexReader, stage: u8) !void {
            const common = Node{ .term = .{ .field = 0, .term = "common" } };
            const rare = Node{ .term = .{ .field = 0, .term = "rare" } };
            const full = Node{ .range = .{ .field = 2, .min = 0, .max = 512 } };
            const narrow = Node{ .range = .{ .field = 2, .min = 0, .max = 127 } };
            const all = Node{ .range = .{ .field = 4, .min = 0, .max = 1 } };
            const empty = Node{ .range = .{ .field = 5, .min = 0, .max = std.math.maxInt(u64) } };
            const queries = [_]Node{
                .{ .boolean = .{ .musts = &.{ common, full } } },
                .{ .boolean = .{ .musts = &.{ full, common } } },
                .{ .boolean = .{ .shoulds = &.{ full, rare } } },
                .{ .boolean = .{ .musts = &.{common}, .must_nots = &.{full} } },
                .{ .boolean = .{ .shoulds = &.{ common, full }, .minimum_should_match = 2 } },
                .{ .boolean = .{ .musts = &.{ common, narrow } } },
                .{ .boolean = .{ .musts = &.{ full, rare } } },
                .{ .boolean = .{ .musts = &.{ common, .{ .range = .{ .field = 4, .min = 0, .max = 1 } } } } },
                .{ .boolean = .{ .musts = &.{all}, .shoulds = &.{rare} } },
                .{ .boolean = .{ .musts = &.{all}, .must_nots = &.{rare} } },
                .{ .boolean = .{ .musts = &.{all}, .shoulds = &.{ rare, narrow }, .minimum_should_match = 1 } },
                .{ .boolean = .{ .musts = &.{all}, .shoulds = &.{ rare, full }, .minimum_should_match = 2 } },
                .{ .boolean = .{ .musts = &.{ all, all, rare } } },
                .{ .boolean = .{ .must_nots = &.{rare} } },
                .{ .boolean = .{ .shoulds = &.{rare}, .minimum_should_match = 0 } },
                .{ .boolean = .{ .musts = &.{all}, .shoulds = &.{empty}, .minimum_should_match = 1 } },
                empty,
            };
            for (queries, 0..) |root, qid| {
                var expected: u64 = 0;
                var expected_ids = @as([513]bool, @splat(false));
                for (0..513) |i| {
                    if (stage != 0 and i == 5) continue;
                    const present = i % 7 != 0;
                    const value = i;
                    const in_range = present and value <= 512;
                    const match = switch (qid) {
                        0, 1, 4 => in_range,
                        2 => in_range or i == 0,
                        3 => !in_range,
                        5 => present and value <= 127,
                        6 => in_range and i == 0,
                        7 => true,
                        8 => true,
                        9 => i != 0,
                        10 => i == 0 or (present and value <= 127),
                        11 => i == 0 and in_range,
                        12, 14 => i == 0,
                        13, 15, 16 => false,
                        else => unreachable,
                    };
                    expected += @intFromBool(match);
                    expected_ids[i] = match;
                }
                var scratch = std.heap.ArenaAllocator.init(gpa);
                defer scratch.deinit();
                var prepared = try r.prepare(gpa, .{ .root = root });
                defer prepared.deinit();
                try std.testing.expectEqual(expected, try r.countPrepared(scratch.allocator(), &prepared));
                // Exercise the shared production lowering directly so bitmap
                // COUNT cannot conceal a broken MUST/MSM/NOT identity rule.
                const lowering = lowering_mod.Context{ .schema = &r.schema, .segments = r.segments };
                const inspected = try inspectQuery(r, scratch.allocator(), .{ .root = root });
                var seen = @as([513]bool, @splat(false));
                if (try lowering.compileNodeMode(scratch.allocator(), &r.segments[0], inspected.root, inspected.statistics, .membership)) |compiled| {
                    var scorer = compiled;
                    while (try scorer.next()) {
                        const doc = scorer.doc();
                        try std.testing.expect(doc < seen.len and !seen[doc]);
                        seen[doc] = true;
                    }
                }
                try std.testing.expectEqualSlices(bool, &expected_ids, &seen);
                if (qid == 0) {
                    var limited = query_memory_mod.Budget{ .backing = gpa, .max_bytes = 1, .refund = true };
                    try std.testing.expectError(error.OutOfMemory, r.countPrepared(limited.allocator(), &prepared));
                    try std.testing.expectEqual(@as(usize, 0), limited.requested);
                    var cancelled = std.atomic.Value(bool).init(true);
                    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 10000 };
                    scope.enter();
                    const result = r.countPrepared(scratch.allocator(), &prepared);
                    scope.leave();
                    try std.testing.expectError(error.SearchCancelled, result);
                    try std.testing.expectEqual(expected, try r.countPrepared(scratch.allocator(), &prepared));
                }
            }
        }
    };
    try Check.run(&pinned, 0);
    _ = try writer.deleteExactTerm("id", "5");
    try writer.commit();
    var changed = try writer.reader();
    defer changed.deinit();
    try Check.run(&changed, 1);
    try Check.run(&pinned, 0);
}
