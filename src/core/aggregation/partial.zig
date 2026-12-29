//! Pure-value aggregation partial state export, reduction, and finalization.
//! Zero reader/segment/distributed borrows: caller owns the returned arena.
const std = @import("std");
const model = @import("model.zig");
const stats = @import("numeric.zig");
const ranges = @import("ranges.zig");
const histogram = @import("histogram.zig");
const Percentiles = @import("percentiles.zig");
const TopHits = @import("top_hits.zig");
const Tuples = @import("tuple.zig");
const Cardinality = @import("cardinality.zig");
const Pipeline = @import("pipeline.zig");
const schema_mod = @import("../model/schema.zig");
const search_mod = @import("../query/model.zig");
const field_order = @import("../query/collect/field_order.zig");
const script_mod = @import("../script/bindings.zig");
const script_metric = @import("../script/metric.zig");
const script_program = @import("../script/program.zig");
const values_source_mod = @import("../values/source.zig");
const selection_mod = @import("../values/selection.zig");
const execution_mod = @import("../runtime/execution.zig");
const query_memory_mod = @import("../runtime/memory.zig");
const hll_mod = @import("../hll.zig");
const facet_path_mod = @import("facet_path.zig");

const Schema = schema_mod.Schema;
const Budget = query_memory_mod.Budget;

pub const Key = union(enum) {
    filter: []const u8,
    term: []const u8,
    tuple: []const u8,
    range: usize,
    histogram: struct { index: i128, key: histogram.Key },
};

pub const Bucket = struct {
    key: Key,
    doc_count: u64,
    value_count: u64,
    children: []const Node = &.{},
};

pub const SortedTerms = struct {
    /// Contiguous UTF-8 bytes of strictly ascending unique terms (`term[i] = blob[prev_end..ends[i]]`).
    blob: []const u8,
    ends: []const u32,
    docs: []const u64,
    /// Sum of `doc_count` dropped by explicit opt-in `shard_size` truncation (`0` when exact).
    truncated_docs: u64 = 0,
    /// Tight upper bound on any single dropped term's `doc_count` on this shard (`0` when exact).
    max_dropped_count: u64 = 0,
};

pub const Payload = union(enum) {
    stats: stats.Partial,
    scripted_metric: []const ?f128,
    cardinality: Cardinality.Partial,
    percentiles: Percentiles.Partial,
    top_hits: []const TopHits.Hit,
    buckets: []const Bucket,
    sorted_terms: SortedTerms,
};

pub const Node = struct {
    name: []const u8,
    matched_docs: u64,
    missing_docs: u64,
    payload: Payload,
};

pub const Result = struct {
    allocator: std.mem.Allocator,
    storage: *std.heap.ArenaAllocator,
    nodes: []const Node,

    pub fn deinit(self: *Result) void {
        self.storage.deinit();
        self.allocator.destroy(self.storage);
        self.* = undefined;
    }
};

pub const DiscoveryEntry = struct {
    scope: [32]u8,
    size: u32 = 0,
    keys: []const []const u8,
};

pub const DiscoveryResult = struct {
    allocator: std.mem.Allocator,
    storage: *std.heap.ArenaAllocator,
    entries: []const DiscoveryEntry,

    pub fn deinit(self: *DiscoveryResult) void {
        self.storage.deinit();
        self.allocator.destroy(self.storage);
        self.* = undefined;
    }
};

pub const Options = struct {
    base: model.Options = .{},
    /// Optional query fingerprint override so disjoint readers/shards compute
    /// identical `composite` parent scope hashes.
    query_hash_override: ?[32]u8 = null,
    /// Optional pre-discovered page keys (`scope -> allowed tuple keys`) for Pass 2.
    page_keys: ?*const std.AutoHashMapUnmanaged([32]u8, []const []const u8) = null,
    /// When true, `composite` cursor validation validates key format via `Tuples.decode`
    /// without requiring `cursor.snapshot == reader.snapshot_hash`.
    ignore_cursor_snapshot: bool = false,
    /// When true, `filters` sub-queries allow embedded `prepared_membership` leaves.
    allow_embedded_membership: bool = false,
    /// Explicit opt-in for 1-pass distributed leaf `composite` collection (caps each
    /// shard's partial state to the smallest `size + 1` keys with `O(size + 1)` memory).
    bounded_leaf_composite: bool = false,
};

pub const OrderValue = union(enum) { unsigned: u128, signed: i128, float: f128 };

pub fn findMetricChild(request: *const model.Request, order: model.MetricOrder) !usize {
    if ((order.metric == .percentile) != (order.percent != null)) return error.InvalidQuery;
    for (request.children, 0..) |child, i| {
        if (!std.mem.eql(u8, child.name, order.child)) continue;
        if (order.metric == .script_value) return if (child.kind == .scripted_metric) i else error.InvalidQuery;
        if (order.metric == .cardinality) return if (child.kind == .cardinality) i else error.InvalidQuery;
        if (order.metric == .percentile) {
            if (child.kind != .percentiles) return error.InvalidQuery;
            for (child.kind.percentiles.percents) |p| if (p == order.percent.?) return i;
            return error.InvalidQuery;
        }
        if (child.kind != .stats) return error.InvalidQuery;
        switch (order.metric) {
            .variance_population, .variance_sample, .stddev_population, .stddev_sample => if (!child.kind.stats.extended) return error.InvalidQuery,
            else => {},
        }
        return i;
    }
    return error.UnknownAggregationMetric;
}

pub fn compareOrderValue(left: OrderValue, right: OrderValue) std.math.Order {
    return switch (left) {
        .unsigned => |v| std.math.order(v, right.unsigned),
        .signed => |v| std.math.order(v, right.signed),
        .float => |v| std.math.order(v, right.float),
    };
}

pub fn finishStatePercentiles(allocator: std.mem.Allocator, state: anytype, budget: anytype) ![]const Percentiles.Value {
    if (state.percentile_result) |res| return res;
    const c = &state.percentiles.?;
    state.percentile_result = try c.finishWithBudget(allocator, budget);
    return state.percentile_result.?;
}

pub fn orderValueFromState(allocator: std.mem.Allocator, state: anytype, order: model.MetricOrder, budget: anytype) !?OrderValue {
    if (order.metric == .script_value) return if (try state.scripted_metric.?.scalar(budget)) |n| .{ .float = n } else null;
    if (order.metric == .cardinality) {
        try budget.charge(state.cardinality.?.registers.len);
        return .{ .unsigned = try state.cardinality.?.count() };
    }
    if (order.metric == .percentile) {
        for (try finishStatePercentiles(allocator, state, budget)) |v| if (v.percent == order.percent.?) {
            return if (v.value) |n| .{ .float = n } else null;
        };
        return error.InvalidQuery;
    }
    const res = try state.metric.finish();
    return switch (order.metric) {
        .count => .{ .unsigned = res.count },
        .sum => switch (res.sum) {
            .unsigned => |v| .{ .unsigned = v },
            .signed => |v| .{ .signed = v },
            .float => |v| .{ .float = v },
        },
        .min => if (res.min_encoded) |v| .{ .unsigned = v } else null,
        .max => if (res.max_encoded) |v| .{ .unsigned = v } else null,
        .average => if (res.average) |v| .{ .float = v } else null,
        .variance_population => if (res.variance_population) |v| .{ .float = v } else null,
        .variance_sample => if (res.variance_sample) |v| .{ .float = v } else null,
        .stddev_population => if (res.stddev_population) |v| .{ .float = v } else null,
        .stddev_sample => if (res.stddev_sample) |v| .{ .float = v } else null,
        .percentile, .cardinality, .script_value => unreachable,
    };
}

pub fn hashJson(scratch: std.mem.Allocator, h: *std.crypto.hash.sha2.Sha256, value: anytype, budget: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(scratch, value, .{});
    defer scratch.free(bytes);
    try budget.charge(1 + bytes.len);
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, bytes.len, .little);
    h.update(&length);
    h.update(bytes);
}

pub fn hashBucketScope(
    scratch: std.mem.Allocator,
    parent: ?[32]u8,
    request: *const model.Request,
    key: model.Key,
    filter_masks: ?[]const []const []const u8,
    budget: anytype,
) ![32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("aggregation-parent-v1");
    if (parent) |p| h.update(&p);
    try hashJson(scratch, &h, .{ request.name, request.field, @tagName(request.kind), key }, budget);
    if (request.json) |binding| try hashJson(scratch, &h, binding, budget);
    if (request.spatial) |binding| binding.hash(&h);
    switch (request.kind) {
        .filters => |filters| if (filter_masks) |masks| for (filters, 0..) |filter, i| {
            if (std.mem.eql(u8, filter.name, key.filter)) for (masks[i]) |bits| {
                try budget.charge(bits.len);
                h.update(bits);
            };
        },
        .ranges => |definitions| try hashJson(scratch, &h, definitions[key.range], budget),
        .nested => |options| try hashJson(scratch, &h, options, budget),
        .facet => |options| try hashJson(scratch, &h, .{ options.root, options.depth, options.encoding }, budget),
        .multi_terms, .composite => |options| h.update(&Tuples.sourcesHash(options.sources)),
        .histogram => |options| {
            try hashJson(scratch, &h, options.hard_bounds, budget);
            switch (options.interval) {
                .calendar => |calendar| try hashJson(scratch, &h, .{ calendar.unit, calendar.offset_minutes, if (calendar.zone) |zone| @as(?[32]u8, zone.sha256) else null }, budget),
                .integer => |value| try hashJson(scratch, &h, value, budget),
                .float => |value| try hashJson(scratch, &h, value, budget),
            }
        },
        else => {},
    }
    return h.finalResult();
}

