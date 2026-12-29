const TermScorer = term_mod.Scorer;
const ConjunctionScorer = conjunction_mod.Scorer;
const RequiredOptionalScorer = composite.RequiredOptionalScorer;
const BoostScorer = composite.BoostScorer;
const ExclusionScorer = composite.ExclusionScorer;

const UnionTermFunctions = union_plan.UnionTermFunctions;
const DisjunctionScorer = union_plan.DisjunctionScorer;
const MembershipDisjunctionScorer = union_plan.MembershipDisjunctionScorer;
const TermDisjunctionScorer = union_plan.TermDisjunctionScorer;
const ComposableTermUnion = union_plan.ComposableTermUnion;
const MembershipTermUnion = union_plan.MembershipTermUnion;
const FlatTermUnion = union_plan.FlatTermUnion;
const createUnion = union_plan.createUnion;
const BitmapScorer = bitmap_cursor_mod.Cursor;
const bitmapHandle = BitmapScorer.handle;

const public = @import("../../model/document.zig");
const membership_mod = @import("../../query/membership.zig");
const allocation_test_mod = @import("../../testing/allocations.zig");
const field_collection = @import("../../query/collect/fields.zig");
const collection_mod = @import("../../query/collection.zig");
const index_mod = @import("../../testing/index.zig");
const execution_mod = @import("../../runtime/execution.zig");
const vector_index = @import("../../vector/index.zig");
const formats = @import("../../storage/formats.zig");
const posting_codec = @import("../../storage/postings.zig");
const schema_mod = @import("../../model/schema.zig");
const search_mod = @import("../../query/model.zig");
const results_mod = @import("../../query/collect/results.zig");
const term_mod = @import("../../query/execute/term.zig");
const conjunction_mod = @import("../../query/execute/conjunction.zig");
const composite = @import("../../query/execute/composite.zig");
const union_plan = @import("../../query/execute/union_plan.zig");
const bitmap_cursor_mod = @import("../../query/execute/bitmap_cursor.zig");
const query_stats = @import("../../query/statistics.zig");
const stream_mod = @import("../../query/execute/stream.zig");
const lib_mod = @import("../../root.zig");
const similarity_mod = @import("../../query/score/similarity.zig");
const block_union_mod = @import("../../query/execute/block_union.zig");
const score_gate_mod = @import("../../query/collect/score_gate.zig");
const std = @import("std");
const TestIndex = index_mod.Index;
const Allocator = std.mem.Allocator;
const Schema = schema_mod.Schema;
const IndexReader = @import("reader.zig").IndexReader;

test "buffered generic union preserves arbitrary arity minimum dismax and sparse windows" {
    const transport = stream_mod;
    inline for ([_]bool{ true, false }) |scoring| for ([_]usize{ 1, 2, 3, 7, 17 }) |arity| {
        for ([_]?f32{ null, 0.25 }) |tie| {
            for ([_]u32{ 0, 1, @intCast(arity) }) |minimum| {
                var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena.deinit();
                const a = arena.allocator();
                const children = try a.alloc(search_mod.Scorer, arity);
                var expected: [513]f32 = @splat(0);
                var maximum: [513]f32 = @splat(0);
                var counts: [513]u32 = @splat(0);
                for (children, 0..) |*child, index| {
                    const bits = try a.alloc(u8, 65);
                    @memset(bits, 0);
                    const value: f32 = if (index % 2 == 0) 1 else @as(f32, @floatFromInt(index + 1)) / 7;
                    for (0..513) |doc_id| {
                        // Child bitmap windows start before this unaligned
                        // parent origin; the middle interval has no matches.
                        if (doc_id < 3) continue;
                        if (doc_id > 128 and doc_id < 384) continue;
                        if ((doc_id + index) % (index + 2) != 0) continue;
                        bits[doc_id / 8] |= @as(u8, 1) << @as(u3, @intCast(doc_id % 8));
                        expected[doc_id] += value;
                        maximum[doc_id] = @max(maximum[doc_id], value);
                        counts[doc_id] += 1;
                    }
                    const cursor = try a.create(BitmapScorer);
                    cursor.* = .{ .bits = bits, .docs = 513, .del = null };
                    child.* = if (index % 2 == 0) bitmapHandle(cursor, 513) else try BoostScorer.create(a, bitmapHandle(cursor, 513), value);
                }
                const Union = if (scoring) DisjunctionScorer else MembershipDisjunctionScorer;
                var scorer = try Union.createWithPolicy(a, children, scoring, true);
                const state: *Union = scorer.native(Union).?;
                state.minimum_matches = minimum;
                state.tie_breaker = tie;
                const Sink = struct {
                    expected: []const f32,
                    maximum: []const f32,
                    counts: []const u32,
                    minimum: u32,
                    tie: ?f32,
                    scoring: bool,
                    at: usize = 0,
                    fn consume(ctx: *anyopaque, block: transport.Block) anyerror!transport.Outcome {
                        const self: *@This() = @ptrCast(@alignCast(ctx));
                        for (block.docs, 0..) |doc_id, slot| {
                            while (self.at < self.counts.len and self.counts[self.at] < @max(self.minimum, 1)) self.at += 1;
                            try std.testing.expectEqual(self.at, doc_id);
                            const sum = self.expected[doc_id];
                            const max = self.maximum[doc_id];
                            const wanted = if (self.tie) |value| max + value * (sum - max) else sum;
                            try std.testing.expectEqual(if (self.scoring) wanted else 0, try block.score(slot));
                            self.at += 1;
                        }
                        return .{ .threshold = std.math.inf(f32) };
                    }
                };
                var sink = Sink{ .expected = &expected, .maximum = &maximum, .counts = &counts, .minimum = minimum, .tie = tie, .scoring = scoring };
                var consumer = transport.Consumer{ .context = &sink, .complete = true, .consume_fn = Sink.consume, .score_demand = .all };
                try scorer.stream(&consumer);
                while (sink.at < counts.len and counts[sink.at] < @max(minimum, 1)) sink.at += 1;
                try std.testing.expectEqual(counts.len, sink.at);
                try std.testing.expect(!try scorer.next());
            }
        }
    };
}

