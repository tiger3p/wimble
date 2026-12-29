//! Post-reduction bucket pipelines. Series align with the emitted bucket order.
const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const Tree = @import("model.zig");
const schema_mod = @import("../model/schema.zig");
const script_mod = @import("../script/bindings.zig");
const script_program = @import("../script/program.zig");
const source_mod = @import("../values/source.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const Schema = schema_mod.Schema;
pub const Operation = Tree.Pipeline.Operation;
pub const Metric = Tree.Pipeline.Metric;
pub const Step = Tree.Pipeline.Step;
pub const Source = Tree.Pipeline.Source;
pub const Request = Tree.Pipeline.Request;
pub const State = Tree.Pipeline.State;
pub const Output = Tree.Pipeline.Output;

const Definition = struct {
    name: []const u8,
    source: Source,
    operation: Operation,
    gap: @FieldType(Request, "gap"),
    window: usize,
    script: ?*const script_program.Prepared,
};
/// Only facts consumed by path lookup and scalar decoding, shared once per
/// pipeline group. No query, script body, buckets or unrelated options are kept.
const Child = struct {
    name: []const u8,
    numeric_kind: ?schema_mod.FieldType,
    children: []const Child,
};
const Data = struct { requests: []const Definition, children: []const Child, resumes: []const Resume };
const Resume = struct { direct: ?State, by_parent: []const State };
/// Continuation descriptors are separate from static definitions in this owner.
/// Their arrays/window bytes borrow the synchronous request; reducers validate
/// and copy selected state at run. No independent owner pairing is representable.
pub const Prepared = opaque {
    fn data(self: *const Prepared) *const Data {
        return @ptrCast(@alignCast(self));
    }
    pub fn run(self: *const Prepared, a: std.mem.Allocator, buckets: []const Tree.Bucket, parent_scope: ?[32]u8, budget: anytype) ![]const Output {
        return execute(a, null, self.data().requests, self.data().children, buckets, .{ .resumes = self.data().resumes, .parent_scope = parent_scope }, budget);
    }
};
const Build = struct { allocator: std.mem.Allocator, definitions: []Definition };

/// a is the request work arena, including failed preparation. Child type facts
/// come from the coordinator's already-validated ValuePlan through budget.
pub fn prepare(a: std.mem.Allocator, requests: []const Request, children: []const Tree.Request, ordered: bool, budget: anytype) !*const Prepared {
    if (requests.len > 1024) return error.QueryTooComplex;
    const definitions = try a.alloc(Definition, requests.len);
    try validateDefinitions(requests, children, ordered, budget, .{ .allocator = a, .definitions = definitions });
    var prefix: [16][]const u8 = undefined;
    const child_views = try cloneChildren(a, children, definitions, &prefix, 0, budget);
    const entries = try a.alloc(Resume, requests.len);
    for (entries, requests) |*entry, request| entry.* = .{ .direct = request.continuation, .by_parent = request.continuation_by_parent };
    const result = try a.create(Data);
    result.* = .{ .requests = definitions, .children = child_views, .resumes = entries };
    return @ptrCast(result);
}
fn scopeNeeded(requests: []const Definition, prefix: []const []const u8) bool {
    for (requests) |request| if (request.source == .metric) {
        const path = request.source.metric.path;
        if (path.len < prefix.len) continue;
        var matches = true;
        for (path[0..prefix.len], prefix) |step, name| if (!std.mem.eql(u8, step.aggregation, name)) {
            matches = false;
            break;
        };
        if (matches) return true;
    };
    return false;
}
fn cloneChildren(a: std.mem.Allocator, children: []const Tree.Request, requests: []const Definition, prefix: *[16][]const u8, depth: usize, budget: anytype) anyerror![]const Child {
    if (!scopeNeeded(requests, prefix[0..depth])) return &.{};
    const output = try a.alloc(Child, children.len);
    for (output, children) |*out, *child| {
        if (depth < prefix.len) prefix[depth] = child.name;
        out.* = .{
            .name = try a.dupe(u8, child.name),
            .numeric_kind = if (child.kind == .stats) try budget.pipelineValueKind(child) else null,
            .children = if (depth < prefix.len) try cloneChildren(a, child.children, requests, prefix, depth + 1, budget) else &.{},
        };
    }
    return output;
}
fn cloneSource(a: std.mem.Allocator, source: Source) !Source {
    return switch (source) {
        .doc_count, .value_count => source,
        .pipeline => |name| .{ .pipeline = try a.dupe(u8, name) },
        .metric => |metric| blk: {
            const path = try a.alloc(Step, metric.path.len);
            for (path, metric.path) |*out, step| out.* = .{ .aggregation = try a.dupe(u8, step.aggregation), .bucket = switch (step.bucket) {
                .index => step.bucket,
                .key => |key| .{ .key = try a.dupe(u8, key) },
            } };
            break :blk .{ .metric = .{ .child = try a.dupe(u8, metric.child), .metric = metric.metric, .path = path } };
        },
    };
}
pub fn plan(a: std.mem.Allocator, requests: []const Request, children: []const Tree.Request, budget: anytype) anyerror![32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (requests) |r| {
        const bytes = try std.json.Stringify.valueAlloc(a, .{ r.name, r.source, r.operation, r.gap, r.window, r.script }, .{});
        defer a.free(bytes);
        try budget.charge(bytes.len + 1);
        hash.update(bytes);
        hash.update(&.{0});
    }
    try budget.planChildren(&hash, children);
    return hash.finalResult();
}
/// The shared plan binds definitions/order; the ordinal binds one reducer's state.
/// No state from a sibling pipeline may resume this reducer, even on the same page.
pub fn statePlan(plan_hash: [32]u8, ordinal: usize) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("pipeline-state-v1");
    hash.update(&plan_hash);
    var index: [8]u8 = undefined;
    std.mem.writeInt(u64, &index, @intCast(ordinal), .little);
    hash.update(&index);
    return hash.finalResult();
}
fn series(operation: Operation) bool {
    return operation == .cumulative_sum or operation == .derivative or operation == .moving_average;
}
fn childIndex(children: anytype, name: []const u8, budget: anytype) !usize {
    for (children, 0..) |child, i| {
        try budget.charge(1 + @min(child.name.len, name.len));
        if (std.mem.eql(u8, child.name, name)) return i;
    }
    return error.UnknownAggregationMetric;
}
fn priorIndex(requests: anytype, name: []const u8, budget: anytype) !usize {
    for (requests, 0..) |request, i| {
        try budget.charge(1 + @min(request.name.len, name.len));
        if (std.mem.eql(u8, request.name, name)) {
            if (!series(request.operation)) return error.InvalidPipelinePath;
            return i;
        }
    }
    return error.InvalidPipelinePath;
}
pub fn validate(requests: []const Request, children: []const Tree.Request, ordered: bool, budget: anytype) !void {
    return validateDefinitions(requests, children, ordered, budget, null);
}
fn validateDefinitions(requests: []const Request, children: []const Tree.Request, ordered: bool, budget: anytype, build: ?Build) !void {
    if (requests.len > 1024) return error.QueryTooComplex;
    for (requests, 0..) |request, i| {
        try budget.charge(1 + request.name.len);
        var program: ?*const script_program.Prepared = null;
        if (request.script) |raw| {
            if (build) |owned| program = try script_program.prepare(owned.allocator, raw, 1, budget) else try script_mod.validate(raw, 1, budget);
        }
        if (request.name.len == 0 or (series(request.operation) and !ordered)) return error.InvalidQuery;
        if (request.operation == .moving_average and (request.window == 0 or request.window > 65536)) return error.InvalidQuery;
        for (requests[0..i]) |prior| {
            try budget.charge(1 + @min(prior.name.len, request.name.len));
            if (std.mem.eql(u8, prior.name, request.name)) return error.DuplicateAggregationName;
        }
        for (children) |child| {
            try budget.charge(1 + @min(child.name.len, request.name.len));
            if (std.mem.eql(u8, child.name, request.name)) return error.DuplicateAggregationName;
        }
        switch (request.source) {
            .doc_count, .value_count => {},
            .pipeline => |name| _ = try priorIndex(requests[0..i], name, budget),
            .metric => |metric| {
                if (metric.path.len > 16) return error.QueryTooComplex;
                var scope = children;
                for (metric.path) |step| {
                    const parent = scope[try childIndex(scope, step.aggregation, budget)];
                    switch (parent.kind) {
                        .filters, .terms, .facet, .multi_terms, .composite, .ranges, .histogram => {},
                        else => return error.InvalidPipelinePath,
                    }
                    if (step.bucket == .key and parent.kind != .filters and parent.kind != .terms and parent.kind != .facet) return error.InvalidPipelinePath;
                    scope = parent.children;
                }
                const child = scope[try childIndex(scope, metric.child, budget)];
                if (metric.metric == .cardinality) {
                    if (child.kind != .cardinality) return error.InvalidPipelinePath;
                } else if (metric.metric == .script_value) {
                    if (child.kind != .scripted_metric) return error.InvalidPipelinePath;
                } else if (child.kind != .stats) return error.InvalidPipelinePath;
            },
        }
        if (build) |owned| owned.definitions[i] = .{
            .name = try owned.allocator.dupe(u8, request.name),
            .source = try cloneSource(owned.allocator, request.source),
            .operation = request.operation,
            .gap = request.gap,
            .window = request.window,
            .script = program,
        };
    }
}
fn pathValue(schema: ?*const Schema, children: anytype, outputs: []const Tree.Output, metric: @FieldType(Source, "metric"), budget: anytype) !?f128 {
    var definitions = children;
    var values = outputs;
    for (metric.path) |step| {
        const index = try childIndex(definitions, step.aggregation, budget);
        const buckets = values[index].buckets;
        const selected: ?usize = switch (step.bucket) {
            .index => |i| if (i < buckets.len) i else null,
            .key => |key| blk: {
                for (buckets, 0..) |bucket, i| {
                    try budget.charge(1 + key.len);
                    const text = switch (bucket.key) {
                        .filter, .term => |text| text,
                        else => return error.InvalidPipelinePath,
                    };
                    if (std.mem.eql(u8, key, text)) break :blk i;
                }
                break :blk null;
            },
        };
        values = buckets[selected orelse return null].children;
        definitions = definitions[index].children;
    }
    const index = try childIndex(definitions, metric.child, budget);
    return metricValue(schema, definitions[index], values[index], metric.metric);
}
fn decoded(schema: ?*const Schema, child: anytype, value: u64) !f128 {
    const kind = if (@TypeOf(child) == Child)
        child.numeric_kind orelse return error.InvalidPipelinePath
    else if (child.kind == .stats and child.kind.stats.script != null)
        schema_mod.FieldType.f64
    else
        (try source_mod.field(schema.?, child.field, child.json, child.spatial)).type;
    return script_mod.decode(kind, value);
}
fn metricValue(schema: ?*const Schema, child: anytype, output: Tree.Output, metric: Metric) !?f128 {
    if (metric == .cardinality) return @floatFromInt(output.cardinality.?);
    if (metric == .script_value) return output.scripted_metric.?.value;
    const s = output.stats.?;
    return switch (metric) {
        .count => @floatFromInt(s.count),
        .sum => switch (s.sum) {
            .unsigned => |v| @floatFromInt(v),
            .signed => |v| @floatFromInt(v),
            .float => |v| v,
        },
        .min => if (s.min_encoded) |v| try decoded(schema, child, v) else null,
        .max => if (s.max_encoded) |v| try decoded(schema, child, v) else null,
        .average => if (s.average) |v| v else null,
        .cardinality, .script_value => unreachable,
    };
}
const Sum = struct {
    value: f128 = 0,
    correction: f128 = 0,
    fn add(self: *Sum, x: f128) !void {
        const next = self.value + x;
        self.correction += if (@abs(self.value) >= @abs(x)) (self.value - next) + x else (x - next) + self.value;
        self.value = next;
        if (!std.math.isFinite(self.total())) return error.NumericOverflow;
    }
    fn total(self: Sum) f128 {
        return self.value + self.correction;
    }
};
pub fn run(a: std.mem.Allocator, schema: *const Schema, requests: []const Request, children: []const Tree.Request, buckets: []const Tree.Bucket, budget: anytype) ![]const Output {
    return execute(a, schema, requests, children, buckets, .{}, budget);
}
const Invocation = struct {
    resumes: []const Resume = &.{},
    parent_scope: ?[32]u8 = null,
    fn state(self: Invocation, index: usize, budget: anytype) !?State {
        const input = self.resumes[index];
        const scope = self.parent_scope orelse return input.direct;
        for (input.by_parent) |saved| {
            try budget.charge(1);
            if (std.mem.eql(u8, &saved.scope, &scope)) return saved;
        }
        // A parent override explicitly resets any unrelated direct state.
        return null;
    }
};
fn execute(a: std.mem.Allocator, schema: ?*const Schema, requests: anytype, children: anytype, buckets: []const Tree.Bucket, invocation: Invocation, budget: anytype) ![]const Output {
    const output = try a.alloc(Output, requests.len);
    for (requests, output, 0..) |request, *result, index| {
        const prior: ?usize = if (request.source == .pipeline) try priorIndex(requests[0..index], request.source.pipeline, budget) else null;
        result.* = .{ .name = try a.dupe(u8, request.name) };
        const values: []?f128 = if (series(request.operation)) try a.alloc(?f128, buckets.len) else &.{};
        @memset(values, null);
        const window: []f128 = if (request.operation == .moving_average) try a.alloc(f128, request.window) else &.{};
        @memset(window, 0);
        var position: usize = 0;
        var count: usize = 0;
        var sum = Sum{};
        var previous: ?f128 = null;
        var extreme: ?f128 = null;
        const continuation = if (@TypeOf(request) == Request) request.continuation else try invocation.state(index, budget);
        if (continuation) |state| {
            if (!std.math.isFinite(state.sum + state.correction) or
                (state.previous != null and !std.math.isFinite(state.previous.?)) or
                (state.extreme != null and !std.math.isFinite(state.extreme.?))) return error.InvalidPipelineState;
            sum = .{ .value = state.sum, .correction = state.correction };
            previous = state.previous;
            extreme = state.extreme;
            count = state.count;
            position = state.position;
            if (state.window.len != window.len or (window.len > 0 and (position >= window.len or count > window.len))) return error.InvalidPipelineState;
            for (state.window) |x| if (!std.math.isFinite(x)) return error.InvalidPipelineState;
            @memcpy(window, state.window);
        }
        for (buckets, 0..) |bucket, i| {
            try budget.charge(1);
            var raw: ?f128 = switch (request.source) {
                .doc_count => @floatFromInt(bucket.doc_count),
                .value_count => @floatFromInt(bucket.value_count),
                .metric => |metric| try pathValue(schema, children, bucket.children, metric, budget),
                .pipeline => output[prior.?].values[i],
            };
            if (request.script) |program| raw = if (@TypeOf(program) == script_mod.Program) try script_mod.run(program, &.{raw}, budget) else try program.run(&.{raw}, budget);
            const x = raw orelse if (request.gap == .insert_zero) @as(f128, 0) else continue;
            if (!std.math.isFinite(x)) return error.NumericOverflow;
            switch (request.operation) {
                .sum_bucket, .avg_bucket, .cumulative_sum => {
                    try sum.add(x);
                    count = std.math.add(usize, count, 1) catch return error.InvalidPipelineState;
                    if (request.operation == .cumulative_sum) values[i] = sum.total();
                },
                .min_bucket, .max_bucket => {
                    extreme = if (extreme) |old| (if (request.operation == .min_bucket) @min(old, x) else @max(old, x)) else x;
                },
                .derivative => {
                    if (previous) |old| {
                        const delta = x - old;
                        if (!std.math.isFinite(delta)) return error.NumericOverflow;
                        values[i] = delta;
                    }
                    previous = x;
                },
                .moving_average => {
                    if (count == window.len) try sum.add(-window[position]) else count += 1;
                    window[position] = x;
                    position = (position + 1) % window.len;
                    try sum.add(x);
                    values[i] = sum.total() / @as(f128, @floatFromInt(count));
                },
            }
        }
        if (series(request.operation)) result.values = values else result.value = switch (request.operation) {
            .sum_bucket => sum.total(),
            .avg_bucket => if (count == 0) null else sum.total() / @as(f128, @floatFromInt(count)),
            .min_bucket, .max_bucket => extreme,
            else => unreachable,
        };
        result.state = .{ .sum = sum.value, .correction = sum.correction, .previous = previous, .extreme = extreme, .count = count, .position = position, .window = window };
    }
    return output;
}

