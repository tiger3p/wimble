//! Canonical bool, IP and correlated finite f64 / exact i64 point docvalues.
const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const schema_mod = @import("../model/schema.zig");
const float_mod = @import("float.zig");
const datetime_mod = @import("../time/datetime.zig");
const geo_mod = @import("../spatial/geo.zig");
const shape_mod = @import("../spatial/shape.zig");
const fields_mod = @import("../json/fields.zig");
const json_codec = @import("../json/codec.zig");
const byte_io = @import("../storage/io.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");
const vector_index_mod = @import("../vector/index.zig");

const std = @import("std");
const TestIndex = index_mod.Index;
const A = std.mem.Allocator;
/// Validate one encoded numeric value without depending on aggregation policy.
pub fn validNumericEncoding(kind: schema_mod.FieldType, encoded: u64) bool {
    if (kind == .boolean) return encoded <= 1;
    if (kind != .f64 and kind != .f32) return kind.isNumeric();
    return float_mod.valid(encoded, kind == .f32);
}

/// i64 maps to order-preserving u64 by flipping the sign bit.
pub fn parseNumeric(ft: schema_mod.FieldType, value: []const u8) !u64 {
    return switch (ft) {
        .boolean => boolean(value),
        .u64 => try std.fmt.parseInt(u64, value, 10),
        .date => sortableSigned(try datetime_mod.parse(value)),
        .i64 => sortableSigned(std.fmt.parseInt(i64, value, 10) catch return error.InvalidNumber),
        .f64 => float_mod.parse(f64, value),
        .f32 => float_mod.parse(f32, value),
        else => error.NotNumeric,
    };
}

/// Numeric literal/boundary policy: normalize invalid u64 to InvalidNumber.
/// Kept distinct from parseNumeric, whose public u64 parser exposes Overflow.
pub fn parseBoundary(kind: schema_mod.FieldType, text: []const u8) !u64 {
    const sign = @as(u64, 1) << 63;
    return switch (kind) {
        .boolean => boolean(text),
        .u64 => std.fmt.parseInt(u64, text, 10) catch return error.InvalidNumber,
        .date => @as(u64, @bitCast(try datetime_mod.parse(text))) ^ sign,
        .i64 => @as(u64, @bitCast(std.fmt.parseInt(i64, text, 10) catch return error.InvalidNumber)) ^ sign,
        .f64 => float_mod.parse(f64, text),
        .f32 => float_mod.parse(f32, text),
        else => error.NotNumericField,
    };
}

fn sortableSigned(v: i64) u64 {
    return @as(u64, @bitCast(v)) ^ (@as(u64, 1) << 63);
}

