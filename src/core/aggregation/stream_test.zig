const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const zs = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const Tree = zs.aggregation_tree;
const a = std.testing.allocator;
const io = std.testing.io;
const all: zs.search.Query = .{ .root = .match_all };

test "scripted metric map reduce simultaneous state weighted oracle nested wildcard cursor and failures" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "x", .type = .i64, .multi_valued = true });
    _ = try schema.addField(.{ .name = "w", .type = .u64 });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for (0..2) |_| {
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "apple1" }, .{ .field_id = 1, .value = "2" }, .{ .field_id = 1, .value = "10" }, .{ .field_id = 2, .value = "2" } } });
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "apple2" }, .{ .field_id = 1, .value = "4" }, .{ .field_id = 2, .value = "3" } } });
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "apple1" }, .{ .field_id = 2, .value = "1" } } });
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "apple2" }, .{ .field_id = 1, .value = "7" } } });
        try writer.flushSegment();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const allocator = arena.allocator();
    const maps = [_]zs.script.Program{
        // sum + coalesce(x, 0) * coalesce(w, 0)
        .{ .code = &.{ .{ .input = 0 }, .{ .input = 2 }, .{ .constant = 0 }, .coalesce, .{ .input = 3 }, .{ .constant = 0 }, .coalesce, .mul, .add } },
        // weight + coalesce(w, 0)
        .{ .code = &.{ .{ .input = 1 }, .{ .input = 3 }, .{ .constant = 0 }, .coalesce, .add } },
    };
    const reductions = [_]zs.script.Program{
        .{ .code = &.{ .{ .input = 0 }, .{ .input = 2 }, .add } },
        .{ .code = &.{ .{ .input = 1 }, .{ .input = 3 }, .add } },
    };
    var metric = Tree.Request{ .name = "weighted", .kind = .{ .scripted_metric = .{
        .inputs = &.{ .{ .field = 1, .selector = .max }, .{ .field = 2 } },
        .initial = &.{ 0, 0 },
        .map = &maps,
        .reduce = &reductions,
        .finalize = .{ .code = &.{ .{ .input = 0 }, .{ .input = 1 }, .div } },
        .mergeable = true,
    } } };
    for ([_]Tree.Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |options| {
        var result = try reader.aggregateTree(a, all, &.{metric}, options);
        defer result.deinit();
        const output = result.aggregations[0];
        try std.testing.expectEqual(@as(u64, 8), output.matched_docs);
        try std.testing.expectEqual(@as(u64, 4), output.missing_docs);
        try std.testing.expectEqualSlices(?f128, &.{ 64, 12 }, output.scripted_metric.?.state);
        try std.testing.expectApproxEqAbs(@as(f128, 64.0 / 12.0), output.scripted_metric.?.value.?, 1e-14);
    }
    const sorted = Tree.Request{ .name = "rank", .field = 0, .kind = .{ .terms = .{ .metric_order = .{ .child = "weighted", .metric = .script_value } } }, .children = &.{metric} };
    var ranking = try reader.aggregateTree(a, all, &.{sorted}, .{ .segment_partials = true });
    defer ranking.deinit();
    try std.testing.expectEqualStrings("apple1", ranking.aggregations[0].buckets[0].key.term);
    var pipelines = [_]Tree.Pipeline.Request{.{ .name = "cum", .source = .{ .metric = .{ .child = "weighted", .metric = .script_value } }, .operation = .cumulative_sum }};
    var pages = [_]Tree.Request{.{ .name = "page", .kind = .{ .composite = .{ .sources = &.{.{ .field = 0 }}, .size = 1 } }, .children = &.{metric}, .pipelines = &pipelines }};
    const filters = [_]Tree.Filter{.{ .name = "wildcard", .query = try zs.query_parser.parse(allocator, &schema, "key:apple*") }};
    const root = Tree.Request{ .name = "parents", .kind = .{ .filters = &filters }, .children = &pages };
    var first = try reader.aggregateTree(a, all, &.{root}, .{ .streaming_composite = true });
    defer first.deinit();
    const one = first.aggregations[0].buckets[0].children[0];
    try std.testing.expectApproxEqAbs(@as(f128, 20.0 / 3.0), one.buckets[0].children[0].scripted_metric.?.value.?, 1e-14);
    pages[0].kind.composite.after_by_parent = &.{one.next.?};
    pipelines[0].continuation_by_parent = &.{one.pipelines[0].state};
    var second = try reader.aggregateTree(a, all, &.{root}, .{ .streaming_composite = true });
    defer second.deinit();
    const two = second.aggregations[0].buckets[0].children[0];
    try std.testing.expect(two.next == null);
    try std.testing.expectEqual(@as(f128, 4), two.buckets[0].children[0].scripted_metric.?.value.?);
    try std.testing.expectApproxEqAbs(@as(f128, 32.0 / 3.0), two.pipelines[0].values[0].?, 1e-14);
    var changed = metric;
    changed.kind.scripted_metric.finalize = .{ .code = &.{.{ .input = 0 }} };
    pages[0].children = &.{changed};
    try std.testing.expectError(error.StalePipelineState, reader.aggregateTree(a, all, &.{root}, .{ .streaming_composite = true }));
    pages[0].children = &.{metric};
    try allocation_test_mod.checkAllFailures(a, struct {
        fn aggregate(allocator_arg: std.mem.Allocator, r: *zs.IndexReader, request: *const Tree.Request) !void {
            var output = try r.aggregateTree(allocator_arg, all, &.{request.*}, .{});
            defer output.deinit();
            try std.testing.expectEqualSlices(?f128, &.{ 64, 12 }, output.aggregations[0].scripted_metric.?.state);
        }
    }.aggregate, .{ &reader, &metric });
    const script_metric_mod = @import("../script/metric.zig");
    var simple_budget = struct {
        pub fn charge(_: *@This(), _: usize) !void {}
    }{};
    const swap_plan = try script_metric_mod.prepare(allocator, &reader.schema, .{ .initial = &.{ 1, 2 }, .map = &.{ .{ .code = &.{.{ .input = 1 }} }, .{ .code = &.{.{ .input = 0 }} } }, .finalize = .{ .code = &.{.{ .input = 0 }} } }, false, &simple_budget);
    var swap = script_metric_mod.Collector.init(swap_plan);
    try std.testing.expect(!try swap.collect(a, &reader.segments[0], 0, &simple_budget));
    try std.testing.expectEqualSlices(?f128, &.{ 2, 1 }, swap.values[0..2]);
    metric.kind.scripted_metric.mergeable = false;
    try std.testing.expectError(error.NonMergeableScript, reader.aggregateTree(a, all, &.{metric}, .{ .parallel_workers = 2 }));
    try std.testing.expectError(error.NonMergeableScript, reader.aggregateTree(a, all, &.{metric}, .{ .segment_partials = true }));
    metric.kind.scripted_metric.finalize = .{ .code = &.{ .{ .input = 0 }, .{ .constant = 0 }, .div } };
    try std.testing.expectError(error.ScriptDivisionByZero, reader.aggregateTree(a, all, &.{metric}, .{}));
    metric.kind.scripted_metric.map = &.{.{ .code = &.{.add} }};
    try std.testing.expectError(error.InvalidScript, reader.aggregateTree(a, all, &.{metric}, .{}));
    metric.kind.scripted_metric.map = &maps;
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, all, &.{metric}, .{ .max_work = 100 }));
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, all, &.{metric}, .{ .max_bytes = 100 }));
}

