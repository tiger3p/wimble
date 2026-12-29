//! Public writer-facing merge API. Execution borrows only directory/manifest state.
const engine = @import("merge_engine.zig");
const writer_mod = @import("../write/writer.zig");

// Test-only module dependencies.
const index_mod = @import("../../testing/index.zig");
const schema_mod = @import("../../model/schema.zig");
const query_memory_mod = @import("../../runtime/memory.zig");
const reader_mod = @import("../read/reader.zig");
const integrity_mod = @import("../catalog/integrity.zig");
const std = @import("std");
const TestIndex = index_mod.Index;
const IndexWriter = writer_mod.IndexWriter;

pub const merge_factor = engine.merge_factor;
pub const hasMergeCandidate = engine.hasMergeCandidate;
pub const max_merged_docs = engine.max_merged_docs;

test "deleted block merge releases decoded store buffers within a bounded live budget" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "payload", .type = .string, .indexed = false, .positions = false });
    _ = try schema.addField(.{ .name = "drop", .type = .string, .stored = false, .positions = false });
    var memory = query_memory_mod.Budget{ .backing = a, .max_bytes = std.math.maxInt(usize), .refund = true };
    {
        var writer = try IndexWriter.create(memory.allocator(), io, path, &schema);
        defer writer.deinit();
        // One stored field has six framing bytes at this length: exactly two
        // 8192-byte records fit each byte-bounded block.
        const payload = @as([(8192 - 6)]u8, @splat('x'));
        const docs = 2048;
        for (0..docs) |doc| try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = &payload },
            .{ .field_id = 1, .value = if (doc % 2 == 0) "yes" else "no" },
        } });
        try writer.commit();
        {
            var original = try writer.reader();
            defer original.deinit();
            for (original.segments) |*seg| {
                try std.testing.expectEqual(@as(u32, docs / 2), seg.docstore.num_blocks);
                for (0..seg.docstore.num_blocks) |block| {
                    const info = try seg.docstore.blockInfo(@intCast(block));
                    try std.testing.expectEqual(@as(u32, 0), info.first_doc % 2);
                    try std.testing.expectEqual(@as(u32, 2), info.end_doc - info.first_doc);
                }
            }
        }
        const removed = try writer.deleteExactTerm("drop", "yes");
        try std.testing.expectEqual(@as(usize, docs / 2), removed);
        try writer.commit();
        // Every input block has a deletion. Retaining decoded predecessors would
        // consume the entire 16 MiB original store instead of a pair of blocks.
        const retained = memory.requested;
        const workspace = 10 * 1024 * 1024;
        memory.max_bytes = retained + workspace;
        memory.peak_bytes = retained;
        try writer.optimize();
        try std.testing.expect(!memory.limited);
        try std.testing.expect(memory.peak_bytes - retained <= workspace);
        memory.max_bytes = std.math.maxInt(usize);
        var reader = try writer.reader();
        defer reader.deinit();
        var result_storage = std.heap.ArenaAllocator.init(a);
        defer result_storage.deinit();
        const result_allocator = result_storage.allocator();
        try std.testing.expectEqual(@as(u64, docs - removed), try reader.count(result_allocator, .{ .root = .match_all }));
        const stored = try reader.storedFieldsEncoded(result_allocator, .{ .segment_ord = 0, .doc_id = 0, .score = 0 });
        try std.testing.expectEqual(@as(usize, 1), stored.len);
        try std.testing.expectEqualSlices(u8, &payload, stored[0].value);
    }
    try std.testing.expectEqual(@as(usize, 0), memory.requested);
}