pub fn boolean(text: []const u8) error{InvalidNumber}!u64 {
    if (std.mem.eql(u8, text, "true")) return 1;
    if (std.mem.eql(u8, text, "false")) return 0;
    return error.InvalidNumber;
}
/// IPv4 is represented as IPv4-mapped IPv6, as in the native IP range domains.
pub fn ip(text: []const u8) error{InvalidIpAddress}![16]u8 {
    if (std.mem.indexOfAny(u8, text, "%[]") != null) return error.InvalidIpAddress;
    if (std.Io.net.Ip4Address.parse(text, 0)) |addr| {
        var bytes = @as([16]u8, @splat(0));
        bytes[10] = 0xff;
        bytes[11] = 0xff;
        @memcpy(bytes[12..], &addr.bytes);
        return bytes;
    } else |_| {}
    if (text.len > 45 or text.len < 2) return error.InvalidIpAddress;
    var left: [8]u16 = @splat(0);
    var right: [8]u16 = @splat(0);
    var l: usize = 0;
    var r: usize = 0;
    if (std.mem.indexOf(u8, text, "::")) |at| {
        if (std.mem.indexOf(u8, text[at + 2 ..], "::") != null) return error.InvalidIpAddress;
        try ip6Words(text[0..at], &left, &l, false);
        try ip6Words(text[at + 2 ..], &right, &r, true);
        if (l + r >= 8) return error.InvalidIpAddress;
        @memcpy(left[8 - r ..], right[0..r]);
    } else {
        try ip6Words(text, &left, &l, true);
        if (l != 8) return error.InvalidIpAddress;
    }
    var output: [16]u8 = undefined;
    for (left, 0..) |v, i| std.mem.writeInt(u16, output[i * 2 ..][0..2], v, .big);
    return output;
}
fn ip6Words(text: []const u8, words: *[8]u16, count: *usize, allow_v4: bool) error{InvalidIpAddress}!void {
    if (text.len == 0) return;
    var parts = std.mem.splitScalar(u8, text, ':');
    while (parts.next()) |part| {
        if (part.len == 0 or count.* >= 8) return error.InvalidIpAddress;
        if (std.mem.indexOfScalar(u8, part, '.')) |_| {
            if (!allow_v4 or count.* > 6 or parts.next() != null) return error.InvalidIpAddress;
            const v4 = std.Io.net.Ip4Address.parse(part, 0) catch return error.InvalidIpAddress;
            words[count.*] = std.mem.readInt(u16, v4.bytes[0..2], .big);
            words[count.* + 1] = std.mem.readInt(u16, v4.bytes[2..4], .big);
            count.* += 2;
            return;
        }
        if (part.len > 4) return error.InvalidIpAddress;
        for (part) |c| if (!std.ascii.isHex(c)) return error.InvalidIpAddress;
        words[count.*] = std.fmt.parseInt(u16, part, 16) catch return error.InvalidIpAddress;
        count.* += 1;
    }
}
pub fn encode(a: A, def: schema_mod.FieldDef, text: []const u8) ![]const u8 {
    if (def.type == .geo_shape) return shape_mod.encodeText(a, text);
    if (def.type == .geo_point) return geo_mod.encodeText(a, text);
    if (def.type == .json) return fields_mod.encode(a, def.json_options, text);
    if (def.type == .ip) return a.dupe(u8, &(try ip(text)));
    if ((def.type != .point and def.type != .i64_point and def.type != .u64_point) or def.dimensions == 0 or def.dimensions > 16) return error.InvalidPoint;
    const parsed = std.json.parseFromSlice(std.json.Value, a, text, .{ .parse_numbers = false }) catch |err| return if (err == error.OutOfMemory) err else error.InvalidPoint;
    defer parsed.deinit();
    if (parsed.value != .array or parsed.value.array.items.len != def.dimensions) return error.InvalidPoint;
    const bytes = try a.alloc(u8, @as(usize, def.dimensions) * 8);
    errdefer a.free(bytes);
    for (parsed.value.array.items, 0..) |item, i| {
        if (item != .number_string) return error.InvalidPoint;
        if (def.type == .u64_point) {
            if (item.number_string.len == 0 or item.number_string[0] == '-') return error.InvalidPoint;
            const value = std.fmt.parseInt(u64, item.number_string, 10) catch return error.InvalidPoint;
            std.mem.writeInt(u64, bytes[i * 8 ..][0..8], value, .big);
            continue;
        }
        if (def.type == .i64_point) {
            const value = std.fmt.parseInt(i64, item.number_string, 10) catch return error.InvalidPoint;
            std.mem.writeInt(u64, bytes[i * 8 ..][0..8], @as(u64, @bitCast(value)) ^ (@as(u64, 1) << 63), .big);
            continue;
        }
        const value = std.fmt.parseFloat(f64, item.number_string) catch return error.InvalidPoint;
        if (!std.math.isFinite(value)) return error.InvalidPoint;
        // One indivisible tuple; axis values are never independently sorted.
        std.mem.writeInt(u64, bytes[i * 8 ..][0..8], float_mod.encode(value), .big);
    }
    return bytes;
}
/// Search overlays consume JSON events. Source-returning consumers retain the
/// full validator below; this proof does not authorize exposing source text.
pub fn validateSearchColumn(def: schema_mod.FieldDef, bytes: []const u8) !void {
    if (def.type != .json) return validate(def, bytes);
    const source = try fields_mod.validateEvents(def.json_options, bytes);
    if (!def.stored and source == null) return error.CorruptFile;
}
pub fn validateSpan(def: schema_mod.FieldDef, source: byte_io.ByteSource, offset: u64, len: u64) !void {
    if (source.sliceOrNull()) |img| {
        const start = std.math.cast(usize, offset) orelse return error.CorruptFile;
        const n = std.math.cast(usize, len) orelse return error.CorruptFile;
        if (start > img.len or n > img.len - start) return error.CorruptFile;
        return validate(def, img[start .. start + n]);
    }
    if (def.type == .geo_shape) return shape_mod.validateSource(source, offset, len, .{});
    if (def.type == .json) return error.CorruptFile;
    if (len > 128) return error.CorruptFile;
    const n: usize = @intCast(len);
    var buf: [128]u8 = undefined;
    try source.readExact(offset, buf[0..n]);
    return validate(def, buf[0..n]);
}
pub fn validateSearchColumnSpan(def: schema_mod.FieldDef, source: byte_io.ByteSource, offset: u64, len: u64) !void {
    if (def.type != .json) return validateSpan(def, source, offset, len);
    return json_codec.validateSourceEvents(source, offset, len, def.json_options, !def.stored);
}
pub fn validate(def: schema_mod.FieldDef, bytes: []const u8) !void {
    if (def.type == .geo_shape) return shape_mod.validate(bytes, .{});
    if (def.type == .geo_point) {
        if (bytes.len != 8) return error.CorruptFile;
        return;
    }
    if (def.type == .json) {
        try fields_mod.validate(def.json_options, bytes);
        if (!def.stored and try fields_mod.source(bytes, def.json_options) == null) return error.CorruptFile;
        return;
    }

    if (def.type == .ip) {
        if (bytes.len != 16) return error.CorruptFile;
    } else if (def.type == .point or def.type == .i64_point or def.type == .u64_point) {
        if (def.dimensions == 0 or def.dimensions > 16) return error.CorruptFile;
        if (bytes.len != @as(usize, def.dimensions) * 8) return error.CorruptFile;
        if (def.type == .i64_point or def.type == .u64_point) return;
        for (0..def.dimensions) |i| {
            const value = std.mem.readInt(u64, bytes[i * 8 ..][0..8], .big);
            if (!float_mod.valid(value, false)) return error.CorruptFile;
        }
    }
}
pub fn coordinate(bytes: []const u8, axis: usize) f64 {
    return float_mod.decode(std.mem.readInt(u64, bytes[axis * 8 ..][0..8], .big));
}
pub const PointRange = struct { field: u16, min: []const f64, max: []const f64 };
pub const I64PointRange = struct { field: u16, min: []const i64, max: []const i64 };
pub const U64PointRange = struct { field: u16, min: []const u64, max: []const u64 };
pub fn unsignedCoordinate(bytes: []const u8, axis: usize) u64 {
    return std.mem.readInt(u64, bytes[axis * 8 ..][0..8], .big);
}
pub fn integerCoordinate(bytes: []const u8, axis: usize) i64 {
    return @bitCast(std.mem.readInt(u64, bytes[axis * 8 ..][0..8], .big) ^ (@as(u64, 1) << 63));
}
pub const IpRange = struct { field: u16, min: [16]u8, max: [16]u8 };
pub fn cidr(field: u16, text: []const u8) !IpRange {
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse return error.InvalidIpAddress;
    const address = text[0..slash];
    const v4 = std.mem.indexOfScalar(u8, address, ':') == null;
    const prefix = std.fmt.parseInt(u8, text[slash + 1 ..], 10) catch return error.InvalidIpAddress;
    if (prefix > (if (v4) @as(u8, 32) else 128)) return error.InvalidIpAddress;
    const bits: usize = if (v4) @as(usize, prefix) + 96 else prefix;
    var low = try ip(address);
    var high = low;
    for (bits..128) |bit| {
        const mask = @as(u8, 1) << @as(u3, @intCast(7 - bit % 8));
        low[bit / 8] &= ~mask;
        high[bit / 8] |= mask;
    }
    return .{ .field = field, .min = low, .max = high };
}

