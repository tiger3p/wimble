const TermScorer = term_mod.Scorer;
const PhraseScorer = phrase_mod.Scorer;
const RequiredOptionalScorer = composite.RequiredOptionalScorer;
const MembershipTermUnion = union_plan.MembershipTermUnion;

const allocation_test_mod = @import("../../testing/allocations.zig");
const collection_mod = @import("../../query/collection.zig");
const index_mod = @import("../../testing/index.zig");
const execution_mod = @import("../../runtime/execution.zig");
const posting_codec = @import("../../storage/postings.zig");
const schema_mod = @import("../../model/schema.zig");
const search_mod = @import("../../query/model.zig");
const results_mod = @import("../../query/collect/results.zig");
const relevance_mod = @import("../../query/collect/relevance.zig");
const term_mod = @import("../../query/execute/term.zig");
const phrase_mod = @import("../../query/execute/phrase.zig");
const composite = @import("../../query/execute/composite.zig");
const union_plan = @import("../../query/execute/union_plan.zig");
const column_codec = @import("../../storage/columns.zig");
const query_stats = @import("../../query/statistics.zig");
const stream_mod = @import("../../query/execute/stream.zig");
const lib_mod = @import("../../root.zig");
const std = @import("std");
const TestIndex = index_mod.Index;
const Allocator = std.mem.Allocator;
const Schema = schema_mod.Schema;

test "phrase long repeated position intersections reset and release on allocation failure" {
    const Case = struct {
        fn run(gpa: Allocator) !void {
            var memory = std.heap.ArenaAllocator.init(gpa);
            defer memory.deinit();
            const a = memory.allocator();
            var bytes: std.ArrayList(u8) = .empty;
            var pos_bytes: std.ArrayList(u8) = .empty;
            var positions: [128]u32 = undefined;
            for (&positions, 0..) |*p, i| p.* = @intCast(i % 64);
            const offset = try @import("../../testing/postings.zig").appendPostings(&bytes, &pos_bytes, a, &.{ 0, 1 }, &.{ 64, 64 }, &positions, true);
            var terms: [17]PhraseScorer.Term = undefined;
            var gaps: [17]u32 = undefined;
            for (&terms, &gaps, 0..) |*term, *gap, i| {
                term.* = .{ .postings = try posting_codec.PostingsIterator.init(a, bytes.items, pos_bytes.items, offset, true), .text = "alpha", .position = @intCast(i) };
                try std.testing.expect(try term.postings.nextDoc());
                gap.* = @intCast(9 + i * 2);
            }
            var scorer = PhraseScorer{
                .lead = 0,
                .terms = &terms,
                .slop = 0,
                .arena = a,
                .score_stats = undefined,
                .norms = &.{},
                .del = null,
            };
            scorer.preparePositionOrder();
            // Independent counts: 64 anchors minus the last required offset.
            try std.testing.expect(try scorer.verifyPositions());
            try std.testing.expectEqual(@as(f32, 48), scorer.cur_freq);
            for (&terms, gaps) |*term, gap| term.position = gap;
            try std.testing.expect(try scorer.verifyPositions());
            try std.testing.expectEqual(@as(f32, 32), scorer.cur_freq);
            for (&terms) |*term| try std.testing.expect(try term.postings.nextDoc());
            try std.testing.expect(try scorer.verifyPositions());
            try std.testing.expectEqual(@as(f32, 32), scorer.cur_freq);
        }
    };
    try Case.run(std.testing.allocator);
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Case.run, .{});
}