test "composite matching defers scores and preserves sum dismax and advances" {
    const Mock = struct {
        const Row = struct { id: u32, value: f32 };
        rows: []const Row,
        position: usize = 0,
        started: bool = false,
        calls: *usize,
        seeks: usize = 0,
        fn scorer(self: *@This()) search_mod.Scorer {
            return .{ .ctx = self, .nextFn = next, .advanceFn = advance, .docFn = doc, .scoreFn = score };
        }
        fn next(ctx: *anyopaque) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.started) self.position += 1 else self.started = true;
            return self.position < self.rows.len;
        }
        fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.seeks += 1;
            if (!self.started and !try next(ctx)) return false;
            while (self.position < self.rows.len and self.rows[self.position].id < target) self.position += 1;
            return self.position < self.rows.len;
        }
        fn doc(ctx: *anyopaque) u32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return if (self.started and self.position < self.rows.len) self.rows[self.position].id else std.math.maxInt(u32);
        }
        fn score(ctx: *anyopaque) f32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls.* += 1;
            return self.rows[self.position].value;
        }
    };
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const left = [_]Mock.Row{ .{ .id = 1, .value = 3 }, .{ .id = 3, .value = 7 } };
    const right = [_]Mock.Row{ .{ .id = 2, .value = 2 }, .{ .id = 3, .value = 11 } };
    var calls: usize = 0;
    var l = Mock{ .rows = &left, .calls = &calls };
    var r = Mock{ .rows = &right, .calls = &calls };
    var children = [_]search_mod.Scorer{ l.scorer(), r.scorer() };
    var either = try DisjunctionScorer.create(a, &children);
    var count: u32 = 0;
    while (try either.next()) count += 1;
    try std.testing.expectEqual(@as(u32, 3), count);
    try std.testing.expectEqual(@as(usize, 0), calls);

    l = .{ .rows = &left, .calls = &calls };
    r = .{ .rows = &right, .calls = &calls };
    children = .{ l.scorer(), r.scorer() };
    either = try DisjunctionScorer.create(a, &children);
    const sum: *DisjunctionScorer = either.native(DisjunctionScorer).?;
    sum.minimum_matches = 2;
    try std.testing.expect(try either.next());
    try std.testing.expectEqual(@as(u32, 3), either.doc());
    try std.testing.expectEqual(@as(usize, 0), calls);
    try std.testing.expectEqual(@as(f32, 18), either.score());
    try std.testing.expectEqual(@as(f32, 18), either.score());
    try std.testing.expectEqual(@as(usize, 2), calls);
    try std.testing.expect(!try either.next());

    l = .{ .rows = &left, .calls = &calls };
    r = .{ .rows = &right, .calls = &calls };
    children = .{ l.scorer(), r.scorer() };
    either = try DisjunctionScorer.create(a, &children);
    const dismax: *DisjunctionScorer = either.native(DisjunctionScorer).?;
    dismax.tie_breaker = 0.25;
    try std.testing.expect(try either.advance(2));
    try std.testing.expectEqual(@as(f32, 2), either.score());
    try std.testing.expect(try either.next());
    try std.testing.expectEqual(@as(f32, 12.75), either.score());
    try std.testing.expect(!try either.next());

    calls = 0;
    l = .{ .rows = &left, .calls = &calls };
    r = .{ .rows = &right, .calls = &calls };
    var required = try RequiredOptionalScorer.create(a, l.scorer(), r.scorer());
    try std.testing.expect(try required.next());
    try std.testing.expectEqual(@as(u32, 1), required.doc());
    try std.testing.expectEqual(@as(usize, 0), calls);
    try std.testing.expect(try required.advance(2));
    try std.testing.expectEqual(@as(u32, 3), required.doc());
    try std.testing.expectEqual(@as(f32, 18), required.score());
    try std.testing.expectEqual(@as(f32, 18), required.score());
    try std.testing.expectEqual(@as(usize, 2), calls);
    try std.testing.expect(!try required.next());

    // A future optional position is an absence proof for every earlier
    // required candidate, including a repeated advance to the current doc.
    calls = 0;
    const dense = [_]Mock.Row{ .{ .id = 1, .value = 3 }, .{ .id = 2, .value = 3 }, .{ .id = 3, .value = 3 }, .{ .id = 10, .value = 7 } };
    const future = [_]Mock.Row{.{ .id = 10, .value = 11 }};
    l = .{ .rows = &dense, .calls = &calls };
    r = .{ .rows = &future, .calls = &calls };
    required = try RequiredOptionalScorer.create(a, l.scorer(), r.scorer());
    for ([_]u32{ 1, 2, 3 }) |id| {
        try std.testing.expect(try required.next());
        try std.testing.expectEqual(id, required.doc());
        try std.testing.expectEqual(@as(f32, 3), required.score());
        try std.testing.expect(try required.advance(id));
        try std.testing.expectEqual(@as(usize, 1), r.seeks);
    }
    try std.testing.expect(try required.next());
    try std.testing.expectEqual(@as(f32, 18), required.score());
    try std.testing.expectEqual(@as(usize, 1), r.seeks);
}

test "batch relevance collector matches full sorting for unordered ties and allocation failure" {
    const a = std.testing.allocator;
    var input: [521]search_mod.Hit = undefined;
    for (&input, 0..) |*hit, i| {
        const address = (i * 137) % input.len;
        hit.* = .{ .segment_ord = @intCast(address % 5), .doc_id = @intCast(address / 5), .score = @floatFromInt(@as(i32, @intCast(address % 17)) - 8) };
    }
    var expected = input;
    const Order = struct {
        fn less(_: void, l: search_mod.Hit, r: search_mod.Hit) bool {
            if (l.score != r.score) return l.score > r.score;
            if (l.segment_ord != r.segment_ord) return l.segment_ord < r.segment_ord;
            return l.doc_id < r.doc_id;
        }
    };
    std.mem.sort(search_mod.Hit, &expected, {}, Order.less);
    const Case = struct {
        fn run(allocator: Allocator, items: []const search_mod.Hit, oracle: []const search_mod.Hit, k: usize) !void {
            var collector = results_mod.SortedHeap.initContext(.{ .sorts = &.{} }, k, allocator);
            defer collector.deinit(allocator);
            for (items) |hit| try collector.offerHit(allocator, hit);
            try std.testing.expect(collector.score.heap.capacity <= 2 * k);
            try collector.finish(0);
            var i = @min(k, oracle.len);
            while (collector.take()) |taken| {
                const entry = taken.entry;
                i -= 1;
                try std.testing.expectEqual(oracle[i].score, entry.hit.score);
                try std.testing.expectEqual(oracle[i].segment_ord, entry.hit.segment_ord);
                try std.testing.expectEqual(oracle[i].doc_id, entry.hit.doc_id);
            }
            try std.testing.expectEqual(@as(usize, 0), i);
        }
    };
    for ([_]usize{ 1, 2, 10, 16, 17, 100, 129, 521, 600 }) |k| try Case.run(a, &input, &expected, k);
    try allocation_test_mod.checkAllFailures(a, Case.run, .{ @as([]const search_mod.Hit, &input), @as([]const search_mod.Hit, &expected), @as(usize, 129) });
    try allocation_test_mod.checkAllFailures(a, Case.run, .{ @as([]const search_mod.Hit, &input), @as([]const search_mod.Hit, &expected), @as(usize, 10) });
}

test "matching visitors preserve prepared reuse dynamic scores deletion and callback failure" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..64) |i| {
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = if (i == 0) "alpha beta removed" else if (i % 2 == 0) "alpha beta" else "alpha alpha" }} });
        if (i == 31) try writer.commit();
    }
    try writer.commit();
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteExactTerm("body", "removed"));
    var reader = try writer.reader();
    defer reader.deinit();
    const Plain = struct {
        hits: std.ArrayList(search_mod.Hit) = .empty,
        pub fn visit(self: *@This(), ord: usize, doc: u32) !void {
            try self.hits.append(std.testing.allocator, .{ .segment_ord = @intCast(ord), .doc_id = doc, .score = 0 });
        }
    };
    const Dynamic = struct {
        hits: std.ArrayList(search_mod.Hit) = .empty,
        checks: usize = 0,
        pub fn needsScore(self: *@This()) bool {
            self.checks += 1;
            return self.hits.items.len % 2 == 0;
        }
        pub fn visit(self: *@This(), ord: usize, doc: u32) !void {
            try std.testing.expect(self.hits.items.len % 2 == 1);
            try self.hits.append(std.testing.allocator, .{ .segment_ord = @intCast(ord), .doc_id = doc, .score = 0 });
        }
        pub fn visitScored(self: *@This(), ord: usize, doc: u32, score: f32) !void {
            try std.testing.expect(self.hits.items.len % 2 == 0);
            try self.hits.append(std.testing.allocator, .{ .segment_ord = @intCast(ord), .doc_id = doc, .score = score });
        }
    };
    const Failing = struct {
        pub fn visit(_: *@This(), _: usize, _: u32) error{VisitorFailed}!void {
            return error.VisitorFailed;
        }
    };
    const Provider = struct {
        fn score(_: []const u8, _: similarity_mod.Inputs) f32 {
            return 2;
        }
    };
    for ([_]search_mod.Node{
        .{ .term = .{ .field = 0, .term = "alpha" } },
        .{ .phrase = .{ .field = 0, .terms = &.{ "alpha", "beta" } } },
        .{ .multi_term = .{ .field = 0, .kind = .prefix, .text = "al" } },
    }) |node| for ([_]bool{ false, true }) |provider| {
        var query = search_mod.Query{ .root = node };
        if (provider) query.similarity.provider = .{ .name = "matching-visitor", .score = Provider.score };
        var memory = std.heap.ArenaAllocator.init(a);
        defer memory.deinit();
        const expected = try reader.searchExhaustive(memory.allocator(), query, 64);
        std.mem.sort(search_mod.Hit, expected, {}, struct {
            fn less(_: void, left: search_mod.Hit, right: search_mod.Hit) bool {
                return if (left.segment_ord == right.segment_ord) left.doc_id < right.doc_id else left.segment_ord < right.segment_ord;
            }
        }.less);
        var prepared = try reader.prepare(a, query);
        defer prepared.deinit();
        for (0..3) |entry| {
            var plain = Plain{};
            defer plain.hits.deinit(a);
            var dynamic = Dynamic{};
            defer dynamic.hits.deinit(a);
            switch (entry) {
                0 => {
                    try reader.visitMatchingDocs(a, query, &plain);
                    try reader.visitMatchingDocs(a, query, &dynamic);
                },
                1 => {
                    try reader.visitMatchingDocsPrepared(a, &prepared, &plain);
                    try reader.visitMatchingDocsPrepared(a, &prepared, &dynamic);
                },
                else => for (0..reader.segments.len) |ord| {
                    try reader.visitSegmentDocsPrepared(a, &prepared, ord, &plain);
                    try reader.visitSegmentDocsPrepared(a, &prepared, ord, &dynamic);
                },
            }
            try std.testing.expectEqual(expected.len, plain.hits.items.len);
            try std.testing.expectEqual(expected.len, dynamic.checks);
            for (expected, plain.hits.items, dynamic.hits.items, 0..) |hit, no_score, scored, i| {
                try std.testing.expectEqual(hit.segment_ord, no_score.segment_ord);
                try std.testing.expectEqual(hit.doc_id, no_score.doc_id);
                try std.testing.expectEqualDeep(search_mod.Hit{ .segment_ord = hit.segment_ord, .doc_id = hit.doc_id, .score = if (i % 2 == 0) hit.score else 0 }, scored);
            }
        }
        var failure = Failing{};
        try std.testing.expectError(error.VisitorFailed, reader.visitMatchingDocs(a, query, &failure));
        var cancelled = std.atomic.Value(bool).init(true);
        var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 0 };
        scope.enter();
        defer scope.leave();
        var stopped = Plain{};
        defer stopped.hits.deinit(a);
        try std.testing.expectError(error.SearchCancelled, reader.visitMatchingDocs(a, query, &stopped));
        cancelled.store(false, .release);
        try std.testing.expectError(error.QueryTooComplex, reader.visitMatchingDocsPrepared(a, &prepared, &stopped));
        try std.testing.expectEqual(@as(usize, 0), stopped.hits.items.len);
    };
}