test "scripted stats preserve reducer results and report missing arithmetic errors and budgets" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "n", .type = .i64, .multi_valued = true });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    for (0..3) |_| {
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "-2" }, .{ .field_id = 0, .value = "7" } } });
        try w.addEncodedDocument(.{ .fields = &.{} });
        try w.flushSegment();
    }
    try w.commit();
    var r = try zs.IndexReader.open(a, io, path);
    defer r.deinit();
    const code = [_]zs.script.Instruction{ .{ .input = 0 }, .{ .constant = 0 }, .coalesce, .{ .constant = 2 }, .mul, .{ .constant = 1 }, .add };
    var request = Tree.Request{ .name = "expr", .field = 0, .kind = .{ .stats = .{ .extended = true, .script = .{ .program = .{ .code = &code }, .inputs = &.{.{ .field = 0 }} } } } };
    for ([_]Tree.Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |options| {
        var result = try r.aggregateTree(a, all, &.{request}, options);
        defer result.deinit();
        const stats = result.aggregations[0].stats.?;
        try std.testing.expectEqual(@as(u64, 6), stats.count);
        try std.testing.expectEqual(@as(f64, -6), stats.sum.float);
        try std.testing.expectEqual(@as(f64, -1), stats.average.?);
        try std.testing.expectEqual(@as(f64, -3), zs.float_numeric.decode(stats.min_encoded.?));
        try std.testing.expectApproxEqAbs(@as(f64, 4), stats.variance_population.?, 0.000001);
    }
    request.kind.stats.script.?.program.code = &.{ .{ .input = 0 }, .{ .constant = 0 }, .div };
    try std.testing.expectError(error.ScriptDivisionByZero, r.aggregateTree(a, all, &.{request}, .{}));
    request.kind.stats.script.?.program.code = &.{.add};
    try std.testing.expectError(error.InvalidScript, r.aggregateTree(a, all, &.{request}, .{}));
    request.kind.stats.script.?.program.code = &.{.{ .input = 4 }};
    try std.testing.expectError(error.InvalidScript, r.aggregateTree(a, all, &.{request}, .{}));
    request.kind.stats.script.?.program.code = &code;
    try std.testing.expectError(error.QueryTooComplex, r.aggregateTree(a, all, &.{request}, .{ .max_work = 30 }));
}