test "typed bool IP correlated points storage filter update merge snapshot and ownership" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "flag", .type = .boolean, .multi_valued = true });
    _ = try schema.addField(.{ .name = "ip", .type = .ip, .multi_valued = true });
    _ = try schema.addField(.{ .name = "point", .type = .point, .dimensions = 2, .multi_valued = true });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    try w.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "false" },     .{ .field_id = 0, .value = "true" },
        .{ .field_id = 1, .value = "192.0.2.1" }, .{ .field_id = 1, .value = "::ffff:c000:201" },
        .{ .field_id = 2, .value = "[0,10]" },    .{ .field_id = 2, .value = "[10,0]" },
    } });
    try w.flushSegment();
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "true" }, .{ .field_id = 1, .value = "2001:db8::1" }, .{ .field_id = 2, .value = "[0,0]" } } });
    try w.addEncodedDocument(.{ .fields = &.{} });
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "false" }, .{ .field_id = 1, .value = "192.0.2.129" }, .{ .field_id = 2, .value = "[16777217,-0]" } } });
    try w.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const alloc = scratch.allocator();
    const all: zs.search.Query = .{ .root = .match_all };
    for ([_]struct { q: []const u8, count: u64 }{
        .{ .q = "flag:true", .count = 2 },                       .{ .q = "flag:[false TO false]", .count = 2 },
        .{ .q = "ip:192.0.2.0/25", .count = 1 },                 .{ .q = "ip:[192.0.2.1 TO 192.0.2.128]", .count = 1 },
        .{ .q = "ip:{192.0.2.1 TO 192.0.2.129}", .count = 0 },   .{ .q = "ip:\"2001:db8::1\"", .count = 1 },
        .{ .q = "ip:[2001:db8::1 TO 2001:db8::1]", .count = 1 },
    }) |c| {
        const q = try zs.query_parser.parse(alloc, &old.schema, c.q);
        try std.testing.expectEqual(c.count, try old.count(alloc, q));
        try std.testing.expectEqualSlices(zs.search.Hit, try old.searchExhaustive(alloc, q, 10), try old.search(alloc, q, 10));
    }
    const stats = try old.aggregateStats(a, all, 0, .{});
    try std.testing.expectEqual(@as(u64, 4), stats.count);
    try std.testing.expectEqual(@as(u128, 2), stats.sum.unsigned);
    var key_stats = try old.aggregateTree(a, all, &.{.{ .name = "flags", .kind = .{ .composite = .{ .sources = &.{.{ .field = 0 }} } } }}, .{});
    defer key_stats.deinit();
    try std.testing.expectEqual(@as(usize, 2), key_stats.aggregations[0].buckets.len);
    const box: zs.search.Query = .{ .root = .{ .point_range = .{ .field = 2, .min = &.{ -1, -1 }, .max = &.{ 1, 1 } } } };
    try std.testing.expectEqual(@as(u64, 1), try old.count(alloc, box));
    const precise: zs.search.Query = .{ .root = .{ .point_range = .{ .field = 2, .min = &.{ 16777217, 0 }, .max = &.{ 16777217, 0 } } } };
    try std.testing.expectEqual(@as(u64, 1), try old.count(alloc, precise));
    var owned = try old.typedValues(a, .{ .segment_ord = 0, .doc_id = 0 }, 2, .{});
    defer owned.deinit();
    try std.testing.expectEqual(@as(f64, 10), coordinate(owned.items[1], 0));
    var tree = try old.explain(a, box, .{ .segment_ord = 1, .doc_id = 0 }, .{});
    defer tree.deinit();
    try std.testing.expect(tree.root.matched);
    try std.testing.expectEqual(@as(f32, 1), tree.root.value);
    var p = try old.prepare(a, box);
    defer p.deinit();
    const changed = try zs.query_parser.parse(alloc, &old.schema, "ip:192.0.2.0/25");
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(changed));
    try w.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "false" }, .{ .field_id = 1, .value = "198.51.100.1" }, .{ .field_id = 2, .value = "[0,0]" },
    } });
    try w.commit();
    var current = try zs.IndexReader.open(a, io, path);
    defer current.deinit();
    try std.testing.expectEqual(@as(u64, 2), try current.count(alloc, box));
    try std.testing.expectEqual(@as(u64, 1), try old.count(alloc, box));
    try std.testing.expectError(error.StalePreparedQuery, current.countPrepared(alloc, &p));
    const remove = try zs.query_parser.parse(alloc, &current.schema, "ip:\"2001:db8::1\"");
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(remove));
    try w.optimize();
    try w.commit();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    try std.testing.expectEqual(@as(u64, 1), try merged.count(alloc, box));
    try std.testing.expectEqual(@as(u64, 1), try merged.count(alloc, precise));
    try std.testing.expectEqual(@as(u128, 0), (try merged.aggregateStats(a, all, 0, .{})).sum.unsigned);
    try zs.integrity.checkIndex(a, io, path);
}

