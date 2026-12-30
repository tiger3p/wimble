//! Immutable query-local columns. Addresses and types are checked once at adoption.
const std = @import("std");
const schema = @import("../model/schema.zig");
const typed = @import("typed.zig");
const floats = @import("float.zig");
const execution = @import("../runtime/execution.zig");
const source = @import("source_plan.zig");
const selection = @import("selection.zig");
const A = std.mem.Allocator;
pub const Address = struct { segment: u32, doc: u32 };
pub const SlotId = u32;
pub const Kind = enum { u64, i64, f64, f32, boolean, date, integer, real, string, binary, ip, point, i64_point, u64_point, geo_point, geo_shape, json };
pub const Type = struct {
    kind: Kind,
    multi: bool = false,
    dimensions: u16 = 0,
    json_options: @import("../json/options.zig").Options = .{},
    pub fn numeric(self: Type) bool {
        return switch (self.kind) {
            .u64, .i64, .f64, .f32, .boolean, .date, .integer, .real => true,
            else => false,
        };
    }
    pub fn eql(self: Type, other: Type) bool {
        return self.kind == other.kind and self.multi == other.multi and self.dimensions == other.dimensions and self.json_options.eql(other.json_options);
    }
    pub fn clone(self: Type, a: A) !Type {
        var copy = self;
        copy.json_options = try self.json_options.clone(a);
        return copy;
    }
    pub fn fromField(def: schema.FieldDef) !Type {
        const kind: Kind = switch (def.type) {
            .text => .string,
            .vector => return error.InvalidValueType,
            inline else => |k| @field(Kind, @tagName(k)),
        };
        var options = def.json_options;
        options.indexed_paths = &.{};
        return .{ .kind = kind, .multi = def.multi_valued, .dimensions = def.dimensions, .json_options = options };
    }
    pub fn field(self: Type) !schema.FieldDef {
        const kind: schema.FieldType = switch (self.kind) {
            .integer, .real => return error.InvalidValueType,
            inline else => |k| @field(schema.FieldType, @tagName(k)),
        };
        return .{ .name = "", .type = kind, .dimensions = self.dimensions, .json_options = self.json_options, .multi_valued = self.multi, .fast = true };
    }
};
pub const Scalar = union(enum) {
    unsigned: u64,
    signed: i128,
    real: f128,
    boolean: bool,
    bytes: []const u8,
    pub fn clone(self: Scalar, a: A) !Scalar {
        try execution.charge(1 + if (self == .bytes) self.bytes.len else @as(usize, 0));
        return switch (self) {
            .bytes => |b| .{ .bytes = try a.dupe(u8, b) },
            else => self,
        };
    }
    pub fn number(self: Scalar) !f128 {
        return switch (self) {
            .unsigned => |n| @floatFromInt(n),
            .signed => |n| blk: {
                const converted: f128 = @floatFromInt(n);
                if (converted >= 0x1p127 or converted < -0x1p127 or @as(i128, @intFromFloat(converted)) != n) return error.NumericPrecisionLoss;
                break :blk converted;
            },
            .real => |n| n,
            .boolean => |n| if (n) 1 else 0,
            else => error.NotNumericField,
        };
    }
};
pub const Row = struct { values: []const Scalar = &.{} };
pub const Column = struct { slot: SlotId, type: Type, rows: []const Row };
pub const Native = struct {
    field: u16,
    json: ?@import("../query/prepare/value_binding.zig").JsonBinding = null,
    spatial: ?@import("../query/prepare/value_binding.zig").SpatialBinding = null,
};
pub const ValueRef = union(enum) { native: Native, local: SlotId, computed: u32 };
pub const Binding = struct { value: ValueRef, selector: ?selection.Selector = null };
pub const Bound = struct {
    type: Type,
    selector: ?selection.Selector,
    source: union(enum) { native: *const source.Prepared, local: struct { owner: *const PreparedColumns, column: usize }, computed: u32 },
    pub fn row(self: Bound, a: A, reader: anytype, address: Address, computed: []const ?Scalar, budget: anytype) !Row {
        switch (self.source) {
            .local => |local| return local.owner.rowAt(local.column, address),
            .computed => |index| return if (computed[index]) |value| .{ .values = try a.dupe(Scalar, &.{value}) } else .{},
            .native => |plan| {
                const seg = &reader.segments[address.segment];
                if (plan.isProjected()) {
                    var iterator = try plan.iterator(a, seg, address.doc, budget);
                    var values: std.ArrayList(Scalar) = .empty;
                    while (try iterator.next(budget)) |item| try values.append(a, switch (item) {
                        .numeric => |v| try decode(self.type, v),
                        .text => |v| .{ .bytes = v },
                    });
                    return .{ .values = try values.toOwnedSlice(a) };
                }
                if (self.type.numeric()) {
                    const native = try seg.numericRow(plan.field(), address.doc);
                    const values = try a.alloc(Scalar, native.len());
                    for (values, 0..) |*v, i| {
                        try budget.charge(1);
                        v.* = try decode(self.type, try native.at(i));
                    }
                    return .{ .values = values };
                }
                const native = if (self.type.kind == .string) try seg.stringRow(plan.field(), address.doc) else try seg.binaryRow(plan.field(), address.doc);
                const values = try a.alloc(Scalar, native.len());
                for (values, 0..) |*v, i| {
                    const bytes = try native.at(a, i);
                    try budget.charge(1 + bytes.len);
                    v.* = .{ .bytes = bytes };
                }
                return .{ .values = values };
            },
        }
    }
    pub fn select(self: Bound, a: A, row_value: Row, budget: anytype) !?Scalar {
        if (row_value.values.len == 0) return null;
        if (self.selector == null) return row_value.values[0];
        const values = try a.dupe(Scalar, row_value.values);
        try selection.sortBy(Scalar, values, budget, less);
        var length = values.len;
        if (self.type.kind == .string) {
            length = 0;
            for (values) |value| {
                if (length != 0 and compare(values[length - 1], value) == .eq) continue;
                values[length] = value;
                length += 1;
            }
        }
        return values[self.selector.?.index(length).?];
    }
};
fn less(budget: anytype, left: Scalar, right: Scalar) !bool {
    try budget.charge(1 + if (left == .bytes and right == .bytes) @min(left.bytes.len, right.bytes.len) else @as(usize, 0));
    return compare(left, right) == .lt;
}
pub fn compare(left: Scalar, right: Scalar) std.math.Order {
    std.debug.assert(std.meta.activeTag(left) == std.meta.activeTag(right));
    return switch (left) {
        .unsigned => |n| std.math.order(n, right.unsigned),
        .signed => |n| std.math.order(n, right.signed),
        .real => |n| std.math.order(n, right.real),
        .boolean => |n| std.math.order(@intFromBool(n), @intFromBool(right.boolean)),
        .bytes => |b| std.mem.order(u8, b, right.bytes),
    };
}
pub fn validate(kind: Type, value: Scalar) !void {
    switch (kind.kind) {
        .u64 => if (value != .unsigned) return error.InvalidValueType,
        .i64, .date => if (value != .signed or value.signed < std.math.minInt(i64) or value.signed > std.math.maxInt(i64)) return error.InvalidValueType,
        .integer => if (value != .signed) return error.InvalidValueType,
        .boolean => if (value != .boolean) return error.InvalidValueType,
        .f32, .f64, .real => {
            if (value != .real or !std.math.isFinite(value.real)) return error.InvalidValueType;
            if (kind.kind == .f32 and @as(f128, @as(f32, @floatCast(value.real))) != value.real) return error.InvalidValueType;
            if (kind.kind == .f64 and @as(f128, @as(f64, @floatCast(value.real))) != value.real) return error.InvalidValueType;
        },
        else => {
            if (value != .bytes) return error.InvalidValueType;
            if (kind.kind == .string) {
                if (!std.unicode.utf8ValidateSlice(value.bytes)) return error.InvalidUtf8;
            } else if (kind.kind != .binary) try typed.validate(try kind.field(), value.bytes);
        },
    }
}
pub fn decode(kind: Type, encoded: u64) !Scalar {
    return switch (kind.kind) {
        .u64 => .{ .unsigned = encoded },
        .i64, .date => .{ .signed = @as(i64, @bitCast(encoded ^ (@as(u64, 1) << 63))) },
        .f64, .f32 => if (typed.validNumericEncoding(if (kind.kind == .f32) .f32 else .f64, encoded)) .{ .real = floats.decode(encoded) } else error.CorruptFile,
        .boolean => if (encoded <= 1) .{ .boolean = encoded != 0 } else error.CorruptFile,
        else => error.NotNumericField,
    };
}
pub fn addressOrder(left: Address, right: Address) std.math.Order {
    const segment = std.math.order(left.segment, right.segment);
    return if (segment == .eq) std.math.order(left.doc, right.doc) else segment;
}

