//! Conservative requested backing bounds for `std.heap.ArenaAllocator`.
//! Uses only public capacity invariants and an explicit node-header constant
//! without inspecting private stdlib fields.
const std = @import("std");
const Arena = std.heap.ArenaAllocator;

/// Upper bound in bytes for one `ArenaAllocator` backing-node header
/// (`BufNode` link pointer + length metadata + alignment padding on 64-bit).
const node_header_bytes: usize = 32;

/// requests counts alloc/growth attempts; request_bytes includes each full new
/// size (not just a resize delta). padding_bytes sums maximum alignment-1.
/// Caller includes all intermediate ArrayList allocations retained by the arena.
pub fn heapBound(existing_bytes: usize, request_bytes: usize, padding_bytes: usize, requests: usize) !usize {
    if (requests == 0) return existing_bytes;
    const logical = try std.math.add(usize, request_bytes, padding_bytes);
    // A failed fit reserves its bytes before trying resize/new-node. Successful
    // resize may reserve that request again. Thus all abandoned end indices
    // charge at most twice logical requests, plus the initial backing.
    const retired = try std.math.add(usize, existing_bytes, try std.math.add(usize, try std.math.mul(usize, logical, 2), try std.math.mul(usize, requests, node_header_bytes)));
    // New node = align2(1.5 * (previous_body + header + alignment + n + 16)).
    // Previous body is bounded by retired, and n+alignment <= logical+1.
    const seed = try std.math.add(usize, retired, try std.math.add(usize, logical, node_header_bytes + 16 + 1));
    const fresh = (try std.math.add(usize, try std.math.add(usize, seed, seed / 2), 1)) & ~@as(usize, 1);
    // In-place resize uses end_index+n, rounded to two bytes, rather than the
    // node-growth formula. Include that path even with no new node allocation.
    const resized = try std.math.add(usize, existing_bytes, try std.math.add(usize, try std.math.mul(usize, logical, 2), node_header_bytes + 1));
    return std.math.add(usize, retired, @max(fresh, resized));
}

test "native arena backing bound covers alignment growth and existing nodes" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |preload| {
        var heap = @import("memory.zig").Budget{ .backing = a, .max_bytes = std.math.maxInt(usize), .refund = true };
        var arena = Arena.init(heap.allocator());
        var live = true;
        defer if (live) arena.deinit();
        if (preload) _ = try arena.allocator().alloc(u8, 100_000);
        const existing = heap.requested;
        var raw: usize = 0;
        const count = 300;
        for (0..count) |i| raw += 1 + (i * 997) % 16384;
        const bound = try heapBound(existing, raw, count * (256 - 1), count);
        heap.max_bytes = bound;
        for (0..count) |i| _ = try arena.allocator().alignedAlloc(u8, .fromByteUnits(256), 1 + (i * 997) % 16384);
        try std.testing.expect(heap.peak_bytes <= bound);
        arena.deinit();
        live = false;
        try std.testing.expectEqual(@as(usize, 0), heap.requested);
    }
}