pub fn planChildrenInto(
    scratch: std.mem.Allocator,
    h: *std.crypto.hash.sha2.Sha256,
    requests: []const model.Request,
    filter_masks_map: ?*const std.AutoHashMapUnmanaged(*const model.Request, []const []const []const u8),
    budget: anytype,
) anyerror!void {
    for (requests) |*request| {
        try hashJson(scratch, h, .{ request.name, request.field, @tagName(request.kind) }, budget);
        if (request.json) |binding| try hashJson(scratch, h, binding, budget);
        if (request.spatial) |binding| binding.hash(h);
        switch (request.kind) {
            .histogram => |options| {
                try hashJson(scratch, h, .{ options.min_doc_count, options.hard_bounds, options.extended_bounds }, budget);
                switch (options.interval) {
                    .calendar => |calendar| try hashJson(scratch, h, .{ calendar.unit, calendar.offset_minutes, if (calendar.zone) |zone| @as(?[32]u8, zone.sha256) else null }, budget),
                    .integer => |value| try hashJson(scratch, h, value, budget),
                    .float => |value| try hashJson(scratch, h, value, budget),
                }
            },
            .filters => |filters| {
                if (filter_masks_map) |map| {
                    const masks = map.get(request) orelse return error.InvalidQuery;
                    for (filters, masks) |filter, segments| {
                        try hashJson(scratch, h, filter.name, budget);
                        for (segments) |bits| {
                            try budget.charge(bits.len);
                            h.update(bits);
                        }
                    }
                } else {
                    for (filters) |filter| try hashJson(scratch, h, filter.name, budget);
                }
            },
            .composite, .multi_terms => |options| {
                h.update(&Tuples.sourcesHash(options.sources));
                try hashJson(scratch, h, .{ options.size, options.order }, budget);
            },
            inline else => |options| try hashJson(scratch, h, options, budget),
        }
        h.update(&try Pipeline.plan(scratch, request.pipelines, request.children, budget));
    }
}

pub fn sliceComposite(
    comptime BucketPtr: type,
    allocator: std.mem.Allocator,
    selected: []BucketPtr,
    request: *const model.Request,
    options: Tuples.Options,
    parent: ?[32]u8,
    query_hash: [32]u8,
    snapshot_hash: [32]u8,
    result: *model.Output,
    cursor_usage: ?*std.AutoHashMapUnmanaged([32]u8, bool),
    budget: anytype,
) ![]BucketPtr {
    var start: usize = 0;
    var continuation = options.after;
    for (options.after_by_parent) |cursor| {
        try budget.charge(1);
        if (parent != null and std.mem.eql(u8, &cursor.parent.?, &parent.?)) {
            continuation = cursor;
            if (cursor_usage) |usage| usage.getPtr(cursor.scope).?.* = true;
        }
    }
    if (continuation) |cursor| {
        const key = try allocator.alloc(u8, cursor.key_hex.len / 2);
        _ = std.fmt.hexToBytes(key, cursor.key_hex) catch return error.InvalidCursor;
        while (start < selected.len and !std.mem.lessThan(u8, key, selected[start].key.tuple)) : (start += 1) try budget.charge(1);
    }
    const end = start + @min(options.size, selected.len - start);
    for (selected[end..]) |bucket| result.other_docs = std.math.add(u64, result.other_docs, bucket.docs) catch return error.NumericOverflow;
    if (request.kind == .composite and end < selected.len) {
        result.next = .{
            .snapshot = snapshot_hash,
            .scope = Tuples.parentScope(request.name, options.sources, query_hash, parent),
            .parent = parent,
            .key_hex = try std.fmt.allocPrint(allocator, "{x}", .{selected[end - 1].key.tuple}),
        };
    }
    return selected[start..end];
}

pub fn finalizeCompositePipelines(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    request: *const model.Request,
    parent: ?[32]u8,
    query_hash: [32]u8,
    snapshot_hash: [32]u8,
    buckets: []const model.Bucket,
    pipelines: []const Pipeline.Output,
    budget: anytype,
) !void {
    if (request.kind != .composite or pipelines.len == 0) return;
    const plan = try Pipeline.plan(scratch, request.pipelines, request.children, budget);
    for (@constCast(pipelines), 0..) |*pipeline, ordinal| {
        pipeline.scope = .paged_prefix;
        pipeline.state.snapshot = snapshot_hash;
        pipeline.state.scope = Tuples.parentScope(request.name, request.kind.composite.sources, query_hash, parent);
        pipeline.state.plan = Pipeline.statePlan(plan, ordinal);
        if (buckets.len > 0) pipeline.state.after = try std.fmt.allocPrint(allocator, "{x}", .{buckets[buckets.len - 1].key.tuple});
    }
}

pub const ReduceContext = struct {
    query_hash: [32]u8 = @splat(0),
    snapshot_hash: [32]u8 = @splat(0),
};

/// Shared composite cursor validation (`after`, `after_by_parent`, snapshot/scope check,
/// hex decode, and parent-cursor usage registration) used by both `tree.zig` and `partial.zig`.
pub fn validateCompositeCursors(
    a: std.mem.Allocator,
    schema: *const Schema,
    request: *const model.Request,
    options: Tuples.Options,
    depth: usize,
    query_hash: [32]u8,
    snapshot_hash: [32]u8,
    ignore_cursor_snapshot: bool,
    cursor_usage: *std.AutoHashMapUnmanaged([32]u8, bool),
    budget: anytype,
) !void {
    if ((depth != 1 and options.after != null) or (depth == 1 and options.after_by_parent.len != 0)) return error.InvalidCursor;
    if (options.after) |cursor| {
        if (cursor.parent != null) return error.InvalidCursor;
        if (!ignore_cursor_snapshot and (!std.mem.eql(u8, &cursor.snapshot, &snapshot_hash) or !std.mem.eql(u8, &cursor.scope, &Tuples.scope(request.name, options.sources, query_hash)))) return error.StaleCursor;
        if (cursor.key_hex.len > 131072 or cursor.key_hex.len % 2 != 0) return error.InvalidCursor;
        const key = try a.alloc(u8, cursor.key_hex.len / 2);
        _ = std.fmt.hexToBytes(key, cursor.key_hex) catch return error.InvalidCursor;
        _ = try Tuples.decode(a, schema, options.sources, key);
    }
    for (options.after_by_parent, 0..) |cursor, ci| {
        try budget.charge(1 + cursor.key_hex.len);
        if (cursor.parent == null or cursor.key_hex.len > 131072 or cursor.key_hex.len % 2 != 0) return error.InvalidCursor;
        if (!ignore_cursor_snapshot and (!std.mem.eql(u8, &cursor.snapshot, &snapshot_hash) or !std.mem.eql(u8, &cursor.scope, &Tuples.parentScope(request.name, options.sources, query_hash, cursor.parent)))) return error.StaleCursor;
        for (options.after_by_parent[0..ci]) |previous| {
            try budget.charge(1);
            if (std.mem.eql(u8, &previous.parent.?, &cursor.parent.?)) return error.InvalidCursor;
        }
        const key = try a.alloc(u8, cursor.key_hex.len / 2);
        _ = std.fmt.hexToBytes(key, cursor.key_hex) catch return error.InvalidCursor;
        _ = try Tuples.decode(a, schema, options.sources, key);
        try cursor_usage.put(a, cursor.scope, false);
    }
}