test "variable stored blocks merge raw and pending rows preserving updated original sources" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    const path = fixture.path();
    var schema = schema_mod.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "payload", .type = .string, .indexed = false, .positions = false });
    _ = try schema.addField(.{ .name = "key", .type = .string, .stored = false, .positions = false });
    _ = try schema.addField(.{ .name = "number", .type = .u64 });
    var writer = try IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const lengths = [_]usize{ 6000, 6000, 6000, 6000, 6000, 6000, 20000, 10, 6000, 6000, 10 };
    var payload: [20000]u8 = undefined;
    for (lengths, 0..) |len, doc| {
        @memset(payload[0..len], @as(u8, 'a') + @as(u8, @intCast(doc)));
        var key: [16]u8 = undefined;
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = payload[0..len] },
            .{ .field_id = 1, .value = try std.fmt.bufPrint(&key, "d{d}", .{doc}) },
            .{ .field_id = 2, .value = "1" },
        } });
        if (doc == 7) try writer.flushSegment();
    }
    try writer.commit();
    var original = try reader_mod.IndexReader.open(a, io, path);
    defer original.deinit();
    try std.testing.expectEqual(@as(usize, 2), original.segments.len);
    const first_store = original.segments[0].docstore;
    try std.testing.expectEqual(@as(u32, 5), first_store.num_blocks);
    const first = try first_store.blockInfo(0);
    const second = try first_store.blockInfo(1);
    try std.testing.expectEqual(@as(u32, 2), first.end_doc);
    const original_raw = original.segments[0].store_map.bytes()[@intCast(first.byte_offset)..@intCast(second.byte_offset)];

    try std.testing.expectEqual(@as(usize, 1), try writer.deleteExactTerm("key", "d2"));
    try writer.commit();
    try writer.optimize();
    try integrity_mod.checkIndex(a, io, path);
    var merged = try reader_mod.IndexReader.open(a, io, path);
    defer merged.deinit();
    try std.testing.expectEqual(@as(usize, 1), merged.segments.len);
    try std.testing.expectEqual(@as(u64, 10), merged.numDocs());
    const store = merged.segments[0].docstore;
    const merged_first = try store.blockInfo(0);
    const merged_second = try store.blockInfo(1);
    try std.testing.expectEqual(@as(u32, 2), merged_first.end_doc);
    try std.testing.expectEqualSlices(u8, original_raw, merged.segments[0].store_map.bytes()[@intCast(merged_first.byte_offset)..@intCast(merged_second.byte_offset)]);
    // The deleted block leaves d3 pending. The following all-live d4/d5
    // block must be repacked across that boundary, then d6 stays oversized.
    try std.testing.expectEqual(@as(u32, 2), merged_second.first_doc);
    try std.testing.expectEqual(@as(u32, 4), merged_second.end_doc);
    const oversized = try store.blockInfo(3);
    try std.testing.expectEqual(@as(u32, 5), oversized.first_doc);
    try std.testing.expectEqual(@as(u32, 6), oversized.end_doc);
    for (lengths, 0..) |len, old_doc| {
        if (old_doc == 2) continue;
        const doc: u32 = @intCast(if (old_doc > 2) old_doc - 1 else old_doc);
        const fields = try merged.storedFieldsEncoded(a, .{ .segment_ord = 0, .doc_id = doc, .score = 0 });
        defer {
            for (fields) |field| a.free(field.value);
            a.free(fields);
        }
        try std.testing.expectEqual(@as(usize, 2), fields.len);
        @memset(payload[0..len], @as(u8, 'a') + @as(u8, @intCast(old_doc)));
        for (fields) |field| switch (field.field_id) {
            0 => try std.testing.expectEqualSlices(u8, payload[0..len], field.value),
            2 => try std.testing.expectEqualStrings("1", field.value),
            else => return error.UnexpectedStoredField,
        };
        const row = try merged.segments[0].numericRow(2, doc);
        try std.testing.expectEqual(@as(u64, 1), try row.at(0));
    }
    // A pinned pre-update snapshot still resolves its original variable ranges.
    const old_fields = try original.storedFieldsEncoded(a, .{ .segment_ord = 0, .doc_id = 2, .score = 0 });
    defer {
        for (old_fields) |field| a.free(field.value);
        a.free(old_fields);
    }
    try std.testing.expectEqual(@as(usize, 6000), old_fields[0].value.len);
    try std.testing.expectEqual(@as(u8, 'c'), old_fields[0].value[0]);
}