test "exact phrase sparse anchors preserve repeated overlaps holes and position endpoints" {
    const Case = struct {
        fn check(a: Allocator, terms: []const []const u8, lists: []const []const u32, gaps: []const u32, expected: u32) !void {
            const bindings = try a.alloc(PhraseScorer.Term, lists.len);
            for (lists, bindings, terms, 0..) |list, *binding, text, i| {
                var bytes: std.ArrayList(u8) = .empty;
                var pos_bytes: std.ArrayList(u8) = .empty;
                const frequency: u32 = @intCast(list.len);
                _ = try @import("../../testing/postings.zig").appendPostings(&bytes, &pos_bytes, a, &.{0}, &.{frequency}, list, true);
                binding.* = .{
                    .postings = try posting_codec.PostingsIterator.init(a, bytes.items, pos_bytes.items, 0, true),
                    .text = text,
                    .position = if (gaps.len == 0) @intCast(i) else gaps[i],
                };
                try std.testing.expect(try binding.postings.nextDoc());
            }
            var scorer = PhraseScorer{
                .lead = 0,
                .terms = bindings,
                .slop = 0,
                .arena = a,
                .score_stats = .{ .idf = 2, .avgdl = 1, .similarity = .{ .k1 = 1, .b = 0 } },
                .norms = &.{},
                .del = null,
                .cur_doc = 0,
            };
            // Explicit occurrence lists supply the independent expected starts.
            // Any equal-DF lead is valid. Cover nonzero anchor offsets and the
            // u32 endpoint as well as resetting document-local scratch.
            for (0..bindings.len) |lead| {
                scorer.lead = lead;
                scorer.preparePositionOrder();
                for (0..2) |_| {
                    try std.testing.expectEqual(expected != 0, try scorer.verifyPositions());
                    if (terms.len == 2) try std.testing.expectEqual(@as(usize, 0), scorer.exact_starts.capacity);
                    if (expected != 0) {
                        const f: f32 = @floatFromInt(expected);
                        try std.testing.expectEqual(f, scorer.cur_freq);
                        try std.testing.expectEqual(2 * (f * 2 / (f + 1)), PhraseScorer.score(&scorer));
                    }
                }
            }
        }
        fn run(gpa: Allocator) !void {
            var memory = std.heap.ArenaAllocator.init(gpa);
            defer memory.deinit();
            const a = memory.allocator();
            const alpha = [_]u32{ 0, 2, 4, 6, 8, 10, 12 };
            const beta = [_]u32{ 1, 5, 9 };
            const repeated = [_]u32{ 0, 1, 2, 3, 4 };
            const terms = [_][]const u8{ "alpha", "beta", "alpha" };
            // No intermediate/capture consumer: the final intersection counts
            // matches without allocating a materialized start list.
            try check(a, &.{ "alpha", "beta" }, &.{ &alpha, &beta }, &.{}, 3);
            // Starts 0, 4, 8; unequal occurrence counts retain all matches.
            try check(a, &terms, &.{ &alpha, &beta, &alpha }, &.{}, 3);
            try check(a, &terms, &.{ &alpha, &beta, &alpha }, &.{ 9, 10, 11 }, 3);
            try check(a, &terms, &.{ &alpha, &.{ 2, 6, 10 }, &alpha }, &.{ 7, 9, 11 }, 3);
            // Starts 0, 1, 2 overlap and reuse different occurrences of one term.
            try check(a, &.{ "a", "a", "a" }, &.{ &repeated, &repeated, &repeated }, &.{}, 3);
            const last = std.math.maxInt(u32);
            // Starts 0 and last-3; adjusted position endpoints cannot wrap.
            try check(a, &.{ "a", "b", "c" }, &.{
                &.{ 0, 2, last - 3, last - 1, last },
                &.{ 1, 2, last - 2, last },
                &.{ 0, 2, last - 1 },
            }, &.{ 7, 8, 9 }, 2);
            // A first-term anchor near the upper endpoint cannot wrap a target.
            try check(a, &.{ "a", "b", "c" }, &.{ &.{last - 1}, &.{ 0, last }, &.{ 0, 1, last } }, &.{}, 0);
        }
    };
    try Case.run(std.testing.allocator);
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Case.run, .{});
}