/// Shared composite pipeline continuation validation (`continuation`, `continuation_by_parent`,
/// snapshot/scope/after/plan hash checks) used by both `tree.zig` and `partial.zig`.
pub fn validatePipelineContinuations(
    scratch: std.mem.Allocator,
    request: *const model.Request,
    depth: usize,
    snapshot_hash: [32]u8,
    ignore_cursor_snapshot: bool,
    budget: anytype,
) !void {
    if (request.kind == .composite and request.kind.composite.after != null) for (request.pipelines) |pipeline| {
        try budget.charge(1);
        if (pipeline.continuation == null) return error.InvalidPipelineState;
    };
    var continuation_plan: ?[32]u8 = null;
    for (request.pipelines, 0..) |pipeline, ordinal| {
        try budget.charge(1);
        if (pipeline.continuation_by_parent.len > 4096) return error.QueryTooComplex;
        if (pipeline.continuation_by_parent.len != 0 and (request.kind != .composite or depth == 1 or pipeline.continuation != null)) return error.InvalidPipelineState;
        if (continuation_plan == null and (pipeline.continuation != null or pipeline.continuation_by_parent.len != 0)) {
            continuation_plan = try Pipeline.plan(scratch, request.pipelines, request.children, budget);
        }
        for (pipeline.continuation_by_parent, 0..) |saved, si| {
            try budget.charge(1);
            var matching: ?Tuples.Cursor = null;
            for (request.kind.composite.after_by_parent) |cursor| {
                try budget.charge(1);
                if (std.mem.eql(u8, &saved.scope, &cursor.scope)) {
                    matching = cursor;
                    break;
                }
            }
            const cursor = matching orelse return error.StalePipelineState;
            try budget.charge(saved.after.len);
            if ((!ignore_cursor_snapshot and !std.mem.eql(u8, &saved.snapshot, &snapshot_hash)) or !std.mem.eql(u8, saved.after, cursor.key_hex) or !std.mem.eql(u8, &saved.plan, &Pipeline.statePlan(continuation_plan.?, ordinal))) return error.StalePipelineState;
            for (pipeline.continuation_by_parent[0..si]) |prior| {
                try budget.charge(1);
                if (std.mem.eql(u8, &prior.scope, &saved.scope)) return error.InvalidPipelineState;
            }
        }
        if (request.kind == .composite) for (request.kind.composite.after_by_parent) |cursor| {
            try budget.charge(1);
            var found = false;
            for (pipeline.continuation_by_parent) |saved| {
                try budget.charge(1);
                if (std.mem.eql(u8, &saved.scope, &cursor.scope)) {
                    found = true;
                    break;
                }
            }
            if (!found) return error.InvalidPipelineState;
        };
    }
    for (request.pipelines, 0..) |pipeline, ordinal| if (pipeline.continuation) |state| {
        try budget.charge(1 + state.after.len);
        if (request.kind != .composite or depth != 1) return error.InvalidPipelineState;
        const cursor = request.kind.composite.after orelse return error.InvalidPipelineState;
        if ((!ignore_cursor_snapshot and !std.mem.eql(u8, &state.snapshot, &snapshot_hash)) or
            !std.mem.eql(u8, &state.scope, &cursor.scope) or !std.mem.eql(u8, state.after, cursor.key_hex) or
            !std.mem.eql(u8, &state.plan, &Pipeline.statePlan(continuation_plan.?, ordinal))) return error.StalePipelineState;
    };
}

const ReducePlan = struct {
    kind: schema_mod.FieldType = .u64,
    scripted_metric: ?*const script_metric.Prepared = null,
    histogram: ?*const histogram.Plan = null,
    pipelines: ?*const Pipeline.Prepared = null,
};

const ReduceBucket = struct {
    key: model.Key,
    docs: u64 = 0,
    values: u64 = 0,
    children: []ReduceState = &.{},
    order_value: ?OrderValue = null,
};

const ReduceState = struct {
    request: *const model.Request,
    plan: *const ReducePlan,
    parent: ?[32]u8 = null,
    matched: u64 = 0,
    missing: u64 = 0,
    metric: stats.Collector,
    scripted_metric: ?script_metric.Collector = null,
    scripted_has_data: bool = false,
    cardinality: ?Cardinality.Collector = null,
    percentiles: ?Percentiles.Collector = null,
    percentile_result: ?[]const Percentiles.Value = null,
    top_hits: std.ArrayList(TopHits.Hit) = .empty,
    terms: std.StringHashMapUnmanaged(*ReduceBucket) = .empty,
    numbers: std.AutoHashMapUnmanaged(i128, *ReduceBucket) = .empty,
    fixed: []*ReduceBucket = &.{},
    histogram_work: usize = 0,
    histogram_limit: usize = 0,
};