const TestBudget = struct {
    work: usize = 0,
    max_work: usize = std.math.maxInt(usize),
    cancel_after: ?usize = null,
    pub fn charge(self: *TestBudget, amount: usize) !void {
        if (self.cancel_after) |after| if (self.work >= after) return error.SearchCancelled;
        if (amount > self.max_work -| self.work) return error.QueryTooComplex;
        self.work += amount;
    }
    pub fn pipelineValueKind(_: *TestBudget, _: *const Tree.Request) !schema_mod.FieldType {
        // These focused public owner tests have no metric child definitions.
        return error.InvalidQuery;
    }
};

test "pipeline prepared owner preserves static inputs and separates parent continuation" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    var name = [_]u8{'p'};
    var code = [_]script_mod.Instruction{ .{ .input = 0 }, .{ .constant = 2 }, .mul };
    const scope_a = @as([32]u8, @splat(1));
    const scope_b = @as([32]u8, @splat(2));
    const parents = [_]State{ .{ .scope = scope_a, .sum = 10, .count = 1 }, .{ .scope = scope_b, .sum = 20, .count = 1 } };
    var requests = [_]Request{.{ .name = &name, .source = .doc_count, .operation = .cumulative_sum, .script = .{ .code = &code }, .continuation = .{ .sum = 7, .count = 1 }, .continuation_by_parent = &parents }};
    var raw_validation = TestBudget{};
    var preparation = TestBudget{};
    try validate(&requests, &.{}, true, &raw_validation);
    const prepared = try prepare(arena.allocator(), &requests, &.{}, true, &preparation);
    try std.testing.expectEqual(@as(usize, 5), preparation.work);
    try std.testing.expectEqual(raw_validation.work, preparation.work);
    const buckets = [_]Tree.Bucket{
        .{ .key = .{ .range = 0 }, .doc_count = 2, .value_count = 50, .children = &.{} },
        .{ .key = .{ .range = 1 }, .doc_count = 3, .value_count = 50, .children = &.{} },
    };
    var raw_work = TestBudget{};
    var prepared_work = TestBudget{};
    const raw = try run(arena.allocator(), &schema, &requests, &.{}, &buckets, &raw_work);
    const owned = try prepared.run(arena.allocator(), &buckets, null, &prepared_work);
    try std.testing.expectEqualSlices(?f128, &.{ 11, 17 }, raw[0].values);
    try std.testing.expectEqualSlices(?f128, &.{ 11, 17 }, owned[0].values);
    try std.testing.expectEqual(@as(usize, 8), prepared_work.work);
    try std.testing.expectEqual(raw_work.work, prepared_work.work);
    code[1] = .{ .input = 63 };
    name[0] = 'x';
    requests[0].source = .value_count;
    requests[0].operation = .sum_bucket;
    requests[0].continuation = .{ .sum = 999 };
    for ([_]?[32]u8{ null, scope_a, scope_b, @as([32]u8, @splat(3)) }, [_][2]?f128{ .{ 11, 17 }, .{ 14, 20 }, .{ 24, 30 }, .{ 4, 10 } }) |scope, expected| {
        const result = try prepared.run(arena.allocator(), &buckets, scope, &prepared_work);
        try std.testing.expectEqualStrings("p", result[0].name);
        try std.testing.expectEqualSlices(?f128, &expected, result[0].values);
    }
    try std.testing.expectError(error.InvalidScript, run(arena.allocator(), &schema, &requests, &.{}, &buckets, &raw_work));
    try std.testing.expectError(error.InvalidScript, prepare(arena.allocator(), &requests, &.{}, true, &preparation));
    var limited = TestBudget{ .max_work = 3 };
    try std.testing.expectError(error.QueryTooComplex, prepared.run(arena.allocator(), &buckets, null, &limited));
    try std.testing.expectEqual(@as(usize, 3), limited.work);
    var cancelled = TestBudget{ .cancel_after = 3 };
    try std.testing.expectError(error.SearchCancelled, prepared.run(arena.allocator(), &buckets, null, &cancelled));
    try std.testing.expectEqual(@as(usize, 3), cancelled.work);

    var old_window = [_]f128{ 1, 2 };
    const moving = [_]Request{.{ .name = "moving", .source = .doc_count, .operation = .moving_average, .window = 2, .continuation = .{ .sum = 3, .count = 2, .position = 0, .window = &old_window } }};
    const moving_plan = try prepare(arena.allocator(), &moving, &.{}, true, &preparation);
    const result = try moving_plan.run(arena.allocator(), buckets[1..], null, &prepared_work);
    try std.testing.expectEqualSlices(?f128, &.{2.5}, result[0].values);
    old_window[1] = 99;
    try std.testing.expectEqualSlices(f128, &.{ 3, 2 }, result[0].state.window);
}

