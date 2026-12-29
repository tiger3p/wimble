//! Canonical finite floating values in the shared sortable u64 column format.
const index_mod = @import("../testing/index.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;
pub fn parse(comptime T: type, text: []const u8) !u64 {
    // Parse directly to target width: f64 -> f32 can double-round decimal input.
    const value = std.fmt.parseFloat(T, text) catch return error.InvalidNumber;
    if (!std.math.isFinite(value)) return error.InvalidNumber;
    return encode(@as(f64, value));
}
pub fn encode(value: f64) u64 {
    const bits: u64 = @bitCast(if (value == 0) @as(f64, 0) else value);
    return if (bits >> 63 != 0) ~bits else bits ^ (@as(u64, 1) << 63);
}
pub fn decode(value: u64) f64 {
    return @bitCast(if (value >> 63 != 0) value ^ (@as(u64, 1) << 63) else ~value);
}
pub fn valid(value: u64, narrow: bool) bool {
    const number = decode(value);
    if (!std.math.isFinite(number) or value == ((@as(u64, 1) << 63) - 1)) return false;
    if (narrow) {
        const rounded: f32 = @floatCast(number);
        return std.math.isFinite(rounded) and @as(f64, rounded) == number;
    }
    return true;
}
test "float32 direct rounding canonical storage and invalid encodings" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 16777216), decode(try parse(f32, "16777217")));
    try t.expectEqual(@as(f64, 16777218), decode(try parse(f32, "16777218")));
    try t.expectEqual(try parse(f32, "0"), try parse(f32, "-0"));
    try t.expect(valid(try parse(f32, "1.401298464324817e-45"), true));
    try t.expect(!valid(encode(0.1), true));
    try t.expect(!valid(encode(1e100), true));
    try t.expect(!valid((@as(u64, 1) << 63) - 1, true));
    for ([_][]const u8{ "nan", "inf", "1e100", "bad" }) |s| try t.expectError(error.InvalidNumber, parse(f32, s));
}

test "float32 columns ranges aggregates update merge and old snapshot" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const t = std.testing;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "f", .type = .f32, .multi_valued = true });
    _ = try schema.addField(.{ .name = "single", .type = .f32 });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "16777217" }, .{ .field_id = 0, .value = "-0" }, .{ .field_id = 1, .value = "0.1" } } });
    try w.flushSegment();
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "16777218" }} });
    try w.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    try t.expectEqual(zs.schema.FieldType.f32, old.schema.field(0).type);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const exact = try zs.query_parser.parse(arena.allocator(), &old.schema, "f:[16777217 TO 16777217]");
    const exclusive = try zs.query_parser.parse(arena.allocator(), &old.schema, "f:{16777217 TO *]");
    try t.expectEqual(@as(u64, 1), try old.count(arena.allocator(), exact));
    try t.expectEqual(@as(u64, 1), try old.count(arena.allocator(), exclusive));
    const all: zs.search.Query = .{ .root = .match_all };
    const stats = try old.aggregateStats(a, all, 0, .{});
    try t.expectEqual(@as(f64, 33554434), stats.sum.float);
    var histogram = try old.aggregateHistogram(a, all, 0, .{ .interval = .{ .float = .{ .width = 16777216 } } });
    defer histogram.deinit();
    try t.expectEqual(@as(usize, 2), histogram.buckets.len);
    try t.expectEqual(@as(u64, 2), histogram.buckets[1].doc_count);
    try zs.integrity.checkIndex(a, io, path);
    try t.expectEqual(@as(usize, 1), try w.deleteQuery(exact));
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "0.5" }} });
    try w.optimize();
    try w.commit();
    var current = try zs.IndexReader.open(a, io, path);
    defer current.deinit();
    try t.expectEqual(@as(u64, 0), try current.count(arena.allocator(), exact));
    try t.expectEqual(@as(u64, 1), try old.count(arena.allocator(), exact));
    try t.expectEqual(@as(f64, 16777218.5), (try current.aggregateStats(a, all, 0, .{})).sum.float);
    try zs.integrity.checkIndex(a, io, path);
}