const Reducer = struct {
    allocator: std.mem.Allocator,
    schema: *const Schema,
    options: model.Options,
    reduce_context: ReduceContext = .{},
    parent: ?[32]u8 = null,
    plans: std.AutoHashMapUnmanaged(*const model.Request, ReducePlan) = .empty,
    cursor_usage: std.AutoHashMapUnmanaged([32]u8, bool) = .empty,
    work: usize = 0,
    nodes: usize = 0,
    buckets: usize = 0,

    pub fn charge(self: *Reducer, count: usize) !void {
        try execution_mod.charge(count);
        if (count > self.options.max_work -| self.work) return error.QueryTooComplex;
        self.work += count;
    }

    fn chargeLocal(self: *Reducer, count: usize) !void {
        if (self.options.cancelled) |c| if (c.load(.acquire)) return error.SearchCancelled;
        if (count > self.options.max_work -| self.work) return error.QueryTooComplex;
        self.work += count;
    }

    pub fn pipelineValueKind(self: *Reducer, request: *const model.Request) !schema_mod.FieldType {
        return (self.plans.get(request) orelse return error.InvalidQuery).kind;
    }

    pub fn planChildren(self: *Reducer, h: *std.crypto.hash.sha2.Sha256, requests: []const model.Request) anyerror!void {
        return planChildrenInto(self.allocator, h, requests, null, self);
    }

    fn prepare(self: *Reducer, requests: []const model.Request, depth: usize) anyerror!void {
        if (depth > self.options.max_depth or depth > 64) return error.QueryTooComplex;
        for (requests, 0..) |*request, i| {
            try self.charge(1 + request.name.len);
            if (request.name.len == 0) return error.InvalidQuery;
            for (requests[0..i]) |prior| {
                try self.charge(1);
                if (std.mem.eql(u8, prior.name, request.name)) return error.DuplicateAggregationName;
            }
            const field = if ((request.kind == .stats and request.kind.stats.script != null) or request.kind == .scripted_metric or request.kind == .filters or request.kind == .nested or request.kind == .top_hits or request.kind == .multi_terms or request.kind == .composite) null else blk: {
                if (request.field >= self.schema.numFields()) return error.UnknownField;
                break :blk try values_source_mod.field(self.schema, request.field, request.json, request.spatial);
            };
            if ((request.json != null or request.spatial != null) and field == null) return error.InvalidQuery;
            switch (request.kind) {
                .filters, .nested, .top_hits, .multi_terms, .composite, .cardinality => {},
                .terms, .facet => if (!field.?.fast or (field.?.type != .text and field.?.type != .string)) return error.NotStringFastField,
                else => if (field != null and !field.?.type.isNumeric()) return error.NotNumericField,
            }
            var plan = ReducePlan{
                .kind = if (field) |f| f.type else if (request.kind == .scripted_metric or (request.kind == .stats and request.kind.stats.script != null)) .f64 else .u64,
            };
            switch (request.kind) {
                .nested => {
                    if (request.field >= self.schema.numFields()) return error.UnknownField;
                    if (self.schema.field(request.field).type != .json) return error.InvalidQuery;
                },
                .filters => |filters| {
                    if (filters.len == 0) return error.InvalidQuery;
                    if (filters.len > self.options.max_buckets) return error.QueryTooComplex;
                    for (filters, 0..) |filter, fi| {
                        if (filter.name.len == 0 or !std.unicode.utf8ValidateSlice(filter.name)) return error.InvalidQuery;
                        try self.charge(filter.name.len);
                        for (filters[0..fi]) |prior| {
                            try self.charge(1);
                            if (std.mem.eql(u8, prior.name, filter.name)) return error.DuplicateAggregationName;
                        }
                    }
                },
                .stats => |opts| {
                    if (request.children.len != 0) return error.InvalidQuery;
                    if (opts.script) |script| {
                        _ = try script_program.prepare(self.allocator, script.program, script.inputs.len, self);
                    }
                },
                .scripted_metric => |m| {
                    if (request.children.len != 0) return error.InvalidQuery;
                    plan.scripted_metric = try script_metric.prepare(self.allocator, self.schema, m, true, self);
                },
                .cardinality => |opts| {
                    if (request.children.len != 0 or opts.max_values == 0 or opts.precision < hll_mod.min_precision or opts.precision > hll_mod.max_precision) return error.InvalidQuery;
                    _ = try Tuples.prepare(self.allocator, self.schema, &.{.{ .field = request.field, .json = request.json, .spatial = request.spatial, .missing_bucket = opts.missing_bucket }}, self);
                },
                .percentiles => |opts| {
                    if (request.children.len != 0) return error.InvalidQuery;
                    if (opts.percents.len > 1024) return error.InvalidQuery;
                    try self.charge(opts.percents.len * opts.percents.len);
                    try opts.validate();
                },
                .top_hits => |opts| {
                    if (request.children.len != 0) return error.InvalidQuery;
                    try self.charge(opts.sorts.len + opts.fields.len + opts.projections.len);
                    try opts.validate(self.schema);
                },
                .facet => |opts| {
                    try self.charge(opts.root.len);
                    try facet_path_mod.validate(opts.root, opts.encoding);
                    if (opts.depth == 0 or opts.depth > 64) return error.InvalidQuery;
                },
                .ranges => |defs| {
                    _ = try ranges.Plan.prepare(self.allocator, field.?.type, defs, .{ .max_buckets = self.options.max_buckets }, self);
                },
                .histogram => |opts| {
                    var bounded = opts;
                    bounded.max_buckets = @min(bounded.max_buckets, self.options.max_buckets);
                    const hp = try self.allocator.create(histogram.Plan);
                    hp.* = try histogram.Plan.init(field.?.type, bounded);
                    plan.histogram = hp;
                },
                .multi_terms, .composite => |opts| {
                    try Tuples.validateOptions(opts, request.kind == .composite);
                    _ = try Tuples.prepare(self.allocator, self.schema, opts.sources, self);
                    try validateCompositeCursors(
                        self.allocator,
                        self.schema,
                        request,
                        opts,
                        depth,
                        self.reduce_context.query_hash,
                        self.reduce_context.snapshot_hash,
                        false,
                        &self.cursor_usage,
                        self,
                    );
                },
                .terms => |opts| {
                    if (opts.shard_size) |ss| {
                        if (ss == 0) return error.InvalidQuery;
                    }
                },
            }
            try self.plans.put(self.allocator, request, plan);
            if (request.children.len != 0) try self.prepare(request.children, depth + 1);
            if (request.pipelines.len != 0) {
                switch (request.kind) {
                    .histogram, .terms, .facet, .multi_terms, .filters, .ranges, .composite => {},
                    else => return error.InvalidQuery,
                }
                self.plans.getPtr(request).?.pipelines = try Pipeline.prepare(
                    self.allocator,
                    request.pipelines,
                    request.children,
                    request.kind == .histogram or request.kind == .composite,
                    self,
                );
                try validatePipelineContinuations(
                    self.allocator,
                    request,
                    depth,
                    self.reduce_context.snapshot_hash,
                    false,
                    self,
                );
            }
            const order = switch (request.kind) {
                .terms => |v| v.metric_order,
                .facet => |v| v.terms.metric_order,
                else => null,
            };
            if (order) |v| {
                try self.charge(request.children.len + v.child.len);
                _ = try findMetricChild(request, v);
            }
        }
    }

    fn initStates(self: *Reducer, requests: []const model.Request) anyerror![]ReduceState {
        if (requests.len > self.options.max_nodes -| self.nodes) return error.QueryTooComplex;
        self.nodes += requests.len;
        const states = try self.allocator.alloc(ReduceState, requests.len);
        for (states, requests) |*state, *request| {
            try self.charge(1);
            if (request.pipelines.len > self.options.max_nodes -| self.nodes) return error.QueryTooComplex;
            self.nodes += request.pipelines.len;
            const plan = self.plans.getPtr(request) orelse return error.InvalidQuery;
            state.* = .{
                .request = request,
                .plan = plan,
                .parent = self.parent,
                .metric = .{
                    .kind = plan.kind,
                    .max_work = self.options.max_work,
                    .extended = if (request.kind == .stats) request.kind.stats.extended else false,
                },
            };
            switch (request.kind) {
                .scripted_metric => state.scripted_metric = script_metric.Collector.init(plan.scripted_metric.?),
                .cardinality => |opts| state.cardinality = .{ .options = opts },
                .percentiles => |opts| state.percentiles = try Percentiles.Collector.init(plan.kind, opts),
                .filters => |filters| {
                    state.fixed = try self.allocator.alloc(*ReduceBucket, filters.len);
                    for (state.fixed, filters) |*bucket, filter| {
                        bucket.* = try self.newBucket(request, .{ .filter = try self.allocator.dupe(u8, filter.name) });
                    }
                },
                .nested => {
                    state.fixed = try self.allocator.alloc(*ReduceBucket, 1);
                    state.fixed[0] = try self.newBucket(request, .{ .filter = try self.allocator.dupe(u8, request.name) });
                },
                .ranges => |defs| {
                    state.fixed = try self.allocator.alloc(*ReduceBucket, defs.len);
                    for (state.fixed, 0..) |*bucket, i| {
                        bucket.* = try self.newBucket(request, .{ .range = i });
                    }
                },
                .histogram => |opts| {
                    state.histogram_limit = @min(opts.max_work, self.options.max_work);
                },
                else => {},
            }
        }
        return states;
    }

    fn newBucket(self: *Reducer, request: *const model.Request, key: model.Key) anyerror!*ReduceBucket {
        try self.charge(1);
        if (self.buckets >= self.options.max_buckets) return error.QueryTooComplex;
        self.buckets += 1;
        const bucket = try self.allocator.create(ReduceBucket);
        const prior = self.parent;
        if (request.children.len != 0) self.parent = try hashBucketScope(self.allocator, self.parent, request, key, null, self);
        defer self.parent = prior;
        bucket.* = .{ .key = key, .children = try self.initStates(request.children) };
        return bucket;
    }

    fn mergeNodes(self: *Reducer, states: []ReduceState, incoming: []const Node) anyerror!void {
        if (states.len != incoming.len) return error.InvalidQuery;
        for (states, incoming) |*state, node| {
            const prior_parent = self.parent;
            self.parent = state.parent;
            defer self.parent = prior_parent;
            try self.charge(1);
            if (!std.mem.eql(u8, state.request.name, node.name)) return error.InvalidQuery;
            state.matched = std.math.add(u64, state.matched, node.matched_docs) catch return error.NumericOverflow;
            state.missing = std.math.add(u64, state.missing, node.missing_docs) catch return error.NumericOverflow;
            switch (state.request.kind) {
                .stats => {
                    if (node.payload != .stats) return error.InvalidQuery;
                    var other = try stats.Collector.fromPartial(node.payload.stats, self.options.max_work);
                    try state.metric.merge(&other);
                },
                .scripted_metric => {
                    if (node.payload != .scripted_metric) return error.InvalidQuery;
                    if (node.matched_docs == 0) continue;
                    const sm = &state.scripted_metric.?;
                    if (!state.scripted_has_data) {
                        try sm.loadPartial(node.payload.scripted_metric);
                        state.scripted_has_data = true;
                    } else {
                        try sm.mergePartial(node.payload.scripted_metric, self);
                    }
                },
                .cardinality => {
                    if (node.payload != .cardinality) return error.InvalidQuery;
                    try state.cardinality.?.mergePartial(self.allocator, node.payload.cardinality, self);
                },
                .percentiles => {
                    if (node.payload != .percentiles) return error.InvalidQuery;
                    try state.percentiles.?.mergePartial(self.allocator, node.payload.percentiles, self);
                },
                .top_hits => |options| {
                    if (node.payload != .top_hits) return error.InvalidQuery;
                    for (node.payload.top_hits) |hit| {
                        if (hit.sort_values.len != options.sorts.len) return error.InvalidQuery;
                        try self.charge(1 + hit.sort_values.len + hit.fields.len);
                        try state.top_hits.append(self.allocator, hit);
                    }
                },
                .ranges, .filters, .nested => {
                    if (node.payload != .buckets) return error.InvalidQuery;
                    const src_buckets = node.payload.buckets;
                    if (src_buckets.len != state.fixed.len) return error.InvalidQuery;
                    for (state.fixed, src_buckets) |dst, src| {
                        try self.mergeBucket(dst, src);
                    }
                },
                .terms, .facet => {
                    if (node.payload == .sorted_terms) {
                        if (state.request.kind != .terms or state.request.children.len != 0) return error.InvalidQuery;
                        const st = node.payload.sorted_terms;
                        if (st.ends.len != st.docs.len) return error.InvalidQuery;
                        var prev_end: usize = 0;
                        for (st.ends, st.docs) |end_u32, dc| {
                            const end: usize = end_u32;
                            if (end < prev_end or end > st.blob.len) return error.InvalidQuery;
                            const raw_key = st.blob[prev_end..end];
                            prev_end = end;
                            try self.charge(1 + raw_key.len);
                            const dst = state.terms.get(raw_key) orelse blk: {
                                const owned = try self.allocator.dupe(u8, raw_key);
                                const created = try self.newBucket(state.request, .{ .term = owned });
                                try state.terms.put(self.allocator, owned, created);
                                break :blk created;
                            };
                            dst.docs = std.math.add(u64, dst.docs, dc) catch return error.NumericOverflow;
                            dst.values = std.math.add(u64, dst.values, dc) catch return error.NumericOverflow;
                        }
                        continue;
                    }
                    if (node.payload != .buckets) return error.InvalidQuery;
                    for (node.payload.buckets) |src| {
                        if (src.key != .term) return error.InvalidQuery;
                        const raw_key = src.key.term;
                        try self.charge(1 + raw_key.len);
                        const dst = state.terms.get(raw_key) orelse blk: {
                            const owned = try self.allocator.dupe(u8, raw_key);
                            const created = try self.newBucket(state.request, .{ .term = owned });
                            try state.terms.put(self.allocator, owned, created);
                            break :blk created;
                        };
                        try self.mergeBucket(dst, src);
                    }
                },
                .multi_terms, .composite => {
                    if (node.payload != .buckets) return error.InvalidQuery;
                    for (node.payload.buckets) |src| {
                        if (src.key != .tuple) return error.InvalidQuery;
                        const raw_key = src.key.tuple;
                        try self.charge(1 + raw_key.len);
                        const dst = state.terms.get(raw_key) orelse blk: {
                            const owned = try self.allocator.dupe(u8, raw_key);
                            const created = try self.newBucket(state.request, .{ .tuple = owned });
                            try state.terms.put(self.allocator, owned, created);
                            break :blk created;
                        };
                        try self.mergeBucket(dst, src);
                    }
                },
                .histogram => {
                    if (node.payload != .buckets) return error.InvalidQuery;
                    const hp = state.plan.histogram.?;
                    for (node.payload.buckets) |src| {
                        if (src.key != .histogram) return error.InvalidQuery;
                        const hkey = src.key.histogram;
                        try hp.validatePartialBucket(hkey.index, hkey.key);
                        const dst = state.numbers.get(hkey.index) orelse blk: {
                            if (state.numbers.count() >= hp.options.max_buckets) return error.QueryTooComplex;
                            const created = try self.newBucket(state.request, .{ .histogram = hkey.key });
                            try state.numbers.put(self.allocator, hkey.index, created);
                            break :blk created;
                        };
                        try self.mergeBucket(dst, src);
                    }
                },
            }
        }
    }

    fn mergeBucket(self: *Reducer, dst: *ReduceBucket, src: Bucket) anyerror!void {
        try self.charge(1);
        dst.docs = std.math.add(u64, dst.docs, src.doc_count) catch return error.NumericOverflow;
        dst.values = std.math.add(u64, dst.values, src.value_count) catch return error.NumericOverflow;
        try self.mergeNodes(dst.children, src.children);
    }

    fn finish(self: *Reducer, states: []ReduceState) anyerror![]const model.Output {
        const output = try self.allocator.alloc(model.Output, states.len);
        for (output, states) |*result, *state| {
            const prior_parent = self.parent;
            self.parent = state.parent;
            defer self.parent = prior_parent;
            try self.charge(1);
            result.* = .{
                .name = try self.allocator.dupe(u8, state.request.name),
                .matched_docs = state.matched,
                .missing_docs = state.missing,
            };
            switch (state.request.kind) {
                .scripted_metric => {
                    result.scripted_metric = try state.scripted_metric.?.finish(self.allocator, self);
                    continue;
                },
                .cardinality => {
                    try self.charge(state.cardinality.?.registers.len);
                    result.cardinality = try state.cardinality.?.count();
                    result.cardinality_approximate = state.request.kind.cardinality.mode == .hll;
                    continue;
                },
                .stats => {
                    result.stats = try state.metric.finish();
                    continue;
                },
                .percentiles => {
                    result.percentiles = try finishStatePercentiles(self.allocator, state, self);
                    result.value_count = state.percentiles.?.count();
                    result.percentiles_approximate = state.request.kind.percentiles.mode == .tdigest;
                    continue;
                },
                .top_hits => |options| {
                    const hits = state.top_hits.items;
                    if (options.size == 0 or hits.len == 0) {
                        result.top_hits = &.{};
                        continue;
                    }
                    const ctx = field_order.Context{ .sorts = options.sorts };
                    try selection_mod.sortBy(TopHits.Hit, hits, .{ .budget = self, .ctx = ctx }, struct {
                        fn less(c: anytype, lhs: TopHits.Hit, rhs: TopHits.Hit) !bool {
                            try c.budget.charge(1);
                            const le = field_order.Entry{ .hit = .{ .segment_ord = lhs.segment_ord, .doc_id = lhs.doc_id, .score = lhs.score orelse 0 }, .values = lhs.sort_values };
                            const re = field_order.Entry{ .hit = .{ .segment_ord = rhs.segment_ord, .doc_id = rhs.doc_id, .score = rhs.score orelse 0 }, .values = rhs.sort_values };
                            return field_order.Context.compare(c.ctx, le, re) == .gt;
                        }
                    }.less);
                    const cap = try options.capacity();
                    const begin = @min(options.from, hits.len);
                    const end = @min(cap, hits.len);
                    result.top_hits = if (begin < end) try TopHits.cloneHits(self.allocator, hits[begin..end], self) else &.{};
                    continue;
                },
                else => {},
            }
            var selected: []*ReduceBucket = undefined;
            switch (state.request.kind) {
                .multi_terms, .composite => |options| {
                    selected = try self.allocator.alloc(*ReduceBucket, state.terms.count());
                    var it = state.terms.valueIterator();
                    var idx: usize = 0;
                    while (it.next()) |b| : (idx += 1) selected[idx] = b.*;
                    try selection_mod.sortBy(*ReduceBucket, selected, .{ .budget = self, .order = options.order }, struct {
                        fn less(ctx: anytype, lhs: *ReduceBucket, rhs: *ReduceBucket) !bool {
                            try ctx.budget.charge(1);
                            if (ctx.order == .count_desc and lhs.docs != rhs.docs) return lhs.docs > rhs.docs;
                            try ctx.budget.charge(@min(lhs.key.tuple.len, rhs.key.tuple.len));
                            return std.mem.lessThan(u8, lhs.key.tuple, rhs.key.tuple);
                        }
                    }.less);
                    selected = try sliceComposite(
                        *ReduceBucket,
                        self.allocator,
                        selected,
                        state.request,
                        options,
                        state.parent,
                        self.reduce_context.query_hash,
                        self.reduce_context.snapshot_hash,
                        result,
                        &self.cursor_usage,
                        self,
                    );
                },
                .terms, .facet => {
                    const options = if (state.request.kind == .terms) state.request.kind.terms else state.request.kind.facet.terms;
                    selected = try self.allocator.alloc(*ReduceBucket, state.terms.count());
                    var it = state.terms.valueIterator();
                    var idx: usize = 0;
                    while (it.next()) |b| : (idx += 1) selected[idx] = b.*;
                    if (options.metric_order) |order| {
                        const cidx = try findMetricChild(state.request, order);
                        for (selected) |b| {
                            try self.charge(1);
                            b.order_value = try orderValueFromState(self.allocator, &b.children[cidx], order, self);
                        }
                    }
                    try selection_mod.sortBy(*ReduceBucket, selected, .{ .budget = self, .options = options }, struct {
                        fn less(ctx: anytype, lhs: *ReduceBucket, rhs: *ReduceBucket) !bool {
                            try ctx.budget.charge(1);
                            const opts = ctx.options;
                            if (opts.metric_order) |metric| {
                                if (lhs.order_value == null or rhs.order_value == null) {
                                    if ((lhs.order_value == null) != (rhs.order_value == null)) return lhs.order_value != null;
                                } else {
                                    const cmp = compareOrderValue(lhs.order_value.?, rhs.order_value.?);
                                    if (cmp != .eq) return if (metric.direction == .asc) cmp == .lt else cmp == .gt;
                                }
                            }
                            const eff_ord = if (opts.metric_order != null) .key_asc else opts.order;
                            if (eff_ord == .count_desc and lhs.docs != rhs.docs) return lhs.docs > rhs.docs;
                            try ctx.budget.charge(@min(lhs.key.term.len, rhs.key.term.len));
                            return std.mem.lessThan(u8, lhs.key.term, rhs.key.term);
                        }
                    }.less);
                    const end = @min(options.limit, selected.len);
                    for (selected[end..]) |b| result.other_docs = std.math.add(u64, result.other_docs, b.docs) catch return error.NumericOverflow;
                    selected = selected[0..end];
                },
                .ranges, .filters, .nested => selected = state.fixed,
                .histogram => {
                    const before = state.histogram_work;
                    state.histogram_limit = @min(state.histogram_limit, before +| (self.options.max_work -| self.work));
                    var enumeration = try state.plan.histogram.?.enumerate(self.allocator, &state.numbers);
                    defer enumeration.deinit(self.allocator);
                    var ordered: std.ArrayList(*ReduceBucket) = .empty;
                    while (try enumeration.next(&state.numbers, &state.histogram_work, state.histogram_limit)) |bucket| {
                        const target = state.numbers.get(bucket.index) orelse try self.newBucket(state.request, .{ .histogram = bucket.key });
                        try ordered.append(self.allocator, target);
                    }
                    try self.chargeLocal(state.histogram_work - before);
                    selected = try ordered.toOwnedSlice(self.allocator);
                },
                else => unreachable,
            }
            const buckets = try self.allocator.alloc(model.Bucket, selected.len);
            for (buckets, selected) |*out_b, src_b| {
                try self.charge(1);
                out_b.* = .{
                    .key = src_b.key,
                    .doc_count = src_b.docs,
                    .value_count = src_b.values,
                    .children = try self.finish(src_b.children),
                };
            }
            result.buckets = buckets;
            if (state.plan.pipelines) |prepared| {
                const parent_scope = if (state.request.kind == .composite and state.parent != null)
                    Tuples.parentScope(state.request.name, state.request.kind.composite.sources, self.reduce_context.query_hash, state.parent)
                else
                    null;
                const pipelines = try prepared.run(self.allocator, buckets, parent_scope, self);
                result.pipelines = pipelines;
                try finalizeCompositePipelines(
                    self.allocator,
                    self.allocator,
                    state.request,
                    state.parent,
                    self.reduce_context.query_hash,
                    self.reduce_context.snapshot_hash,
                    buckets,
                    pipelines,
                    self,
                );
            }
        }
        return output;
    }
};