test "typed input special values dimensions CIDR and corrupt encodings fail explicitly" {
    try std.testing.expectEqual(@as(u64, 0), try parseNumeric(.boolean, "false"));
    try std.testing.expectEqual(@as(u64, 0), try parseNumeric(.i64, "-9223372036854775808"));
    try std.testing.expectEqual(std.math.maxInt(u64), try parseNumeric(.i64, "9223372036854775807"));
    try std.testing.expectEqual(std.math.maxInt(u64), try parseNumeric(.u64, "18446744073709551615"));
    try std.testing.expectError(error.InvalidNumber, parseNumeric(.i64, "9223372036854775808"));
    try std.testing.expectError(error.Overflow, parseNumeric(.u64, "18446744073709551616"));
    try std.testing.expectError(error.InvalidNumber, parseNumeric(.boolean, "yes"));
    try std.testing.expectError(error.NotNumeric, parseNumeric(.text, "1"));
    try std.testing.expectEqual(std.math.maxInt(u64), try parseBoundary(.u64, "18446744073709551615"));
    try std.testing.expectEqual(@as(u64, 0), try parseBoundary(.i64, "-9223372036854775808"));
    try std.testing.expectError(error.InvalidNumber, parseBoundary(.u64, "18446744073709551616"));
    try std.testing.expectError(error.InvalidNumber, parseBoundary(.boolean, "yes"));
    try std.testing.expectError(error.NotNumericField, parseBoundary(.text, "1"));
    const a = std.testing.allocator;
    const def = schema_mod.FieldDef{ .name = "p", .type = .point, .dimensions = 2 };
    for ([_][]const u8{ "[1]", "[1,2,3]", "[1e999,0]", "[\"1\",2]", "[]", "bad" }) |text| {
        try std.testing.expectError(error.InvalidPoint, encode(a, def, text));
    }
    for ([_][]const u8{ "TRUE", "0", "1", "", "null" }) |text| try std.testing.expectError(error.InvalidNumber, boolean(text));
    for ([_][]const u8{ "999.1.1.1", "192.0.2.1:80", "fe80::1%en0", "[::1]" }) |text| try std.testing.expectError(error.InvalidIpAddress, ip(text));
    try std.testing.expectEqualSlices(u8, &(try ip("192.0.2.1")), &(try ip("::ffff:192.0.2.1")));
    try std.testing.expectError(error.InvalidIpAddress, cidr(0, "::1/129"));
    try std.testing.expectError(error.InvalidIpAddress, cidr(0, "192.0.2.1/33"));
    const bytes = @constCast(try encode(a, def, "[1.0000000000000002,-0]"));
    defer a.free(bytes);
    try std.testing.expectEqual(@as(f64, 1.0000000000000002), coordinate(bytes, 0));
    try std.testing.expectEqual(@as(u64, 0), @as(u64, @bitCast(coordinate(bytes, 1))));
    std.mem.writeInt(u64, bytes[0..8], float_mod.encode(std.math.inf(f64)), .big);
    try std.testing.expectError(error.CorruptFile, validate(def, bytes));
    try std.testing.expectError(error.CorruptFile, validate(def, bytes[0..8]));
}

