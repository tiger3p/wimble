//! Schema-only virtual field bindings and validation, without reader/cursor ownership.
const schema_mod = @import("../../model/schema.zig");
const json_values = @import("../../json/fields.zig");
const json_path_mod = @import("../../json/path.zig");
const datetime_mod = @import("../../time/datetime.zig");
const float_mod = @import("../../values/float.zig");
const geo_mod = @import("../../spatial/geo.zig");
const geotile_mod = @import("../../spatial/geotile.zig");

const std = @import("std");

const Schema = schema_mod.Schema;

pub const JsonBinding = struct {
    pub const Type = enum { u64, i64, f64, boolean, string, date };
    path: []const []const u8,
    type: Type,
    pub fn fieldTypeFor(value_type: Type) schema_mod.FieldType {
        return switch (value_type) {
            .u64 => .u64,
            .i64 => .i64,
            .f64 => .f64,
            .boolean => .boolean,
            .string => .string,
            .date => .date,
        };
    }
    pub fn numeric(b: JsonBinding, v: json_values.Value) !?u64 {
        return numericType(b.type, v);
    }
    pub fn numericType(value_type: Type, v: json_values.Value) !?u64 {
        switch (value_type) {
            .string => return null,
            .boolean => return if (v == .boolean) @intFromBool(v.boolean) else null,
            .date => {
                const micros: i64 = switch (v) {
                    .string => |text| try datetime_mod.parse(text),
                    .i64 => |n| n,
                    .u64 => |n| if (n <= std.math.maxInt(i64)) @intCast(n) else return null,
                    else => return null,
                };
                return @as(u64, @bitCast(micros)) ^ (@as(u64, 1) << 63);
            },
            .u64 => return switch (v) {
                .u64 => |n| n,
                .i64 => |n| if (n >= 0) @intCast(n) else null,
                .f64 => |n| if (n >= 0 and n < 18446744073709551616.0 and @trunc(n) == n) @intFromFloat(n) else null,
                else => null,
            },
            .i64 => {
                const n: i64 = switch (v) {
                    .i64 => |n| n,
                    .u64 => |n| if (n <= std.math.maxInt(i64)) @intCast(n) else return null,
                    .f64 => |n| if (n >= -9223372036854775808.0 and n < 9223372036854775808.0 and @trunc(n) == n) @intFromFloat(n) else return null,
                    else => return null,
                };
                return @as(u64, @bitCast(n)) ^ (@as(u64, 1) << 63);
            },
            .f64 => {
                const n: f64 = switch (v) {
                    .f64 => |n| n,
                    .i64 => |n| blk: {
                        const cast: f64 = @floatFromInt(n);
                        if (@as(f128, cast) != @as(f128, @floatFromInt(n))) return error.JsonNumericPrecisionLoss;
                        break :blk cast;
                    },
                    .u64 => |n| blk: {
                        const cast: f64 = @floatFromInt(n);
                        if (@as(f128, cast) != @as(f128, @floatFromInt(n))) return error.JsonNumericPrecisionLoss;
                        break :blk cast;
                    },
                    else => return null,
                };
                return float_mod.encode(n);
            },
        }
    }
};
/// Resolves only the schema/type portion of a JSON projection. The path owner
/// must validate or prepare its path before exposing the resulting binding.
pub fn jsonTypeField(schema: *const Schema, fid: u16, value_type: JsonBinding.Type) !schema_mod.FieldDef {
    if (fid >= schema.numFields()) return error.UnknownField;
    var definition = schema.field(fid);
    if (definition.type != .json) return error.NotJsonField;
    definition.type = JsonBinding.fieldTypeFor(value_type);
    definition.fast = true;
    definition.multi_valued = true;
    return definition;
}
pub fn jsonField(schema: *const Schema, fid: u16, binding: ?JsonBinding) !schema_mod.FieldDef {
    if (fid >= schema.numFields()) return error.UnknownField;
    var definition = schema.field(fid);
    if (binding) |b| {
        definition = try jsonTypeField(schema, fid, b.type);
        _ = try json_path_mod.canonicalEncodedSize(b.path, definition.json_options.expand_dots);
    }
    return definition;
}
pub const SpatialBinding = union(enum) {
    axis: u16,
    distance: geo_mod.Point,
    ip: void,
    tuple: void,
    /// Quantized geo_point only. Web Mercator precision 0..29, key "z/x/y".
    /// Existing string terms/composite ordering is lexical, not numeric x/y.
    geotile: u8,
    pub fn eql(a: SpatialBinding, b: SpatialBinding) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .axis => |n| n == b.axis,
            .distance => |p| p.lat == b.distance.lat and p.lon == b.distance.lon,
            .geotile => |precision| precision == b.geotile,
            .ip, .tuple => true,
        };
    }
    pub fn hash(b: SpatialBinding, h: anytype) void {
        h.update("spatial-source-v1");
        h.update(&.{@backingInt(b)});
        var bytes: [16]u8 = @splat(0);
        switch (b) {
            .axis => |axis| std.mem.writeInt(u16, bytes[0..2], axis, .little),
            .distance => |p| {
                std.mem.writeInt(u64, bytes[0..8], float_mod.encode(p.lat), .little);
                std.mem.writeInt(u64, bytes[8..16], float_mod.encode(p.lon), .little);
            },
            .geotile => |precision| bytes[0] = precision,
            .ip, .tuple => {},
        }
        h.update(&bytes);
    }
};
pub fn spatialField(s: *const schema_mod.Schema, fid: u16, b: SpatialBinding) !schema_mod.FieldDef {
    if (fid >= s.numFields()) return error.UnknownField;
    var def = s.field(fid);
    const kind = def.type;
    def.type = switch (b) {
        .axis => |n| blk: {
            if ((kind != .point and kind != .i64_point and kind != .u64_point and kind != .geo_point) or n >= def.dimensions) return error.InvalidSpatialSource;
            break :blk switch (kind) {
                .i64_point => .i64,
                .u64_point => .u64,
                else => .f64,
            };
        },
        .distance => |p| blk: {
            if (kind != .geo_point) return error.InvalidSpatialSource;
            try geo_mod.check(p);
            break :blk .f64;
        },
        .geotile => |precision| blk: {
            if (kind != .geo_point) return error.InvalidSpatialSource;
            try geotile_mod.validate(precision);
            break :blk .string;
        },
        .ip => if (kind == .ip) .string else return error.InvalidSpatialSource,
        .tuple => if (kind == .point or kind == .i64_point or kind == .u64_point or kind == .geo_point) .string else return error.InvalidSpatialSource,
    };
    def.fast = true;
    def.multi_valued = true;
    return def;
}
pub fn field(s: *const Schema, fid: u16, json: ?JsonBinding, spatial: ?SpatialBinding) !schema_mod.FieldDef {
    if (spatial) |b| {
        if (json != null) return error.InvalidQuery;
        return spatialField(s, fid, b);
    }
    return jsonField(s, fid, json);
}
