//! Embedded Wikipedia text-indexing benchmark using the public pure-Zig `wimble` API.
const std = @import("std");
const wimble = @import("wimble");

fn ns(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn countQuery(reader: *const wimble.IndexReader, a: std.mem.Allocator, query: wimble.Query) !u64 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    return reader.count(arena.allocator(), query);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(a);
    defer a.free(args);
    if ((args.len == 6 or args.len == 9) and std.mem.eql(u8, args[4], "--korean")) {
        const parallel: ?wimble.IndexWriter.ParallelOptions = if (args.len == 9) blk: {
            if (!std.mem.eql(u8, args[6], "--parallel")) return error.ExpectedParallelWorkerCountAndCumulativeBytes;
            const workers = try std.fmt.parseInt(usize, args[7], 10);
            if (workers == 0) return error.InvalidWorkerCount;
            break :blk .{
                .workers = workers,
                .max_bytes = try std.fmt.parseInt(usize, args[8], 10),
                .memtable_bytes_per_worker = (64 << 20) / workers,
            };
        } else null;
        var korean = try wimble.analysis.korean.Handle.open(a, io, args[5], .{});
        defer korean.deinit();
        return run(true, io, a, args, &korean, parallel);
    }
    return run(false, io, a, args, null, null);
}

fn run(
    comptime ko: bool,
    io: std.Io,
    a: std.mem.Allocator,
    args: []const [:0]const u8,
    korean: ?*wimble.analysis.korean.Handle,
    parallel: ?wimble.IndexWriter.ParallelOptions,
) !void {
    if (!ko and args.len != 4) return error.ExpectedFixtureIndexAndDocumentCount;
    const document_count = try std.fmt.parseInt(usize, args[3], 10);
    const file = try std.Io.Dir.cwd().openFile(io, args[1], .{});
    defer file.close(io);
    const buf = try a.alloc(u8, 1 << 20);
    defer a.free(buf);
    var input = file.reader(io, buf);
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(a);

    var schema = wimble.Schema.init(a);
    defer schema.deinit();
    if (ko) {
        try schema.registerProvider(korean.?.provider());
        try schema.registerAnalyzer(.{ .name = "korean", .chain = korean.?.chain() });
    }
    const analyzer_name: []const u8 = if (ko) "korean" else "whitespace";
    const title_id = try schema.addField(.{ .name = "title", .type = .text, .stored = true, .analyzer = analyzer_name });
    const body_id = try schema.addField(.{ .name = "body", .type = .text, .stored = true, .analyzer = analyzer_name });

    const start = ns(io);
    var writer = try wimble.IndexWriter.create(a, io, args[2], &schema);
    errdefer writer.deinit();
    {
        var batch = std.heap.ArenaAllocator.init(a);
        defer batch.deinit();
        const docs = if (parallel != null) try batch.allocator().alloc(wimble.Document, document_count) else null;
        const field_pairs = if (parallel != null) try batch.allocator().alloc([2]wimble.DocField, document_count) else null;
        for (0..document_count) |i| {
            var header: [8]u8 = undefined;
            try input.interface.readSliceAll(&header);
            const title_length: usize = std.mem.readInt(u32, header[0..4], .little);
            const body_length: usize = std.mem.readInt(u32, header[4..8], .little);
            try payload.resize(a, title_length + body_length);
            try input.interface.readSliceAll(payload.items);
            const bytes = if (docs != null) try batch.allocator().dupe(u8, payload.items) else payload.items;
            if (docs) |entries| {
                field_pairs.?[i] = .{
                    .{ .field_id = title_id, .value = bytes[0..title_length] },
                    .{ .field_id = body_id, .value = bytes[title_length..] },
                };
                entries[i] = .{ .fields = &field_pairs.?[i] };
            } else {
                const doc_fields = [_]wimble.DocField{
                    .{ .field_id = title_id, .value = bytes[0..title_length] },
                    .{ .field_id = body_id, .value = bytes[title_length..] },
                };
                try writer.addEncodedDocument(.{ .fields = &doc_fields });
            }
        }
        if (parallel) |raw_options| {
            var options = raw_options;
            options.max_documents = @max(options.max_documents, document_count);
            try writer.addEncodedDocumentsParallel(docs.?, options);
        }
    }
    const fed = ns(io);
    try writer.commit();
    const committed = ns(io);

    var reader = if (ko)
        try wimble.IndexReader.openWithProviders(a, io, args[2], &.{korean.?.provider()})
    else
        try wimble.IndexReader.open(a, io, args[2]);
    defer reader.deinit();

    const all = try countQuery(&reader, a, .{ .root = .match_all });
    const title = try countQuery(&reader, a, .{ .root = .{ .term = .{ .field = title_id, .term = if (ko) "한국" else "history" } } });
    const body = try countQuery(&reader, a, .{ .root = .{ .term = .{ .field = body_id, .term = if (ko) "한국" else "history" } } });
    const phrase = if (ko)
        try countQuery(&reader, a, .{ .root = .{ .phrase = .{ .field = body_id, .terms = &.{ "세계", "대전" } } } })
    else
        0;
    const ready = ns(io);

    writer.deinit();
    const drained = ns(io);
    std.debug.print("feed_ms={d} commit_done_ms={d} search_done_ms={d} drained_ms={d} docs={d} pending_merges=0", .{
        @divTrunc(fed - start, 1000000),   @divTrunc(committed - start, 1000000),
        @divTrunc(ready - start, 1000000), @divTrunc(drained - start, 1000000),
        all,
    });
    if (ko) {
        std.debug.print(" title_term={d} body_term={d} body_phrase={d}\n", .{ title, body, phrase });
    } else {
        std.debug.print(" title_history={d} body_history={d}\n", .{ title, body });
    }
}
