//! Borrowed bitmap cursor, shared by constant unions and typed/spatial filters.
//! Cache a 64-document word; clearing an already-returned source bit is allowed.

const deletion_codec = @import("../../storage/deletions.zig");
const formats = @import("../../storage/formats.zig");
const execution = @import("../../runtime/execution.zig");
const scorer_api = @import("scorer.zig");

const std = @import("std");

const unit_scores = @as([64]f32, @splat(1));

fn readWord(bytes: []const u8) u64 {
    if (bytes.len == 8) return std.mem.readInt(u64, bytes[0..8], .little);
    var word: u64 = 0;
    for (bytes, 0..) |byte, lane| word |= @as(u64, byte) << @as(u6, @intCast(lane * 8));
    return word;
}

pub const Cursor = struct {
    const Error = execution.Error || error{CorruptFile};
    bits: []const u8,
    docs: u32,
    del: ?*const deletion_codec.DelBitmap,
    cur: u32 = std.math.maxInt(u32),
    exhausted: bool = false,
    byte_at: usize = 0,
    remaining: u64 = 0,
    loaded: bool = false,

    pub fn handle(self: *Cursor, approximate: u32) scorer_api.Scorer {
        return .{ .ctx = self, .approx_df = approximate, .nextFn = next, .advanceFn = advance, .docFn = doc, .scoreFn = score, .boundFn = scorer_api.unitScoreBound, .pure_score = true, .windowFn = window };
    }

    pub fn advance(ctx: *anyopaque, target: u32) Error!bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.exhausted) return false;
        if (self.cur != std.math.maxInt(u32) and self.cur >= target) return true;
        const wanted = @as(usize, target / 64) * 8;
        if (!self.loaded or self.byte_at != wanted) {
            self.byte_at = wanted;
            self.loaded = false;
        }
        var shift: u6 = @intCast(target % 64);
        while (self.byte_at < self.bits.len) {
            const width = @min(@as(usize, 8), self.bits.len - self.byte_at);
            if (!self.loaded) {
                try execution.charge(1);
                const bytes = self.bits[self.byte_at..][0..width];
                self.remaining = readWord(bytes);
                self.loaded = true;
            }
            self.remaining &= @as(u64, std.math.maxInt(u64)) << shift;
            shift = 0;
            while (self.remaining != 0) {
                try execution.charge(1);
                const bit = @ctz(self.remaining);
                const first = std.math.mul(u64, @intCast(self.byte_at), 8) catch return error.CorruptFile;
                const found = std.math.add(u64, first, bit) catch return error.CorruptFile;
                // Validate before consuming so a retried corrupt cursor cannot
                // silently discard the bad bit and return a successful result.
                if (found >= self.docs) return error.CorruptFile;
                self.remaining &= self.remaining - 1;
                const doc_id: u32 = @intCast(found);
                if (self.del) |deleted| if (deleted.isDeleted(doc_id)) continue;
                self.cur = doc_id;
                return true;
            }
            self.byte_at += width;
            self.loaded = false;
        }
        self.cur = std.math.maxInt(u32);
        self.exhausted = true;
        return false;
    }
    pub fn next(ctx: *anyopaque) Error!bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return advance(ctx, if (self.cur == std.math.maxInt(u32)) 0 else self.cur + 1);
    }
    pub fn doc(ctx: *anyopaque) u32 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.cur;
    }
    pub fn score(_: *anyopaque) f32 {
        return 1;
    }
    /// Borrow the current word without advancing. Consumers must advance past
    /// the returned interval after using it; scalar iteration remains valid.
    pub fn window(ctx: *anyopaque) Error!?scorer_api.ScoreWindow {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.exhausted or !self.loaded or self.cur == std.math.maxInt(u32)) return null;
        const first = self.cur & ~@as(u32, 63);
        const length: u32 = @intCast(@min(@as(u64, 64), @as(u64, self.docs) - first));
        const valid = if (length == 64) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(length))) - 1;
        var bits = self.remaining | (@as(u64, 1) << @as(u6, @intCast(self.cur - first)));
        if (bits & ~valid != 0) return error.CorruptFile;
        try execution.charge(1 + 2 * @as(usize, @popCount(bits)));
        if (self.del) |deleted| {
            if (first > deleted.num_docs or length > deleted.num_docs - first) return error.CorruptFile;
            bits &= ~deleted.word(u64, first);
        }
        return .{ .first = first, .end_doc = first + length - 1, .bits = bits, .scores = unit_scores[0..length], .upper = 1 };
    }
};

