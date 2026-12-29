//! Synchronous bounded candidate transport; borrowed data expires at consume.
const execution_mod = @import("../../runtime/execution.zig");

const std = @import("std");
pub const capacity: usize = 128;
pub const unit_scores: [capacity]f32 = @splat(1);
pub const Mask = u128;
pub fn fullMask(count: usize) Mask {
    std.debug.assert(count <= capacity);
    return if (count == capacity) std.math.maxInt(Mask) else (@as(Mask, 1) << @as(u7, @intCast(count))) - 1;
}
pub const Block = struct {
    docs: []const u32,
    live: Mask,
    values: ?[]const f32 = null,
    score_context: *anyopaque,
    score_fn: *const fn (*anyopaque, usize) anyerror!f32,
    score_batch_fn: ?*const fn (*anyopaque, Mask, []f32) anyerror!void = null,
    /// Native borrowed rows are visited lazily. The producer charges and filters
    /// only this prefix; it must not move or refill until consume returns.
    visit_fn: ?*const fn (*anyopaque, []const u32, Mask) anyerror!Mask = null,
    pub fn scored(docs: []const u32, values: []const f32) Block {
        std.debug.assert(docs.len == values.len);
        return .{ .docs = docs, .live = fullMask(docs.len), .values = values, .score_context = undefined, .score_fn = unavailable };
    }
    fn unavailable(_: *anyopaque, _: usize) anyerror!f32 {
        unreachable;
    }
    pub fn score(self: Block, slot: usize) !f32 {
        std.debug.assert(slot < self.docs.len);
        if (self.values) |values| return values[slot];
        return self.score_fn(self.score_context, slot);
    }
    pub fn visit(self: Block, first: usize, end: usize) !Mask {
        const mask = (self.live >> @as(u7, @intCast(first))) & fullMask(end - first);
        if (self.visit_fn) |visit_rows| return visit_rows(self.score_context, self.docs[first..end], mask);
        return mask;
    }
};
pub const Action = union(enum) { exhausted, seek: u32, stop };
pub const Outcome = struct {
    threshold: f32 = -std.math.inf(f32),
    action: Action = .exhausted,
};
pub const Consumer = struct {
    /// Every matching document must be emitted. A collector may still reject
    /// its score, but cannot turn that rejection into traversal pruning.
    complete: bool = false,
    /// A filtering parent requests scores only after narrowing the live mask.
    /// Terminal relevance collectors can accept eager scores for every candidate.
    score_demand: enum { all, selected } = .selected,
    context: *anyopaque,
    threshold: f32 = -std.math.inf(f32),
    action: Action = .exhausted,
    /// Only range_stream producers accept this protocol. Called at the actual
    /// current candidate before borrowing, also after each proven seek. The
    /// consumer owns prefix visits and can return seek/stop before exhausting.
    prepare_fn: ?*const fn (*anyopaque, u32) anyerror!?u32 = null,
    consume_fn: *const fn (*anyopaque, Block) anyerror!Outcome,
    /// Optional full-consumption membership transport. Bit i names first+i,
    /// not a slot in an ID array. The producer has already visited these rows
    /// and applied deletions; no lazy visit or score callback is bypassed.
    /// Capabilities stay fixed during a synchronous stream. Filtering parents
    /// retain their ID consumer rather than forwarding this callback.
    consume_membership_fn: ?*const fn (*anyopaque, u32, Mask) anyerror!void = null,
    pub inline fn consumeMembership(self: *Consumer, first: u32, live: Mask) !bool {
        const receive = self.consume_membership_fn orelse return false;
        if (!self.complete or self.prepare_fn != null) return false;
        self.action = .exhausted;
        if (live != 0) {
            // Preserve the address validity that ID materialization checked,
            // without enumerating every set bit merely to check its addition.
            const last_bit: u32 = 127 - @as(u32, @clz(live));
            if (first > std.math.maxInt(u32) - last_bit) return error.CorruptFile;
            try receive(self.context, first, live);
        }
        self.threshold = -std.math.inf(f32);
        return true;
    }
    pub inline fn consume(self: *Consumer, block: Block) !void {
        std.debug.assert(block.docs.len <= capacity);
        std.debug.assert(block.live & ~fullMask(block.docs.len) == 0);
        self.action = .exhausted;
        var input = block;
        if (self.prepare_fn == null and block.visit_fn != null) {
            input.live = try block.visit(0, block.docs.len);
            input.visit_fn = null;
        }
        if (input.live == 0) return;
        const outcome = try self.consume_fn(self.context, input);
        std.debug.assert(self.prepare_fn != null or outcome.action == .exhausted);
        std.debug.assert(!self.complete or outcome.action == .exhausted);
        self.threshold = if (self.complete) -std.math.inf(f32) else outcome.threshold;
        self.action = outcome.action;
    }
};
pub fn scalar(scorer: anytype, consumer: *Consumer) !void {
    const Scorer = @TypeOf(scorer.*);
    const Source = struct {
        fn score(context: *anyopaque, _: usize) anyerror!f32 {
            const current: *Scorer = @ptrCast(@alignCast(context));
            return current.score();
        }
    };
    var alive = try scorer.next();
    while (alive) {
        const docs = [_]u32{scorer.doc()};
        try consumer.consume(.{ .docs = &docs, .live = 1, .score_context = scorer, .score_fn = Source.score });
        alive = if (std.math.isFinite(consumer.threshold) and scorer.canSkip()) try scorer.skipBelow(consumer.threshold) else try scorer.next();
    }
}
pub fn windows(scorer: anytype, consumer: *Consumer) !void {
    const Scorer = @TypeOf(scorer.*);
    const Source = struct {
        fn score(context: *anyopaque, _: usize) anyerror!f32 {
            const current: *Scorer = @ptrCast(@alignCast(context));
            return current.score();
        }
    };
    var alive = try scorer.next();
    while (alive) {
        try execution_mod.charge(1);
        if (try scorer.windowFn.?(scorer.ctx)) |window| {
            try consumeWindow(consumer, window);
            if (window.end_doc == std.math.maxInt(u32)) return;
            alive = try scorer.advance(window.end_doc + 1);
        } else {
            const docs = [_]u32{scorer.doc()};
            try consumer.consume(.{ .docs = &docs, .live = 1, .score_context = scorer, .score_fn = Source.score });
            alive = if (std.math.isFinite(consumer.threshold) and scorer.canSkip()) try scorer.skipBelow(consumer.threshold) else try scorer.next();
        }
    }
}