test "singleton union retains provider zero normalization" {
    const Fixture = struct {
        returned: bool = false,
        fn next(ctx: *anyopaque) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.returned) return false;
            self.returned = true;
            return true;
        }
        fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
            if (target > 0) return false;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.returned = true;
            return true;
        }
        fn doc(_: *anyopaque) u32 {
            return 0;
        }
        fn score(_: *anyopaque) f32 {
            return @bitCast(@as(u32, 0x80000000));
        }
    };
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var fixture = Fixture{};
    var children = [_]search_mod.Scorer{.{ .ctx = &fixture, .nextFn = Fixture.next, .advanceFn = Fixture.advance, .docFn = Fixture.doc, .scoreFn = Fixture.score }};
    var union_scorer = try createUnion(memory.allocator(), &children, 1, null);
    try std.testing.expect(try union_scorer.next());
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(union_scorer.score())));
    try std.testing.expect(!try union_scorer.next());
}

test "production stream sink rejects budgets cancellation and hidden invalid scores" {
    const a = std.testing.allocator;
    const transport = stream_mod;
    const execution = execution_mod;
    var scores = @as([8]f32, @splat(1));
    const docs = [_]u32{ 64, 65, 66, 67, 68, 69, 70, 71 };
    var block = transport.Block.scored(&docs, &scores);
    for ([_]bool{ false, true }) |segment_local| {
        scores[0] = 1;
        block.live = 3;
        var cancelled = std.atomic.Value(bool).init(false);
        var scope = execution.Scope{ .cancelled = &cancelled, .max_work = 2 };
        scope.enter();
        defer scope.leave();
        var heap = results_mod.SortedHeap.initContext(.{ .sorts = &.{} }, 1, a);
        defer heap.deinit(a);
        if (segment_local) heap.beginSegment(0);
        var control = collection_mod.Control{ .options = .{ .max_matches = 1 } };
        var sink = results_mod.RelevanceBlockSink.init(&heap, a, &control, null, 0);
        var consumer = sink.streamConsumer();
        try std.testing.expectError(error.QueryTooComplex, consumer.consume(block));
        try std.testing.expectEqual(@as(usize, 2), scope.work.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 0), control.matches);
        try std.testing.expectEqual(@as(usize, 0), heap.count());
        scope.work.store(0, .monotonic);
        scope.max_work = 1;
        control.options.max_matches = 2;
        try std.testing.expectError(error.QueryTooComplex, consumer.consume(block));
        try std.testing.expectEqual(@as(usize, 0), scope.work.load(.monotonic));
        cancelled.store(true, .release);
        try std.testing.expectError(error.SearchCancelled, consumer.consume(block));
        try std.testing.expectEqual(@as(usize, 0), control.matches);
        cancelled.store(false, .release);
        scope.max_work = 100;
        try consumer.consume(block);
        try std.testing.expectEqual(@as(usize, 2), control.matches);
        try std.testing.expectEqual(@as(u32, 64), heap.peek().?.hit.doc_id);
        // Full heap and continuation filtering must not hide an invalid live score.
        sink.after = .{ .score = -100, .segment_ord = 0, .doc_id = 0 };
        control.options.max_matches = 100;
        scores[0] = std.math.nan(f32);
        block.live = 255;
        try std.testing.expectError(error.InvalidScore, consumer.consume(block));
        try std.testing.expectEqual(@as(usize, 10), control.matches);
        // Inactive lanes are not query matches and may contain poison values.
        block.live = 254;
        try consumer.consume(block);
        try std.testing.expectEqual(@as(usize, 17), control.matches);
        try std.testing.expectEqual(@as(u32, 64), heap.peek().?.hit.doc_id);
        cancelled.store(true, .release);
        try std.testing.expectError(error.SearchCancelled, consumer.consume(block));
        try std.testing.expectEqual(@as(usize, 17), control.matches);
    }
}

test "relevance block sink reserves visits before provider scoring" {
    const Mock = struct {
        calls: usize = 0,
        fn doc(_: *anyopaque) u32 {
            return 7;
        }
        fn score(ctx: *anyopaque) f32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return -2;
        }
    };
    const a = std.testing.allocator;
    var heap = results_mod.SortedHeap.initContext(.{ .sorts = &.{} }, 1, a);
    defer heap.deinit(a);
    var control = collection_mod.Control{ .options = .{ .max_matches = 0 } };
    var sink = results_mod.RelevanceBlockSink.init(&heap, a, &control, null, 0);
    var provider = Mock{};
    try std.testing.expectError(error.QueryTooComplex, sink.scorer(.{ .doc = Mock.doc, .score = Mock.score }, &provider));
    try std.testing.expectEqual(@as(usize, 0), provider.calls);
    control.options.max_matches = 1;
    try sink.scorer(.{ .doc = Mock.doc, .score = Mock.score }, &provider);
    try std.testing.expectEqual(@as(usize, 1), provider.calls);
    try std.testing.expectEqual(@as(f32, -2), heap.peek().?.hit.score);
}

test "relevance hit heap growth failure preserves prior winners and can retry" {
    const a = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 1, .resize_fail_index = 0 });
    const allocator = failing.allocator();
    var heap = results_mod.SortedHeap.initContext(.{ .sorts = &.{} }, 10, allocator);
    defer heap.deinit(allocator);
    for (0..8) |i| try heap.offerHit(allocator, .{ .score = @floatFromInt(i), .segment_ord = 0, .doc_id = @intCast(i) });
    const before = heap.peek().?.hit;
    try std.testing.expectError(error.OutOfMemory, heap.offerHit(allocator, .{ .score = 99, .segment_ord = 0, .doc_id = 99 }));
    try std.testing.expectEqual(@as(usize, 8), heap.count());
    try std.testing.expectEqualDeep(before, heap.peek().?.hit);
    failing.fail_index = std.math.maxInt(usize);
    try heap.offerHit(allocator, .{ .score = 99, .segment_ord = 0, .doc_id = 99 });
    var last: search_mod.Hit = undefined;
    while (heap.take()) |taken| last = taken.entry.hit;
    try std.testing.expectEqual(@as(f32, 99), last.score);
}