test "bitmap word cursor preserves tails sparse seeks deletions and consumed-bit refinement" {
    const a = std.testing.allocator;
    for ([_]u32{ 0, 1, 7, 8, 9, 63, 64, 65, 127, 128, 129, 257 }) |count| {
        var bits: [33]u8 = @splat(0);
        var deleted = try deletion_codec.DelBitmap.init(a, count);
        defer deleted.deinit(a);
        var expected: [257]u32 = undefined;
        var length: usize = 0;
        for (0..count) |i| {
            if (i % 5 != 1 and i % 13 != 0) continue;
            bits[i / 8] |= @as(u8, 1) << @intCast(i % 8);
            if (i % 11 == 0) deleted.deleteDoc(@intCast(i)) else {
                expected[length] = @intCast(i);
                length += 1;
            }
        }
        var cursor = Cursor{ .bits = bits[0 .. (@as(usize, count) + 7) / 8], .docs = count, .del = &deleted };
        var index: usize = 0;
        while (try Cursor.next(&cursor)) {
            try std.testing.expect(index < length);
            try std.testing.expectEqual(expected[index], cursor.cur);
            index += 1;
        }
        try std.testing.expectEqual(length, index);
        cursor = .{ .bits = cursor.bits, .docs = count, .del = &deleted };
        index = 0;
        var alive = try Cursor.next(&cursor);
        while (alive) {
            const block = (try Cursor.window(&cursor)).?;
            var window_bits = block.bits;
            while (window_bits != 0) {
                const bit: u32 = @intCast(@ctz(window_bits));
                window_bits &= window_bits - 1;
                try std.testing.expect(index < length);
                try std.testing.expectEqual(expected[index], block.first + bit);
                try std.testing.expectEqual(@as(f32, 1), block.scores[bit]);
                index += 1;
            }
            alive = try Cursor.advance(&cursor, block.end_doc + 1);
        }
        try std.testing.expectEqual(length, index);
        cursor = .{ .bits = cursor.bits, .docs = count, .del = &deleted };
        index = 0;
        for ([_]u32{ 0, 1, 7, 8, 63, 64, 65, 127, 128, 256, std.math.maxInt(u32) }) |target| {
            while (index < length and expected[index] < target) : (index += 1) {}
            const found = try Cursor.advance(&cursor, target);
            try std.testing.expectEqual(index < length, found);
            if (found) try std.testing.expectEqual(expected[index], cursor.cur);
        }
    }
    var mutable = [_]u8{ 255, 3 };
    var refine = Cursor{ .bits = &mutable, .docs = 10, .del = null };
    var visited: usize = 0;
    while (try Cursor.next(&refine)) {
        mutable[refine.cur / 8] &= ~(@as(u8, 1) << @intCast(refine.cur % 8));
        visited += 1;
    }
    try std.testing.expectEqual(@as(usize, 10), visited);
}

test "bitmap word cursor keeps corruption cancellation and work failure visible" {
    var broken = Cursor{ .bits = &.{ 1, 128 }, .docs = 9, .del = null };
    try std.testing.expect(try Cursor.next(&broken));
    try std.testing.expectError(error.CorruptFile, Cursor.window(&broken));
    try std.testing.expectError(error.CorruptFile, Cursor.next(&broken));
    try std.testing.expectError(error.CorruptFile, Cursor.next(&broken));
    var cancelled = std.atomic.Value(bool).init(false);
    var scope = execution.Scope{ .cancelled = &cancelled, .max_work = 0, .local_only = true };
    scope.enter();
    defer scope.leave();
    var cursor = Cursor{ .bits = &.{3}, .docs = 2, .del = null };
    try std.testing.expectError(error.QueryTooComplex, Cursor.next(&cursor));
    scope.max_work = 8;
    try std.testing.expect(try Cursor.next(&cursor));
    try std.testing.expectEqual(@as(u32, 0), cursor.cur);
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, Cursor.window(&cursor));
    try std.testing.expectError(error.SearchCancelled, Cursor.next(&cursor));
    cancelled.store(false, .release);
    try std.testing.expect(try Cursor.next(&cursor));
    try std.testing.expectEqual(@as(u32, 1), cursor.cur);
}
