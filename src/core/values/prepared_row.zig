//! Owned canonical column row and its immutable schema/type validation proof.
const public = @import("../model/document.zig");
const NativeSchema = @import("../index/catalog/native_schema.zig").NativeSchema;
const delta = @import("delta.zig");
const binary = @import("binary.zig");
const spatial = @import("../spatial/tree.zig");
const json = @import("../json/codec.zig");
const byte_io = @import("../storage/io.zig");
const execution = @import("../runtime/execution.zig");
const std = @import("std");
const A = std.mem.Allocator;

const Numbers = struct {
    values: []const u64,
    pub fn len(self: @This()) usize {
        return self.values.len;
    }
    pub fn at(self: @This(), i: usize) !u64 {
        return self.values[i];
    }
};
const Bytes = struct {
    values: []const []const u8,
    pub fn len(self: @This()) usize {
        return self.values.len;
    }
    pub fn at(self: @This(), i: usize) ![]const u8 {
        return self.values[i];
    }
};

pub const PreparedRow = opaque {
    const Data = struct {
        references: std.atomic.Value(usize) = .init(1),
        allocator: A,
        schema: [32]u8,
        field: u16,
        kind: delta.Kind,
        bytes: []u8,
        digest: [32]u8,
        is_json: bool,
        spatial_bytes: ?[]u8,
        tree: ?spatial.Reader,
    };

    fn data(self: *const PreparedRow) *const Data {
        return @ptrCast(@alignCast(self));
    }

    /// Inputs and binding are borrowed only until return. The result owns all
    /// row/tree bytes and needs no source buffer or schema pointer afterward.
    pub fn prepare(gpa: A, binding: *NativeSchema, fid: u16, input: []const public.Field) !*PreparedRow {
        const schema = binding.borrow();
        if (fid >= schema.numFields()) return error.UnknownField;
        const def = schema.field(fid);
        if (!def.canUpdateColumn()) return error.NotUpdatableColumn;
        if (!def.multi_valued and input.len > 1) return error.MultiValuedField;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const kind: delta.Kind = if (def.type.isNumeric()) .numeric else if (def.type == .string or def.type == .text) .strings else .binary;
        const numbers = try a.alloc(u64, if (kind == .numeric) input.len else 0);
        var values = try a.alloc([]const u8, if (kind != .numeric) input.len else 0);
        for (input, 0..) |item, i| {
            try execution.charge(1 + item.value.inputBytes());
            if (item.field != fid) return error.InvalidColumnField;
            try item.value.validateType(def);
            if (kind == .numeric) {
                numbers[i] = try item.value.numeric();
            } else {
                values[i] = try item.value.column(a, def);
                if (kind == .strings and !std.unicode.utf8ValidateSlice(values[i])) return error.InvalidUtf8;
            }
        }
        if (kind == .numeric) std.mem.sort(u64, numbers, {}, struct {
            fn less(_: void, l: u64, r: u64) bool {
                return l < r;
            }
        }.less);
        if (kind == .strings) {
            std.mem.sort([]const u8, values, {}, struct {
                fn less(_: void, l: []const u8, r: []const u8) bool {
                    return std.mem.lessThan(u8, l, r);
                }
            }.less);
            var unique: usize = 0;
            for (values) |v| {
                if (unique != 0 and std.mem.eql(u8, values[unique - 1], v)) continue;
                values[unique] = v;
                unique += 1;
            }
            values = values[0..unique];
        }
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        var target = byte_io.ListSink{ .list = &bytes, .gpa = gpa };
        var sink = target.sink();
        if (kind == .numeric) try delta.encodeNumericRow(&sink, Numbers{ .values = numbers }) else try delta.encodeBinaryRow(&sink, Bytes{ .values = values });
        var tree_bytes: ?[]u8 = null;
        errdefer if (tree_bytes) |b| gpa.free(b);
        var tree: ?spatial.Reader = null;
        if (binary.spatialSpec(def)) |spec| if (values.len != 0) {
            const points = try a.alloc(spatial.Point, values.len);
            for (points, values) |*point, value| point.* = .{ .doc = 0, .value = value };
            tree_bytes = try spatial.buildPoints(gpa, spec, 1, points, .{});
            tree = try spatial.Reader.init(tree_bytes.?);
        };
        const encoded = try bytes.toOwnedSlice(gpa);
        errdefer gpa.free(encoded);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("wimble-prepared-row-v1");
        const schema_hash = binding.fingerprint();
        hash.update(&schema_hash);
        var field_bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &field_bytes, fid, .little);
        hash.update(&field_bytes);
        hash.update(encoded);
        const owned = try gpa.create(Data);
        owned.* = .{ .allocator = gpa, .schema = schema_hash, .field = fid, .kind = kind, .bytes = encoded, .digest = hash.finalResult(), .is_json = def.type == .json, .spatial_bytes = tree_bytes, .tree = tree };
        return @ptrCast(owned);
    }

    pub fn retain(self: *const PreparedRow) error{TooManyReaders}!*PreparedRow {
        try @import("../runtime/reference.zig").retain(&@constCast(self.data()).references);
        return @constCast(self);
    }
    pub fn release(self: *PreparedRow) void {
        const owned = @constCast(self.data());
        const previous = owned.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
        if (previous != 1) return;
        const gpa = owned.allocator;
        gpa.free(owned.bytes);
        if (owned.spatial_bytes) |bytes| gpa.free(bytes);
        gpa.destroy(owned);
    }
    pub fn schemaFingerprint(self: *const PreparedRow) [32]u8 {
        return self.data().schema;
    }
    pub fn field(self: *const PreparedRow) u16 {
        return self.data().field;
    }
    pub fn fingerprint(self: *const PreparedRow) [32]u8 {
        return self.data().digest;
    }
    /// Borrow until the final row release. Construction already validated it.
    pub fn row(self: *const PreparedRow) delta.Row {
        return .{ .bytes = self.data().bytes, .kind = self.data().kind };
    }
    pub fn jsonEvents(self: *const PreparedRow, index: usize) !json.RowEvents {
        if (!self.data().is_json) return error.NotJsonField;
        return .{ .mapped = try json.MappedEvents.init(try self.row().value(self.data().allocator, index), .{}) };
    }
    pub fn spatialMatch(self: *const PreparedRow, low: []const u8, high: []const u8) !bool {
        const tree = self.data().tree orelse return false;
        var bit = [_]u8{0};
        try tree.intersect(low, high, &bit);
        return bit[0] != 0;
    }
};

