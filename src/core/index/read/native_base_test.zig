const std = @import("std");
const native = @import("native_base.zig");
const core = @import("../../root.zig");
const Fixture = @import("../../testing/index.zig").Index;
const failures = @import("../../testing/allocations.zig");

fn make(path: []const u8, schema: *const core.schema.Schema, text: []const u8) !*native.NativeBase {
    var writer = try core.IndexWriter.create(std.testing.allocator, std.testing.io, path, schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = text }} });
    var reader = try writer.reader();
    defer reader.deinit();
    return reader.captureBase();
}

test "native composition owns selected leases after source release and unwinds allocation failures" {
    const a = std.testing.allocator;
    var left = try Fixture.init();
    defer left.deinit();
    var right = try Fixture.init();
    defer right.deinit();
    var schema = core.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    const first = try make(left.path(), &schema, "shared");
    var first_live = true;
    defer if (first_live) first.release();
    const second = try make(right.path(), &schema, "shared shared shared");
    var second_live = true;
    defer if (second_live) second.release();
    try std.testing.expect(!std.mem.eql(u8, &first.layouts()[0].id, &second.layouts()[0].id));
    const first_ids = [_]native.LayoutId{first.layouts()[0].id};
    const second_ids = [_]native.LayoutId{second.layouts()[0].id};
    const parts = [_]native.BasePart{ .{ .base = second, .layouts = &second_ids }, .{ .base = first, .layouts = &first_ids } };
    const Trial = struct {
        fn run(allocator: std.mem.Allocator, inputs: []const native.BasePart) !void {
            const result = try native.composeNative(allocator, inputs);
            defer result.release();
        }
    };
    try failures.checkAllFailures(a, Trial.run, .{&parts});
    try std.testing.expectError(error.DuplicateLayout, native.composeNative(a, &.{ parts[0], parts[0] }));
    const composed = try native.composeNative(a, &parts);
    defer composed.release();
    try std.testing.expectEqualSlices(u8, &second_ids[0], &composed.layouts()[0].id);
    first.release();
    first_live = false;
    second.release();
    second_live = false;
    var reader = try composed.reader();
    defer reader.deinit();
    try std.testing.expectError(error.ImmutableNativeBase, reader.refresh());
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectEqual(@as(u64, 2), try reader.count(arena.allocator(), .{ .root = .{ .term = .{ .field = 0, .term = "shared" } } }));
    var clean = try Fixture.init();
    defer clean.deinit();
    var oracle_writer = try core.IndexWriter.create(a, std.testing.io, clean.path(), &schema);
    defer oracle_writer.deinit();
    for ([_][]const u8{ "shared shared shared", "shared" }) |text| try oracle_writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = text }} });
    var oracle = try oracle_writer.reader();
    defer oracle.deinit();
    const query: core.search.Query = .{ .root = .{ .term = .{ .field = 0, .term = "shared" } } };
    const actual = try reader.search(arena.allocator(), query, 2);
    const expected = try oracle.search(arena.allocator(), query, 2);
    try std.testing.expectEqual(expected.len, actual.len);
    for (actual, expected) |hit, reference| {
        try std.testing.expectEqual(reference.score, hit.score);
        try std.testing.expectEqual(reference.doc_id, hit.segment_ord);
    }
}