test "exact phrase monotonic position work remains bounded and observes cancellation" {
    const execution = execution_mod;
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var common: [2048]u32 = undefined;
    for (&common, 0..) |*p, i| p.* = @intCast(i);
    const lists = [_][]const u32{ &common, &.{1025}, &.{1026} };
    var terms: [3]PhraseScorer.Term = undefined;
    for (lists, &terms, [_][]const u8{ "a", "b", "c" }, 0..) |list, *term, text, i| {
        var bytes: std.ArrayList(u8) = .empty;
        var pos_bytes: std.ArrayList(u8) = .empty;
        const frequency: u32 = @intCast(list.len);
        _ = try @import("../../testing/postings.zig").appendPostings(&bytes, &pos_bytes, a, &.{0}, &.{frequency}, list, true);
        term.* = .{ .postings = try posting_codec.PostingsIterator.init(a, bytes.items, pos_bytes.items, 0, true), .text = text, .position = @intCast(i) };
        try std.testing.expect(try term.postings.nextDoc());
        // Isolate the phrase intersection's work contract from codec work.
        _ = try term.postings.positions();
    }
    var scorer = PhraseScorer{
        .lead = 1,
        .terms = &terms,
        .slop = 0,
        .arena = a,
        .score_stats = undefined,
        .norms = &.{},
        .del = null,
    };
    scorer.preparePositionOrder();
    {
        var scope = execution.Scope{ .cancelled = null, .max_work = 2048 };
        scope.enter();
        defer scope.leave();
        try std.testing.expect(try scorer.verifyPositions());
        try std.testing.expectEqual(@as(f32, 1), scorer.cur_freq);
        try std.testing.expect(scope.work.load(.monotonic) <= 2048);
    }
    {
        // Exhaust the limit during a forward position scan, then retry after
        // leaving the failed request scope. No partial frequency is published.
        var scope = execution.Scope{ .cancelled = null, .max_work = 32 };
        scope.enter();
        defer scope.leave();
        scorer.cur_freq = 0;
        try std.testing.expectError(error.QueryTooComplex, scorer.verifyPositions());
        try std.testing.expectEqual(@as(f32, 0), scorer.cur_freq);
        try std.testing.expect(scope.work.load(.monotonic) <= 32);
    }
    var cancelled = std.atomic.Value(bool).init(true);
    {
        var scope = execution.Scope{ .cancelled = &cancelled, .max_work = 2048 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.SearchCancelled, scorer.verifyPositions());
        try std.testing.expectEqual(@as(usize, 0), scope.work.load(.monotonic));
    }
    cancelled.store(false, .release);
    try std.testing.expect(try scorer.verifyPositions());
    try std.testing.expectEqual(@as(f32, 1), scorer.cur_freq);
}