/// Mutable raw input owns every descriptor and byte through its storage arena.
/// Creation copies inputs; successful adoption alone transfers this owner.
pub const OwnedColumnSet = struct {
    storage: std.heap.ArenaAllocator,
    domain: []const Address,
    columns: []const Column,
    pub fn create(a: A, domain: []const Address, columns: []const Column) !OwnedColumnSet {
        var storage = std.heap.ArenaAllocator.init(a);
        errdefer storage.deinit();
        const arena = storage.allocator();
        const addresses = try arena.dupe(Address, domain);
        const result = try arena.dupe(Column, columns);
        for (result) |*column| {
            column.type = try column.type.clone(arena);
            const rows = try arena.dupe(Row, column.rows);
            column.rows = rows;
            for (rows) |*row_value| {
                const values = try arena.dupe(Scalar, row_value.values);
                row_value.values = values;
                for (values) |*v| v.* = try v.clone(arena);
            }
        }
        return .{ .storage = storage, .domain = addresses, .columns = result };
    }
    pub fn deinit(self: *OwnedColumnSet) void {
        self.storage.deinit();
        self.* = undefined;
    }
};
pub const PreparedColumns = opaque {
    const Data = struct { allocator: A, references: std.atomic.Value(usize) = .init(1), snapshot: [32]u8, owned: OwnedColumnSet };
    fn data(self: *const PreparedColumns) *Data {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    pub fn adopt(a: A, reader: anytype, input: *?OwnedColumnSet) !*PreparedColumns {
        const raw = if (input.*) |*r| r else return error.InvalidColumns;
        for (raw.domain, 0..) |address, i| {
            try execution.charge(1);
            if (address.segment >= reader.segments.len or address.doc >= reader.segments[address.segment].meta.num_docs or (i != 0 and addressOrder(raw.domain[i - 1], address) != .lt)) return error.InvalidColumns;
        }
        for (raw.columns, 0..) |column, i| {
            if (column.rows.len != raw.domain.len or (i != 0 and raw.columns[i - 1].slot >= column.slot)) return error.InvalidColumns;
            for (column.rows) |row_value| {
                if (!column.type.multi and row_value.values.len > 1) return error.InvalidColumns;
                for (row_value.values) |value| {
                    try execution.charge(1 + if (value == .bytes) value.bytes.len else @as(usize, 0));
                    try validate(column.type, value);
                }
            }
        }
        const owned = try a.create(Data);
        owned.* = .{ .allocator = a, .snapshot = reader.snapshot_hash, .owned = raw.* };
        input.* = null;
        return @ptrCast(owned);
    }
    pub fn snapshot(self: *const PreparedColumns) [32]u8 {
        return self.data().snapshot;
    }
    pub fn domain(self: *const PreparedColumns) []const Address {
        return self.data().owned.domain;
    }
    pub fn findColumn(self: *const PreparedColumns, slot: SlotId) !usize {
        const columns = self.data().owned.columns;
        var low: usize = 0;
        var high = columns.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (columns[mid].slot < slot) low = mid + 1 else high = mid;
        }
        if (low == columns.len or columns[low].slot != slot) return error.UnpreparedValue;
        return low;
    }
    pub fn typeAt(self: *const PreparedColumns, index: usize) Type {
        return self.data().owned.columns[index].type;
    }
    pub fn rowAt(self: *const PreparedColumns, index: usize, address: Address) !Row {
        const addresses = self.domain();
        var low: usize = 0;
        var high = addresses.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (addressOrder(addresses[mid], address) == .lt) low = mid + 1 else high = mid;
        }
        if (low == addresses.len or addressOrder(addresses[low], address) != .eq) return error.UnpreparedValue;
        return self.data().owned.columns[index].rows[low];
    }
    pub fn retain(self: *const PreparedColumns) !*PreparedColumns {
        try @import("../runtime/reference.zig").retain(&self.data().references);
        return @constCast(self);
    }
    pub fn release(self: *PreparedColumns) void {
        const d = self.data();
        if (d.references.fetchSub(1, .acq_rel) != 1) return;
        const a = d.allocator;
        d.owned.deinit();
        a.destroy(d);
    }
};
