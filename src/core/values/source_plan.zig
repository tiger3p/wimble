//! Internal owner-scoped value bindings. Not re-exported by the library facade.
//! Preparation owns JSON path bytes; each document iterator owns only its row
//! position and borrows the snapshot. No mutable cursor/budget lives in a plan.
const allocation_test_mod = @import("../testing/allocations.zig");
const schema_mod = @import("../model/schema.zig");
const binding_mod = @import("../query/prepare/value_binding.zig");
const json_source = @import("../json/source.zig");
const spatial_source = @import("../spatial/source.zig");
const segment_mod = @import("../index/read/segment_reader.zig");
const selection = @import("selection.zig");
const field_order = @import("../query/collect/field_order.zig");
// Test-only module dependencies.
const test_index = @import("../testing/index.zig");
const lib_mod = @import("../root.zig");
const std = @import("std");

const A = std.mem.Allocator;
const Schema = schema_mod.Schema;
const Segment = segment_mod.SegmentReader;
const JsonBinding = binding_mod.JsonBinding;
const SpatialBinding = binding_mod.SpatialBinding;
pub const Value = spatial_source.Value;

/// Construct only with prepare, in an arena that outlives all joined consumers.
/// The native case records type for scalar consumers, but does not wrap native
/// numeric/string collector cursors or change their access/selection policy.
const Data = struct {
    field: u16,
    kind: schema_mod.FieldType,
    projection: union(enum) {
        native,
        json: json_source.Plan,
        spatial: spatial_source.Plan,
    },
};

/// Opaque, immutable capability: public checked adapters may accept a plan
/// without making a caller-constructible trusted struct part of their surface.
pub const Prepared = opaque {
    fn data(self: *const Prepared) *const Data {
        return @ptrCast(@alignCast(self));
    }
    pub fn field(self: *const Prepared) u16 {
        return self.data().field;
    }
    pub fn kind(self: *const Prepared) schema_mod.FieldType {
        return self.data().kind;
    }
    pub fn isProjected(self: *const Prepared) bool {
        return self.data().projection != .native;
    }
    pub fn iterator(self: *const Prepared, a: A, segment: *Segment, doc: u32, budget: anytype) !Iterator {
        return switch (self.data().projection) {
            .native => error.InvalidQuery,
            .json => .{ .json = try (&self.data().projection.json).iterator(a, segment, doc, self.field(), budget) },
            .spatial => |*plan| .{ .spatial = try plan.iterator(a, segment, doc, self.field(), budget) },
        };
    }
    pub fn selectNumeric(self: *const Prepared, a: A, segment: *Segment, doc: u32, selector: selection.Selector, budget: anytype) !?u64 {
        if (self.data().projection == .native) {
            const row = try segment.numericRow(self.field(), doc);
            try budget.charge(row.len());
            return row.select(selector);
        }
        var it = try self.iterator(a, segment, doc, budget);
        var selected: selection.ValueSelector(u64) = .{};
        defer selected.deinit(a);
        while (try it.next(budget)) |v| {
            if (v != .numeric) return error.NotNumericField;
            try selected.add(a, selector, v.numeric);
        }
        return selected.finish(selector, budget);
    }
    pub fn sortValue(self: *const Prepared, a: A, segment: *Segment, doc: u32, spec: field_order.SortSpec, budget: anytype) !field_order.SortValue {
        if (spec.kind != .string) {
            const n = try self.selectNumeric(a, segment, doc, spec.selector, budget);
            return .{ .present = n != null, .encoded = n orelse 0 };
        }
        var it = try self.iterator(a, segment, doc, budget);
        var selected: selection.ValueSelector([]const u8) = .{};
        defer selected.deinit(a);
        while (try it.next(budget)) |v| {
            if (v != .text) return error.NotStringFastField;
            try budget.charge(v.text.len);
            try selected.add(a, spec.selector, v.text);
        }
        const text = try selected.finish(spec.selector, budget);
        return .{ .present = text != null, .text = text orelse "", .encoded = 0 };
    }
};

