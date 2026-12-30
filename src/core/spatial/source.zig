//! Scalar projections over correlated immutable spatial tuples. No float cast of
//! integer axes, and no permanent virtual columns beside the authoritative rows.
const schema = @import("../model/schema.zig");
const value_binding_mod = @import("../query/prepare/value_binding.zig");
const view_mod = @import("../values/view.zig");
const segment_reader_mod = @import("../index/read/segment_reader.zig");
const typed_mod = @import("../values/typed.zig");
const float_mod = @import("../values/float.zig");
const geo_mod = @import("geo.zig");
const geotile_mod = @import("geotile.zig");
const math_mod = @import("math.zig");

const std = @import("std");

pub const Binding = value_binding_mod.SpatialBinding;
pub const field = value_binding_mod.spatialField;
pub const Value = union(enum) { numeric: u64, text: []const u8 };

const Descriptor = struct {
    source: schema.FieldDef,
    binding: Binding,
};

/// Allocation-free immutable projection prepared against one schema snapshot.
/// Cursors copy the decoding descriptor and borrow only their current row.
pub const Plan = struct {
    descriptor: Descriptor,
    output_kind: schema.FieldType,

    pub fn prepare(s: *const schema.Schema, fid: u16, binding: Binding) !Plan {
        const projected = try field(s, fid, binding);
        return .{
            .descriptor = .{ .source = s.field(fid), .binding = binding },
            .output_kind = projected.type,
        };
    }

    pub fn kind(self: *const Plan) schema.FieldType {
        return self.output_kind;
    }

    pub fn iterator(self: *const Plan, a: std.mem.Allocator, segment: *segment_reader_mod.SegmentReader, doc: u32, fid: u16, budget: anytype) !Iterator {
        try budget.charge(1);
        return .{
            .allocator = a,
            .row = try segment.binaryRow(fid, doc),
            .descriptor = self.descriptor,
        };
    }
};

pub const Iterator = struct {
    allocator: std.mem.Allocator,
    row: view_mod.BytesRow,
    descriptor: Descriptor,
    index: usize = 0,
    pub fn next(it: *@This(), budget: anytype) !?Value {
        if (it.index == it.row.len()) return null;
        const bytes = try it.row.at(it.allocator, it.index);
        it.index += 1;
        try budget.charge(1 + bytes.len);
        try typed_mod.validate(it.descriptor.source, bytes);
        return switch (it.descriptor.binding) {
            .axis => |axis| .{ .numeric = switch (it.descriptor.source.type) {
                .i64_point, .u64_point => std.mem.readInt(u64, bytes[@as(usize, axis) * 8 ..][0..8], .big),
                .point => float_mod.encode(typed_mod.coordinate(bytes, axis)),
                .geo_point => blk: {
                    const p = geo_mod.decode(bytes);
                    break :blk float_mod.encode(if (axis == 0) p.lat else p.lon);
                },
                else => unreachable,
            } },
            .distance => |center| blk: {
                try budget.charge(32);
                const p = geo_mod.decode(bytes);
                break :blk .{ .numeric = float_mod.encode(math_mod.distance(center.lat, center.lon, p.lat, p.lon)) };
            },
            .geotile => |precision| blk: {
                try budget.charge(32);
                break :blk .{ .text = try geotile_mod.key(it.allocator, bytes, precision) };
            },
            .ip => blk: {
                try budget.charge(39);
                const hex = std.fmt.bytesToHex(bytes[0..16].*, .lower);
                const text = try it.allocator.alloc(u8, 39);
                for (0..8) |group| {
                    @memcpy(text[group * 5 ..][0..4], hex[group * 4 ..][0..4]);
                    if (group < 7) text[group * 5 + 4] = ':';
                }
                break :blk .{ .text = text };
            },
            .tuple => blk: {
                try budget.charge(bytes.len * 2);
                break :blk .{ .text = try std.fmt.allocPrint(it.allocator, "{x}", .{bytes}) };
            },
        };
    }
};