test "streaming composite bounded key discovery exact replay and pipeline state across pages" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .u64 });
    _ = try schema.addField(.{ .name = "n", .type = .u64 });
    _ = try schema.addField(.{ .name = "rank", .type = .u64 });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    for (0..40) |reverse| {
        const key = 39 - reverse;
        var buffer: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{d}", .{key});
        for (0..2) |rank| try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = text }, .{ .field_id = 1, .value = text }, .{ .field_id = 2, .value = if (rank == 0) "0" else "1" } } });
    }
    try w.commit();
    var r = try zs.IndexReader.open(a, io, path);
    defer r.deinit();
    const selected: zs.search.Node = .{ .range = .{ .field = 2, .min = 1, .max = 1 } };
    const ranked: zs.search.Query = .{ .root = .{ .boolean = .{ .musts = &.{.match_all}, .shoulds = &.{.{ .boost = .{ .query = &selected, .factor = 2 } }} } } };
    const children = [_]Tree.Request{
        .{ .name = "sum", .field = 1, .kind = .{ .stats = .{} } },
        .{ .name = "scores", .kind = .{ .top_hits = .{ .fields = &.{2}, .size = 2 } } },
    };
    var pipelines = [_]Tree.Pipeline.Request{
        .{ .name = "cum", .source = .{ .metric = .{ .child = "sum", .metric = .sum } }, .operation = .cumulative_sum },
        .{ .name = "diff", .source = .{ .pipeline = "cum" }, .operation = .derivative },
        .{ .name = "moving", .source = .{ .metric = .{ .child = "sum", .metric = .sum } }, .operation = .moving_average, .window = 3 },
        .{ .name = "script", .source = .doc_count, .operation = .sum_bucket, .script = .{ .code = &.{ .{ .input = 0 }, .{ .constant = 3 }, .mul } } },
    };
    var request = Tree.Request{ .name = "page", .kind = .{ .composite = .{ .sources = &.{.{ .field = 0 }}, .size = 7 } }, .children = &children, .pipelines = &pipelines };
    var oracle_request = request;
    oracle_request.kind.composite.size = 40;
    var oracle = try r.aggregateTree(a, ranked, &.{oracle_request}, .{});
    defer oracle.deinit();
    try std.testing.expectEqual(@as(usize, 40), oracle.aggregations[0].buckets.len);
    // Full collection exceeds 12 buckets; a 7-key streaming page needs only 8 root buckets.
    try std.testing.expectError(error.QueryTooComplex, r.aggregateTree(a, ranked, &.{request}, .{ .max_buckets = 12 }));
    var retained = try r.aggregateTree(a, ranked, &.{request}, .{ .streaming_composite = true, .max_buckets = 12 });
    defer retained.deinit();
    var total: usize = 0;
    while (true) {
        const page = retained.aggregations[0];
        try std.testing.expect(!page.other_docs_exact);
        for (page.buckets, 0..) |bucket, i| {
            const expected = oracle.aggregations[0].buckets[total + i];
            try std.testing.expectEqualSlices(u8, expected.key.tuple, bucket.key.tuple);
            try std.testing.expectEqual(@as(u64, 2), bucket.doc_count);
            try std.testing.expectEqual(expected.children[0].stats.?.sum.unsigned, bucket.children[0].stats.?.sum.unsigned);
            const hits = bucket.children[1].top_hits.?;
            try std.testing.expectEqual(@as(usize, 2), hits.len);
            // match_all contributes 1; the rank=1 range contributes boost 2.
            // Replay must keep score 3 before score 1, reversing insertion order.
            for (hits, [_]u64{ 1, 0 }, [_]f32{ 3, 1 }) |hit, rank, score| {
                try std.testing.expectEqual(score, hit.score.?);
                try std.testing.expectEqual(rank, hit.fields[0].values[0].numeric);
            }
            for (0..3) |p| try std.testing.expectEqual(oracle.aggregations[0].pipelines[p].values[total + i], page.pipelines[p].values[i]);
        }
        total += page.buckets.len;
        try std.testing.expectEqual(@as(f128, @floatFromInt(total * 6)), page.pipelines[3].value.?);
        const cursor = page.next orelse break;
        request.kind.composite.after = cursor;
        for (&pipelines, page.pipelines) |*dst, src| dst.continuation = src.state;
        var wrong = pipelines[0].continuation.?;
        wrong.snapshot[0] ^= 1;
        pipelines[0].continuation = wrong;
        try std.testing.expectError(error.StalePipelineState, r.aggregateTree(a, ranked, &.{request}, .{ .streaming_composite = true }));
        pipelines[0].continuation = page.pipelines[0].state;
        const next = try r.aggregateTree(a, ranked, &.{request}, .{ .streaming_composite = true, .max_buckets = 12 });
        retained.deinit();
        retained = next;
    }
    try std.testing.expectEqual(@as(usize, 40), total);
    request.kind.composite.after = null;
    for (&pipelines) |*p| p.continuation = null;
    try std.testing.expectError(error.QueryTooComplex, r.aggregateTree(a, ranked, &.{request}, .{ .streaming_composite = true, .max_bytes = 100 }));
    try std.testing.expectError(error.InvalidQuery, r.aggregateTree(a, ranked, &.{request}, .{ .streaming_composite = true, .parallel_workers = 2 }));
}