/// a must be the execution or prepared owner's arena (also on failure). All
/// returned path/descriptor bytes die with that owner after joined consumers
/// finish; the immutable plan contains no cursor, budget, or cache state.
pub fn prepare(a: A, schema: *const Schema, fid: u16, json: ?JsonBinding, spatial: ?SpatialBinding, budget: anytype) !*const Prepared {
    const data = try resolve(a, schema, fid, json, spatial, budget);
    errdefer if (data.projection == .json) data.projection.json.deinit(a);
    return owned(a, data);
}
fn resolve(a: A, schema: *const Schema, fid: u16, json: ?JsonBinding, spatial: ?SpatialBinding, budget: anytype) !Data {
    if (json) |binding| {
        if (spatial != null) return error.InvalidQuery;
        const plan = try json_source.Plan.prepare(a, schema, fid, binding, budget);
        return .{ .field = fid, .kind = plan.kind(), .projection = .{ .json = plan } };
    }
    if (spatial) |binding| {
        const plan = try spatial_source.Plan.prepare(schema, fid, binding);
        return .{ .field = fid, .kind = plan.kind(), .projection = .{ .spatial = plan } };
    }
    const logical = try binding_mod.field(schema, fid, null, null);
    return .{ .field = fid, .kind = logical.type, .projection = .native };
}

fn owned(a: A, data: Data) !*const Prepared {
    const result = try a.create(Data);
    result.* = data;
    return @ptrCast(result);
}

const FieldBinding = struct { source: *const Prepared, selector: selection.Selector };
const FieldsData = struct { bindings: []const FieldBinding };
const empty_fields = FieldsData{ .bindings = &.{} };
/// Numeric field inputs, separate from any expression/program or mutable state.
/// A metric collector can fill its own bindings directly from this capability.
pub const Fields = opaque {
    fn data(self: *const Fields) *const FieldsData {
        return @ptrCast(@alignCast(self));
    }
    pub fn count(self: *const Fields) usize {
        return self.data().bindings.len;
    }
    pub fn at(self: *const Fields, index: usize) !*const FieldBinding {
        if (index >= self.count()) return error.InvalidScript;
        return &self.data().bindings[index];
    }
};
pub fn prepareFields(a: A, schema: *const Schema, inputs: anytype, budget: anytype) !*const Fields {
    if (inputs.len > 64) return error.InvalidScript;
    if (inputs.len == 0) return @ptrCast(&empty_fields);
    const bindings = try a.alloc(FieldBinding, inputs.len);
    for (inputs, bindings) |input, *binding| {
        const source = try prepare(a, schema, input.field, input.json, input.spatial, budget);
        if (!source.kind().isNumeric()) return error.NotNumericField;
        binding.* = .{ .source = source, .selector = input.selector };
    }
    const result = try a.create(FieldsData);
    result.* = .{ .bindings = bindings };
    return @ptrCast(result);
}

/// No allocation for ordinary sorts. The aligned optional array exists only
/// when a projected key is requested; consumers keep native keys on direct paths.
pub fn prepareSorts(a: A, schema: *const Schema, sorts: []const field_order.SortSpec, budget: anytype) ![]const ?*const Prepared {
    var projected = false;
    for (sorts) |spec| if (spec.json != null or spec.spatial != null) {
        projected = true;
        break;
    };
    if (!projected) return &.{};
    const sources = try a.alloc(?*const Prepared, sorts.len);
    @memset(sources, null);
    for (sorts, sources) |spec, *source| if (spec.json != null or spec.spatial != null) {
        source.* = try prepare(a, schema, spec.field, spec.json, spec.spatial, budget);
    };
    return sources;
}

pub const Iterator = union(enum) {
    json: json_source.Iterator,
    spatial: spatial_source.Iterator,
    pub fn next(it: *@This(), budget: anytype) !?Value {
        switch (it.*) {
            .spatial => |*i| return i.next(budget),
            .json => |*i| while (try i.next(budget)) |v| {
                if (i.valueType() == .string) {
                    if (v == .string) return .{ .text = v.string };
                } else if (try JsonBinding.numericType(i.valueType(), v)) |n| return .{ .numeric = n };
            },
        }
        return null;
    }
};