test "term block bound follows loaded blocks exhaustion and decode failure" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    var pos_bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    defer pos_bytes.deinit(a);
    var docs: [257]u32 = undefined;
    var freqs: [257]u32 = undefined;
    for (&docs, &freqs, 0..) |*d, *f, i| {
        d.* = @intCast(i);
        f.* = if (i < 128) 1 else if (i < 256) 9 else 3;
    }
    const off = try @import("../../testing/postings.zig").appendPostings(&bytes, &pos_bytes, a, &docs, &freqs, &.{}, false);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var scorer = TermScorer{
        .it = try posting_codec.PostingsIterator.init(arena.allocator(), bytes.items, pos_bytes.items, off, false),
        .scoring = .{ .idf = 2, .avgdl = 1, .similarity = .{ .k1 = 2, .b = 0 } },
        .norms = &.{},
        .del = null,
    };
    try std.testing.expectEqual(@as(?search_mod.ScoreBound, null), try TermScorer.bound(&scorer));
    for ([_]u32{ 0, 1, 127, 128, 129, 255, 256 }) |target| {
        try std.testing.expect(try TermScorer.advance(&scorer, target));
        const frequency: f32 = if (target < 128) 1 else if (target < 256) 9 else 3;
        const expected = 2 * (frequency * 3 / (frequency + 2)) * 1.000001;
        const end: u32 = if (target < 128) 127 else if (target < 256) 255 else 256;
        for (0..3) |_| {
            const got = (try TermScorer.bound(&scorer)).?;
            try std.testing.expectEqual(expected, got.score);
            try std.testing.expectEqual(end, got.end_doc);
        }
    }
    try std.testing.expect(!try TermScorer.next(&scorer));
    try std.testing.expectEqual(@as(?search_mod.ScoreBound, null), try TermScorer.bound(&scorer));
    scorer.it = try posting_codec.PostingsIterator.init(arena.allocator(), bytes.items, pos_bytes.items, off, false);
    scorer.bound_block = -1;
    try std.testing.expect(try TermScorer.next(&scorer));
    _ = try TermScorer.bound(&scorer);
    // The next block has an invalid zero frequency upper bound (footer header 16B + entry0 20B + last_doc 4B).
    const max_freq_at: usize = @intCast(off + 16 + 20 + 4);
    std.mem.writeInt(u32, bytes.items[max_freq_at..][0..4], 0, .little);
    try std.testing.expectError(error.CorruptFile, TermScorer.advance(&scorer, 128));
    try std.testing.expectError(error.CorruptFile, TermScorer.bound(&scorer));
}

test "required optional production dispatch preserves late winners and page ties" {
    const a = std.testing.allocator;
    var required_bytes: std.ArrayList(u8) = .empty;
    var required_pos_bytes: std.ArrayList(u8) = .empty;
    defer required_bytes.deinit(a);
    defer required_pos_bytes.deinit(a);
    var optional_bytes: std.ArrayList(u8) = .empty;
    var optional_pos_bytes: std.ArrayList(u8) = .empty;
    defer optional_bytes.deinit(a);
    defer optional_pos_bytes.deinit(a);
    var docs: [1025]u32 = undefined;
    var freqs: [1025]u32 = undefined;
    var expected: [1025]search_mod.Hit = undefined;
    var used: usize = 0;
    const required_stats = query_stats.Scoring{ .idf = 2, .avgdl = 1, .similarity = .{ .k1 = 2, .b = 0 } };
    const optional_stats = query_stats.Scoring{ .idf = 1.5, .avgdl = 1, .similarity = .{ .k1 = 2, .b = 0 } };
    for (0..1025) |i| {
        if (i % 13 == 7) continue;
        docs[used] = @intCast(i);
        freqs[used] = if (i == 1024) 100 else 1;
        var score = required_stats.score(@floatFromInt(freqs[used]), 1);
        if (i == 0 or i == 128 or i == 260) score += optional_stats.score(1, 1);
        expected[used] = .{ .doc_id = @intCast(i), .segment_ord = 0, .score = score };
        used += 1;
    }
    const required_off = try @import("../../testing/postings.zig").appendPostings(&required_bytes, &required_pos_bytes, a, docs[0..used], freqs[0..used], &.{}, false);
    // 254 is absent from required and would be competitive if required[0]
    // were accidentally omitted when optional becomes the candidate driver.
    const optional_off = try @import("../../testing/postings.zig").appendPostings(&optional_bytes, &optional_pos_bytes, a, &.{ 0, 128, 254, 260 }, &.{ 1, 1, 100, 1 }, &.{}, false);
    std.mem.sort(search_mod.Hit, expected[0..used], {}, struct {
        fn less(_: void, l: search_mod.Hit, r: search_mod.Hit) bool {
            return l.score > r.score or (l.score == r.score and l.doc_id < r.doc_id);
        }
    }.less);
    for ([_]usize{ 1, 2, 8 }) |k| {
        var after: ?search_mod.PageCursor = null;
        for (0..3) |page| {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            var terms: [2]TermScorer = undefined;
            const inputs = [_][]const u8{ required_bytes.items, optional_bytes.items };
            const offsets = [_]u64{ required_off, optional_off };
            const statistics = [_]query_stats.Scoring{ required_stats, optional_stats };
            var scorers: [2]search_mod.Scorer = undefined;
            for (&terms, &scorers, inputs, offsets, statistics) |*term, *scorer, bytes, off, stats| {
                term.* = .{ .it = try posting_codec.PostingsIterator.init(arena.allocator(), bytes, &.{}, off, false), .scoring = stats, .bm25 = query_stats.BM25Kernel.init(&stats).?, .norms = &.{}, .del = null };
                scorer.* = term.handle(term.it.df, true);
            }
            var scorer = try RequiredOptionalScorer.create(arena.allocator(), scorers[0], scorers[1]);
            var heap = results_mod.SortedHeap.initContext(.{ .sorts = &.{} }, k, a);
            defer heap.deinit(a);
            try std.testing.expect(scorer.streamFn != null);
            try relevance_mod.collect(&scorer, null, 1025, after, null, a, &heap, 0);
            try std.testing.expectEqual(k, heap.count());
            try heap.finish(0);
            var index = (page + 1) * k;
            while (heap.take()) |taken| {
                const entry = taken.entry;
                index -= 1;
                try std.testing.expectEqualDeep(expected[index], entry.hit);
                if (index + 1 == (page + 1) * k) after = .{ .snapshot = @splat(0), .query = @splat(0), .sorts = &.{}, .values = &.{}, .last = entry.hit };
            }
        }
    }
}