/// Convert a borrowed window only for the duration of the synchronous callback.
/// Producers retain control of how to advance beyond that window.
pub fn consumeWindow(consumer: *Consumer, window: anytype) !void {
    if (std.math.isFinite(window.upper) and window.upper >= 0 and window.upper < consumer.threshold) return;
    if (try consumer.consumeMembership(window.first, window.bits)) return;
    var docs: [64]u32 = undefined;
    var bits = window.bits;
    while (bits != 0) {
        const bit = @ctz(bits);
        docs[bit] = window.first + @as(u32, bit);
        bits &= bits - 1;
    }
    const length: usize = @intCast(@as(u64, window.end_doc) - window.first + 1);
    var block = Block.scored(docs[0..length], window.scores[0..length]);
    block.live = window.bits;
    try consumer.consume(block);
}

test "native membership transport keeps address masks and lazy ID visits distinct" {
    const Sink = struct {
        masks: usize = 0,
        blocks: usize = 0,
        visits: usize = 0,
        fail: bool = false,
        fn membership(ctx: *anyopaque, first: u32, live: Mask) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail) return error.TestFailure;
            try std.testing.expectEqual(@as(u32, 37), first);
            try std.testing.expectEqual(@as(Mask, 1) | (@as(Mask, 1) << 127), live);
            self.masks += 1;
        }
        fn consume(ctx: *anyopaque, block: Block) anyerror!Outcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try std.testing.expectEqual(@as(Mask, 1), block.live);
            try std.testing.expectEqual(@as(u32, 37), block.docs[0]);
            self.blocks += 1;
            return .{ .threshold = std.math.inf(f32) };
        }
        fn visit(ctx: *anyopaque, docs: []const u32, live: Mask) anyerror!Mask {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.visits += docs.len;
            return live & 1;
        }
        fn prepare(_: *anyopaque, _: u32) anyerror!?u32 {
            return null;
        }
    };
    var sink = Sink{};
    var consumer = Consumer{ .context = &sink, .complete = true, .consume_fn = Sink.consume, .consume_membership_fn = Sink.membership };
    const mask = @as(Mask, 1) | (@as(Mask, 1) << 127);
    try std.testing.expect(try consumer.consumeMembership(37, mask));
    try std.testing.expect(try consumer.consumeMembership(0, 0));
    try std.testing.expectEqual(@as(usize, 1), sink.masks);
    try std.testing.expectError(error.CorruptFile, consumer.consumeMembership(std.math.maxInt(u32), 2));
    sink.fail = true;
    try std.testing.expectError(error.TestFailure, consumer.consumeMembership(37, mask));
    sink.fail = false;
    consumer.complete = false;
    try std.testing.expect(!try consumer.consumeMembership(37, mask));
    consumer.complete = true;
    consumer.prepare_fn = Sink.prepare;
    try std.testing.expect(!try consumer.consumeMembership(37, mask));
    consumer.prepare_fn = null;
    const docs = [_]u32{ 37, 99, 164 };
    const values = [_]f32{ 0, 0, 0 };
    var block = Block.scored(&docs, &values);
    block.score_context = &sink;
    block.visit_fn = Sink.visit;
    try consumer.consume(block);
    try std.testing.expectEqual(@as(usize, 3), sink.visits);
    try std.testing.expectEqual(@as(usize, 1), sink.blocks);
    try std.testing.expectEqual(@as(usize, 1), sink.masks);
    try std.testing.expectEqual(-std.math.inf(f32), consumer.threshold);
}