test "prepared value paths own request bytes preserve row budgets and survive scratch resets" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try test_index.Index.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "meta", .type = .json, .json_options = .{ .expand_dots = true } });
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    for ([_][]const u8{ "{\"a\":{\"n\":[3,1,3,2]}}", "{}" }) |json| {
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = json }} });
        try writer.flushSegment();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, fixture.path());
    defer reader.deinit();
    const Budget = struct {
        work: usize = 0,
        limit: usize = std.math.maxInt(usize),
        cancelled: bool = false,
        pub fn charge(self: *@This(), n: usize) !void {
            if (self.cancelled) return error.SearchCancelled;
            if (n > self.limit -| self.work) return error.QueryTooComplex;
            self.work += n;
        }
    };
    var request = std.heap.ArenaAllocator.init(a);
    defer request.deinit();
    var part = [_]u8{ 'a', '.', 'n' };
    const path = [_][]const u8{&part};
    var preparation = Budget{};
    const source = try prepare(request.allocator(), &reader.schema, 0, .{ .path = &path, .type = .u64 }, null, &preparation);
    try std.testing.expectEqual(@as(usize, 4), preparation.work);
    @memset(&part, 'x');
    var left_budget = Budget{};
    var right_budget = Budget{};
    var left = try source.iterator(request.allocator(), &reader.segments[0], 0, &left_budget);
    var right = try source.iterator(request.allocator(), &reader.segments[0], 0, &right_budget);
    try std.testing.expectEqual(@as(u64, 3), (try left.next(&left_budget)).?.numeric);
    try std.testing.expectEqual(@as(u64, 3), (try right.next(&right_budget)).?.numeric);
    try std.testing.expectEqual(@as(u64, 1), (try left.next(&left_budget)).?.numeric);
    try std.testing.expectEqual(@as(u64, 1), (try right.next(&right_budget)).?.numeric);
    for (0..3) |_| for (reader.segments, 0..) |_, ord| {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var row_budget = Budget{};
        const actual = try source.selectNumeric(scratch.allocator(), &reader.segments[ord], 0, .middle_min, &row_budget);
        try std.testing.expectEqual(if (ord == 0) @as(?u64, 2) else null, actual);
    };
    var cancelled = Budget{ .cancelled = true };
    // Even an absent value must poll after preparation instead of silently
    // losing the cancellation checkpoint formerly supplied by path charging.
    try std.testing.expectError(error.SearchCancelled, source.iterator(request.allocator(), &reader.segments[1], 0, &cancelled));
    var short = Budget{ .limit = 3 };
    try std.testing.expectError(error.QueryTooComplex, prepare(request.allocator(), &reader.schema, 0, .{ .path = &.{"a.n"}, .type = .u64 }, null, &short));
    short = .{ .limit = 0 };
    try std.testing.expectError(error.QueryTooComplex, source.selectNumeric(request.allocator(), &reader.segments[0], 0, .min, &short));

    const sorts = [_]field_order.SortSpec{.{ .field = 0, .selector = .middle_min, .json = .{ .path = &.{"a.n"}, .type = .u64 } }};
    const all: zs.search.Query = .{ .root = .match_all };
    var first = try reader.searchOwned(a, all, &sorts, 1, null, .{});
    defer first.deinit();
    try std.testing.expectEqual(@as(u32, 0), first.page.hits[0].segment_ord);
    try std.testing.expectEqual(@as(u64, 2), first.page.next.?.values[0].encoded);
    var next = try reader.searchOwned(a, all, &sorts, 1, first.page.next, .{});
    defer next.deinit();
    try std.testing.expectEqual(@as(u32, 1), next.page.hits[0].segment_ord);
    const Failures = struct {
        fn factory(allocator: A, definition: *const Schema) !void {
            // Inspect the private ownership graph so every allocation, including
            // the descriptor after encoded_path, can fail independently. This
            // test cleanup does not expose a general allocator API to callers.
            var budget = Budget{};
            const prepared = try prepare(allocator, definition, 0, .{ .path = &.{"a.n"}, .type = .u64 }, null, &budget);
            const data = prepared.data();
            data.projection.json.deinit(allocator);
            allocator.destroy(data);
        }
        fn requestRun(allocator: A, r: *const zs.IndexReader, order: []const field_order.SortSpec) !void {
            var result = try r.searchOwned(allocator, .{ .root = .match_all }, order, 1, null, .{});
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failures.factory, .{&reader.schema});
    try allocation_test_mod.checkAllFailures(a, Failures.requestRun, .{ &reader, &sorts });
}