test "production stream sink keeps visited work and independent cursor winners" {
    const a = std.testing.allocator;
    const transport = stream_mod;
    const execution = execution_mod;
    var docs: [64]u32 = undefined;
    var scores: [64]f32 = undefined;
    var mask: transport.Mask = 0;
    var ordered: [64]search_mod.Hit = undefined;
    var len: usize = 0;
    for (&docs, &scores, 0..) |*doc, *score, i| {
        doc.* = @intCast(i);
        score.* = @floatFromInt(@as(i32, @intCast((i * 17) % 13)) - 6);
        if (i % 5 == 0) continue;
        mask |= @as(transport.Mask, 1) << @intCast(i);
        ordered[len] = .{ .score = score.*, .segment_ord = 0, .doc_id = doc.* };
        len += 1;
    }
    std.sort.insertion(search_mod.Hit, ordered[0..len], {}, struct {
        fn less(_: void, left: search_mod.Hit, right: search_mod.Hit) bool {
            return left.score > right.score or (left.score == right.score and left.doc_id < right.doc_id);
        }
    }.less);
    for ([_]usize{ 1, 10, 17 }) |k| for ([_]bool{ false, true }) |segment_local| {
        var after: ?search_mod.PageCursor = null;
        for (0..2) |page| {
            var scope = execution.Scope{ .cancelled = null, .max_work = 10000 };
            scope.enter();
            defer scope.leave();
            var control = collection_mod.Control{ .options = .{ .max_matches = len } };
            var heap = results_mod.SortedHeap.initContext(.{ .sorts = &.{} }, k, a);
            defer heap.deinit(a);
            if (segment_local) heap.beginSegment(0);
            var sink = results_mod.RelevanceBlockSink.init(&heap, a, &control, after, 0);
            var consumer = sink.streamConsumer();
            var block = transport.Block.scored(&docs, &scores);
            block.live = mask;
            // Isolate visit accounting from any heap partition work. Every
            // candidate is behind this cursor, but still counts as visited.
            sink.after = .{ .score = -std.math.inf(f32), .segment_ord = 0, .doc_id = 0 };
            try consumer.consume(block);
            try std.testing.expectEqual(len, scope.work.load(.monotonic));
            try std.testing.expectEqual(len, control.matches);
            try std.testing.expectEqual(@as(usize, 0), heap.count());
            sink.after = if (after) |cursor| cursor.last else null;
            control.matches = 0;
            try consumer.consume(block);
            try std.testing.expectEqual(len, control.matches);
            const start = @min(page * k, len);
            const end = @min(start + k, len);
            try std.testing.expectEqual(end - start, heap.count());
            if (segment_local) try heap.endSegment(a);
            try heap.finish(0);
            var index = end;
            while (heap.take()) |taken| {
                const entry = taken.entry;
                index -= 1;
                try std.testing.expectEqualDeep(ordered[index], entry.hit);
                if (index + 1 == end) after = .{ .snapshot = @splat(0), .query = @splat(0), .sorts = &.{}, .values = &.{}, .last = entry.hit };
            }
            try std.testing.expectEqual(start, index);
        }
    };
}

