//! Borrowed application values. Writer calls consume them synchronously; queues
//! copy them before acceptance. Stored results belong to the caller's arena.
const std = @import("std");
const schema = @import("schema.zig");
const typed = @import("../values/typed.zig");
const float = @import("../values/float.zig");
const geo = @import("../spatial/geo.zig");
const shape = @import("../spatial/shape.zig");
const vector = @import("../vector/search.zig");
const vector_column = @import("../vector/column.zig");
const extra = @import("../vector/extra.zig");
const json = @import("../json/codec.zig");
const datetime = @import("../time/datetime.zig");

/// Self-identifying binary prefix for packed little-endian f32 dense vectors in
/// stored vector field bytes. Byte 0 is `0x00`, which cannot start any valid UTF-8
/// JSON document, preserving 100% backward compatibility with JSON stored vectors.
pub const packed_dense_f32_magic: [4]u8 = .{ 0, 'B', 'V', 'F' };

pub fn isPackedDenseF32(bytes: []const u8) bool {
    return bytes.len >= packed_dense_f32_magic.len and
        std.mem.eql(u8, bytes[0..packed_dense_f32_magic.len], &packed_dense_f32_magic);
}

pub fn decodePackedDenseF32(a: std.mem.Allocator, bytes: []const u8, dimensions: u16, metric: vector_column.Metric) ![]f32 {
    if (!isPackedDenseF32(bytes)) return error.InvalidVector;
    const expected_len = packed_dense_f32_magic.len + @as(usize, dimensions) * 4;
    if (bytes.len != expected_len) return error.InvalidVector;
    const out = try a.alloc(f32, dimensions);
    errdefer a.free(out);
    const payload = bytes[packed_dense_f32_magic.len..];
    if (@import("builtin").cpu.arch.endian() == .little) {
        @memcpy(std.mem.sliceAsBytes(out), payload);
    } else {
        for (out, 0..) |*dst, i| {
            dst.* = @bitCast(std.mem.readInt(u32, payload[i * 4 ..][0..4], .little));
        }
    }
    try vector_column.validate(out, dimensions, metric);
    return out;
}

