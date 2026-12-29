const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const zs = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const a = std.testing.allocator;
const io = std.testing.io;
const all: zs.search.Query = .{ .root = .match_all };
fn schema() !zs.schema.Schema {
    var s = zs.schema.Schema.init(a);
    errdefer s.deinit();
    _ = try s.addField(.{ .name = "id", .type = .string });
    _ = try s.addField(.{ .name = "bytes", .type = .binary, .indexed = false, .multi_valued = true });
    _ = try s.addField(.{ .name = "one", .type = .binary, .indexed = false });
    return s;
}
fn expectValues(r: *zs.IndexReader, seg: u32, doc: u32, fid: u16, expected: []const []const u8) !void {
    var v = try r.binaryValues(a, .{ .segment_ord = seg, .doc_id = doc }, fid, .{});
    defer v.deinit();
    try std.testing.expectEqual(expected.len, v.items.len);
    for (v.items, expected) |actual, value| try std.testing.expectEqualSlices(u8, value, actual);
}
test "binary docvalues end to end update clear rollback merge pinned snapshot and owned values" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var s = try schema();
    defer s.deinit();
    var w = try zs.IndexWriter.create(a, io, path, &s);
    defer w.deinit();
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 1, .value = "\xff\x00" }, .{ .field_id = 0, .value = "a" }, .{ .field_id = 2, .value = "\x80\xfe" }, .{ .field_id = 1, .value = "" }, .{ .field_id = 1, .value = "\xff\x00" } } });
    try w.flushSegment();
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "b" }, .{ .field_id = 1, .value = "" } } });
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "c" }} });
    try w.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    try expectValues(&old, 0, 0, 1, &.{ "\xff\x00", "", "\xff\x00" });
    try expectValues(&old, 1, 0, 1, &.{""});
    try expectValues(&old, 1, 1, 1, &.{});
    try expectValues(&old, 0, 0, 2, &.{"\x80\xfe"});
    try zs.integrity.checkIndex(a, io, path);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    try std.testing.expectEqual(@as(u64, 2), try old.count(scratch.allocator(), .{ .root = .{ .exists = 1 } }));
    const stored = try old.storedFieldsEncoded(scratch.allocator(), .{ .segment_ord = 0, .doc_id = 0, .score = 0 });
    try std.testing.expectEqual(@as(usize, 5), stored.len);
    for (stored, [_]u16{ 1, 0, 2, 1, 1 }, [_][]const u8{ "\xff\x00", "a", "\x80\xfe", "", "\xff\x00" }) |field, id, value| {
        try std.testing.expectEqual(id, field.field_id);
        try std.testing.expectEqualSlices(u8, value, field.value);
    }
    _ = try w.deleteExactTerm("id", "b");
    try w.optimize();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    try std.testing.expectEqual(@as(usize, 1), merged.segments.len);
    try expectValues(&merged, 0, 0, 1, &.{ "\xff\x00", "", "\xff\x00" });
    try zs.integrity.checkIndex(a, io, path);
    try expectValues(&old, 0, 0, 1, &.{ "\xff\x00", "", "\xff\x00" });
    var owned = try merged.binaryValues(a, .{ .segment_ord = 0, .doc_id = 0 }, 1, .{});
    defer owned.deinit();
    try std.testing.expectEqual(@as(usize, 3), owned.items.len);
    try std.testing.expectError(error.QueryTooComplex, merged.binaryValues(a, .{ .segment_ord = 0, .doc_id = 0 }, 1, .{ .max_values = 2 }));
    try std.testing.expectError(error.QueryTooComplex, merged.binaryValues(a, .{ .segment_ord = 0, .doc_id = 0 }, 1, .{ .max_bytes = 1 }));
    const Failure = struct {
        fn read(failing: std.mem.Allocator, r: *zs.IndexReader) !void {
            var values = try r.binaryValues(failing, .{ .segment_ord = 0, .doc_id = 0 }, 1, .{});
            defer values.deinit();
        }
        fn open(failing: std.mem.Allocator, p: []const u8) !void {
            var r = try zs.IndexReader.open(failing, io, p);
            defer r.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failure.read, .{&merged});
    try allocation_test_mod.checkAllFailures(a, Failure.open, .{path});
    _ = all;
}
