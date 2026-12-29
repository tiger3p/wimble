//! Internal request-owned scripted metric. Immutable map/reduce/finalize proofs
//! and field policies are shared; every bucket/worker owns its state separately.
const script = @import("bindings.zig");
const program_mod = @import("program.zig");
const schema_mod = @import("../model/schema.zig");
const segment_mod = @import("../index/read/segment_reader.zig");
const source_plan = @import("../values/source_plan.zig");
const std = @import("std");

pub fn validateInputs(plan: script.Metric, definition: *const schema_mod.Schema, needs_reduce: bool, budget: anytype) !usize {
    const n = plan.initial.len;
    if (n == 0 or n > 16 or plan.inputs.len > 64 - n or plan.map.len != n or (plan.reduce.len != 0 and plan.reduce.len != n)) return error.InvalidScript;
    if (needs_reduce and !plan.mergeable) return error.NonMergeableScript;
    if (plan.mergeable and plan.reduce.len != n) return error.InvalidScript;
    for (plan.initial) |value| {
        try budget.charge(1);
        if (value) |x| if (!std.math.isFinite(x)) return error.InvalidScript;
    }
    for (plan.inputs) |input| {
        try budget.charge(1);
        try script.validateField(definition, input, budget);
    }
    return n;
}

const Data = struct {
    fields: *const source_plan.Fields,
    initial: [16]?f128 = @splat(null),
    map: []const *const program_mod.Prepared,
    reduce: []const *const program_mod.Prepared,
    finalize: *const program_mod.Prepared,
    mergeable: bool,
};
pub const Prepared = opaque {
    fn data(self: *const Prepared) *const Data {
        return @ptrCast(@alignCast(self));
    }
};
/// The caller's arena owns the complete plan and cleans partial failures too.
/// Validation charge/order matches raw validation followed by field preparation.
pub fn prepare(a: std.mem.Allocator, definition: *const schema_mod.Schema, raw: script.Metric, needs_reduce: bool, budget: anytype) !*const Prepared {
    const n = try validateInputs(raw, definition, needs_reduce, budget);
    const map = try a.alloc(*const program_mod.Prepared, raw.map.len);
    for (raw.map, map) |program, *out| out.* = try program_mod.prepare(a, program, n + raw.inputs.len, budget);
    const reduce = try a.alloc(*const program_mod.Prepared, raw.reduce.len);
    for (raw.reduce, reduce) |program, *out| out.* = try program_mod.prepare(a, program, n * 2, budget);
    const finalize = try program_mod.prepare(a, raw.finalize, n, budget);
    const fields = try source_plan.prepareFields(a, definition, raw.inputs, budget);
    const result = try a.create(Data);
    result.* = .{ .fields = fields, .map = map, .reduce = reduce, .finalize = finalize, .mergeable = raw.mergeable };
    for (raw.initial, result.initial[0..n]) |value, *out| out.* = if (value) |x| x else null;
    return @ptrCast(result);
}

/// Fill the consumer's binding stack directly. Source plans contain no candidate
/// value cache; decoded values and missingness belong to this document only.
pub fn readInputs(a: std.mem.Allocator, segment: *segment_mod.SegmentReader, doc: u32, fields: *const source_plan.Fields, output: []?f128, budget: anytype) !bool {
    if (output.len != fields.count()) return error.InvalidScript;
    var missing = false;
    for (output, 0..) |*out, index| {
        try budget.charge(1);
        const input = try fields.at(index);
        const encoded = try input.source.selectNumeric(a, segment, doc, input.selector, budget);
        out.* = if (encoded) |value| try script.decode(input.source.kind(), value) else null;
        missing = missing or out.* == null;
    }
    return missing;
}

pub const Collector = struct {
    plan: *const Prepared,
    values: [16]?f128,

    pub fn init(plan: *const Prepared) Collector {
        return .{ .plan = plan, .values = plan.data().initial };
    }
    pub fn collect(self: *Collector, a: std.mem.Allocator, segment: *segment_mod.SegmentReader, doc: u32, budget: anytype) !bool {
        const plan = self.plan.data();
        const n = plan.map.len;
        var bindings: [64]?f128 = undefined;
        @memcpy(bindings[0..n], self.values[0..n]);
        const missing = try readInputs(a, segment, doc, plan.fields, bindings[n..][0..plan.fields.count()], budget);
        try program_mod.applyAll(plan.map, self.values[0..n], bindings[0 .. n + plan.fields.count()], budget);
        return missing;
    }
    pub fn merge(self: *Collector, right: *const Collector, budget: anytype) !void {
        const plan = self.plan.data();
        if (!plan.mergeable) return error.NonMergeableScript;
        if (self.plan != right.plan) return error.InvalidScript;
        const n = plan.map.len;
        var bindings: [32]?f128 = undefined;
        @memcpy(bindings[0..n], self.values[0..n]);
        @memcpy(bindings[n .. n * 2], right.values[0..n]);
        try program_mod.applyAll(plan.reduce, self.values[0..n], bindings[0 .. n * 2], budget);
    }
    pub fn scalar(self: *const Collector, budget: anytype) !?f128 {
        const plan = self.plan.data();
        return plan.finalize.run(self.values[0..plan.map.len], budget);
    }
    pub fn finish(self: *const Collector, a: std.mem.Allocator, budget: anytype) !script.MetricResult {
        return .{ .value = try self.scalar(budget), .state = try a.dupe(?f128, self.values[0..self.plan.data().map.len]) };
    }
    pub fn exportPartial(self: *const Collector, a: std.mem.Allocator, budget: anytype) ![]const ?f128 {
        const n = self.plan.data().map.len;
        try budget.charge(1 + n);
        return a.dupe(?f128, self.values[0..n]);
    }
    pub fn loadPartial(self: *Collector, state: []const ?f128) !void {
        const n = self.plan.data().map.len;
        if (state.len != n) return error.InvalidScript;
        for (state) |v| if (v) |x| if (!std.math.isFinite(x)) return error.InvalidScript;
        @memcpy(self.values[0..n], state);
    }
    pub fn mergePartial(self: *Collector, state: []const ?f128, budget: anytype) !void {
        const plan = self.plan.data();
        const n = plan.map.len;
        if (state.len != n) return error.InvalidScript;
        for (state) |v| if (v) |x| if (!std.math.isFinite(x)) return error.InvalidScript;
        var right = Collector{ .plan = self.plan, .values = @splat(null) };
        @memcpy(right.values[0..n], state);
        try self.merge(&right, budget);
    }
};