test "decoded union cursor preserves frequencies across block windows and jumps" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var terms: [2]TermScorer = undefined;
    var images: [2][]const u8 = undefined;
    var offsets: [2]u64 = undefined;
    for (&terms, &images, &offsets, 0..) |*term, *image, *off, index| {
        var docs: [300]u32 = undefined;
        var frequencies: [300]u32 = undefined;
        for (&docs, &frequencies, 0..) |*d, *f, i| {
            d.* = @intCast(i * (index + 2));
            f.* = @intCast(i % 3 + 1);
        }
        var bytes: std.ArrayList(u8) = .empty;
        var pos_bytes: std.ArrayList(u8) = .empty;
        off.* = try @import("../../testing/postings.zig").appendPostings(&bytes, &pos_bytes, a, &docs, &frequencies, &.{}, false);
        image.* = bytes.items;
        const stats = query_stats.Scoring{ .idf = @floatFromInt(index + 1), .avgdl = 4 };
        term.* = .{ .it = try posting_codec.PostingsIterator.init(a, image.*, &.{}, off.*, false), .scoring = stats, .bm25 = query_stats.BM25Kernel.init(&stats).?, .norms = &.{}, .del = null };
    }
    var cursor = field_collection.DecodedFieldCursor.init(a, &.{ &terms[0], &terms[1] }, @import("../../storage/columns.zig").column_block_len);
    try std.testing.expect(cursor.phase == .initial);
    try std.testing.expect(try cursor.next());
    try std.testing.expect(cursor.phase == .positioned);
    try std.testing.expect(try cursor.next());
    try std.testing.expectEqual(@as(u32, 2), cursor.doc());
    try std.testing.expect(cursor.phase == .positioned);
    try std.testing.expect(try cursor.advance(128));
    try std.testing.expectEqual(@as(u32, 128), cursor.doc());
    try std.testing.expect(cursor.phase == .positioned);
    try std.testing.expectEqual(terms[0].scoreFrequency(128, 2), try cursor.score());
    try std.testing.expect(cursor.phase == .buffered);
    for (&terms, images, offsets) |*term, image, off| term.it = try posting_codec.PostingsIterator.init(a, image, &.{}, off, false);
    cursor = field_collection.DecodedFieldCursor.init(a, &.{ &terms[0], &terms[1] }, @import("../../storage/columns.zig").column_block_len);
    var previous: ?u32 = null;
    var count: usize = 0;
    while (try cursor.next()) {
        const doc = cursor.doc();
        if (previous) |last| try std.testing.expect(doc > last);
        previous = doc;
        var expected: f32 = 0;
        for (&terms, 0..) |*term, index| {
            const stride: u32 = @intCast(index + 2);
            if (doc % stride == 0 and doc / stride < 300) expected += term.scoreFrequency(doc, doc / stride % 3 + 1);
        }
        try std.testing.expect(expected > 0);
        try std.testing.expectEqual(expected, try cursor.score());
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 500), count);
    for (&terms, images, offsets) |*term, image, off| term.it = try posting_codec.PostingsIterator.init(a, image, &.{}, off, false);
    cursor = field_collection.DecodedFieldCursor.init(a, &.{ &terms[0], &terms[1] }, @import("../../storage/columns.zig").column_block_len);
    for ([_]u32{ 0, 3, 127, 128, 255, 300, 599, 600, 897, 898 }) |target| {
        var wanted = target;
        while (wanted <= 897 and !((wanted % 2 == 0 and wanted / 2 < 300) or (wanted % 3 == 0 and wanted / 3 < 300))) wanted += 1;
        const found = try cursor.advance(target);
        try std.testing.expectEqual(wanted <= 897, found);
        if (found) {
            try std.testing.expectEqual(wanted, cursor.doc());
            const score = try cursor.score();
            try std.testing.expect(try cursor.advance(target));
            try std.testing.expectEqual(score, try cursor.score());
        }
    }
}

test "composable term union switches sparse probes and local score windows" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var terms: [2]TermScorer = undefined;
    var images: [2][]const u8 = undefined;
    var offsets: [2]u64 = undefined;
    for (&terms, &images, &offsets, 0..) |*term, *image, *off, index| {
        var docs: [300]u32 = undefined;
        var frequencies: [300]u32 = undefined;
        for (&docs, &frequencies, 0..) |*d, *f, i| {
            d.* = @intCast(i * (index + 2));
            f.* = @intCast(i % 3 + 1);
        }
        var bytes: std.ArrayList(u8) = .empty;
        var pos_bytes: std.ArrayList(u8) = .empty;
        off.* = try @import("../../testing/postings.zig").appendPostings(&bytes, &pos_bytes, a, &docs, &frequencies, &.{}, false);
        image.* = bytes.items;
        const stats = query_stats.Scoring{ .idf = @floatFromInt(index + 1), .avgdl = 4 };
        term.* = .{ .it = undefined, .scoring = stats, .bm25 = query_stats.BM25Kernel.init(&stats).?, .norms = &.{}, .del = null };
    }
    inline for (.{ ComposableTermUnion, MembershipTermUnion }) |Node| {
        for (&terms, images, offsets) |*term, image, off| term.it = try posting_codec.PostingsIterator.init(a, image, &.{}, off, false);
        var scorer = try Node.create(a, &.{ &terms[0], &terms[1] });
        const state: *Node = scorer.native(Node).?;
        try std.testing.expect(try scorer.advance(201));
        try std.testing.expectEqual(@as(u32, 201), scorer.doc());
        try std.testing.expectEqual(.positioned, state.phase);
        try std.testing.expectEqual(@as(usize, 0), state.scores.len);
        try std.testing.expect(try scorer.advance(202));
        try std.testing.expectEqual(.buffered, state.phase);
        if (Node == MembershipTermUnion) try std.testing.expectEqual(@as(usize, 0), state.scores.len);
        try std.testing.expect(try scorer.advance(700));
        try std.testing.expectEqual(@as(u32, 702), scorer.doc());
        try std.testing.expectEqual(.positioned, state.phase);
        var expected_doc: u32 = 702;
        while (true) {
            const doc_id = scorer.doc();
            try std.testing.expectEqual(expected_doc, doc_id);
            expected_doc += 3;
            var expected: f32 = 0;
            if (Node == ComposableTermUnion) for (&terms, 0..) |*term, index| {
                const stride: u32 = @intCast(index + 2);
                if (doc_id % stride == 0 and doc_id / stride < 300) expected += term.scoreFrequency(doc_id, doc_id / stride % 3 + 1);
            };
            try std.testing.expectEqual(expected, scorer.score());
            if (try scorer.bound()) |bound| {
                try std.testing.expect(bound.end_doc >= doc_id and bound.score >= expected);
                // Check the whole claimed interval against the independent
                // posting formula, not only its currently returned document.
                var future = doc_id;
                while (future <= @min(bound.end_doc, 897)) : (future += 1) {
                    var value: f32 = 0;
                    for (&terms, 0..) |*term, index| {
                        const stride: u32 = @intCast(index + 2);
                        if (future % stride == 0 and future / stride < 300) value += term.scoreFrequency(future, future / stride % 3 + 1);
                    }
                    try std.testing.expect(bound.score >= value);
                }
            } else try std.testing.expect(Node == MembershipTermUnion);
            try std.testing.expect(try scorer.advance(doc_id));
            try std.testing.expectEqual(expected, scorer.score());
            if (!try scorer.next()) break;
        }
        try std.testing.expectEqual(@as(u32, 900), expected_doc);
        if (Node == ComposableTermUnion) {
            // Bounds are optional demand. Reuse the real posting/factory path,
            // then switch from scalar movement to bounds and borrowed windows.
            for (&terms, images, offsets) |*term, image, off| term.it = try posting_codec.PostingsIterator.init(a, image, &.{}, off, false);
            var lazy = try Node.createWithHorizon(a, &.{ &terms[0], &terms[1] }, 128);
            try std.testing.expect(try lazy.next());
            try std.testing.expect(try lazy.next());
            try std.testing.expect(try lazy.next());
            try std.testing.expectEqual(@as(u32, 3), lazy.doc());

            var scope = execution_mod.Scope{ .cancelled = null, .max_work = 0, .local_only = true };
            scope.enter();
            defer scope.leave();
            // A failed first computation must not publish a ready cache.
            try std.testing.expectError(error.QueryTooComplex, lazy.bound());
            try std.testing.expectEqual(@as(usize, 0), scope.work.load(.monotonic));
            scope.max_work = std.math.maxInt(usize);
            const first_bound = (try lazy.bound()).?;
            const first_work = scope.work.load(.monotonic);
            try std.testing.expect(first_work != 0);
            const first_window = (try lazy.windowFn.?(lazy.ctx)).?;
            try std.testing.expectEqual(@as(usize, @popCount(first_window.bits)), first_work);
            try std.testing.expectEqual(first_bound.score, first_window.upper);
            try std.testing.expectEqual(first_bound, (try lazy.bound()).?);
            try std.testing.expectEqual(first_work, scope.work.load(.monotonic));

            // A new word needs one scan; repeated demand in that word does not.
            try std.testing.expect(try lazy.advance(70));
            const before_second = scope.work.load(.monotonic);
            const second_bound = (try lazy.bound()).?;
            const second_work = scope.work.load(.monotonic);
            try std.testing.expect(second_work > before_second);
            const second_window = (try lazy.windowFn.?(lazy.ctx)).?;
            try std.testing.expectEqual(second_bound.score, second_window.upper);
            try std.testing.expectEqual(second_work, scope.work.load(.monotonic));

            // Return to word zero in a different fill, then refill word zero
            // again. The old word index alone must never validate a new buffer.
            try std.testing.expect(try lazy.advance(132));
            const middle_window = (try lazy.windowFn.?(lazy.ctx)).?;
            try std.testing.expectEqual(@as(u32, 132), middle_window.first);
            try std.testing.expect(try lazy.advance(888));
            try std.testing.expect(try lazy.next());
            try std.testing.expect(try lazy.next());
            try std.testing.expect(try lazy.next());
            try std.testing.expectEqual(@as(u32, 897), lazy.doc());
            const before_tail = scope.work.load(.monotonic);
            const tail_bound = (try lazy.bound()).?;
            // Only the current document remains, and pop already removed its
            // bit. This independently detects a missing current-bit restore.
            const tail_score = terms[1].scoreFrequency(897, 3);
            try std.testing.expectEqual(tail_score, lazy.score());
            try std.testing.expectEqual(tail_score, tail_bound.score);
            try std.testing.expectEqual(before_tail + 1, scope.work.load(.monotonic));
            const tail_window = (try lazy.windowFn.?(lazy.ctx)).?;
            try std.testing.expectEqual(@as(u64, 1) << @as(u6, @intCast(897 - tail_window.first)), tail_window.bits);
            try std.testing.expectEqual(tail_score, tail_window.upper);
            try std.testing.expectEqual(tail_bound, (try lazy.bound()).?);
            try std.testing.expectEqual(before_tail + 1, scope.work.load(.monotonic));
        }
    }
}