fn parsePair(csv: []const u8) ![2]i64 {
    var parts = std.mem.splitScalar(u8, csv, ',');
    const result = [2]i64{
        try std.fmt.parseInt(i64, parts.next().?, 10),
        try std.fmt.parseInt(i64, parts.next().?, 10),
    };
    if (parts.next() != null) return error.InvalidPoint;
    return result;
}

test "i64 point pinned Lucene encoding correlated boxes scores and exhaustive order" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "p", .type = .i64_point, .dimensions = 2, .multi_valued = true });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const docs = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/fixtures/lucene_i64_point_docs.tsv", alloc, .limited(1 << 20));
    var rows = std.mem.tokenizeScalar(u8, docs, '\n');
    while (rows.next()) |row| {
        var cells = std.mem.splitScalar(u8, row, '\t');
        _ = cells.next();
        var points = std.mem.tokenizeScalar(u8, cells.next().?, ';');
        var fields: std.ArrayList(zs.schema.DocField) = .empty;
        while (points.next()) |point| try fields.append(alloc, .{ .field_id = 0, .value = try std.fmt.allocPrint(alloc, "[{s}]", .{point}) });
        try w.addEncodedDocument(.{ .fields = fields.items });
    }
    try w.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    const fixture = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/fixtures/lucene_i64_point.tsv", alloc, .limited(1 << 20));
    rows = std.mem.tokenizeScalar(u8, fixture, '\n');
    var queries: usize = 0;
    while (rows.next()) |row| {
        var cells = std.mem.splitScalar(u8, row, '\t');
        const kind = cells.next().?;
        const low_text = cells.next().?;
        if (std.mem.eql(u8, kind, "E")) {
            const bytes = try encode(a, schema.field(0), try std.fmt.allocPrint(alloc, "[{s}]", .{low_text}));
            defer a.free(bytes);
            var expected: [16]u8 = undefined;
            _ = try std.fmt.hexToBytes(&expected, cells.next().?);
            try std.testing.expectEqualSlices(u8, &expected, bytes);
            const pair = try parsePair(low_text);
            for (pair, 0..) |v, axis| try std.testing.expectEqual(v, integerCoordinate(bytes, axis));
            continue;
        }
        const high_text = cells.next().?;
        const min = try parsePair(low_text);
        const max = try parsePair(high_text);
        const query: zs.search.Query = .{ .root = .{ .i64_point_range = .{ .field = 0, .min = &min, .max = &max } } };
        const hits = try reader.search(alloc, query, 20);
        try std.testing.expectEqualSlices(zs.search.Hit, try reader.searchExhaustive(alloc, query, 20), hits);
        var ids = std.mem.tokenizeScalar(u8, cells.next().?, ',');
        for (hits) |hit| {
            try std.testing.expectEqual(try std.fmt.parseInt(u32, ids.next() orelse return error.MissingNativeHit, 10), hit.doc_id);
            try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
            try std.testing.expectEqual(@as(f32, 1), hit.score);
        }
        try std.testing.expect(ids.next() == null);
        const parsed = try zs.query_parser.parse(alloc, &reader.schema, try std.fmt.allocPrint(alloc, "p:[{s} TO {s}]", .{ low_text, high_text }));
        try std.testing.expectEqualSlices(zs.search.Hit, hits, try reader.search(alloc, parsed, 20));
        queries += 1;
    }
    try std.testing.expectEqual(@as(usize, 29), queries);
}

