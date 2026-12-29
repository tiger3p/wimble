//! Field-sort ordering and owned keys. Independent of reader and posting state.
const execution = @import("../../runtime/execution.zig");
const strings_mod = @import("../../values/strings.zig");
const value_binding_mod = @import("../prepare/value_binding.zig");
const schema_mod = @import("../../model/schema.zig");

const std = @import("std");

const Allocator = std.mem.Allocator;

/// fast field 정렬.
pub const SortSpec = struct {
    kind: enum { numeric, score, string } = .numeric,
    field: u16 = 0,
    desc: bool = false,
    missing_first: bool = false,
    selector: strings_mod.Field.Selector = .min,
    json: ?value_binding_mod.JsonBinding = null,
    spatial: ?value_binding_mod.SpatialBinding = null,
    pub fn eql(left: SortSpec, right: SortSpec) bool {
        if (left.kind != right.kind or left.field != right.field or left.desc != right.desc or left.missing_first != right.missing_first or left.selector != right.selector or (left.json == null) != (right.json == null)) return false;
        if ((left.spatial == null) != (right.spatial == null)) return false;
        if (left.spatial) |binding| if (!binding.eql(right.spatial.?)) return false;
        if (left.json) |binding| {
            const other = right.json.?;
            if (binding.type != other.type or binding.path.len != other.path.len) return false;
            for (binding.path, other.path) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        }
        return true;
    }
    pub fn clone(self: SortSpec, arena: std.mem.Allocator) !SortSpec {
        var result = self;
        if (self.json) |binding| {
            const path = try arena.alloc([]const u8, binding.path.len);
            for (path, binding.path) |*dst, part| dst.* = try arena.dupe(u8, part);
            result.json.?.path = path;
        }
        return result;
    }
    pub fn validate(self: SortSpec, schema: *const schema_mod.Schema) !void {
        if (self.kind == .score) {
            if (self.field != 0 or self.missing_first or self.selector != .min or self.json != null or self.spatial != null) return error.InvalidQuery;
            return;
        }
        const field = try value_binding_mod.field(schema, self.field, self.json, self.spatial);
        if (self.kind == .numeric and !field.type.isNumeric()) return error.NotNumericField;
        if (self.kind == .string and (!field.fast or (field.type != .text and field.type != .string))) return error.NotStringFastField;
    }
    pub fn jsonStringify(self: SortSpec, writer: anytype) !void {
        try writer.beginObject();
        inline for (.{ "kind", "field", "desc", "missing_first", "selector" }) |name| {
            try writer.objectField(name);
            try writer.write(@field(self, name));
        }
        if (self.json) |binding| {
            try writer.objectField("json");
            try writer.write(binding);
        }
        if (self.spatial) |binding| {
            try writer.objectField("spatial");
            try writer.write(binding);
        }
        try writer.endObject();
    }
};

pub fn encodeSortScore(score: f32) u64 {
    const bits: u32 = if (score == 0) 0 else @bitCast(score);
    return if (bits & (@as(u32, 1) << 31) != 0) ~bits else bits ^ (@as(u32, 1) << 31);
}

/// Encoded numeric sort value; missing has a canonical zero payload.
pub const SortValue = struct { present: bool, encoded: u64, text: []const u8 = "" };
/// Caller-owned continuation tied to an immutable snapshot and exact query/sort configuration.
pub const PageCursor = struct {
    snapshot: [32]u8,
    query: [32]u8,
    sorts: []const SortSpec,
    values: []const SortValue,
    last: Hit,
};
pub const SearchPage = struct { hits: []Hit, next: ?PageCursor };

pub const Hit = struct {
    score: f32,
    segment_ord: u32,
    doc_id: u32,
};

/// Collector-owned transient keys. Copy before the collector next mutates.
pub const View = struct { hit: Hit, values: []const SortValue };

pub const Entry = struct {
    hit: Hit,
    values: []const SortValue,

    pub fn copyOwned(self: Entry, allocator: Allocator) !Entry {
        const values = try allocator.dupe(SortValue, self.values);
        errdefer allocator.free(values);
        var copied: usize = 0;
        errdefer for (values[0..copied]) |value| allocator.free(value.text);
        for (values) |*value| {
            try execution.charge(1 + value.text.len);
            value.text = try allocator.dupe(u8, value.text);
            copied += 1;
        }
        return .{ .hit = self.hit, .values = values };
    }

    pub fn deinitOwned(self: Entry, allocator: Allocator) void {
        for (self.values) |value| allocator.free(value.text);
        allocator.free(self.values);
    }
};

pub const Context = struct {
    sorts: []const SortSpec,

    pub fn fixedWidth(self: Context) bool {
        if (self.sorts.len == 0) return false;
        for (self.sorts) |spec| if (spec.kind == .string) return false;
        return true;
    }

    pub fn better(self: Context, left: Entry, right: Entry) bool {
        return self.compare(left, right) == .gt;
    }

    /// Positive means better; equal keys leave subsequent keys/ties undecided.
    pub inline fn compareValue(spec: SortSpec, a: SortValue, b: SortValue) std.math.Order {
        if (a.present != b.present) {
            const left_first = if (spec.missing_first) !a.present else a.present;
            return if (left_first) .gt else .lt;
        }
        if (!a.present) return .eq;
        const order = if (spec.kind == .string) std.mem.order(u8, a.text, b.text) else std.math.order(a.encoded, b.encoded);
        return if (spec.desc) order else order.invert();
    }

    /// Return a total order once, rather than evaluating `better` in both
    /// directions for every priority-queue comparison. Positive means better.
    pub fn compare(self: Context, left: Entry, right: Entry) std.math.Order {
        if (self.sorts.len == 0 and left.hit.score != right.hit.score)
            return if (left.hit.score > right.hit.score) .gt else .lt;
        for (self.sorts, left.values, right.values) |spec, a, b| {
            const order = compareValue(spec, a, b);
            if (order != .eq) return order;
        }
        if (left.hit.segment_ord != right.hit.segment_ord) return std.math.order(right.hit.segment_ord, left.hit.segment_ord);
        return std.math.order(right.hit.doc_id, left.hit.doc_id);
    }
};