test "score neutral exclusion forwards competition before visiting negative inputs" {
    const Fake = struct {
        current: u32 = std.math.maxInt(u32),
        negative_calls: usize = 0,
        exclude_four: bool = false,
        fn next(ctx: *anyopaque) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return advance(ctx, if (self.current == std.math.maxInt(u32)) 0 else self.current + 1);
        }
        fn advance(ctx: *anyopaque, target: u32) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.current = target;
            return target < 8;
        }
        fn doc(ctx: *anyopaque) u32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.current;
        }
        fn score(ctx: *anyopaque) f32 {
            return if (doc(ctx) < 4) 0 else 2;
        }
        fn bound(ctx: *anyopaque) anyerror!?search_mod.ScoreBound {
            return .{ .score = score(ctx), .end_doc = if (doc(ctx) < 4) 3 else 7 };
        }
        fn negative(ctx: *anyopaque, target: u32) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.negative_calls += 1;
            self.current = 4;
            return self.exclude_four and target <= 4;
        }
    };
    inline for (.{ false, true }) |exclude_four| {
        var positive = Fake{};
        var negative = Fake{ .exclude_four = exclude_four };
        var nots = [_]search_mod.Scorer{.{ .ctx = &negative, .nextFn = Fake.next, .advanceFn = Fake.negative, .docFn = Fake.doc, .scoreFn = Fake.score }};
        var exclusion = ExclusionScorer{
            .main = .{ .ctx = &positive, .nextFn = Fake.next, .advanceFn = Fake.advance, .docFn = Fake.doc, .scoreFn = Fake.score, .boundFn = Fake.bound },
            .nots = &nots,
        };
        try std.testing.expect(try ExclusionScorer.competitive(&exclusion, 2));
        try std.testing.expectEqual(@as(u32, if (exclude_four) 5 else 4), ExclusionScorer.doc(&exclusion));
        try std.testing.expectEqual(@as(usize, if (exclude_four) 2 else 1), negative.negative_calls);
        try std.testing.expectEqual(@as(f32, 2), ExclusionScorer.score(&exclusion));
    }
}

test "conjunction owned storage is reused while borrowed handle order is preserved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Mock = struct {
        fn next(_: *anyopaque) anyerror!bool {
            return false;
        }
        fn advance(_: *anyopaque, _: u32) anyerror!bool {
            return false;
        }
        fn doc(_: *anyopaque) u32 {
            return std.math.maxInt(u32);
        }
        fn score(_: *anyopaque) f32 {
            return 0;
        }
    };
    var tokens = [_]u8{ 0, 1, 2 };
    var handles: [3]search_mod.Scorer = undefined;
    for (&handles, &tokens, [_]u32{ 9, 1, 1 }) |*handle, *token, estimate| {
        handle.* = .{ .ctx = token, .approx_df = estimate, .nextFn = Mock.next, .advanceFn = Mock.advance, .docFn = Mock.doc, .scoreFn = Mock.score };
    }
    const borrowed = try ConjunctionScorer.create(arena.allocator(), &handles);
    const before: *ConjunctionScorer = borrowed.native(ConjunctionScorer).?;
    try std.testing.expect(handles[0].ctx == @as(*anyopaque, &tokens[0]));
    try std.testing.expect(before.lead.ctx == @as(*anyopaque, &tokens[1]));
    try std.testing.expect(before.others[0].ctx == @as(*anyopaque, &tokens[2]));
    const owned = try ConjunctionScorer.createOwned(arena.allocator(), &handles);
    const after: *ConjunctionScorer = owned.native(ConjunctionScorer).?;
    try std.testing.expect(after.others.ptr == handles[1..].ptr);
    try std.testing.expect(after.lead.ctx == @as(*anyopaque, &tokens[1]));
    try std.testing.expect(after.others[0].ctx == @as(*anyopaque, &tokens[2]));
}