/// Reduce multiple disjoint partial trees (produced by `tree.collectPartialPrepared`)
/// and finalize once globally (including `histogram.enumerate`, `metric_order`, and `pipelines`).
pub fn reduceAndFinalize(
    allocator: std.mem.Allocator,
    schema: *const Schema,
    requests: []const model.Request,
    partials: []const []const Node,
    options: model.Options,
) !model.Result {
    return reduceAndFinalizeWithContext(allocator, schema, requests, partials, options, .{});
}

pub fn reduceAndFinalizeWithContext(
    allocator: std.mem.Allocator,
    schema: *const Schema,
    requests: []const model.Request,
    partials: []const []const Node,
    options: model.Options,
    context: ReduceContext,
) !model.Result {
    try model.validateOptions(options);
    var scope = execution_mod.Scope{ .cancelled = options.cancelled, .max_work = std.math.maxInt(usize), .local_only = true };
    if (options.cancelled != null) scope.enter();
    defer if (options.cancelled != null) scope.leave();
    try execution_mod.charge(1);

    const storage = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(storage);
    storage.* = std.heap.ArenaAllocator.init(allocator);
    errdefer storage.deinit();

    var memory = Budget{ .backing = storage.allocator(), .max_bytes = options.max_bytes };
    var reducer = Reducer{
        .allocator = memory.allocator(),
        .schema = schema,
        .options = options,
        .reduce_context = context,
    };
    return runReduce(&reducer, allocator, storage, requests, partials) catch |err|
        return if (err == error.OutOfMemory and memory.limited) error.QueryTooComplex else err;
}