test "fixed field collection reuses bounded keys and retains arbitrary compound order" {
    const a = std.testing.allocator;
    for ([_]usize{ 2, 3, 7, 17 }) |width| {
        const sorts = try a.alloc(search_mod.SortSpec, width);
        defer a.free(sorts);
        const values = try a.alloc(search_mod.SortValue, width);
        defer a.free(values);
        for (sorts, 0..) |*spec, f| spec.* = .{ .field = @intCast(f) };
        sorts[width - 2].desc = true;
        var failing = std.testing.FailingAllocator.init(a, .{});
        const allocator = failing.allocator();
        var heap = results_mod.SortedHeap.initContext(.{ .sorts = sorts }, 4, allocator);
        defer heap.deinit(allocator);
        for (0..1000) |i| {
            // Once K keys are owned, improving candidates must reuse them
            // without allocating more key rows.
            if (i == heap.limit) {
                failing.fail_index = failing.alloc_index;
                failing.resize_fail_index = failing.resize_index;
            }
            // Equal prefixes force comparison through every requested key.
            @memset(values, .{ .present = true, .encoded = 0 });
            values[width - 2].encoded = i / 2;
            values[width - 1].encoded = i % 2;
            try results_mod.offerSorted(&heap, .{ .hit = .{ .score = 0, .segment_ord = 0, .doc_id = @intCast(i) }, .values = values }, allocator);
            @memset(values, .{ .present = false, .encoded = 0 });
        }
        try std.testing.expect(!failing.has_induced_failure);
        try heap.finish(0);
        for ([_]u32{ 997, 996, 999, 998 }) |doc| {
            const taken = heap.take().?;
            defer taken.deinit(allocator);
            const entry = taken.entry;
            try std.testing.expectEqual(doc, entry.hit.doc_id);
            for (entry.values[0 .. width - 2]) |value| {
                try std.testing.expect(value.present);
                try std.testing.expectEqual(@as(u64, 0), value.encoded);
            }
            try std.testing.expectEqual(@as(u64, doc / 2), entry.values[width - 2].encoded);
            try std.testing.expectEqual(@as(u64, doc % 2), entry.values[width - 1].encoded);
        }
    }
}