test "composite pipeline continuation rejects swapped reducers and overflowing totals" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var definition = zs.schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "key", .type = .u64 });
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &definition);
    defer writer.deinit();
    for ([_][]const u8{ "0", "0", "1" }) |key| try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = key }} });
    var reader = try writer.reader();
    defer reader.deinit();
    var accepted_invalid = false;
    for ([_]bool{ false, true }) |streaming| {
        var pipelines = [_]Tree.Pipeline.Request{
            .{ .name = "sum", .source = .doc_count, .operation = .sum_bucket },
            .{ .name = "diff", .source = .doc_count, .operation = .derivative },
        };
        var request = Tree.Request{ .name = "page", .kind = .{ .composite = .{ .sources = &.{.{ .field = 0 }}, .size = 1 } }, .pipelines = &pipelines };
        const options = Tree.Options{ .streaming_composite = streaming };
        var first = try reader.aggregateTree(a, all, &.{request}, options);
        defer first.deinit();
        const page = first.aggregations[0];
        try std.testing.expectEqual(@as(f128, 2), page.pipelines[0].value.?);
        request.kind.composite.after = page.next.?;
        for (&pipelines, page.pipelines) |*dst, src| dst.continuation = src.state;
        var second = try reader.aggregateTree(a, all, &.{request}, options);
        defer second.deinit();
        try std.testing.expectEqual(@as(f128, 3), second.aggregations[0].pipelines[0].value.?);
        try std.testing.expectEqualSlices(?f128, &.{-1}, second.aggregations[0].pipelines[1].values);
        for (0..2) |invalid| {
            var state = page.pipelines[0].state;
            if (invalid == 0) {
                state = page.pipelines[1].state;
            } else {
                const last = second.aggregations[0];
                for (&pipelines, last.pipelines) |*dst, src| dst.continuation = src.state;
                state = last.pipelines[0].state;
                // Empty next page must validate state before emitting its total.
                request.kind.composite.after.?.key_hex = state.after;
                var empty = try reader.aggregateTree(a, all, &.{request}, options);
                defer empty.deinit();
                try std.testing.expectEqual(@as(usize, 0), empty.aggregations[0].buckets.len);
                try std.testing.expectEqual(@as(f128, 3), empty.aggregations[0].pipelines[0].value.?);
                state.sum = std.math.floatMax(f128);
                state.correction = std.math.floatMax(f128);
            }
            pipelines[0].continuation = state;
            if (reader.aggregateTree(a, all, &.{request}, options)) |owned| {
                var unexpected = owned;
                defer unexpected.deinit();
                accepted_invalid = true;
                std.debug.print("accepted invalid pipeline state: case={d}, streaming={}\n", .{ invalid, streaming });
            } else |err| {
                try std.testing.expectEqual(if (invalid == 0) error.StalePipelineState else error.InvalidPipelineState, err);
            }
        }
    }
    try std.testing.expect(!accepted_invalid);
}