pub const Date = struct { unix_micros: i64 };
pub const Field = struct { field: u16, value: Value };
pub const Document = struct { fields: []const Field = &.{} };
pub const Value = union(enum) {
    string: []const u8,
    u64: u64,
    i64: i64,
    f64: f64,
    f32: f32,
    boolean: bool,
    date: Date,
    binary: []const u8,
    /// A serialized JSON document, not a quoted JSON string.
    json: []const u8,
    /// Network-order IPv6 bytes; IPv4 uses the IPv4-mapped IPv6 representation.
    ip: [16]u8,
    point: []const f64,
    i64_point: []const i64,
    u64_point: []const u64,
    geo_point: geo.Point,
    geo_shape: shape.Shape,
    vector: vector.Input,

    pub fn validateType(self: Value, def: schema.FieldDef) !void {
        const matches = switch (self) {
            .string => def.type == .text or def.type == .string,
            inline else => |_, tag| std.mem.eql(u8, @tagName(tag), @tagName(def.type)),
        };
        if (!matches) return error.FieldTypeMismatch;
    }

    pub fn numeric(self: Value) !u64 {
        return switch (self) {
            .u64 => |v| v,
            .i64 => |v| signed(v),
            .date => |v| signed(v.unix_micros),
            .boolean => |v| @intFromBool(v),
            inline .f64, .f32 => |v| if (std.math.isFinite(v)) float.encode(v) else error.InvalidNumber,
            else => error.NotNumeric,
        };
    }

    /// Direct canonical column encoding; no text round trip for typed values.
    pub fn column(self: Value, a: std.mem.Allocator, def: schema.FieldDef) ![]const u8 {
        return switch (self) {
            .string, .binary => |v| v,
            .json => |v| typed.encode(a, def, v),
            .ip => |v| a.dupe(u8, &v),
            .geo_point => |v| a.dupe(u8, &(try geo.encode(v))),
            .geo_shape => |v| shape.encode(a, v, .{}),
            inline .point, .i64_point, .u64_point => |v, tag| blk: {
                if (v.len != def.dimensions or v.len == 0 or v.len > 16) return error.InvalidPoint;
                const bytes = try a.alloc(u8, v.len * 8);
                errdefer a.free(bytes);
                for (v, 0..) |axis, i| {
                    const encoded = if (tag == .point) n: {
                        if (!std.math.isFinite(axis)) return error.InvalidPoint;
                        break :n float.encode(axis);
                    } else if (tag == .i64_point) signed(axis) else axis;
                    std.mem.writeInt(u64, bytes[i * 8 ..][0..8], encoded, .big);
                }
                break :blk bytes;
            },
            else => error.NotColumnValue,
        };
    }

    pub fn inputBytes(self: Value) usize {
        return switch (self) {
            .geo_shape => |v| shape.inputBytes(v),
            .string, .binary, .json => |v| v.len,
            inline .point, .i64_point, .u64_point => |v| v.len * 8,
            .vector => |v| switch (v) {
                .dense => |s| s.len * 4,
                .sparse => |s| (s.indices.len + s.values.len) * 4,
                .multi_dense => |s| s.values.len * 4,
            },
            inline else => |v| @sizeOf(@TypeOf(v)),
        };
    }

    /// Serialize only at the stored-document boundary. The storage format stays
    /// compatible with encoded ingestion, while indexing uses typed values.
    pub fn stored(self: Value, a: std.mem.Allocator) ![]const u8 {
        return switch (self) {
            .string, .binary, .json => |v| v,
            inline .u64, .i64 => |v| std.fmt.allocPrint(a, "{d}", .{v}),
            inline .f64, .f32 => |v| std.fmt.allocPrint(a, "{d}", .{v}),
            .boolean => |v| if (v) "true" else "false",
            .date => |v| std.fmt.allocPrint(a, "{d}", .{v.unix_micros}),
            .point => |v| std.json.Stringify.valueAlloc(a, v, .{}),
            .i64_point => |v| std.json.Stringify.valueAlloc(a, v, .{}),
            .u64_point => |v| std.json.Stringify.valueAlloc(a, v, .{}),
            .geo_point => |v| std.json.Stringify.valueAlloc(a, [2]f64{ v.lat, v.lon }, .{}),
            .geo_shape => |v| shape.stored(a, v),
            .vector => |v| switch (v) {
                .dense => |s| std.json.Stringify.valueAlloc(a, s, .{}),
                .sparse => |s| std.json.Stringify.valueAlloc(a, s, .{}),
                .multi_dense => |s| blk: {
                    if (s.rows == 0 or s.values.len % s.rows != 0) return error.InvalidVector;
                    const rows = try a.alloc([]const f32, s.rows);
                    defer a.free(rows);
                    const dims = s.values.len / s.rows;
                    for (rows, 0..) |*row, i| row.* = s.values[i * dims ..][0..dims];
                    break :blk std.json.Stringify.valueAlloc(a, rows, .{});
                },
            },
            .ip => |v| std.fmt.allocPrint(a, "{x}:{x}:{x}:{x}:{x}:{x}:{x}:{x}", .{
                std.mem.readInt(u16, v[0..2], .big),   std.mem.readInt(u16, v[2..4], .big),
                std.mem.readInt(u16, v[4..6], .big),   std.mem.readInt(u16, v[6..8], .big),
                std.mem.readInt(u16, v[8..10], .big),  std.mem.readInt(u16, v[10..12], .big),
                std.mem.readInt(u16, v[12..14], .big), std.mem.readInt(u16, v[14..16], .big),
            }),
        };
    }

    pub fn fromNumeric(kind: schema.FieldType, encoded: u64) !Value {
        if (!typed.validNumericEncoding(kind, encoded)) return error.CorruptFile;
        return switch (kind) {
            .u64 => .{ .u64 = encoded },
            .i64 => .{ .i64 = @bitCast(encoded ^ (@as(u64, 1) << 63)) },
            .date => .{ .date = .{ .unix_micros = @bitCast(encoded ^ (@as(u64, 1) << 63)) } },
            .boolean => .{ .boolean = encoded != 0 },
            .f64 => .{ .f64 = float.decode(encoded) },
            .f32 => .{ .f32 = @floatCast(float.decode(encoded)) },
            else => error.NotNumeric,
        };
    }
    pub fn fromColumn(a: std.mem.Allocator, def: schema.FieldDef, bytes: []const u8) !Value {
        try typed.validate(def, bytes);
        return switch (def.type) {
            .json => .{ .json = try a.dupe(u8, (try json.source(bytes, def.json_options)) orelse return error.StoredJsonSourceRequired) },
            .binary => .{ .binary = try a.dupe(u8, bytes) },
            .ip => .{ .ip = bytes[0..16].* },
            .geo_point => .{ .geo_point = geo.decode(bytes) },
            .geo_shape => .{ .geo_shape = try shape.decode(a, bytes) },
            inline .point, .i64_point, .u64_point => |tag| blk: {
                const T = switch (tag) {
                    .point => f64,
                    .i64_point => i64,
                    .u64_point => u64,
                    else => unreachable,
                };
                const result = try a.alloc(T, def.dimensions);
                for (result, 0..) |*v, i| {
                    const bits = std.mem.readInt(u64, bytes[i * 8 ..][0..8], .big);
                    v.* = if (tag == .point) float.decode(bits) else if (tag == .i64_point) @bitCast(bits ^ (@as(u64, 1) << 63)) else bits;
                }
                break :blk @unionInit(Value, @tagName(tag), result);
            },
            else => error.NotColumnValue,
        };
    }
    /// Read original stored input. Column updates do not rewrite this value.
    pub fn fromStored(a: std.mem.Allocator, def: schema.FieldDef, bytes: []const u8) !Value {
        return switch (def.type) {
            .text, .string => .{ .string = bytes },
            .binary => .{ .binary = bytes },
            .json => .{ .json = bytes },
            .u64 => .{ .u64 = try std.fmt.parseInt(u64, bytes, 10) },
            .i64 => .{ .i64 = try std.fmt.parseInt(i64, bytes, 10) },
            .date => .{ .date = .{ .unix_micros = try datetime.parse(bytes) } },
            .boolean => .{ .boolean = (try typed.boolean(bytes)) != 0 },
            .f64 => .{ .f64 = float.decode(try typed.parseNumeric(.f64, bytes)) },
            .f32 => .{ .f32 = @floatCast(float.decode(try typed.parseNumeric(.f32, bytes))) },
            .ip => .{ .ip = try typed.ip(bytes) },
            .vector => blk: {
                const parsed: vector.Input = if (isPackedDenseF32(bytes)) p: {
                    if (def.vector_kind != .dense) return error.InvalidVector;
                    break :p .{ .dense = try decodePackedDenseF32(a, bytes, def.dimensions, def.metric) };
                } else try extra.parseJson(a, bytes, def.vector_kind, def.dimensions, def.metric);
                errdefer switch (parsed) {
                    .dense => |s| a.free(s),
                    .sparse => |s| {
                        a.free(s.indices);
                        a.free(s.values);
                    },
                    .multi_dense => |m| a.free(m.values),
                };
                try extra.validateStored(parsed, def.vector_kind, def.dimensions, def.metric, def.vector_datatype);
                break :blk .{ .vector = parsed };
            },
            .geo_point => blk: {
                const p = std.json.parseFromSlice([2]f64, a, bytes, .{}) catch |err| return if (err == error.OutOfMemory) err else error.InvalidGeo;
                defer p.deinit();
                const pt = geo.Point{ .lat = p.value[0], .lon = p.value[1] };
                try geo.check(pt);
                break :blk .{ .geo_point = pt };
            },
            .geo_shape => .{ .geo_shape = try shape.parse(a, bytes) },
            inline .point, .i64_point, .u64_point => |tag| blk: {
                const T = switch (tag) {
                    .point => f64,
                    .i64_point => i64,
                    .u64_point => u64,
                    else => unreachable,
                };
                if (def.dimensions == 0 or def.dimensions > 16) return error.InvalidPoint;
                const p = std.json.parseFromSlice([]const T, a, bytes, .{}) catch |err| return if (err == error.OutOfMemory) err else error.InvalidPoint;
                defer p.deinit();
                if (p.value.len != def.dimensions) return error.InvalidPoint;
                if (tag == .point) for (p.value) |axis| if (!std.math.isFinite(axis)) return error.InvalidPoint;
                break :blk @unionInit(Value, @tagName(tag), try a.dupe(T, p.value));
            },
        };
    }
};
fn signed(v: i64) u64 {
    return @as(u64, @bitCast(v)) ^ (@as(u64, 1) << 63);
}

