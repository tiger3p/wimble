//! Minimal embedded lifecycle example using the pure-Zig Core kernel.
const std = @import("std");
const wimble = @import("wimble");

pub fn main() !void {
    var gpa_state = std.heap.DebugAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const path = "/tmp/wimble-embedded-example";
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, path) catch {};

    var schema = wimble.Schema.init(gpa);
    defer schema.deinit();
    const title = try schema.addField(.{ .name = "title", .type = .text, .stored = true });
    const body = try schema.addField(.{ .name = "body", .type = .text, .stored = true });

    var writer = try wimble.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = title, .value = "Wimble Kernel" },
        .{ .field_id = body, .value = "Pure Zig full-text and vector search engine" },
    } });
    try writer.commit();

    var reader = try wimble.IndexReader.open(gpa, io, path);
    defer reader.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const query = try wimble.query_parser.parse(arena_state.allocator(), &reader.schema, "zig");
    const hits = try reader.search(arena_state.allocator(), query, 10);
    std.debug.print("matched {d} doc(s)\n", .{hits.len});
}