test "shallow competitive union preserves exhaustive results for arbitrary arity and ties" {
    const HitOrder = struct {
        fn better(_: void, left: search_mod.Hit, right: search_mod.Hit) bool {
            return score_gate_mod.better(left, right);
        }
    };
    const backing = std.testing.allocator;
    for ([_]usize{ 1, 2, 3, 4, 7, 17, 33 }) |arity| {
        var memory = std.heap.ArenaAllocator.init(backing);
        defer memory.deinit();
        const a = memory.allocator();
        const images = try a.alloc([]const u8, arity);
        const offsets = try a.alloc(u64, arity);
        const terms = try a.alloc(TermScorer, arity);
        const handles = try a.alloc(search_mod.Scorer, arity);
        var expected_scores: [512]f32 = @splat(0);
        var matched: [512]bool = @splat(false);
        var match_counts: [512]u32 = @splat(0);
        for (images, offsets, 0..) |*image, *off, index| {
            var docs: std.ArrayList(u32) = .empty;
            var freqs: std.ArrayList(u32) = .empty;
            const stats = query_stats.Scoring{ .idf = @as(f32, @floatFromInt(index + 1)) / 7, .avgdl = 4 };
            const kernel = query_stats.BM25Kernel.init(&stats).?;
            for (0..512) |doc| if ((doc + index * 3) % (index + 2) == 0) {
                const frequency: u32 = @intCast((doc + index) % 5 + 1);
                try docs.append(a, @intCast(doc));
                try freqs.append(a, frequency);
                matched[doc] = true;
                match_counts[doc] += 1;
                expected_scores[doc] += kernel.scoreNorm(frequency, formats.quantizeLen(1));
            };
            var bytes: std.ArrayList(u8) = .empty;
            var pos_bytes: std.ArrayList(u8) = .empty;
            off.* = try @import("../../testing/postings.zig").appendPostings(&bytes, &pos_bytes, a, docs.items, freqs.items, &.{}, false);
            image.* = bytes.items;
        }
        var expected: std.ArrayList(search_mod.Hit) = .empty;
        for (matched, expected_scores, 0..) |present, score, doc| if (present)
            try expected.append(a, .{ .score = score, .segment_ord = 0, .doc_id = @intCast(doc) });
        std.mem.sort(search_mod.Hit, expected.items, {}, HitOrder.better);
        for ([_]usize{ 1, 10, 50, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10 }, 0..) |k, pass| {
            for (terms, handles, images, offsets, 0..) |*term, *handle, image, off, index| {
                const stats = query_stats.Scoring{ .idf = @as(f32, @floatFromInt(index + 1)) / 7, .avgdl = 4 };
                term.* = .{ .it = try posting_codec.PostingsIterator.init(a, image, &.{}, off, false), .scoring = stats, .bm25 = query_stats.BM25Kernel.init(&stats).?, .norms = &.{}, .del = null };
                term.it.doc_limit = 512;
                // This fixture deliberately assigns equal lead costs so its
                // independent original-order score sum also covers AND.
                handle.* = term.handle(std.math.maxInt(u32), true);
            }
            var scorer = if (pass == 7) try ConjunctionScorer.create(a, handles) else if (pass == 5) try FlatTermUnion.create(a, handles, 1) else try TermDisjunctionScorer.create(a, handles);
            var expected_page = expected.items[0..k];
            if (pass == 6 or pass == 7) {
                const minimum: u32 = @intCast(if (pass == 7) arity else @min(arity, 2));
                if (pass == 6) {
                    const state: *TermDisjunctionScorer = scorer.native(TermDisjunctionScorer).?;
                    state.minimum_matches = minimum;
                }
                var restricted: std.ArrayList(search_mod.Hit) = .empty;
                for (expected.items) |hit| if (match_counts[hit.doc_id] >= minimum) {
                    try restricted.append(a, hit);
                };
                expected_page = restricted.items[0..@min(k, restricted.items.len)];
            }
            const group_width: usize = if (pass == 10) 1 else if (pass == 11) 5 else if (pass == 12) 2 else 3;
            const grouped = try a.alloc(block_union_mod.Group, (arity + group_width - 1) / group_width);
            for (grouped, 0..) |*group, i| group.* = .{ .start = i * group_width, .end = @min(arity, i * group_width + group_width) };
            const group_minimum: u32 = @intCast(if (pass == 9) @min(grouped.len, 2) else 1);
            if (pass >= 8) {
                var grouped_expected: std.ArrayList(search_mod.Hit) = .empty;
                for ((if (pass == 11) @as(usize, 129) else 0)..512) |doc| {
                    var total: f32 = 0;
                    var group_matches: usize = 0;
                    for (grouped) |group| {
                        var sum: f32 = 0;
                        var present = false;
                        for (group.start..group.end) |index| if ((doc + index * 3) % (index + 2) == 0) {
                            present = true;
                            sum += terms[index].scoreFrequency(@intCast(doc), @intCast((doc + index) % 5 + 1));
                        };
                        total += sum;
                        if (present) group_matches += 1;
                    }
                    if (group_matches >= group_minimum and (pass != 12 or doc % 2 == 0)) try grouped_expected.append(a, .{ .score = total, .segment_ord = 0, .doc_id = @intCast(doc) });
                }
                std.mem.sort(search_mod.Hit, grouped_expected.items, {}, HitOrder.better);
                expected_page = grouped_expected.items[0..@min(k, grouped_expected.items.len)];
            }
            var collector = search_mod.TopKCollector.init(a, k);
            if (pass >= 4) {
                const Sink = struct {
                    fn consume(context: *anyopaque, block: stream_mod.Block) anyerror!stream_mod.Outcome {
                        const output: *search_mod.TopKCollector = @ptrCast(@alignCast(context));
                        var live = block.live;
                        while (live != 0) {
                            const slot: usize = @ctz(live);
                            try output.push(.{ .score = try block.score(slot), .segment_ord = 0, .doc_id = block.docs[slot] });
                            live &= live - 1;
                        }
                        return .{ .threshold = if (output.isFull()) output.minScore() else -std.math.inf(f32) };
                    }
                };
                var consumer = stream_mod.Consumer{ .context = &collector, .complete = pass == 4, .consume_fn = Sink.consume, .score_demand = if (pass == 4) .all else .selected };
                if (pass >= 8) {
                    const pointers = try a.alloc(*TermScorer, terms.len);
                    for (terms, pointers) |*term, *pointer| {
                        pointer.* = term;
                        if (pass >= 10) _ = try TermScorer.advance(term, if (pass == 11) 129 else 0);
                    }
                    if (pass == 12) {
                        const Filter = struct {
                            downstream: *stream_mod.Consumer,
                            fn consume(ctx: *anyopaque, input: stream_mod.Block) anyerror!stream_mod.Outcome {
                                const self: *@This() = @ptrCast(@alignCast(ctx));
                                if (input.values != null or input.score_batch_fn == null) return error.UnexpectedEagerScores;
                                var selected = input;
                                for (input.docs, 0..) |doc_id, slot| if (doc_id % 2 != 0) {
                                    selected.live &= ~(@as(stream_mod.Mask, 1) << @as(u7, @intCast(slot)));
                                };
                                try self.downstream.consume(selected);
                                return .{ .threshold = self.downstream.threshold };
                            }
                        };
                        var filter = Filter{ .downstream = &consumer };
                        var filtered = stream_mod.Consumer{ .context = &filter, .consume_fn = Filter.consume };
                        try block_union_mod.runGrouped(TermScorer, UnionTermFunctions, a, pointers, grouped, group_minimum, true, &filtered);
                    } else try block_union_mod.runGrouped(TermScorer, UnionTermFunctions, a, pointers, grouped, group_minimum, pass >= 10, &consumer);
                } else try scorer.stream(&consumer);
                try std.testing.expectEqualSlices(search_mod.Hit, expected_page, try collector.results());
                continue;
            }
            var steps: usize = 0;
            while (true) : (steps += 1) {
                // A caller may alternate competitive, sequential, and seek
                // navigation. Cached pivot order must survive or be invalidated.
                const found = if (pass == 3 and steps % 5 == 1)
                    try scorer.next()
                else if (pass == 3 and steps % 5 == 3)
                    try scorer.advance(scorer.doc() + 1)
                else if (collector.isFull())
                    try scorer.skipBelow(collector.minScore())
                else
                    try scorer.next();
                if (!found) break;
                try collector.push(.{ .score = scorer.score(), .segment_ord = 0, .doc_id = scorer.doc() });
            }
            try std.testing.expectEqualSlices(search_mod.Hit, expected_page, try collector.results());
        }
    }
}

test "recovered candidate stream filters windows before batched scores" {
    const transport = stream_mod;
    const Mock = struct {
        current: u32 = std.math.maxInt(u32),
        moves: usize = 0,
        windows: usize = 0,
        batches: usize = 0,
        values: [64]f32 = @splat(0),
        fn next(context: *anyopaque) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            return advance(context, if (self.current == std.math.maxInt(u32)) 0 else self.current + 2);
        }
        fn advance(context: *anyopaque, target: u32) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.moves += 1;
            self.current = if (target < 128) target + target % 2 else std.math.maxInt(u32);
            return self.current < 128;
        }
        fn doc(context: *anyopaque) u32 {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.current;
        }
        fn score(_: *anyopaque) f32 {
            return 0;
        }
        fn window(context: *anyopaque) anyerror!?search_mod.ScoreWindow {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.current >= 128) return null;
            self.windows += 1;
            return .{ .first = self.current, .end_doc = @min(self.current + 63, 127), .bits = 0x5555555555555555, .scores = &self.values, .upper = 0 };
        }
        fn forbidden(_: *anyopaque, _: usize) anyerror!f32 {
            return error.UnexpectedScalarScore;
        }
        fn batch(context: *anyopaque, mask: transport.Mask, out: []f32) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.batches += 1;
            if (mask != 0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa) return error.ExcludedScoreEvaluated;
            var live = mask;
            while (live != 0) {
                out[@ctz(live)] = 7;
                live &= live - 1;
            }
        }
        fn stream(context: *anyopaque, consumer: *transport.Consumer) anyerror!void {
            var docs: [128]u32 = undefined;
            for (&docs, 0..) |*d, i| d.* = @intCast(i);
            try consumer.consume(.{ .docs = &docs, .live = transport.fullMask(128), .score_context = context, .score_fn = forbidden, .score_batch_fn = batch });
        }
        fn scorer(self: *@This()) search_mod.Scorer {
            return .{ .ctx = self, .nextFn = next, .advanceFn = advance, .docFn = doc, .scoreFn = score, .pure_score = true, .windowFn = window };
        }
    };
    var main = Mock{};
    var negative = Mock{};
    var positive = main.scorer();
    positive.streamFn = Mock.stream;
    var nots = [_]search_mod.Scorer{negative.scorer()};
    var filtered = ExclusionScorer{ .main = positive, .nots = &nots };
    const a = std.testing.allocator;
    var heap = results_mod.SortedHeap.initContext(.{ .sorts = &.{} }, 2, a);
    defer heap.deinit(a);
    var control = collection_mod.Control{ .options = .{ .max_matches = 64 } };
    var sink = results_mod.RelevanceBlockSink.init(&heap, a, &control, null, 0);
    var consumer = sink.streamConsumer();
    try ExclusionScorer.stream(&filtered, &consumer);
    try std.testing.expectEqual(@as(usize, 1), main.batches);
    try std.testing.expectEqual(@as(usize, 2), negative.windows);
    try std.testing.expectEqual(@as(usize, 2), negative.moves);
    try std.testing.expectEqual(@as(usize, 64), control.matches);
    try std.testing.expectEqual(@as(u32, 3), heap.peek().?.hit.doc_id);
    try std.testing.expect(try nots[0].advance(128) == false);
    try std.testing.expectEqual(@as(u8, 0), nots[0].membership_cache.length);
}