test "prepared RAM rows own canonical numeric string and typed bytes" {
    const a = std.testing.allocator;
    const Schema = @import("../model/schema.zig").Schema;
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "number", .type = .u64, .multi_valued = true });
    _ = try schema.addField(.{ .name = "labels", .type = .string, .fast = true, .indexed = false, .multi_valued = true });
    _ = try schema.addField(.{ .name = "json", .type = .json });
    _ = try schema.addField(.{ .name = "point", .type = .u64_point, .dimensions = 2 });
    _ = try schema.addField(.{ .name = "text", .type = .text });
    const binding = try NativeSchema.copy(a, &schema);
    defer binding.release();
    const numeric = try PreparedRow.prepare(a, binding, 0, &.{ .{ .field = 0, .value = .{ .u64 = 9 } }, .{ .field = 0, .value = .{ .u64 = 2 } } });
    defer numeric.release();
    try std.testing.expectEqual(@as(usize, 2), numeric.row().len());
    try std.testing.expectEqual(@as(u64, 2), try numeric.row().number(0));
    try std.testing.expectEqual(@as(u64, 9), try numeric.row().number(1));
    var source = [_]u8{'z'};
    const labels = try PreparedRow.prepare(a, binding, 1, &.{ .{ .field = 1, .value = .{ .string = &source } }, .{ .field = 1, .value = .{ .string = "a" } }, .{ .field = 1, .value = .{ .string = "a" } } });
    defer labels.release();
    source[0] = 'x';
    try std.testing.expectEqual(@as(usize, 2), labels.row().len());
    try std.testing.expectEqualStrings("a", try labels.row().value(a, 0));
    try std.testing.expectEqualStrings("z", try labels.row().value(a, 1));
    const document = try PreparedRow.prepare(a, binding, 2, &.{.{ .field = 2, .value = .{ .json = "{\"a\":3}" } }});
    defer document.release();
    _ = try document.jsonEvents(0);
    const point = try PreparedRow.prepare(a, binding, 3, &.{.{ .field = 3, .value = .{ .u64_point = &.{ 2, 3 } } }});
    defer point.release();
    var low: [16]u8 = undefined;
    var high: [16]u8 = undefined;
    std.mem.writeInt(u64, low[0..8], 1, .big);
    std.mem.writeInt(u64, low[8..16], 1, .big);
    std.mem.writeInt(u64, high[0..8], 4, .big);
    std.mem.writeInt(u64, high[8..16], 4, .big);
    try std.testing.expect(try point.spatialMatch(&low, &high));
    const clear = try PreparedRow.prepare(a, binding, 0, &.{});
    defer clear.release();
    try std.testing.expectEqual(@as(usize, 0), clear.row().len());
    try std.testing.expectError(error.NotUpdatableColumn, PreparedRow.prepare(a, binding, 4, &.{}));
    try std.testing.expectError(error.InvalidColumnField, PreparedRow.prepare(a, binding, 0, &.{.{ .field = 1, .value = .{ .u64 = 1 } }}));
}

test "prepared RAM row partial allocations release encoded and spatial output" {
    const a = std.testing.allocator;
    const Schema = @import("../model/schema.zig").Schema;
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "point", .type = .u64_point, .dimensions = 2 });
    const binding = try NativeSchema.copy(a, &schema);
    defer binding.release();
    const Case = struct {
        fn run(gpa: A, bound: *NativeSchema) !void {
            const row = try PreparedRow.prepare(gpa, bound, 0, &.{.{ .field = 0, .value = .{ .u64_point = &.{ 2, 3 } } }});
            defer row.release();
            const second = try row.retain();
            defer second.release();
            try std.testing.expectEqual(@as(usize, 1), second.row().len());
        }
    };
    try @import("../testing/allocations.zig").checkAllFailures(a, Case.run, .{binding});
}