fn runReduce(
    reducer: *Reducer,
    allocator: std.mem.Allocator,
    storage: *std.heap.ArenaAllocator,
    requests: []const model.Request,
    partials: []const []const Node,
) !model.Result {
    try reducer.prepare(requests, 1);
    const states = try reducer.initStates(requests);
    for (partials) |part| {
        try reducer.mergeNodes(states, part);
    }
    const outputs = try reducer.finish(states);
    var usage = reducer.cursor_usage.valueIterator();
    while (usage.next()) |used| if (!used.*) return error.StaleCursor;
    return .{ .allocator = allocator, .storage = storage, .aggregations = outputs };
}

test "aggregation partial multi-reader export merge finalize matches single-index aggregateTree" {
    const lib = @import("../root.zig");
    const TestIndex = @import("../testing/index.zig").Index;
    const a = std.testing.allocator;
    const io = std.testing.io;

    var combined = try TestIndex.init();
    defer combined.deinit();
    var shard1 = try TestIndex.init();
    defer shard1.deinit();
    var shard2 = try TestIndex.init();
    defer shard2.deinit();

    var def = Schema.init(a);
    defer def.deinit();
    _ = try def.addField(.{ .name = "cat", .type = .string, .fast = true });
    _ = try def.addField(.{ .name = "val", .type = .i64 });
    _ = try def.addField(.{ .name = "when", .type = .date });
    _ = try def.addField(.{ .name = "path", .type = .string, .fast = true });

    var w_all = try lib.IndexWriter.create(a, io, combined.path(), &def);
    defer w_all.deinit();
    var w1 = try lib.IndexWriter.create(a, io, shard1.path(), &def);
    defer w1.deinit();
    var w2 = try lib.IndexWriter.create(a, io, shard2.path(), &def);
    defer w2.deinit();

    const Row = struct { cat: []const u8, val: []const u8, when: []const u8, path: []const u8 };
    const rows = [_]Row{
        .{ .cat = "alpha", .val = "10", .when = "2024-01-10T10:00:00Z", .path = "/a/x" },
        .{ .cat = "alpha", .val = "30", .when = "2024-01-20T10:00:00Z", .path = "/a/y" },
        .{ .cat = "beta", .val = "20", .when = "2024-03-05T10:00:00Z", .path = "/b/x" },
        .{ .cat = "beta", .val = "40", .when = "2024-03-15T10:00:00Z", .path = "/b/y" },
        .{ .cat = "gamma", .val = "-5", .when = "2024-01-15T10:00:00Z", .path = "/a/x" },
    };
    for (rows, 0..) |r, idx| {
        const doc = schema_mod.Document{
            .fields = &.{
                .{ .field_id = 0, .value = r.cat },
                .{ .field_id = 1, .value = r.val },
                .{ .field_id = 2, .value = r.when },
                .{ .field_id = 3, .value = r.path },
            },
        };
        try w_all.addEncodedDocument(doc);
        if (idx % 2 == 0) try w1.addEncodedDocument(doc) else try w2.addEncodedDocument(doc);
    }
    try w_all.commit();
    try w1.commit();
    try w2.commit();

    var r_all = try lib.IndexReader.open(a, io, combined.path());
    defer r_all.deinit();
    var r1 = try lib.IndexReader.open(a, io, shard1.path());
    defer r1.deinit();
    var r2 = try lib.IndexReader.open(a, io, shard2.path());
    defer r2.deinit();

    const q = search_mod.Query{ .root = .match_all };
    var p_all = try r_all.prepare(a, q);
    defer p_all.deinit();
    var p1 = try r1.prepare(a, q);
    defer p1.deinit();
    var p2 = try r2.prepare(a, q);
    defer p2.deinit();

    const sm_inputs = [_]script_mod.Field{.{ .field = 1 }};
    const sm_init = [_]?f64{ 0, 0 };
    const sm_map = [_]script_mod.Program{
        .{ .code = &.{ .{ .input = 0 }, .{ .input = 2 }, .{ .constant = 0 }, .coalesce, .add } },
        .{ .code = &.{ .{ .input = 1 }, .{ .constant = 1 }, .add } },
    };
    const sm_red = [_]script_mod.Program{
        .{ .code = &.{ .{ .input = 0 }, .{ .input = 2 }, .add } },
        .{ .code = &.{ .{ .input = 1 }, .{ .input = 3 }, .add } },
    };
    const sm_fin = script_mod.Program{ .code = &.{ .{ .input = 0 }, .{ .input = 1 }, .div } };

    const month_children = [_]model.Request{
        .{ .name = "vstats", .field = 1, .kind = .{ .stats = .{ .extended = true } } },
    };
    const month_pipes = [_]Pipeline.Request{
        .{ .name = "cum_sum", .source = .{ .metric = .{ .child = "vstats", .metric = .sum } }, .operation = .cumulative_sum, .gap = .insert_zero },
        .{ .name = "total_sum", .source = .{ .metric = .{ .child = "vstats", .metric = .sum } }, .operation = .sum_bucket, .gap = .skip },
        .{ .name = "mov_avg", .source = .doc_count, .operation = .moving_average, .window = 2 },
    };
    const cat_children = [_]model.Request{
        .{ .name = "s", .field = 1, .kind = .{ .stats = .{ .extended = true } } },
        .{ .name = "p", .field = 1, .kind = .{ .percentiles = .{ .percents = &.{ 50, 95 }, .mode = .exact } } },
        .{ .name = "td", .field = 1, .kind = .{ .percentiles = .{ .percents = &.{ 50, 95 }, .mode = .tdigest, .compression = 20 } } },
        .{ .name = "c_exact", .field = 3, .kind = .{ .cardinality = .{ .mode = .exact } } },
        .{ .name = "c_hll", .field = 3, .kind = .{ .cardinality = .{ .mode = .hll, .precision = 10 } } },
        .{ .name = "sm", .kind = .{ .scripted_metric = .{
            .inputs = &sm_inputs,
            .initial = &sm_init,
            .map = &sm_map,
            .reduce = &sm_red,
            .finalize = sm_fin,
            .mergeable = true,
        } } },
    };
    const requests = [_]model.Request{
        .{ .name = "by_cat", .field = 0, .kind = .{ .terms = .{ .limit = 10, .metric_order = .{ .child = "s", .metric = .stddev_sample, .direction = .desc } } }, .children = &cat_children },
        .{ .name = "months", .field = 2, .kind = .{ .histogram = .{ .interval = .{ .calendar = .{ .unit = .month } }, .min_doc_count = 0 } }, .children = &month_children, .pipelines = &month_pipes },
        .{ .name = "facets", .field = 3, .kind = .{ .facet = .{ .root = "/", .depth = 1 } } },
        .{ .name = "ranges", .field = 1, .kind = .{ .ranges = &.{
            .{ .to = try ranges.parseBoundary(.i64, "20") },
            .{ .from = try ranges.parseBoundary(.i64, "20") },
        } } },
        .{ .name = "filters", .kind = .{ .filters = &.{
            .{ .name = "alpha_only", .query = .{ .root = .{ .term = .{ .field = 0, .term = "alpha" } } } },
            .{ .name = "all", .query = q },
        } } },
        .{ .name = "multi", .kind = .{ .multi_terms = .{ .sources = &.{ .{ .field = 0 }, .{ .field = 3 } }, .size = 10 } } },
    };

    var expected = try r_all.aggregateTreePrepared(a, &p_all, &requests, .{});
    defer expected.deinit();

    var part1 = try r1.aggregateTreePartialPrepared(a, &p1, &requests, .{});
    defer part1.deinit();
    var part2 = try r2.aggregateTreePartialPrepared(a, &p2, &requests, .{});
    defer part2.deinit();

    var actual = try reduceAndFinalize(a, &def, &requests, &.{ part1.nodes, part2.nodes }, .{});
    defer actual.deinit();

    try std.testing.expectEqual(expected.aggregations.len, actual.aggregations.len);
    // by_cat: exact order & extended stats, exact percentiles, exact+hll cardinality, scripted_metric
    try std.testing.expectEqual(expected.aggregations[0].buckets.len, actual.aggregations[0].buckets.len);
    for (expected.aggregations[0].buckets, actual.aggregations[0].buckets) |eb, ab| {
        try std.testing.expectEqualStrings(eb.key.term, ab.key.term);
        try std.testing.expectEqual(eb.doc_count, ab.doc_count);
        try std.testing.expectEqualDeep(eb.children[0].stats, ab.children[0].stats);
        try std.testing.expectEqualDeep(eb.children[1].percentiles, ab.children[1].percentiles);
        try std.testing.expectEqual(eb.children[2].value_count, ab.children[2].value_count);
        try std.testing.expectEqual(eb.children[3].cardinality, ab.children[3].cardinality);
        try std.testing.expectEqual(eb.children[4].cardinality, ab.children[4].cardinality);
        try std.testing.expectEqualDeep(eb.children[5].scripted_metric, ab.children[5].scripted_metric);
    }
    // months calendar histogram (Jan, Feb empty, Mar) + pipelines
    try std.testing.expectEqual(@as(usize, 3), actual.aggregations[1].buckets.len);
    try std.testing.expectEqualDeep(expected.aggregations[1].buckets, actual.aggregations[1].buckets);
    try std.testing.expectEqualDeep(expected.aggregations[1].pipelines, actual.aggregations[1].pipelines);
    // facets, ranges, filters, multi_terms exact parity
    try std.testing.expectEqualDeep(expected.aggregations[2].buckets, actual.aggregations[2].buckets);
    try std.testing.expectEqualDeep(expected.aggregations[3].buckets, actual.aggregations[3].buckets);
    try std.testing.expectEqualDeep(expected.aggregations[4].buckets, actual.aggregations[4].buckets);
    try std.testing.expectEqualDeep(expected.aggregations[5].buckets, actual.aggregations[5].buckets);

    // Unified HLL precision: 15 rejected
    const bad_hll = [_]model.Request{.{ .name = "bad", .field = 0, .kind = .{ .cardinality = .{ .mode = .hll, .precision = 15 } } }};
    try std.testing.expectError(error.InvalidQuery, r1.aggregateTreePartialPrepared(a, &p1, &bad_hll, .{}));

    // Composite 2-pass discovery across disjoint readers
    const qhash: [32]u8 = @splat(0x42);
    const comp_req = [_]model.Request{.{
        .name = "comp",
        .kind = .{ .composite = .{ .sources = &.{.{ .field = 0 }}, .size = 2 } },
        .children = &.{.{ .name = "s", .field = 1, .kind = .{ .stats = .{} } }},
    }};
    var d1 = try r1.discoverCompositeKeysPrepared(a, &p1, &comp_req, 1, .{ .query_hash_override = qhash, .ignore_cursor_snapshot = true });
    defer d1.deinit();
    var d2 = try r2.discoverCompositeKeysPrepared(a, &p2, &comp_req, 1, .{ .query_hash_override = qhash, .ignore_cursor_snapshot = true });
    defer d2.deinit();
    try std.testing.expectEqual(@as(usize, 1), d1.entries.len);
    try std.testing.expectEqual(@as(usize, 1), d2.entries.len);
    try std.testing.expectEqualSlices(u8, &d1.entries[0].scope, &d2.entries[0].scope);
}