test "i64 point update clear NRT merge deletion owned preparation ANN filtering and guards" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    try std.testing.expectError(error.InvalidDimensions, schema.addField(.{ .name = "bad", .type = .i64_point }));
    _ = try schema.addField(.{ .name = "p", .type = .i64_point, .dimensions = 2, .multi_valued = true });
    _ = try schema.addField(.{ .name = "v", .type = .vector, .dimensions = 2, .metric = .l2 });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    try std.testing.expectError(error.InvalidPoint, w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "[9223372036854775808,0]" }} }));
    for ([_][]const u8{ "[9007199254740993,1]", "[9007199254740992,1]", "[0,0]" }, 0..) |p, i| {
        const vector = [2]f32{ @floatFromInt(i), 0 };
        try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = p }}, .vectors = &.{.{ .field_id = 1, .values = &vector }} });
        if (i == 0) try w.flushSegment();
    }
    try w.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var min = [_]i64{ 9007199254740993, 1 };
    var max = min;
    const box: zs.search.Query = .{ .root = .{ .i64_point_range = .{ .field = 0, .min = &min, .max = &max } } };
    var prepared = try old.prepare(a, box);
    defer prepared.deinit();
    min[0] = 0;
    max[0] = 0;
    try std.testing.expectEqual(@as(u64, 1), try old.countPrepared(alloc, &prepared));
    const exact = try zs.query_parser.parse(alloc, &old.schema, "p:\"9007199254740993,1\"");
    for ([_]struct { text: []const u8, count: u64 }{
        .{ .text = "p:[* TO *]", .count = 3 },
        .{ .text = "p:{9007199254740992,0 TO 9007199254740994,2}", .count = 1 },
        .{ .text = "p:{9223372036854775807,0 TO *]", .count = 0 },
        .{ .text = "p:[* TO -9223372036854775808,-9223372036854775808}", .count = 0 },
        .{ .text = "p:[1,1 TO 0,0]", .count = 0 },
    }) |case| try std.testing.expectEqual(case.count, try old.count(alloc, try zs.query_parser.parse(alloc, &old.schema, case.text)));
    try std.testing.expectError(error.InvalidQuery, zs.query_parser.parse(alloc, &old.schema, "p:[1 TO 2]"));
    const broad = try zs.query_parser.parse(alloc, &old.schema, "p:[* TO *]");
    var page = try old.searchOwned(a, broad, &.{}, 1, null, .{});
    defer page.deinit();
    try std.testing.expectError(error.InvalidCursor, old.searchOwned(a, exact, &.{}, 1, page.page.next, .{}));
    const AllocationCheck = struct {
        fn run(allocator: A, r: *zs.IndexReader, q: zs.search.Query) !void {
            var p = try r.prepare(allocator, q);
            defer p.deinit();
            var result = try r.searchOwnedPrepared(allocator, &p, &.{}, 1, null, .{});
            defer result.deinit();
            var v = try r.typedValues(allocator, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
            defer v.deinit();
            try std.testing.expectEqual(@as(i64, 9007199254740993), integerCoordinate(v.items[0], 0));
        }
    };
    try allocation_test_mod.checkAllFailures(a, AllocationCheck.run, .{ &old, exact });
    var values = try old.typedValues(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer values.deinit();
    for ([_]vector_index_mod.Options{ .{ .mode = .exact }, .{ .mode = .ann, .visit_limit = 1 } }) |options| {
        const vector = try old.knnSearchPrepared(alloc, 1, &.{ 2, 0 }, 1, &prepared, options);
        try std.testing.expectEqual(@as(usize, 1), vector.hits.len);
        try std.testing.expectEqual(@as(u32, 0), vector.hits[0].segment_ord);
    }
    var explanation = try old.explain(a, exact, .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer explanation.deinit();
    try std.testing.expect(explanation.root.matched);
    try std.testing.expectEqual(@as(f32, 1), explanation.root.value);
    try std.testing.expectError(error.QueryTooComplex, old.searchOwned(a, exact, &.{}, 1, null, .{ .max_work = 1 }));
    try std.testing.expectError(error.InvalidQuery, old.prepare(a, .{ .root = .{ .i64_point_range = .{ .field = 0, .min = &.{ 0, 1 }, .max = &.{ 0, 0 } } } }));
    const target = try zs.query_parser.parse(alloc, &old.schema, "p:9007199254740992,1");
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(target));
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "[9007199254740993,1]" }, .{ .field_id = 0, .value = "[9007199254740993,1]" } } });
    var nrt = try w.reader();
    defer nrt.deinit();
    try std.testing.expectEqual(@as(u64, 2), try nrt.count(alloc, exact));
    try std.testing.expectEqual(@as(u64, 1), try old.count(alloc, exact));
    try std.testing.expectError(error.StalePreparedQuery, nrt.countPrepared(alloc, &prepared));
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(try zs.query_parser.parse(alloc, &nrt.schema, "p:0,0")));
    try w.optimize();
    try w.commit();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    try std.testing.expectEqual(@as(u64, 2), try merged.count(alloc, exact));
    try std.testing.expectEqual(@as(i64, 9007199254740993), integerCoordinate(values.items[0], 0));
    var merged_values = try merged.typedValues(a, .{ .segment_ord = 0, .doc_id = 1 }, 0, .{});
    defer merged_values.deinit();
    try std.testing.expectEqual(@as(usize, 2), merged_values.items.len);
    try std.testing.expectEqual(@as(usize, 2), try w.deleteQuery(exact));
    var cleared = try w.reader();
    defer cleared.deinit();
    try std.testing.expectEqual(@as(u64, 0), try cleared.count(alloc, exact));
    try zs.integrity.checkIndex(a, io, path);
}

test "i64 point exact input boundaries corruption and allocation failures" {
    const a = std.testing.allocator;
    const def: schema_mod.FieldDef = .{ .name = "p", .type = .i64_point, .dimensions = 2 };
    for ([_][]const u8{ "[1.0,2]", "[1e0,2]", "[9223372036854775808,0]", "[-9223372036854775809,0]", "[1]", "[1,2,3]", "[null,0]", "[\"1\",0]" }) |text| try std.testing.expectError(error.InvalidPoint, encode(a, def, text));
    const Check = struct {
        fn run(alloc: A) !void {
            const bytes = try encode(alloc, def, "[-9223372036854775808,9223372036854775807]");
            defer alloc.free(bytes);
            try validate(def, bytes);
            try std.testing.expectEqual(std.math.minInt(i64), integerCoordinate(bytes, 0));
            try std.testing.expectEqual(std.math.maxInt(i64), integerCoordinate(bytes, 1));
            try std.testing.expectError(error.CorruptFile, validate(def, bytes[0..8]));
        }
    };
    try allocation_test_mod.checkAllFailures(a, Check.run, .{});
}
