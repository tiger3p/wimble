//! Benchmark adapter. Both writers run the same immutable Korean dictionary.
const std = @import("std");
const zs = @import("wimble");
const allocator = std.heap.smp_allocator;
const Owner = struct { io: std.Io.Threaded, handle: zs.analysis.korean.Handle };
const Stream = @typeInfo(@typeInfo(@TypeOf(zs.analysis.Analyzer.tokenStream)).@"fn".return_type.?).error_union.payload;
const Cursor = struct { arena: std.heap.ArenaAllocator, stream: Stream };
const RawToken = extern struct { text: [*]const u8, len: usize, start: u32, end: u32, increment: u32, length: u32 };

export fn ko_open(path: [*]const u8, len: usize) ?*Owner {
    const owner = allocator.create(Owner) catch return null;
    owner.io = std.Io.Threaded.init(allocator, .{});
    owner.handle = zs.analysis.korean.Handle.open(allocator, owner.io.io(), path[0..len], .{}) catch |err| {
        std.debug.print("dictionary: {s}\n", .{@errorName(err)});
        owner.io.deinit();
        allocator.destroy(owner);
        return null;
    };
    return owner;
}
export fn ko_close(owner: *Owner) void {
    owner.handle.deinit();
    owner.io.deinit();
    allocator.destroy(owner);
}
export fn ko_stream(owner: *Owner, input: [*]const u8, len: usize) ?*Cursor {
    const cursor = allocator.create(Cursor) catch return null;
    cursor.arena = std.heap.ArenaAllocator.init(allocator);
    cursor.stream = owner.handle.provider().factory.create(cursor.arena.allocator(), input[0..len], null) catch |err| {
        std.debug.print("analysis: {s}\n", .{@errorName(err)});
        cursor.arena.deinit();
        allocator.destroy(cursor);
        return null;
    };
    return cursor;
}
export fn ko_next(cursor: *Cursor, output: *RawToken) c_int {
    if (!cursor.stream.next()) {
        _ = cursor.stream.end() catch return -1;
        return 0;
    }
    const t = cursor.stream.token;
    output.* = .{ .text = t.text.ptr, .len = t.text.len, .start = t.start, .end = t.end, .increment = t.increment, .length = t.position_length };
    return 1;
}
export fn ko_drop(cursor: *Cursor) void {
    cursor.arena.deinit();
    allocator.destroy(cursor);
}