test "ZS-364 partial composite pagination, top_hits merge, histogram validation, empty-segment scripted_metric, and multi-string tuple dedup" {
    const lib = @import("../root.zig");
    const TestIndex = @import("../testing/index.zig").Index;
    const a = std.testing.allocator;
    const io = std.testing.io;

    var fx1 = try TestIndex.init();
    defer fx1.deinit();
    var fx2 = try TestIndex.init();
    defer fx2.deinit();

    var def = Schema.init(a);
    defer def.deinit();
    _ = try def.addField(.{ .name = "tag", .type = .string, .fast = true, .multi_valued = true });
    _ = try def.addField(.{ .name = "n", .type = .u64 });

    var w1 = try lib.IndexWriter.create(a, io, fx1.path(), &def);
    defer w1.deinit();
    try w1.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "a" }, .{ .field_id = 0, .value = "a" }, .{ .field_id = 1, .value = "10" } } });
    try w1.flushSegment();
    try w1.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "b" }, .{ .field_id = 1, .value = "30" } } });
    try w1.commit();

    var w2 = try lib.IndexWriter.create(a, io, fx2.path(), &def);
    defer w2.deinit();
    try w2.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "c" }, .{ .field_id = 1, .value = "20" } } });
    try w2.commit();

    var r1 = try lib.IndexReader.open(a, io, fx1.path());
    defer r1.deinit();
    var r2 = try lib.IndexReader.open(a, io, fx2.path());
    defer r2.deinit();

    const q = search_mod.Query{ .root = .match_all };
    var p1 = try r1.prepare(a, q);
    defer p1.deinit();
    var p2 = try r2.prepare(a, q);
    defer p2.deinit();

    // 1. Multi-valued string tuple dedup: doc 0 has ["a", "a"] -> doc_count must be 1, not 2.
    const multi_req = [_]model.Request{.{
        .name = "mt",
        .kind = .{ .multi_terms = .{ .sources = &.{.{ .field = 0 }}, .size = 10 } },
    }};
    var mt_res = try r1.aggregateTreePrepared(a, &p1, &multi_req, .{});
    defer mt_res.deinit();
    try std.testing.expectEqual(@as(usize, 2), mt_res.aggregations[0].buckets.len);
    try std.testing.expectEqual(@as(u64, 1), mt_res.aggregations[0].buckets[0].doc_count);

    // 2. scripted_metric with non-zero initial across empty segment matches single-pass.
    const sm_init = [_]?f64{10};
    const sm_map = [_]script_mod.Program{.{ .code = &.{ .{ .input = 0 }, .{ .input = 1 }, .add } }};
    const sm_red = [_]script_mod.Program{.{ .code = &.{ .{ .input = 0 }, .{ .input = 1 }, .add } }};
    const sm_fin = script_mod.Program{ .code = &.{.{ .input = 0 }} };
    const sm_req = [_]model.Request{.{
        .name = "sm",
        .kind = .{ .scripted_metric = .{
            .inputs = &.{.{ .field = 1 }},
            .initial = &sm_init,
            .map = &sm_map,
            .reduce = &sm_red,
            .finalize = sm_fin,
            .mergeable = true,
        } },
    }};
    const only_b = search_mod.Query{ .root = .{ .term = .{ .field = 0, .term = "b" } } };
    var p_b = try r1.prepare(a, only_b);
    defer p_b.deinit();
    var sm_single = try r1.aggregateTreePrepared(a, &p_b, &sm_req, .{});
    defer sm_single.deinit();
    var sm_seg = try r1.aggregateTreePrepared(a, &p_b, &sm_req, .{ .segment_partials = true });
    defer sm_seg.deinit();
    var sm_par = try r1.aggregateTreePrepared(a, &p_b, &sm_req, .{ .parallel_workers = 2 });
    defer sm_par.deinit();
    try std.testing.expectEqual(@as(f128, 40), sm_single.aggregations[0].scripted_metric.?.value.?);
    try std.testing.expectEqual(sm_single.aggregations[0].scripted_metric.?.value, sm_seg.aggregations[0].scripted_metric.?.value);
    try std.testing.expectEqual(sm_single.aggregations[0].scripted_metric.?.value, sm_par.aggregations[0].scripted_metric.?.value);

    // 3. partial.reduceAndFinalize: composite pagination + .paged_prefix pipeline + top_hits with from > 0.
    const comp_pipes = [_]Pipeline.Request{.{ .name = "cum", .source = .doc_count, .operation = .cumulative_sum }};
    var page1_reqs = [_]model.Request{
        .{ .name = "comp", .kind = .{ .composite = .{ .sources = &.{.{ .field = 0 }}, .size = 2 } }, .pipelines = &comp_pipes },
        .{ .name = "th", .kind = .{ .top_hits = .{ .sorts = &.{.{ .field = 1, .kind = .numeric, .desc = true }}, .fields = &.{1}, .from = 1, .size = 2 } } },
    };
    var part1 = try r1.aggregateTreePartialPrepared(a, &p1, &page1_reqs, .{ .ignore_cursor_snapshot = true });
    defer part1.deinit();
    var part2 = try r2.aggregateTreePartialPrepared(a, &p2, &page1_reqs, .{ .ignore_cursor_snapshot = true });
    defer part2.deinit();
    var reduced1 = try reduceAndFinalize(a, &def, &page1_reqs, &.{ part1.nodes, part2.nodes }, .{});
    defer reduced1.deinit();
    try std.testing.expectEqual(@as(usize, 2), reduced1.aggregations[0].buckets.len);
    try std.testing.expect(reduced1.aggregations[0].next != null);
    try std.testing.expectEqual(@as(u64, 1), reduced1.aggregations[0].other_docs);
    try std.testing.expect(reduced1.aggregations[0].pipelines[0].scope == .paged_prefix);
    // top_hits descending on n=[30, 20, 10] with from=1, size=2 -> [20, 10]
    try std.testing.expectEqual(@as(usize, 2), reduced1.aggregations[1].top_hits.?.len);
    try std.testing.expectEqual(@as(u64, 20), reduced1.aggregations[1].top_hits.?[0].fields[0].values[0].numeric);
    try std.testing.expectEqual(@as(u64, 10), reduced1.aggregations[1].top_hits.?[1].fields[0].values[0].numeric);

    // Page 2 using `after` cursor from page 1 + pipeline continuation.
    var page2_pipes = [_]Pipeline.Request{.{
        .name = "cum",
        .source = .doc_count,
        .operation = .cumulative_sum,
        .continuation = reduced1.aggregations[0].pipelines[0].state,
    }};
    const page2_reqs = [_]model.Request{.{
        .name = "comp",
        .kind = .{ .composite = .{ .sources = &.{.{ .field = 0 }}, .size = 2, .after = reduced1.aggregations[0].next.? } },
        .pipelines = &page2_pipes,
    }};
    var reduced2 = try reduceAndFinalize(a, &def, &page2_reqs, &.{ part1.nodes[0..1], part2.nodes[0..1] }, .{});
    defer reduced2.deinit();
    try std.testing.expectEqual(@as(usize, 1), reduced2.aggregations[0].buckets.len);
    try std.testing.expect(reduced2.aggregations[0].next == null);
    try std.testing.expectEqual(@as(f128, 3), reduced2.aggregations[0].pipelines[0].values[0].?);

    // 4. Reject invalid partial histogram key, out-of-hard_bounds bucket, leaf pipelines, and cancelled entry.
    const hist_req = [_]model.Request{.{
        .name = "h",
        .field = 1,
        .kind = .{ .histogram = .{ .interval = .{ .integer = .{ .width = 10 } }, .hard_bounds = .{ .min = 10, .max = 20 } } },
    }};
    const bad_key_part = [_]Node{.{ .name = "h", .matched_docs = 1, .missing_docs = 0, .payload = .{ .buckets = &.{.{ .key = .{ .histogram = .{ .index = 1, .key = .{ .integer = 999 } } }, .doc_count = 1, .value_count = 1 }} } }};
    try std.testing.expectError(error.InvalidQuery, reduceAndFinalize(a, &def, &hist_req, &.{&bad_key_part}, .{}));
    const oob_part = [_]Node{.{ .name = "h", .matched_docs = 1, .missing_docs = 0, .payload = .{ .buckets = &.{.{ .key = .{ .histogram = .{ .index = 3, .key = .{ .integer = 30 } } }, .doc_count = 1, .value_count = 1 }} } }};
    try std.testing.expectError(error.InvalidQuery, reduceAndFinalize(a, &def, &hist_req, &.{&oob_part}, .{}));
    const bad_leaf_pipe = [_]model.Request{.{ .name = "s", .field = 1, .kind = .{ .stats = .{} }, .pipelines = &comp_pipes }};
    try std.testing.expectError(error.InvalidQuery, reduceAndFinalize(a, &def, &bad_leaf_pipe, &.{}, .{}));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, reduceAndFinalize(a, &def, &hist_req, &.{}, .{ .cancelled = &cancelled }));

    // 5. `ZS-389`: `reduceAndFinalizeWithContext` validates cursor/continuation context & unused parent cursors,
    //    and `collectPartialPrepared` honors `ignore_cursor_snapshot` for pipeline continuations (including `.filters` children).
    const other_snap: [32]u8 = @splat(0xEE);
    try std.testing.expectError(error.StaleCursor, reduceAndFinalizeWithContext(a, &def, &page2_reqs, &.{ part1.nodes[0..1], part2.nodes[0..1] }, .{}, .{ .snapshot_hash = other_snap }));
    var p2_partial = try r1.aggregateTreePartialPrepared(a, &p1, &page2_reqs, .{ .ignore_cursor_snapshot = true });
    defer p2_partial.deinit();
    try std.testing.expectEqual(@as(usize, 1), p2_partial.nodes.len);

    // Composite with `.filters` child + pipeline continuation must produce matching `plan` hash across
    // `reduceAndFinalize` and page-2 `aggregateTreePartialPrepared(.ignore_cursor_snapshot = true)`.
    const filter_child = [_]model.Request{.{
        .name = "flt",
        .kind = .{ .filters = &.{.{ .name = "hi", .query = .{ .root = .{ .term = .{ .field = 0, .term = "a" } } } }} },
    }};
    const flt_comp_p1_reqs = [_]model.Request{.{
        .name = "comp_flt",
        .kind = .{ .composite = .{ .sources = &.{.{ .field = 0 }}, .size = 2 } },
        .children = &filter_child,
        .pipelines = &comp_pipes,
    }};
    var flt_part1 = try r1.aggregateTreePartialPrepared(a, &p1, &flt_comp_p1_reqs, .{ .ignore_cursor_snapshot = true });
    defer flt_part1.deinit();
    var flt_part2 = try r2.aggregateTreePartialPrepared(a, &p2, &flt_comp_p1_reqs, .{ .ignore_cursor_snapshot = true });
    defer flt_part2.deinit();
    var flt_red1 = try reduceAndFinalize(a, &def, &flt_comp_p1_reqs, &.{ flt_part1.nodes, flt_part2.nodes }, .{});
    defer flt_red1.deinit();
    const flt_p2_pipes = [_]Pipeline.Request{.{
        .name = "cum",
        .source = .doc_count,
        .operation = .cumulative_sum,
        .continuation = flt_red1.aggregations[0].pipelines[0].state,
    }};
    const flt_comp_p2_reqs = [_]model.Request{.{
        .name = "comp_flt",
        .kind = .{ .composite = .{ .sources = &.{.{ .field = 0 }}, .size = 2, .after = flt_red1.aggregations[0].next.? } },
        .children = &filter_child,
        .pipelines = &flt_p2_pipes,
    }};
    var flt_p2_partial = try r1.aggregateTreePartialPrepared(a, &p1, &flt_comp_p2_reqs, .{ .ignore_cursor_snapshot = true });
    defer flt_p2_partial.deinit();
    try std.testing.expectEqual(@as(usize, 1), flt_p2_partial.nodes.len);

    // Unused `after_by_parent` cursor MUST fail closed with `error.StaleCursor`.
    const fake_parent: [32]u8 = @splat(0x77);
    const parent_sources = [_]Tuples.Source{.{ .field = 0 }};
    const unused_cursor = [_]Tuples.Cursor{.{
        .snapshot = @splat(0),
        .scope = Tuples.parentScope("sub", &parent_sources, @splat(0), fake_parent),
        .parent = fake_parent,
        .key_hex = reduced1.aggregations[0].next.?.key_hex,
    }};
    const nested_children = [_]model.Request{.{
        .name = "sub",
        .kind = .{ .composite = .{ .sources = &parent_sources, .size = 2, .after_by_parent = &unused_cursor } },
    }};
    const nested_reqs = [_]model.Request{.{
        .name = "outer",
        .field = 0,
        .kind = .{ .terms = .{ .limit = 5 } },
        .children = &nested_children,
    }};
    try std.testing.expectError(error.StaleCursor, reduceAndFinalize(a, &def, &nested_reqs, &.{}, .{}));

    // `terms.shard_size == 0` must be rejected by Reducer.prepare just like local tree validation.
    const bad_terms_reqs = [_]model.Request{.{
        .name = "bad_terms",
        .field = 0,
        .kind = .{ .terms = .{ .limit = 5, .shard_size = 0 } },
    }};
    try std.testing.expectError(error.InvalidQuery, reduceAndFinalize(a, &def, &bad_terms_reqs, &.{}, .{}));
}