test "segment relevance checkpoints preserve global ties partial buffers and abort" {
    const a = std.testing.allocator;
    // Exercise both local layouts and bulk handoff with independently sorted
    // candidates, including segments that individually contain fewer than K.
    for ([_]usize{ 1, 10, 16, 17, 100 }) |limit| for ([_]bool{ false, true }) |blocks| {
        var actual = results_mod.SortedHeap.initContext(.{ .sorts = &.{} }, limit, a);
        defer actual.deinit(a);
        var expected: [213]search_mod.Hit = undefined;
        var used: usize = 0;
        for ([_]u32{ 3, 1, 2 }) |ordinal| {
            actual.beginSegment(ordinal);
            var docs: [71]u32 = undefined;
            var scores: [71]f32 = undefined;
            for (0..71) |i| {
                const hit = search_mod.Hit{ .score = @floatFromInt((i * 19 + ordinal) % 31), .doc_id = @intCast(70 - i), .segment_ord = ordinal };
                expected[used] = hit;
                used += 1;
                docs[i] = hit.doc_id;
                scores[i] = hit.score;
                if (!blocks) try actual.offerHit(a, hit);
            }
            if (blocks) {
                var sink = results_mod.RelevanceBlockSink.init(&actual, a, null, null, ordinal);
                var consumer = sink.streamConsumer();
                try consumer.consume(stream_mod.Block.scored(&docs, &scores));
            }
            try actual.endSegment(a);
        }
        std.mem.sort(search_mod.Hit, &expected, {}, struct {
            fn less(_: void, left: search_mod.Hit, right: search_mod.Hit) bool {
                if (left.score != right.score) return left.score > right.score;
                if (left.segment_ord != right.segment_ord) return left.segment_ord < right.segment_ord;
                return left.doc_id < right.doc_id;
            }
        }.less);
        try actual.finish(0);
        var i = limit;
        while (i != 0) {
            i -= 1;
            try std.testing.expectEqual(expected[i], actual.take().?.entry.hit);
        }
        try std.testing.expect(actual.take() == null);
    };
    var heap = results_mod.SortedHeap.initContext(.{ .sorts = &.{} }, 3, a);
    defer heap.deinit(a);
    for ([_]u32{ 3, 1, 2 }) |segment| {
        heap.beginSegment(segment);
        for ([_]u32{ 4, 2, 0, 3, 1 }) |doc| try heap.offerHit(a, .{ .score = 10, .segment_ord = segment, .doc_id = doc });
        try heap.endSegment(a);
    }
    try heap.finish(0);
    for ([_]u32{ 2, 1, 0 }) |doc| {
        const hit = heap.take().?.entry.hit;
        try std.testing.expectEqual(@as(u32, 1), hit.segment_ord);
        try std.testing.expectEqual(doc, hit.doc_id);
    }
    try std.testing.expect(heap.take() == null);

    var partial = results_mod.SortedHeap.initContext(.{ .sorts = &.{} }, 4, a);
    defer partial.deinit(a);
    partial.beginSegment(0);
    try partial.offerHit(a, .{ .score = 1, .segment_ord = 0, .doc_id = 0 });
    try partial.offerHit(a, .{ .score = 2, .segment_ord = 0, .doc_id = 1 });
    try partial.endSegment(a);
    partial.beginSegment(1);
    try partial.offerHit(a, .{ .score = 3, .segment_ord = 1, .doc_id = 0 });
    try partial.offerHit(a, .{ .score = 4, .segment_ord = 1, .doc_id = 1 });
    try std.testing.expect(partial.count() < 4);
    try std.testing.expect(partial.peek() == null);
    try partial.endSegment(a);
    try std.testing.expectEqual(@as(usize, 4), partial.count());
    const threshold = partial.peek().?.hit;
    partial.beginSegment(2);
    try partial.offerHit(a, .{ .score = 100, .segment_ord = 2, .doc_id = 0 });
    partial.abortSegment();
    try std.testing.expectEqual(threshold, partial.peek().?.hit);
    try std.testing.expectEqual(@as(usize, 4), partial.count());
}

test "prepared constant predicates preserve public scores counts pages vectors and mixed lexical statistics" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "rank", .type = .u64, .filter_index = true });
    _ = try schema.addField(.{ .name = "dense", .type = .vector, .dimensions = 2, .metric = .dot });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for ([_][]const u8{ "alpha", "alpha alpha", "alpha beta", "beta" }, 0..) |text, id| {
        var bytes: [16]u8 = undefined;
        const values = [_]f32{ @floatFromInt(id), 0 };
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = text }, .{ .field_id = 1, .value = try std.fmt.bufPrint(&bytes, "{d}", .{id}) } }, .vectors = &.{.{ .field_id = 2, .values = &values }} });
        if (id == 1) try writer.flushSegment();
    }
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const arena = memory.allocator();
    const range = search_mod.Query{ .root = .{ .range = .{ .field = 1, .min = 1, .max = 2 } } };
    for ([_]search_mod.Query{ range, .{ .root = .match_all }, .{ .root = .match_none }, .{ .root = .{ .exists = 1 } } }, [_]usize{ 2, 4, 0, 4 }) |raw, total| {
        var prepared = try reader.prepare(a, raw);
        defer prepared.deinit();
        const hits = try reader.searchPrepared(arena, &prepared, 10);
        try std.testing.expectEqual(total, hits.len);
        try std.testing.expectEqual(@as(u64, @intCast(total)), try reader.countPrepared(arena, &prepared));
        try std.testing.expectEqualSlices(search_mod.Hit, try reader.searchExhaustive(arena, raw, 10), hits);
        try std.testing.expectEqualSlices(search_mod.Hit, try reader.searchExhaustivePrepared(arena, &prepared, 10), hits);
        for (hits) |hit| {
            try std.testing.expectEqual(@as(f32, 1), hit.score);
            var explanation_tree = try reader.explainPrepared(a, &prepared, .{ .segment_ord = hit.segment_ord, .doc_id = hit.doc_id }, .{});
            defer explanation_tree.deinit();
            try std.testing.expect(explanation_tree.root.matched);
            try std.testing.expectEqual(hit.score, explanation_tree.root.value);
        }
        const page = try reader.searchPagePrepared(arena, &prepared, &.{}, 1, null);
        try std.testing.expectEqual(@min(total, 1), page.hits.len);
        if (page.next) |cursor| {
            const next = try reader.searchPagePrepared(arena, &prepared, &.{}, 1, cursor);
            try std.testing.expectEqualSlices(search_mod.Hit, hits[1..2], next.hits);
        }
    }
    var prepared = try reader.prepare(a, range);
    defer prepared.deinit();
    const vectors = try reader.knnSearchPrepared(arena, 2, &.{ 1, 0 }, 10, &prepared, .{ .mode = .exact });
    try std.testing.expectEqual(@as(usize, 2), vectors.hits.len);
    try std.testing.expectEqual(@as(f32, 2), vectors.hits[0].score);
    try std.testing.expectEqual(@as(f32, 1), vectors.hits[1].score);
    const musts = [_]search_mod.Node{ range.root, .{ .term = .{ .field = 0, .term = "alpha" } } };
    var mixed = try reader.prepare(a, .{ .root = .{ .boolean = .{ .musts = &musts } } });
    defer mixed.deinit();
    const scored = try reader.searchPrepared(arena, &mixed, 10);
    try std.testing.expectEqual(@as(usize, 2), scored.len);
    const idf = @log(@as(f32, 1) + 1.5 / 3.5);
    for (scored, [_]f32{ 2, 1 }) |hit, frequency| {
        const expected = 1 + idf * (frequency * 2.2) / (frequency + 1.2 * (0.25 + 0.75 * 2 / 1.5));
        try std.testing.expectApproxEqAbs(expected, hit.score, 0.000001);
    }
    const Provider = struct {
        fn score(_: []const u8, _: similarity_mod.Inputs) f32 {
            return 1;
        }
    };
    var reference = range;
    reference.similarity.provider = .{ .name = "constant-preparation-contract", .score = Provider.score };
    var scope = execution_mod.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize) };
    scope.enter();
    defer scope.leave();
    var full = try reader.prepare(a, reference);
    defer full.deinit();
    const work = scope.work.load(.monotonic);
    scope.work.store(0, .monotonic);
    var measured = try reader.prepare(a, range);
    defer measured.deinit();
    try std.testing.expectEqual(work, scope.work.load(.monotonic));
    scope.work.store(0, .monotonic);
    scope.max_work = work - 1;
    try std.testing.expectError(error.QueryTooComplex, reader.prepare(a, range));
}