test "pipeline prepared allocation failures release partial definitions and result windows" {
    try allocation_test_mod.checkAllFailures(std.testing.allocator, struct {
        fn exercise(a: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            var budget = TestBudget{};
            const requests = [_]Request{
                .{ .name = "first", .source = .doc_count, .operation = .moving_average, .window = 3, .script = .{ .code = &.{ .{ .input = 0 }, .{ .constant = 2 }, .mul } } },
                .{ .name = "second", .source = .{ .pipeline = "first" }, .operation = .cumulative_sum },
            };
            const prepared = try prepare(arena.allocator(), &requests, &.{}, true, &budget);
            const buckets = [_]Tree.Bucket{.{ .key = .{ .range = 0 }, .doc_count = 3, .value_count = 0, .children = &.{} }};
            const result = try prepared.run(arena.allocator(), &buckets, null, &budget);
            try std.testing.expectEqualSlices(?f128, &.{6}, result[1].values);
        }
    }.exercise, .{});
}

test "pipeline tree global reduction chained series gaps nesting and limits" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "x", .type = .u64 });
    _ = try schema.addField(.{ .name = "n", .type = .i64 });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for ([_][2][]const u8{ .{ "0", "2" }, .{ "2", "8" } }) |row| try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = row[0] }, .{ .field_id = 1, .value = row[1] } } });
    try writer.flushSegment();
    for ([_][2][]const u8{ .{ "0", "4" }, .{ "4", "-2" } }) |row| try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = row[0] }, .{ .field_id = 1, .value = row[1] } } });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "3" }} });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    const query: zs.search.Query = .{ .root = .match_all };
    const children = [_]Tree.Request{
        .{ .name = "n.stats", .field = 1, .kind = .{ .stats = .{} } },
        .{ .name = "distinct", .field = 1, .kind = .{ .cardinality = .{} } },
    };
    const pipelines = [_]Request{
        .{ .name = "cum", .source = .{ .metric = .{ .child = "n.stats", .metric = .sum } }, .operation = .cumulative_sum },
        .{ .name = "delta", .source = .{ .pipeline = "cum" }, .operation = .derivative },
        .{ .name = "avg", .source = .{ .metric = .{ .child = "n.stats", .metric = .average } }, .operation = .avg_bucket },
        .{ .name = "moving", .source = .{ .metric = .{ .child = "n.stats", .metric = .average } }, .operation = .moving_average, .window = 2 },
        .{ .name = "zero", .source = .{ .metric = .{ .child = "n.stats", .metric = .average } }, .operation = .moving_average, .window = 2, .gap = .insert_zero },
        .{ .name = "max", .source = .{ .metric = .{ .child = "distinct", .metric = .cardinality } }, .operation = .max_bucket },
        .{ .name = "min", .source = .{ .metric = .{ .child = "n.stats", .metric = .min } }, .operation = .min_bucket },
        .{ .name = "docs", .source = .doc_count, .operation = .sum_bucket },
        .{ .name = "transformed", .source = .doc_count, .operation = .sum_bucket, .script = .{ .code = &.{ .{ .input = 0 }, .{ .constant = 3 }, .mul } } },
    };
    const histogram = Tree.Request{ .name = "hist", .field = 0, .kind = .{ .histogram = .{ .interval = .{ .integer = .{ .width = 1 } }, .min_doc_count = 0, .extended_bounds = .{ .min = 0, .max = 4 } } }, .children = &children, .pipelines = &pipelines };
    const nested = [_]Tree.Request{.{ .name = "scope", .kind = .{ .filters = &.{.{ .name = "all", .query = query }} }, .children = &.{histogram} }};
    for ([_]Tree.Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |options| {
        var result = try reader.aggregateTree(a, query, &nested, options);
        defer result.deinit();
        const p = result.aggregations[0].buckets[0].children[0].pipelines;
        try std.testing.expectEqualSlices(?f128, &.{ 6, 6, 14, 14, 12 }, p[0].values);
        try std.testing.expectEqualSlices(?f128, &.{ null, 0, 8, 0, -2 }, p[1].values);
        try std.testing.expectEqual(@as(f128, 3), p[2].value.?);
        try std.testing.expectEqualSlices(?f128, &.{ 3, null, 5.5, null, 3 }, p[3].values);
        try std.testing.expectEqualSlices(?f128, &.{ 3, 1.5, 4, 4, -1 }, p[4].values);
        try std.testing.expectEqual(@as(f128, 2), p[5].value.?);
        try std.testing.expectEqual(@as(f128, -2), p[6].value.?);
        try std.testing.expectEqual(@as(f128, 5), p[7].value.?);
        try std.testing.expectEqual(@as(f128, 15), p[8].value.?);
    }
    var bad = histogram;
    var deep = histogram;
    deep.children = &.{.{ .name = "scope", .kind = .{ .filters = &.{.{ .name = "all", .query = query }} }, .children = &children }};
    deep.pipelines = &.{
        .{ .name = "path", .source = .{ .metric = .{ .child = "n.stats", .metric = .sum, .path = &.{.{ .aggregation = "scope", .bucket = .{ .key = "all" } }} } }, .operation = .cumulative_sum },
        .{ .name = "gap", .source = .{ .metric = .{ .child = "n.stats", .metric = .sum, .path = &.{.{ .aggregation = "scope", .bucket = .{ .key = "absent" } }} } }, .operation = .cumulative_sum },
        .{ .name = "transformed", .source = .{ .metric = .{ .child = "n.stats", .metric = .sum, .path = &.{.{ .aggregation = "scope", .bucket = .{ .key = "all" } }} } }, .operation = .cumulative_sum, .script = .{ .code = &.{ .{ .input = 0 }, .{ .constant = 2 }, .mul } } },
    };
    for ([_]Tree.Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |options| {
        var result = try reader.aggregateTree(a, query, &.{deep}, options);
        defer result.deinit();
        try std.testing.expectEqualSlices(?f128, &.{ 6, 6, 14, 14, 12 }, result.aggregations[0].pipelines[0].values);
        try std.testing.expectEqualSlices(?f128, &.{ null, null, null, null, null }, result.aggregations[0].pipelines[1].values);
        try std.testing.expectEqualSlices(?f128, &.{ 12, 12, 28, 28, 24 }, result.aggregations[0].pipelines[2].values);
    }
    bad.pipelines = &.{.{ .name = "forward", .source = .{ .pipeline = "later" }, .operation = .derivative }};
    try std.testing.expectError(error.InvalidPipelinePath, reader.aggregateTree(a, query, &.{bad}, .{}));
    bad.pipelines = &.{.{ .name = "missing", .source = .{ .metric = .{ .child = "no", .metric = .sum } }, .operation = .sum_bucket }};
    try std.testing.expectError(error.UnknownAggregationMetric, reader.aggregateTree(a, query, &.{bad}, .{}));
    bad.pipelines = &.{.{ .name = "wrong", .source = .{ .metric = .{ .child = "distinct", .metric = .sum } }, .operation = .sum_bucket }};
    try std.testing.expectError(error.InvalidPipelinePath, reader.aggregateTree(a, query, &.{bad}, .{}));
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, query, &nested, .{ .max_bytes = 1 }));
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, query, &nested, .{ .max_work = 1 }));
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, query, &nested, .{ .max_nodes = 4 }));
    // A missing series value is distinct from an empty sequence.
    var empty = histogram;
    empty.kind.histogram.extended_bounds = null;
    var no_hits = try reader.aggregateTree(a, .{ .root = .match_none }, &.{empty}, .{});
    defer no_hits.deinit();
    try std.testing.expectEqual(@as(usize, 0), no_hits.aggregations[0].pipelines[0].values.len);
    try std.testing.expect(no_hits.aggregations[0].pipelines[2].value == null);
    try std.testing.expectEqual(@as(f128, 0), no_hits.aggregations[0].pipelines[7].value.?);
    var duplicate = pipelines;
    duplicate[1].name = "cum";
    bad.pipelines = &duplicate;
    try std.testing.expectError(error.DuplicateAggregationName, reader.aggregateTree(a, query, &.{bad}, .{}));
    var unordered = nested[0];
    unordered.pipelines = &.{.{ .name = "sequence", .source = .doc_count, .operation = .derivative }};
    try std.testing.expectError(error.InvalidQuery, reader.aggregateTree(a, query, &.{unordered}, .{}));
    var prepared = try reader.prepare(a, query);
    defer prepared.deinit();
    var retained = try reader.aggregateTreePrepared(a, &prepared, &.{histogram}, .{});
    defer retained.deinit();
    _ = try writer.deleteQuery(.{ .root = .{ .range = .{ .field = 0, .min = 0, .max = 0 } } });
    try writer.commit();
    try writer.optimize();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    var after = try merged.aggregateTree(a, query, &.{histogram}, .{});
    defer after.deinit();
    try std.testing.expectEqualSlices(?f128, &.{ 0, 0, 8, 8, 6 }, after.aggregations[0].pipelines[0].values);
    try std.testing.expectEqualSlices(?f128, &.{ 6, 6, 14, 14, 12 }, retained.aggregations[0].pipelines[0].values);
    try std.testing.expectError(error.StalePreparedQuery, merged.aggregateTreePrepared(a, &prepared, &.{histogram}, .{}));
}