test "nested streaming composite isolates parent cursors pipeline windows and discovery depth" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "parent", .type = .u64 });
    _ = try schema.addField(.{ .name = "key", .type = .u64 });
    _ = try schema.addField(.{ .name = "metric", .type = .u64 });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    for (0..2) |parent| for (0..3) |key| {
        var pbuf: [16]u8 = undefined;
        var kbuf: [16]u8 = undefined;
        var mbuf: [16]u8 = undefined;
        try w.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = try std.fmt.bufPrint(&pbuf, "{d}", .{parent}) },
            .{ .field_id = 1, .value = try std.fmt.bufPrint(&kbuf, "{d}", .{key}) },
            .{ .field_id = 2, .value = try std.fmt.bufPrint(&mbuf, "{d}", .{parent * 100 + key}) },
        } });
    };
    try w.commit();
    var r = try zs.IndexReader.open(a, io, path);
    defer r.deinit();
    const metrics = [_]Tree.Request{.{ .name = "stats", .field = 2, .kind = .{ .stats = .{} } }};
    var pipeline = [_]Tree.Pipeline.Request{
        .{ .name = "cum", .source = .{ .metric = .{ .child = "stats", .metric = .sum } }, .operation = .cumulative_sum },
        .{ .name = "docs", .source = .doc_count, .operation = .cumulative_sum },
    };
    var nested = [_]Tree.Request{.{ .name = "page", .kind = .{ .composite = .{ .sources = &.{.{ .field = 1 }}, .size = 2 } }, .children = &metrics, .pipelines = &pipeline }};
    const filters = [_]Tree.Filter{
        .{ .name = "left", .query = .{ .root = .{ .range = .{ .field = 0, .min = 0, .max = 0 } } } },
        .{ .name = "right", .query = .{ .root = .{ .range = .{ .field = 0, .min = 1, .max = 1 } } } },
    };
    const root = Tree.Request{ .name = "parents", .kind = .{ .filters = &filters }, .children = &nested };
    var first = try r.aggregateTree(a, all, &.{root}, .{ .streaming_composite = true });
    defer first.deinit();
    var cursors: [2]Tree.Tuples.Cursor = undefined;
    var saved: [2]Tree.Pipeline.State = undefined;
    var saved_docs: [2]Tree.Pipeline.State = undefined;
    try std.testing.expectEqual(@as(usize, 2), first.aggregations[0].buckets.len);
    for (first.aggregations[0].buckets, 0..) |parent, i| {
        const page = parent.children[0];
        try std.testing.expectEqual(@as(usize, 2), page.buckets.len);
        try std.testing.expectEqual(@as(f128, @floatFromInt(i * 200 + 1)), page.pipelines[0].values[1].?);
        cursors[i] = page.next.?;
        saved[i] = page.pipelines[0].state;
        saved_docs[i] = page.pipelines[1].state;
    }
    nested[0].kind.composite.after_by_parent = &cursors;
    pipeline[0].continuation_by_parent = &saved;
    pipeline[1].continuation_by_parent = &saved_docs;
    var second = try r.aggregateTree(a, all, &.{root}, .{ .streaming_composite = true });
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 2), second.aggregations[0].buckets.len);
    for (second.aggregations[0].buckets, 0..) |parent, i| {
        const page = parent.children[0];
        try std.testing.expectEqual(@as(usize, 1), page.buckets.len);
        try std.testing.expect(page.next == null);
        try std.testing.expectEqual(@as(f128, @floatFromInt(i * 300 + 3)), page.pipelines[0].values[0].?);
        try std.testing.expectEqualSlices(?f128, &.{3}, page.pipelines[1].values);
    }
    // Identical reducer kinds still bind to their own source/position in the plan.
    pipeline[0].continuation_by_parent = &saved_docs;
    try std.testing.expectError(error.StalePipelineState, r.aggregateTree(a, all, &.{root}, .{ .streaming_composite = true }));
    pipeline[0].continuation_by_parent = &saved;
    saved[0].scope[0] ^= 1;
    try std.testing.expectError(error.StalePipelineState, r.aggregateTree(a, all, &.{root}, .{ .streaming_composite = true }));
    nested[0].kind.composite.after_by_parent = &.{};
    for (&pipeline) |*p| p.continuation_by_parent = &.{};
    // Composite below another composite requires two key-discovery passes.
    var layered = Tree.Request{ .name = "parent_page", .kind = .{ .composite = .{ .sources = &.{.{ .field = 0 }}, .size = 2 } }, .children = &nested };
    var streamed = try r.aggregateTree(a, all, &.{layered}, .{ .streaming_composite = true });
    defer streamed.deinit();
    var full = try r.aggregateTree(a, all, &.{layered}, .{});
    defer full.deinit();
    try std.testing.expectEqual(@as(usize, 2), full.aggregations[0].buckets.len);
    for (streamed.aggregations[0].buckets, full.aggregations[0].buckets) |actual, expected| {
        try std.testing.expectEqualSlices(u8, actual.key.tuple, expected.key.tuple);
        try std.testing.expectEqualSlices(?f128, actual.children[0].pipelines[0].values, expected.children[0].pipelines[0].values);
    }
    layered.kind.composite.size = 1;
    try std.testing.expectError(error.QueryTooComplex, r.aggregateTree(a, all, &.{layered}, .{ .streaming_composite = true, .max_work = 100 }));
}