test "field membership collection preserves arbitrary schema width and independent numeric pages" {
    const a = std.testing.allocator;
    const document_count = 319;
    for ([_]usize{ 1, 2, 3, 7, 17 }) |field_count| {
        var fixture = try TestIndex.init();
        defer fixture.deinit();
        var schema = Schema.init(a);
        defer schema.deinit();
        for (0..field_count) |f| {
            var name: [24]u8 = undefined;
            _ = try schema.addField(.{ .name = try std.fmt.bufPrint(&name, "text{d}", .{f}), .type = .text, .analyzer = "whitespace" });
        }
        const ordinal = try schema.addField(.{ .name = "ordinal", .type = .u64, .fast = true });
        var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
        defer writer.deinit();
        const fields = try a.alloc(schema_mod.DocField, field_count + 1);
        defer a.free(fields);
        var expected: std.ArrayList(u32) = .empty;
        defer expected.deinit(a);
        for (0..document_count) |d| {
            var matches = false;
            for (fields[0..field_count], 0..) |*field, f| {
                const present = d % (f + 2) == 0;
                matches = matches or present;
                field.* = .{ .field_id = @intCast(f), .value = if (present) "alpha" else "beta" };
            }
            var number: [24]u8 = undefined;
            fields[field_count] = .{ .field_id = ordinal, .value = try std.fmt.bufPrint(&number, "{d}", .{d}) };
            try writer.addEncodedDocument(.{ .fields = fields });
            if (matches) try expected.append(a, @intCast(d));
        }
        try writer.commit();
        var reader = try writer.reader();
        defer reader.deinit();
        const query: search_mod.Query = .{ .root = .{ .term = .{ .term = "alpha" } } };
        const Check = struct {
            fn hits(actual: []const search_mod.Hit, wanted: []const u32, width: usize) !void {
                try std.testing.expectEqual(wanted.len, actual.len);
                for (actual, wanted) |hit, doc| {
                    try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
                    try std.testing.expectEqual(doc, hit.doc_id);
                    // Every indexed field has one token per document: BM25's
                    // length/TF factor is one. Compute IDF from fixture counts.
                    var score: f64 = 0;
                    for (0..width) |f| if (doc % (f + 2) == 0) {
                        const df: f64 = @floatFromInt((document_count - 1) / (f + 2) + 1);
                        score += @log(1 + (document_count - df + 0.5) / (df + 0.5));
                    };
                    try std.testing.expectApproxEqRel(@as(f32, @floatCast(score)), hit.score, 0.00001);
                }
            }
        };
        for ([_]bool{ false, true }) |descending| {
            if (descending) std.mem.reverse(u32, expected.items);
            const sorts = [_]search_mod.SortSpec{.{ .field = ordinal, .desc = descending }};
            for ([_]usize{ 1, 7, 31 }) |k| for ([_]bool{ false, true }) |exact| {
                var first = try reader.searchOwned(a, query, &sorts, k, null, .{ .exact_count = exact });
                defer first.deinit();
                try Check.hits(first.page.hits, expected.items[0..k], field_count);
                if (exact) try std.testing.expectEqual(@as(?u64, expected.items.len), first.total_hits);
                var second = try reader.searchOwned(a, query, &sorts, k, first.page.next, .{ .exact_count = exact });
                defer second.deinit();
                try Check.hits(second.page.hits, expected.items[k .. k * 2], field_count);
                if (exact) try std.testing.expectEqual(@as(?u64, expected.items.len), second.total_hits);
            };
        }
    }
}