test "ZS-363 Value.fromColumn, Value.stored, and Value.fromStored validate bounds and release temporaries" {
    const a = std.testing.allocator;
    const geo_def = schema.FieldDef{ .name = "g", .type = .geo_point };
    const ip_def = schema.FieldDef{ .name = "ip", .type = .ip };
    const pt_def = schema.FieldDef{ .name = "pt", .type = .point, .dimensions = 2 };

    // fromColumn rejects truncated/invalid encodings instead of hitting debug assert / OOB.
    try std.testing.expectError(error.CorruptFile, Value.fromColumn(a, geo_def, "short"));
    try std.testing.expectError(error.CorruptFile, Value.fromColumn(a, ip_def, "short"));
    try std.testing.expectError(error.CorruptFile, Value.fromColumn(a, pt_def, "short"));

    // Value.stored validates multi_dense shape and frees temporary row slice.
    try std.testing.expectError(error.InvalidVector, (Value{ .vector = .{ .multi_dense = .{ .rows = 0, .values = &.{} } } }).stored(a));
    try std.testing.expectError(error.InvalidVector, (Value{ .vector = .{ .multi_dense = .{ .rows = 2, .values = &.{ 1, 2, 3 } } } }).stored(a));
    const md = try (Value{ .vector = .{ .multi_dense = .{ .rows = 2, .values = &.{ 1, 2, 3, 4 } } } }).stored(a);
    defer a.free(md);
    try std.testing.expectEqualStrings("[[1,2],[3,4]]", md);

    // Value.fromStored validates geo/point invariants, normalizes syntax errors to domain errors, and leaks zero memory on GPA allocator.
    try std.testing.expectError(error.InvalidGeo, Value.fromStored(a, geo_def, "[91.0, 0.0]"));
    try std.testing.expectError(error.InvalidGeo, Value.fromStored(a, geo_def, "{\"lat\":37.5,\"lon\":127.0}"));
    try std.testing.expectError(error.InvalidGeo, Value.fromStored(a, geo_def, "[37.5]"));
    const gp = try Value.fromStored(a, geo_def, "[37.5, 127.0]");
    try std.testing.expectEqual(@as(f64, 37.5), gp.geo_point.lat);
    try std.testing.expectError(error.InvalidPoint, Value.fromStored(a, pt_def, "[1.0]"));
    try std.testing.expectError(error.InvalidPoint, Value.fromStored(a, pt_def, "{\"x\":1.0}"));
    try std.testing.expectError(error.InvalidPoint, Value.fromStored(a, pt_def, "[1e500, 1.0]"));
    try std.testing.expectError(error.InvalidCharacter, Value.fromStored(a, .{ .name = "n", .type = .u64 }, "not-a-number"));
    try std.testing.expectError(error.Overflow, Value.fromStored(a, .{ .name = "n", .type = .u64 }, "-1"));
    const pt = try Value.fromStored(a, pt_def, "[1.5, -2.5]");
    defer a.free(pt.point);
    try std.testing.expectEqualSlices(f64, &.{ 1.5, -2.5 }, pt.point);

    // ZS-381: Value.fromStored frees allocated vector buffers when validateStored rejects datatype bounds.
    const f16_dense_def = schema.FieldDef{
        .name = "vd",
        .type = .vector,
        .vector_kind = .dense,
        .dimensions = 2,
        .metric = .dot,
        .vector_datatype = .float16,
    };
    try std.testing.expectError(error.InvalidVector, Value.fromStored(a, f16_dense_def, "[70000.0, 1.0]"));
    const f16_sparse_def = schema.FieldDef{
        .name = "vs",
        .type = .vector,
        .vector_kind = .sparse,
        .metric = .dot,
        .vector_datatype = .float16,
    };
    try std.testing.expectError(error.InvalidVector, Value.fromStored(a, f16_sparse_def, "{\"indices\":[0],\"values\":[70000.0]}"));
    const u8_multi_def = schema.FieldDef{
        .name = "vm",
        .type = .vector,
        .vector_kind = .multi_dense,
        .dimensions = 2,
        .metric = .cosine,
        .vector_datatype = .uint8,
    };
    try std.testing.expectError(error.InvalidVector, Value.fromStored(a, u8_multi_def, "[[0.1, 0.1]]"));
    const f16_multi_def = schema.FieldDef{
        .name = "vm16",
        .type = .vector,
        .vector_kind = .multi_dense,
        .dimensions = 2,
        .metric = .dot,
        .vector_datatype = .float16,
    };
    try std.testing.expectError(error.InvalidVector, Value.fromStored(a, f16_multi_def, "[[1.0, 70000.0]]"));
}