test "ZS-395 histogram single-charges parent execution scope and continuation validation charges work" {
    const execution_mod = @import("../runtime/execution.zig");
    var fx = try TestIndex.init();
    defer fx.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "v", .type = .i64 });
    var writer = try zs.IndexWriter.create(a, io, fx.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "0" }} });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "1000" }} });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, fx.path());
    defer reader.deinit();

    // 1. Histogram enumeration (1001 buckets, min_doc_count=0) must NOT double-charge active
    //    parent execution.Scope: parent_work must track local options.max_work within tiny
    //    query-setup overhead (<< 1001), never inflated by +1001 over local work.
    const hist_req = Tree.Request{ .name = "h", .field = 0, .kind = .{ .histogram = .{ .interval = .{ .integer = .{ .width = 1 } }, .min_doc_count = 0 } } };
    var baseline_scope = execution_mod.Scope{ .cancelled = null, .max_work = 100_000, .local_only = true };
    baseline_scope.enter();
    defer baseline_scope.leave();
    var res = try reader.aggregateTree(a, all, &.{hist_req}, .{ .max_work = 100_000 });
    defer res.deinit();
    try std.testing.expectEqual(@as(usize, 1001), res.aggregations[0].buckets.len);
    const parent_work = baseline_scope.work.load(.monotonic);
    // If enumeration double-charged parent_scope by +1001, parent_work - 200 would still
    // exceed local work and falsely succeed; single-charging forces QueryTooComplex.
    baseline_scope.work.store(0, .monotonic);
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, all, &.{hist_req}, .{ .max_work = parent_work - 200 }));

    // Same single-charge invariant for partial reduce path.
    var pq = try reader.prepare(a, all);
    defer pq.deinit();
    var part = try reader.aggregateTreePartialPrepared(a, &pq, &.{hist_req}, .{ .base = .{ .max_work = 100_000 } });
    defer part.deinit();
    baseline_scope.work.store(0, .monotonic);
    var reduced = try Tree.Partial.reduceAndFinalize(a, &reader.schema, &.{hist_req}, &.{part.nodes}, .{ .max_work = 100_000 });
    defer reduced.deinit();
    try std.testing.expectEqual(@as(usize, 1001), reduced.aggregations[0].buckets.len);
    const reduce_parent_work = baseline_scope.work.load(.monotonic);
    baseline_scope.work.store(0, .monotonic);
    try std.testing.expectError(error.QueryTooComplex, Tree.Partial.reduceAndFinalize(a, &reader.schema, &.{hist_req}, &.{part.nodes}, .{ .max_work = reduce_parent_work - 200 }));

    // 2. validatePipelineContinuations must charge work on continuation_by_parent scans and respect limits.
    const BudgetProbe = struct {
        charges: usize = 0,
        limit: usize = 1000,
        pub fn charge(self: *@This(), n: usize) !void {
            if (n > self.limit -| self.charges) return error.QueryTooComplex;
            self.charges += n;
        }
        pub fn planChildren(_: *@This(), _: *std.crypto.hash.sha2.Sha256, _: []const Tree.Request) anyerror!void {}
    };
    var cursors: [10]@import("tuple.zig").Cursor = undefined;
    var states: [10]@import("pipeline.zig").State = undefined;
    for (0..10) |i| {
        var sc: [32]u8 = @splat(0);
        sc[0] = @intCast(i + 1);
        cursors[i] = .{ .snapshot = reader.snapshot_hash, .scope = sc, .parent = sc, .key_hex = "00" };
        states[i] = .{ .snapshot = reader.snapshot_hash, .scope = sc, .after = "00", .plan = @splat(0) };
    }
    const p_reqs = [_]@import("pipeline.zig").Request{.{
        .name = "p",
        .operation = .cumulative_sum,
        .source = .doc_count,
        .continuation_by_parent = &states,
    }};
    const c_req = Tree.Request{
        .name = "c",
        .kind = .{ .composite = .{ .sources = &.{.{ .field = 0 }}, .size = 1, .after_by_parent = &cursors } },
        .pipelines = &p_reqs,
    };
    var probe = BudgetProbe{ .limit = 10_000 };
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    // Plan hash won't match zeroed state.plan -> StalePipelineState, after charging continuation scan.
    try std.testing.expectError(error.StalePipelineState, Tree.Partial.validatePipelineContinuations(scratch.allocator(), &c_req, 2, reader.snapshot_hash, true, &probe));
    try std.testing.expect(probe.charges > 0);
    // Tight limit below plan+scan cost must reject with QueryTooComplex.
    var tight = BudgetProbe{ .limit = probe.charges - 1 };
    try std.testing.expectError(error.QueryTooComplex, Tree.Partial.validatePipelineContinuations(scratch.allocator(), &c_req, 2, reader.snapshot_hash, true, &tight));
}