test "field membership horizon bounds read ahead and preserves arbitrary term counts" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var docs: [8193]u32 = undefined;
    var freqs: [8193]u32 = @splat(1);
    for (&docs, 0..) |*doc, i| doc.* = @intCast(i);
    var bytes: std.ArrayList(u8) = .empty;
    var pos_bytes: std.ArrayList(u8) = .empty;
    const off = try @import("../../testing/postings.zig").appendPostings(&bytes, &pos_bytes, a, &docs, &freqs, &.{}, false);
    for ([_]usize{ 1, 3, 7, 17 }) |n| {
        const terms = try a.alloc(*TermScorer, n);
        for (terms) |*slot| {
            const term = try a.create(TermScorer);
            term.* = .{ .it = try posting_codec.PostingsIterator.initMembership(a, bytes.items, pos_bytes.items, off, false), .scoring = .{ .idf = 0, .avgdl = 1 }, .norms = &.{}, .del = null };
            term.it.doc_limit = docs.len;
            slot.* = term;
        }
        var cursor = try MembershipTermUnion.createWithHorizon(a, terms, column_codec.column_block_len);
        const state: *MembershipTermUnion = cursor.native(MembershipTermUnion).?;
        try std.testing.expect(try cursor.next());
        try std.testing.expectEqual(@as(u64, column_codec.column_block_len), state.end);
        try std.testing.expect(try cursor.advance(400));
        for (400..docs.len) |doc| {
            try std.testing.expectEqual(@as(u32, @intCast(doc)), cursor.doc());
            try std.testing.expectEqual(@as(f32, 0), cursor.score());
            try std.testing.expectEqual(doc + 1 < docs.len, try cursor.next());
        }
        for (terms) |term| {
            term.it = try posting_codec.PostingsIterator.initMembership(a, bytes.items, pos_bytes.items, off, false);
            term.it.doc_limit = docs.len;
        }
        var sequential = try MembershipTermUnion.create(a, terms);
        try std.testing.expect(sequential.streamFn != null);
        const Check = struct {
            seen: u32 = 0,
            fn consume(context: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
                const self: *@This() = @ptrCast(@alignCast(context));
                var live = block.live;
                while (live != 0) {
                    const index = @ctz(live);
                    try std.testing.expectEqual(self.seen, block.docs[index]);
                    try std.testing.expectEqual(@as(f32, 0), try block.score(index));
                    self.seen += 1;
                    live &= live - 1;
                }
                // Complete consumers cannot turn a threshold into pruning.
                return .{ .threshold = std.math.inf(f32) };
            }
        };
        var check = Check{};
        var consumer = stream_mod.Consumer{ .complete = true, .context = &check, .consume_fn = Check.consume };
        try sequential.stream(&consumer);
        try std.testing.expectEqual(@as(u32, docs.len), check.seen);
        // Complete field collectors consume windows through advance(), not
        // stream(). They must retain the same horizon after the first refill.
        for (terms) |term| {
            term.it = try posting_codec.PostingsIterator.initMembership(a, bytes.items, pos_bytes.items, off, false);
            term.it.doc_limit = docs.len;
        }
        var windows = try MembershipTermUnion.create(a, terms);
        var seen: u32 = 0;
        var alive = try windows.next();
        while (alive) {
            const window = (try windows.windowFn.?(windows.ctx)).?;
            var bits = window.bits;
            while (bits != 0) : (bits &= bits - 1) {
                try std.testing.expectEqual(seen, window.first + @as(u32, @ctz(bits)));
                seen += 1;
            }
            const owner = windows.native(MembershipTermUnion).?;
            try std.testing.expectEqual(@min(@as(u64, docs.len), @as(u64, owner.first) + 4096), owner.end);
            alive = try windows.advance(window.end_doc + 1);
        }
        try std.testing.expectEqual(@as(u32, docs.len), seen);
    }
}

test "survivor batch count controlled zero top k preserves budgets cancellation and exact totals" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    const sources = [_][]const u8{ "lead gate dense", "lead dense", "gate dense", "dense" };
    var expected: u64 = 0;
    for (0..257) |d| {
        const source = sources[d % sources.len];
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = source }} });
        if (std.mem.eql(u8, source, "lead gate dense")) expected += 1;
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const query: search_mod.Query = .{ .root = .{ .boolean = .{ .musts = &.{
        .{ .term = .{ .field = 0, .term = "dense" } },
        .{ .term = .{ .field = 0, .term = "gate" } },
        .{ .term = .{ .field = 0, .term = "lead" } },
    } } } };
    // Budget failure locations may change with the intersection algorithm.
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &.{}, 0, null, .{ .exact_count = true, .max_work = 0 }));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, reader.searchOwned(a, query, &.{}, 0, null, .{ .exact_count = true, .cancelled = &cancelled }));
    cancelled.store(false, .release);
    var result = try reader.searchOwned(a, query, &.{}, 0, null, .{ .exact_count = true, .max_work = 100_000, .cancelled = &cancelled });
    defer result.deinit();
    try std.testing.expectEqual(@as(?u64, expected), result.total_hits);
    try std.testing.expectEqual(@as(usize, 0), result.page.hits.len);
    try std.testing.expect(result.page.next == null);
    try std.testing.expect(result.work > 0 and result.work <= 100_000);
}