test "ZS-361 end-to-end filtered_window oracle, sparse membership cursor, and corrupt .vextra multi_dense HNSW" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // 1. End-to-end `MUST [high-df (constant/match_all), boost(term, 0)]` across 128-doc blocks
    //    verifying BOTH search results and exact count match brute-force oracle 100%,
    //    plus sparse `membership.Scorer` `retain` + narrower `advance` + `probe` + `next` + exhaustion.
    {
        var fixture = try TestIndex.init();
        defer fixture.deinit();
        var schema = Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
        var writer = try lib_mod.IndexWriter.create(a, io, fixture.path(), &schema);
        defer writer.deinit();

        const total_docs: usize = 300;
        var expected_docs: std.ArrayList(u32) = .empty;
        defer expected_docs.deinit(a);
        for (0..total_docs) |d| {
            const has_b = (d < 128 and d % 3 != 0) or (d >= 131 and d < 265 and d % 2 == 0) or d == 290;
            const text: []const u8 = if (has_b) "hi lo" else "hi";
            try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = text }} });
            if (has_b) try expected_docs.append(a, @intCast(d));
        }
        try writer.commit();

        var reader = try writer.reader();
        defer reader.deinit();
        var arena_state = std.heap.ArenaAllocator.init(a);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const musts = [_]search_mod.Node{
            .{ .boost = .{ .query = &.{ .term = .{ .field = 0, .term = "hi" } }, .factor = 1.0 } },
            .{ .boost = .{ .query = &.{ .term = .{ .field = 0, .term = "lo" } }, .factor = 0.0 } },
        };
        const q = search_mod.Query{ .root = .{ .boolean = .{ .musts = &musts } } };
        const exact_count = try reader.count(arena, q);
        try std.testing.expectEqual(@as(u64, expected_docs.items.len), exact_count);
        const hits = try reader.searchExhaustive(arena, q, total_docs);
        try std.testing.expectEqual(expected_docs.items.len, hits.len);
        const found = try a.alloc(u32, hits.len);
        defer a.free(found);
        for (hits, found) |h, *dst| dst.* = h.doc_id;
        std.mem.sort(u32, found, {}, std.sort.asc(u32));
        try std.testing.expectEqualSlices(u32, expected_docs.items, found);

        // Sparse membership.Scorer: retain across [0, 64) followed by advance(20),
        // then probe hit followed by next() (must NOT duplicate doc 20) + exhaustion doc() == maxInt.
        const sparse_ids = [_]u32{ 5, 20, 40, 80 };
        var dom_opt: ?membership_mod.OwnedDomain = try membership_mod.OwnedDomain.create(a, &.{.{
            .docs = @intCast(total_docs),
            .values = .{ .ids = &sparse_ids },
        }});
        defer if (dom_opt) |*d| d.deinit();
        const prep_mem = try membership_mod.PreparedMembership.adopt(a, &reader, &dom_opt);
        defer prep_mem.release();
        const view = prep_mem.segment(0);
        try std.testing.expect(!view.dense);

        const membership_exec = @import("../../query/execute/membership.zig");
        var ms = membership_exec.Scorer{ .view = view, .segment = &reader.segments[0] };
        var mh = ms.handle();
        // retain(0, all-ones) advances ms.index past doc 40 while ms.current stays maxInt.
        const kept = try mh.retainFn.?(mh.ctx, 0, std.math.maxInt(u64));
        try std.testing.expectEqual((@as(u64, 1) << 5) | (@as(u64, 1) << 20) | (@as(u64, 1) << 40), kept);
        // Narrower advance(20) MUST rewind and land on 20 (previously overshot to 80!).
        try std.testing.expect(try mh.advance(20));
        try std.testing.expectEqual(@as(u32, 20), mh.doc());
        // probe(40) hits 40; subsequent next() MUST return 80 (not repeat 40!).
        try std.testing.expect(try mh.probeFn.?(mh.ctx, 40));
        try std.testing.expectEqual(@as(u32, 40), mh.doc());
        try std.testing.expect(try mh.next());
        try std.testing.expectEqual(@as(u32, 80), mh.doc());
        try std.testing.expect(!try mh.next());
        try std.testing.expectEqual(std.math.maxInt(u32), mh.doc());

        // Sparse next() after retain overshoot AND missed probe(35) MUST NOT skip live docs!
        var ms2 = membership_exec.Scorer{ .view = view, .segment = &reader.segments[0] };
        var mh2 = ms2.handle();
        try std.testing.expect(try mh2.next());
        try std.testing.expectEqual(@as(u32, 5), mh2.doc());
        _ = try mh2.retainFn.?(mh2.ctx, 0, std.math.maxInt(u64));
        try std.testing.expect(try mh2.next());
        try std.testing.expectEqual(@as(u32, 20), mh2.doc());
        try std.testing.expect(!try mh2.probeFn.?(mh2.ctx, 35));
        try std.testing.expect(try mh2.next());
        try std.testing.expectEqual(@as(u32, 40), mh2.doc());
    }

    // 2. Corrupt `.vextra` multi_dense HNSW field ID mismatch must return `error.CorruptFile` (no `.?` panic).
    {
        var fixture = try TestIndex.init();
        defer fixture.deinit();
        var schema = Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{
            .name = "mv",
            .type = .vector,
            .vector_kind = .multi_dense,
            .dimensions = 4,
            .metric = .dot,
            .vector_index = .{ .algorithm = .hnsw },
        });
        var writer = try lib_mod.IndexWriter.create(a, io, fixture.path(), &schema);
        defer writer.deinit();
        const mv_rows = [_]f32{ 1, 0, 0, 0, 0, 1, 0, 0 };
        try writer.addEncodedDocument(.{
            .fields = &.{},
            .multi_vectors = &.{.{ .field_id = 0, .values = &mv_rows, .rows = 2 }},
        });
        try writer.commit();

        const seg_id = blk: {
            var r_tmp = try writer.reader();
            defer r_tmp.deinit();
            break :blk try a.dupe(u8, &r_tmp.segments[0].meta.id);
        };
        defer a.free(seg_id);
        const vextra_path = try std.fmt.allocPrint(a, "{s}/segments/{s}.vextra", .{ fixture.path(), seg_id });
        defer a.free(vextra_path);
        const f = try std.Io.Dir.cwd().openFile(io, vextra_path, .{ .mode = .read_write });
        defer f.close(io);
        const flen = @as(usize, @intCast(try f.length(io)));
        const buf = try a.alloc(u8, flen);
        defer a.free(buf);
        _ = try f.readPositionalAll(io, buf, 0);

        // Locate inner HNSW magic `0x57414e4e` (little-endian), mutate its `fid` from 0 -> 1,
        // and recompute inner HNSW CRC32 + outer `.vextra` CRC32.
        const wann = [4]u8{ 0x4e, 0x4e, 0x41, 0x57 };
        const h_off = std.mem.indexOf(u8, buf, &wann) orelse return error.TestUnexpectedResult;
        // Inner HNSW graph ends at `buf.len - 4` (sole field, graph is last section before outer CRC).
        const graph_end = buf.len - 4;
        try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, buf[h_off + 14 ..][0..2], .little));
        std.mem.writeInt(u16, buf[h_off + 14 ..][0..2], 1, .little);
        const inner_crc = std.hash.crc.@"CRC-32/ISO-HDLC".hash(buf[h_off .. graph_end - 4]);
        std.mem.writeInt(u32, buf[graph_end - 4 ..][0..4], inner_crc, .little);
        const outer_crc = std.hash.crc.@"CRC-32/ISO-HDLC".hash(buf[0 .. buf.len - 4]);
        std.mem.writeInt(u32, buf[buf.len - 4 ..][0..4], outer_crc, .little);
        try f.writePositionalAll(io, buf, 0);

        try std.testing.expectError(error.CorruptFile, lib_mod.IndexReader.open(a, io, fixture.path()));
    }
}
