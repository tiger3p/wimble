//! Typed JSON leaf projection for existing scalar/tuple collectors. Input bytes are
//! borrowed from immutable columns; iterator/path storage belongs to request scratch.
const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const json = @import("fields.zig");
const path_mod = @import("path.zig");
const codec = @import("codec.zig");
const schema_mod = @import("../model/schema.zig");
const value_binding_mod = @import("../query/prepare/value_binding.zig");
const view_mod = @import("../values/view.zig");
const segment_reader_mod = @import("../index/read/segment_reader.zig");
const strings_mod = @import("../values/strings.zig");
const execution_mod = @import("../runtime/execution.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const Schema = schema_mod.Schema;
pub const Binding = value_binding_mod.JsonBinding;
/// Active validated ZJS3 object slice used by scoped nested aggregations.
pub const Scope = struct {
    field: u16,
    row_index: u32 = 0,
    bytes: []const u8,
    start: u32,
    end: u32,
};
/// Immutable request-owned projection. It owns the encoded canonical path and
/// retains only decoding limits from the schema snapshot, not schema path data.
const PlanData = struct {
    kind: schema_mod.FieldType,
    value_type: Binding.Type,
    options: json.Options,
    path: []const u8,
};

pub const Plan = struct {
    data: PlanData,

    pub fn prepare(a: std.mem.Allocator, schema: *const Schema, fid: u16, binding: Binding, budget: anytype) !Plan {
        const definition = try value_binding_mod.jsonTypeField(schema, fid, binding.type);
        const canonical = try path_mod.Canonical.init(binding.path, definition.json_options.expand_dots);
        for (binding.path) |part| try budget.charge(1 + part.len);
        var options = definition.json_options;
        const path = try canonical.encode(a);
        // Row decoding uses limits and expansion only. Indexed path ownership
        // remains with the schema and must not leak into a retained request plan.
        options.indexed_paths = &.{};
        return .{ .data = .{ .kind = definition.type, .value_type = binding.type, .options = options, .path = path } };
    }

    pub fn kind(self: *const Plan) schema_mod.FieldType {
        return self.data.kind;
    }

    pub fn deinit(self: Plan, a: std.mem.Allocator) void {
        a.free(self.data.path);
    }

    pub fn iterator(self: *const Plan, a: std.mem.Allocator, segment: *segment_reader_mod.SegmentReader, doc: u32, fid: u16, budget: anytype) !Iterator {
        // Reused plans must retain a live cancellation point for missing rows.
        try budget.charge(0);
        const B = @TypeOf(budget);
        if (comptime @typeInfo(B) == .pointer and @hasField(@typeInfo(B).pointer.child, "active_json_scope")) {
            if (budget.active_json_scope) |scope| {
                if (scope.field == fid) {
                    if (scope.start > scope.end or scope.end > scope.bytes.len) return error.CorruptFile;
                    try budget.charge(1 + (scope.end - scope.start));
                    return .{
                        .allocator = a,
                        .plan = self.data,
                        .row = .empty,
                        .scoped = codec.SliceLeafIterator.init(scope.bytes[scope.start..scope.end]),
                    };
                }
            }
        }
        return .{ .allocator = a, .plan = self.data, .row = try segment.jsonRow(fid, doc, self.data.options) };
    }
};

/// One row cursor. It copies the small immutable projection descriptor, borrows
/// its encoded path from request scratch, and borrows snapshot-owned row bytes.
pub const Iterator = struct {
    allocator: std.mem.Allocator,
    plan: PlanData,
    row: view_mod.JsonRow,
    index: usize = 0,
    current: ?codec.RowIterator = null,
    scoped: ?codec.SliceLeafIterator = null,
    pub fn valueType(self: *const Iterator) Binding.Type {
        return self.plan.value_type;
    }
    pub fn next(it: *@This(), budget: anytype) !?json.Value {
        if (it.scoped != null) {
            while (true) {
                try budget.charge(1);
                if (try it.scoped.?.next()) |entry| {
                    if (std.mem.eql(u8, entry.path, it.plan.path)) return entry.value;
                } else return null;
            }
        }
        while (true) {
            if (it.current == null) {
                if (it.index == it.row.len()) return null;
                it.current = try it.row.jsonIterator(it.allocator, it.index);
                try budget.charge(1 + it.current.?.events.byteLen());
                it.index += 1;
            }
            try budget.charge(1);
            if (try it.current.?.next()) |entry| {
                if (std.mem.eql(u8, entry.path, it.plan.path)) return entry.value;
            } else it.current = null;
        }
    }
};

pub const ExecutionBudget = struct {
    pub fn charge(_: @This(), count: usize) !void {
        try execution_mod.charge(count);
    }
};

test "JSON sources nested metrics tuples reducers streaming type projection and failures" {
    const zs = lib_mod;
    const tree = zs.aggregation_tree;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var definition = Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "meta", .type = .json });
    var w = try zs.IndexWriter.create(a, io, path, &definition);
    defer w.deinit();
    for ([_][]const u8{
        "{\"n\":[3,1,3,2],\"tag\":[\"b\",\"a\",\"a\"],\"neg\":[-2,-1],\"float\":[1.5,2.5],\"bool\":[true,false],\"big\":9007199254740993}",
        "{\"n\":[2],\"tag\":[\"a\"],\"neg\":[-3],\"bool\":true}",
        "{\"n\":[\"2\",true],\"float\":4}",
        "{}",
    }, 0..) |value, i| {
        try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = value }} });
        if (i < 2) try w.flushSegment();
    }
    try w.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    const n = Binding{ .path = &.{"n"}, .type = .u64 };
    const tag = Binding{ .path = &.{"tag"}, .type = .string };
    // Numeric middle selectors retain duplicates; text middle selectors deduplicate.
    var selector_arena = std.heap.ArenaAllocator.init(a);
    defer selector_arena.deinit();
    const source_plan_mod = @import("../values/source_plan.zig");
    for ([_]strings_mod.Field.Selector{ .middle_min, .middle_max }, [_]u64{ 2, 3 }, [_][]const u8{ "a", "b" }) |selector, number, text| {
        const Budget = struct {
            work: usize = 0,
            pub fn charge(self: *@This(), count: usize) !void {
                self.work += count;
            }
        };
        var common: Budget = .{};
        const num_plan = try source_plan_mod.prepare(selector_arena.allocator(), &reader.schema, 0, n, null, &common);
        try std.testing.expectEqual(number, (try num_plan.selectNumeric(selector_arena.allocator(), &reader.segments[0], 0, selector, &common)).?);
        const tag_plan = try source_plan_mod.prepare(selector_arena.allocator(), &reader.schema, 0, tag, null, &common);
        const projected = try tag_plan.sortValue(selector_arena.allocator(), &reader.segments[0], 0, .{ .kind = .string, .json = tag, .selector = selector }, &common);
        try std.testing.expect(projected.present);
        try std.testing.expectEqualStrings(text, projected.text);
    }
    const children = [_]tree.Request{.{ .name = "sum", .field = 0, .json = n, .kind = .{ .stats = .{ .extended = true } } }};
    const script_stats = tree.Request{ .name = "selected", .kind = .{ .stats = .{ .script = .{
        .inputs = &.{.{ .field = 0, .json = n, .selector = .middle_min }},
        .program = .{ .code = &.{.{ .input = 0 }} },
    } } } };
    const scripted_metric = tree.Request{ .name = "mapped", .kind = .{ .scripted_metric = .{
        .inputs = &.{.{ .field = 0, .json = n, .selector = .max }},
        .initial = &.{0},
        .map = &.{.{ .code = &.{ .{ .input = 0 }, .{ .input = 1 }, .{ .constant = 0 }, .coalesce, .add } }},
        .reduce = &.{.{ .code = &.{ .{ .input = 0 }, .{ .input = 1 }, .add } }},
        .finalize = .{ .code = &.{.{ .input = 0 }} },
        .mergeable = true,
    } } };
    const sources = [_]tree.Tuples.Source{ .{ .field = 0, .json = tag }, .{ .field = 0, .json = n } };
    const all: zs.search.Query = .{ .root = .match_all };
    var requests = [_]tree.Request{
        .{ .name = "stats", .field = 0, .json = n, .kind = .{ .stats = .{ .extended = true } } },
        .{ .name = "distinct", .field = 0, .json = n, .kind = .{ .cardinality = .{ .missing_bucket = true } } },
        .{ .name = "tags", .field = 0, .json = tag, .kind = .{ .terms = .{ .order = .key_asc } }, .children = &children },
        .{ .name = "pairs", .kind = .{ .composite = .{ .sources = &sources, .size = 10 } }, .children = &children },
        .{ .name = "median", .field = 0, .json = n, .kind = .{ .percentiles = .{ .percents = &.{50} } } },
        .{ .name = "hist", .field = 0, .json = n, .kind = .{ .histogram = .{ .interval = .{ .integer = .{ .width = 2 } } } }, .children = &children },
        .{ .name = "ranges", .field = 0, .json = n, .kind = .{ .ranges = &.{ .{ .from = 0, .to = 2 }, .{ .from = 2, .to = 4 } } } },
        .{ .name = "negative", .field = 0, .json = .{ .path = &.{"neg"}, .type = .i64 }, .kind = .{ .stats = .{} } },
        .{ .name = "float", .field = 0, .json = .{ .path = &.{"float"}, .type = .f64 }, .kind = .{ .stats = .{} } },
        .{ .name = "bool", .field = 0, .json = .{ .path = &.{"bool"}, .type = .boolean }, .kind = .{ .stats = .{} } },
        .{ .name = "big", .field = 0, .json = .{ .path = &.{"big"}, .type = .u64 }, .kind = .{ .stats = .{} } },
        script_stats,
        scripted_metric,
        .{ .name = "pipeline", .field = 0, .json = tag, .kind = .{ .terms = .{ .order = .key_asc } }, .children = &children, .pipelines = &.{.{ .name = "minimums", .source = .{ .metric = .{ .child = "sum", .metric = .min } }, .operation = .sum_bucket }} },
    };
    for ([_]tree.Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 }, .{ .streaming_composite = true } }) |options| {
        var result = try reader.aggregateTree(a, all, &requests, options);
        defer result.deinit();
        const outputs = result.aggregations;
        try std.testing.expectEqual(@as(u64, 5), outputs[0].stats.?.count);
        try std.testing.expectEqual(@as(u128, 11), outputs[0].stats.?.sum.unsigned);
        try std.testing.expectEqual(@as(u64, 2), outputs[0].missing_docs);
        try std.testing.expectEqual(@as(u64, 4), outputs[1].cardinality.?);
        try std.testing.expectEqual(@as(usize, 2), outputs[2].buckets.len);
        try std.testing.expectEqualStrings("a", outputs[2].buckets[0].key.term);
        try std.testing.expectEqual(@as(u64, 2), outputs[2].buckets[0].doc_count);
        try std.testing.expectEqual(@as(u64, 3), outputs[2].buckets[0].value_count);
        try std.testing.expectEqual(@as(u128, 11), outputs[2].buckets[0].children[0].stats.?.sum.unsigned);
        try std.testing.expectEqual(@as(usize, 6), outputs[3].buckets.len);
        try std.testing.expectEqual(@as(u64, 2), outputs[3].buckets[1].doc_count);
        try std.testing.expectEqual(@as(f128, 2), outputs[4].percentiles.?[0].value.?);
        try std.testing.expectEqual(@as(u64, 2), outputs[5].buckets[1].doc_count);
        try std.testing.expectEqual(@as(u64, 4), outputs[5].buckets[1].value_count);
        try std.testing.expectEqual(@as(u64, 2), outputs[6].buckets[1].doc_count);
        try std.testing.expectEqual(@as(i128, -6), outputs[7].stats.?.sum.signed);
        try std.testing.expectEqual(@as(f64, 8), outputs[8].stats.?.sum.float);
        try std.testing.expectEqual(@as(u128, 2), outputs[9].stats.?.sum.unsigned);
        try std.testing.expectEqual(@as(u128, 9007199254740993), outputs[10].stats.?.sum.unsigned);
        try std.testing.expectEqual(@as(u64, 2), outputs[11].stats.?.count);
        try std.testing.expectEqual(@as(f64, 4), outputs[11].stats.?.sum.float);
        try std.testing.expectEqual(@as(f128, 5), outputs[12].scripted_metric.?.value.?);
        try std.testing.expectEqual(@as(u64, 2), outputs[12].missing_docs);
        try std.testing.expectEqual(@as(f128, 2), outputs[13].pipelines[0].value.?);
    }
    for ([_]strings_mod.Field.Selector{ .min, .max, .middle_min, .middle_max }, [_]f64{ 3, 5, 4, 5 }) |selector, expected| {
        var input = script_stats.kind.stats.script.?.inputs[0];
        input.selector = selector;
        var selected = script_stats;
        selected.kind.stats.script.?.inputs = &.{input};
        var result = try reader.aggregateTree(a, all, &.{selected}, .{});
        defer result.deinit();
        try std.testing.expectEqual(expected, result.aggregations[0].stats.?.sum.float);
    }
    var imprecise = requests[10];
    imprecise.json.?.type = .f64;
    for ([_]tree.Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |options| try std.testing.expectError(error.JsonNumericPrecisionLoss, reader.aggregateTree(a, all, &.{imprecise}, options));
    var bad_input = scripted_metric.kind.scripted_metric.inputs[0];
    bad_input.json = .{ .path = &.{"big"}, .type = .f64 };
    var bad_script = scripted_metric;
    bad_script.kind.scripted_metric.inputs = &.{bad_input};
    try std.testing.expectError(error.JsonNumericPrecisionLoss, reader.aggregateTree(a, all, &.{bad_script}, .{ .parallel_workers = 2 }));
    bad_input.json = tag;
    bad_script.kind.scripted_metric.inputs = &.{bad_input};
    try std.testing.expectError(error.NotNumericField, reader.aggregateTree(a, all, &.{bad_script}, .{}));
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, all, &requests, .{ .max_bytes = 1 }));
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, all, &requests, .{ .max_work = 1 }));
    const wrong = tree.Request{ .name = "bad", .json = n, .kind = .{ .filters = &.{} } };
    try std.testing.expectError(error.InvalidQuery, reader.aggregateTree(a, all, &.{wrong}, .{}));
    requests[3].kind.composite.size = 2;
    var first = try reader.aggregateTree(a, all, requests[3..4], .{ .streaming_composite = true });
    defer first.deinit();
    requests[3].kind.composite.after = first.aggregations[0].next;
    var next = try reader.aggregateTree(a, all, requests[3..4], .{ .streaming_composite = true });
    defer next.deinit();
    try std.testing.expect(std.mem.lessThan(u8, first.aggregations[0].buckets[1].key.tuple, next.aggregations[0].buckets[0].key.tuple));
    var changed_sources = sources;
    changed_sources[1].json.?.path = &.{"big"};
    requests[3].kind.composite.sources = &changed_sources;
    try std.testing.expectError(error.StaleCursor, reader.aggregateTree(a, all, requests[3..4], .{}));
    var parents = tree.Request{ .name = "parent", .field = 0, .json = tag, .kind = .{ .terms = .{ .order = .key_asc } }, .children = requests[3..4] };
    requests[3].kind.composite.sources = &sources;
    requests[3].kind.composite.after = null;
    var page = try reader.aggregateTree(a, all, &.{parents}, .{ .streaming_composite = true });
    defer page.deinit();
    requests[3].kind.composite.after_by_parent = &.{page.aggregations[0].buckets[0].children[0].next.?};
    // Same bucket text from a different parent binding must not inherit a cursor.
    parents.json.?.path = &.{"different_tag"};
    try std.testing.expectError(error.StaleCursor, reader.aggregateTree(a, all, &.{parents}, .{ .streaming_composite = true }));
    const AllocationCheck = struct {
        fn run(allocator: std.mem.Allocator, r: *zs.IndexReader, q: zs.search.Query, req: []const tree.Request) !void {
            var result = try r.aggregateTree(allocator, q, req, .{});
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, AllocationCheck.run, .{ &reader, all, requests[0..3] });
    try allocation_test_mod.checkAllFailures(a, AllocationCheck.run, .{ &reader, all, requests[11..13] });
    const target: zs.search.Query = .{ .root = .{ .json_path = .{ .field = 0, .path = &.{"n"}, .predicate = .{ .equal = .{ .i64 = 3 } } } } };
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(target));
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "{\"n\":[7,7],\"tag\":\"a\"}" }} });
    var nrt = try w.reader();
    defer nrt.deinit();
    var updated = try nrt.aggregateTree(a, all, requests[0..1], .{});
    defer updated.deinit();
    try std.testing.expectEqual(@as(u128, 16), updated.aggregations[0].stats.?.sum.unsigned);
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(.{ .root = .{ .json_path = .{ .field = 0, .path = &.{"n"}, .predicate = .{ .equal = .{ .i64 = 2 } } } } }));
    try w.optimize();
    try w.commit();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    var after = try merged.aggregateTree(a, all, requests[0..1], .{ .segment_partials = true });
    defer after.deinit();
    try std.testing.expectEqual(@as(u128, 14), after.aggregations[0].stats.?.sum.unsigned);
    var before = try reader.aggregateTree(a, all, requests[0..1], .{});
    defer before.deinit();
    try std.testing.expectEqual(@as(u128, 11), before.aggregations[0].stats.?.sum.unsigned);
    requests[3].kind.composite.after_by_parent = &.{};
    requests[3].kind.composite.after = first.aggregations[0].next;
    try std.testing.expectError(error.StaleCursor, merged.aggregateTree(a, all, requests[3..4], .{}));
    // Repeated per-document JSON parsing/median scratch must actually be freed;
    // retaining a fresh arena allocation per row would exhaust this cap.
    for (0..128) |_| try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "{\"n\":[3,1,3,2]}" }} });
    try w.commit();
    var many = try zs.IndexReader.open(a, io, path);
    defer many.deinit();
    for ([_]tree.Options{ .{ .max_bytes = 512 * 1024 }, .{ .max_bytes = 512 * 1024, .segment_partials = true }, .{ .max_bytes = 512 * 1024, .parallel_workers = 2 }, .{ .max_bytes = 512 * 1024, .streaming_composite = true } }) |options| {
        var bounded = try many.aggregateTree(a, all, &.{script_stats}, options);
        defer bounded.deinit();
        try std.testing.expectEqual(@as(f64, 263), bounded.aggregations[0].stats.?.sum.float);
    }
}
