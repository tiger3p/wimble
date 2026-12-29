//! Dense HNSW vector search and BM25 + vector hybrid (RRF) search example.
const std = @import("std");
const wimble = @import("wimble");

pub fn main() !void {
    var gpa_state = std.heap.DebugAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const path = "/tmp/wimble-example-vector-hybrid";
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, path) catch {};

    var schema = wimble.Schema.init(gpa);
    defer schema.deinit();
    const title = try schema.addField(.{ .name = "title", .type = .text, .stored = true });
    const embedding = try schema.addField(.{
        .name = "embedding",
        .type = .vector,
        .vector_kind = .dense,
        .dimensions = 4,
        .vector_index = .{ .algorithm = .hnsw },
    });

    {
        var writer = try wimble.IndexWriter.create(gpa, io, path, &schema);
        defer writer.deinit();

        const docs = [_]struct { title: []const u8, vec: [4]f32 }{
            .{ .title = "Zig systems search kernel", .vec = .{ 0.95, 0.20, 0.05, 0.00 } },
            .{ .title = "Distributed Raft consensus log", .vec = .{ 0.15, 0.92, 0.10, 0.05 } },
            .{ .title = "HNSW approximate nearest neighbor", .vec = .{ 0.88, 0.10, 0.45, 0.05 } },
            .{ .title = "Korean morphological tokenization", .vec = .{ 0.10, 0.05, 0.20, 0.96 } },
        };

        for (docs) |d| {
            try writer.addDocument(.{ .fields = &.{
                .{ .field = title, .value = .{ .string = d.title } },
                .{ .field = embedding, .value = .{ .vector = .{ .dense = &d.vec } } },
            } });
        }
        try writer.commit();
    }

    var reader = try wimble.IndexReader.open(gpa, io, path);
    defer reader.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const query_vec = [_]f32{ 0.90, 0.15, 0.35, 0.00 };
    const knn_hits = try reader.knn(arena, embedding, &query_vec, 2, null);
    std.debug.print("knn top {d} hits (best score={d:.4})\n", .{ knn_hits.len, knn_hits[0].score });

    const lexical = try wimble.query_parser.parse(arena, &reader.schema, "search OR hnsw");
    const hybrid_hits = try reader.hybrid(arena, lexical, embedding, &query_vec, 3, null, .{
        .rrf_k = 60,
        .vector_search = .{ .mode = .automatic },
    });
    std.debug.print("hybrid top {d} hits (best rrf score={d:.4})\n", .{ hybrid_hits.len, hybrid_hits[0].score });
}
