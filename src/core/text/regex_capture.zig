//! Ordered, bounded Pike VM. Query DFA and capture matching share the regex AST,
//! but capture priority/slots are retained only in this explicitly owned matcher.
const allocation_test_mod = @import("../testing/allocations.zig");
const regex = @import("regex.zig");

const std = @import("std");

const A = std.mem.Allocator;
const Error = regex.Error;
const unset = std.math.maxInt(u32);
pub const Range = struct { start: u32, end: u32 };
pub const Match = struct {
    groups: [17]?Range = @splat(null),
    count: u32,
    pub fn whole(self: Match) Range {
        return self.groups[0].?;
    }
};
const Thread = struct { pc: u32, slots: [34]u32 = @splat(unset) };
const Instruction = union(enum) {
    consume: struct { node: u32, next: u32 },
    split: struct { first: u32, second: u32 },
    save: struct { slot: u32, next: u32 },
    assertion: struct { node: u32, next: u32 },
    accept: void,
    fail: void,
};
pub const Matcher = struct {
    engine: regex.Engine,
    code: std.ArrayList(Instruction) = .empty,
    active: std.ArrayList(Thread) = .empty,
    next: std.ArrayList(Thread) = .empty,
    stack: std.ArrayList(Thread) = .empty,
    seen: []u32 = &.{},
    epoch: u32 = 0,
    root: u32 = 0,

    pub fn init(a: A, pattern: []const u8, options: regex.Options, max_work: usize) Error!Matcher {
        var self = Matcher{ .engine = try regex.Engine.initCaptures(a, pattern, options, max_work) };
        errdefer self.deinit();
        self.build() catch |err| return self.translate(err);
        return self;
    }
    fn translate(self: *Matcher, err: Error) Error {
        return if (err == error.OutOfMemory and self.engine.memory.exceeded) error.QueryTooComplex else err;
    }
    pub fn deinit(self: *Matcher) void {
        const a = self.engine.captureAllocator();
        self.code.deinit(a);
        self.active.deinit(a);
        self.next.deinit(a);
        self.stack.deinit(a);
        a.free(self.seen);
        self.engine.deinit();
        self.* = undefined;
    }
    fn add(self: *Matcher, instruction: Instruction) Error!u32 {
        try self.engine.charge(1);
        if (self.code.items.len >= self.engine.options.max_states) return error.QueryTooComplex;
        const result: u32 = @intCast(self.code.items.len);
        try self.code.append(self.engine.captureAllocator(), instruction);
        return result;
    }
    fn build(self: *Matcher) Error!void {
        const end = try self.add(.accept);
        const save_end = try self.add(.{ .save = .{ .slot = 1, .next = end } });
        self.root = try self.compile(self.engine.root, save_end, 0);
        self.seen = try self.engine.captureAllocator().alloc(u32, self.code.items.len);
        @memset(self.seen, 0);
    }
    fn compile(self: *Matcher, id: u32, continuation: u32, depth: usize) Error!u32 {
        try self.engine.charge(1);
        if (depth > 128) return error.QueryTooComplex;
        const node = self.engine.nodes.items[id];
        switch (node.tag) {
            .context => return self.compile(node.ids[0], continuation, depth + 1),
            .epsilon => return continuation,
            .empty => return self.add(.fail),
            .chars, .intersection, .complement => return self.add(.{ .consume = .{ .node = id, .next = continuation } }),
            .capture => {
                const end = try self.add(.{ .save = .{ .slot = node.ids[1] * 2 + 1, .next = continuation } });
                const child = try self.compile(node.ids[0], end, depth + 1);
                return self.add(.{ .save = .{ .slot = node.ids[1] * 2, .next = child } });
            },
            .cat => {
                var result = continuation;
                var i = node.ids.len;
                while (i > 0) {
                    i -= 1;
                    result = try self.compile(node.ids[i], result, depth + 1);
                }
                return result;
            },
            .alt => {
                if (node.ids.len == 0) return self.add(.fail);
                var result = try self.compile(node.ids[node.ids.len - 1], continuation, depth + 1);
                var i = node.ids.len - 1;
                while (i > 0) {
                    i -= 1;
                    const first = try self.compile(node.ids[i], continuation, depth + 1);
                    result = try self.add(.{ .split = .{ .first = first, .second = result } });
                }
                return result;
            },
            .star => {
                const branch = try self.add(.fail);
                const body = try self.compile(node.ids[0], branch, depth + 1);
                self.code.items[branch] = .{ .split = if (node.ids[1] != 0) .{ .first = body, .second = continuation } else .{ .first = continuation, .second = body } };
                if (node.ids.len == 3) return body;
                // Nullable x* must enter x before its repeating split: (x+)?
                // preserves leftmost-first capture priority through epsilon cycles.
                if (try self.mayBeEmpty(node.ids[0], 0)) return self.add(.{ .split = if (node.ids[1] != 0) .{ .first = body, .second = continuation } else .{ .first = continuation, .second = body } });
                return branch;
            },
            .full => return error.InvalidQuery,
            else => return self.add(.{ .assertion = .{ .node = id, .next = continuation } }),
        }
    }
    fn mayBeEmpty(self: *Matcher, id: u32, depth: usize) Error!bool {
        try self.engine.charge(1);
        if (depth > 128) return error.QueryTooComplex;
        const node = self.engine.nodes.items[id];
        return switch (node.tag) {
            .chars, .empty, .intersection, .complement => false,
            .capture, .context => self.mayBeEmpty(node.ids[0], depth + 1),
            .cat => blk: {
                for (node.ids) |child| if (!try self.mayBeEmpty(child, depth + 1)) break :blk false;
                break :blk true;
            },
            .alt => blk: {
                for (node.ids) |child| if (try self.mayBeEmpty(child, depth + 1)) break :blk true;
                break :blk false;
            },
            else => true,
        };
    }
    fn generation(self: *Matcher) void {
        if (self.epoch == std.math.maxInt(u32)) {
            @memset(self.seen, 0);
            self.epoch = 0;
        }
        self.epoch += 1;
    }
    fn closure(self: *Matcher, out: *std.ArrayList(Thread), initial: Thread, position: u32, context: u8) Error!void {
        const a = self.engine.captureAllocator();
        self.stack.clearRetainingCapacity();
        try self.stack.append(a, initial);
        while (self.stack.pop()) |original| {
            try self.engine.charge(1);
            var thread = original;
            if (self.seen[thread.pc] == self.epoch) continue;
            self.seen[thread.pc] = self.epoch;
            switch (self.code.items[thread.pc]) {
                .fail => {},
                .accept, .consume => try out.append(a, thread),
                .split => |split| {
                    thread.pc = split.second;
                    try self.stack.append(a, thread);
                    thread.pc = split.first;
                    try self.stack.append(a, thread);
                },
                .save => |save| {
                    thread.slots[save.slot] = position;
                    thread.pc = save.next;
                    try self.stack.append(a, thread);
                },
                .assertion => |assertion| if (try self.engine.captureBoundary(assertion.node, context)) {
                    thread.pc = assertion.next;
                    try self.stack.append(a, thread);
                },
            }
        }
    }
    fn current(text: []const u8, position: usize) Error!?u21 {
        if (position == text.len) return null;
        const width = std.unicode.utf8ByteSequenceLength(text[position]) catch return error.InvalidQuery;
        if (width > text.len - position) return error.InvalidQuery;
        return std.unicode.utf8Decode(text[position..][0..width]) catch return error.InvalidQuery;
    }
    pub fn matchAt(self: *Matcher, text: []const u8, start: usize) Error!?Match {
        return self.matchInternal(text, start, false) catch |err| return self.translate(err);
    }
    /// Earliest start wins; earlier threads precede a new start in the same
    /// state generation. No repeated suffix scans or backtracking.
    pub fn findFrom(self: *Matcher, text: []const u8, start: usize) Error!?Match {
        return self.matchInternal(text, start, true) catch |err| return self.translate(err);
    }
    fn matchInternal(self: *Matcher, text: []const u8, start: usize, unanchored: bool) Error!?Match {
        if (text.len > std.math.maxInt(u32) or start > text.len or (start < text.len and text[start] & 0xc0 == 0x80)) return error.InvalidQuery;
        var previous: ?u21 = null;
        if (start > 0) {
            var begin = start - 1;
            while (start - begin < 4 and (text[begin] & 0xc0) == 0x80) {
                if (begin == 0) return error.InvalidQuery;
                begin -= 1;
            }
            const width = std.unicode.utf8ByteSequenceLength(text[begin]) catch return error.InvalidQuery;
            if (width != start - begin) return error.InvalidQuery;
            previous = std.unicode.utf8Decode(text[begin..start]) catch return error.InvalidQuery;
        }
        var position = start;
        var scalar = try current(text, position);
        self.active.clearRetainingCapacity();
        self.generation();
        var first = Thread{ .pc = self.root };
        first.slots[0] = @intCast(start);
        try self.closure(&self.active, first, @intCast(position), try self.engine.captureContext(previous, scalar, position == 0));
        var selected: ?Match = null;
        while (true) {
            const next_position = if (scalar) |cp| position + (std.unicode.utf8CodepointSequenceLength(cp) catch return error.InvalidQuery) else position;
            const next_scalar = if (scalar != null) try current(text, next_position) else null;
            const next_context = if (scalar != null) try self.engine.captureContext(scalar, next_scalar, false) else 0;
            self.next.clearRetainingCapacity();
            self.generation();
            for (self.active.items) |thread| {
                try self.engine.charge(1);
                switch (self.code.items[thread.pc]) {
                    .accept => {
                        var matched = Match{ .count = self.engine.capture_count + 1 };
                        for (0..matched.count) |group| {
                            const from = thread.slots[group * 2];
                            const end = thread.slots[group * 2 + 1];
                            if (from != unset and end != unset and from <= end) matched.groups[group] = .{ .start = from, .end = end };
                        }
                        selected = matched;
                        break; // Lower-priority threads cannot beat this match.
                    },
                    .consume => |consume| if (scalar) |cp| {
                        if (try self.engine.captureScalar(consume.node, cp, 0)) {
                            var next_thread = thread;
                            next_thread.pc = consume.next;
                            try self.closure(&self.next, next_thread, @intCast(next_position), next_context);
                        }
                    },
                    else => unreachable,
                }
            }
            if (unanchored and scalar != null and selected == null) {
                var fresh = Thread{ .pc = self.root };
                fresh.slots[0] = @intCast(next_position);
                try self.closure(&self.next, fresh, @intCast(next_position), next_context);
            }
            if (scalar == null or (self.next.items.len == 0 and (selected != null or !unanchored))) return selected;
            std.mem.swap(std.ArrayList(Thread), &self.active, &self.next);
            position = next_position;
            scalar = next_scalar;
        }
    }
};

test "capture regex Pike priorities greedy lazy named UTF8 context and budgets" {
    const a = std.testing.allocator;
    for ([_]struct { pattern: []const u8, text: []const u8, whole: []const u8, group: ?[]const u8 }{
        .{ .pattern = "(a|ab)", .text = "ab", .whole = "a", .group = "a" },
        .{ .pattern = "(ab|a)", .text = "ab", .whole = "ab", .group = "ab" },
        .{ .pattern = "(a+)", .text = "aaa!", .whole = "aaa", .group = "aaa" },
        .{ .pattern = "(a+?)", .text = "aaa!", .whole = "a", .group = "a" },
        .{ .pattern = "(ab){1,3}", .text = "ababab!", .whole = "ababab", .group = "ab" },
        .{ .pattern = "(a)?b", .text = "b", .whole = "b", .group = null },
        .{ .pattern = "(?<word>\\b\\w+\\b)", .text = "한글!", .whole = "한글", .group = "한글" },
        .{ .pattern = "()", .text = "a", .whole = "", .group = "" },
    }) |case| {
        var matcher = try Matcher.init(a, case.pattern, .{}, 2_000_000);
        defer matcher.deinit();
        const match = (try matcher.matchAt(case.text, 0)).?;
        try std.testing.expectEqualStrings(case.whole, case.text[match.whole().start..match.whole().end]);
        if (case.group) |expected| {
            const group = match.groups[1].?;
            try std.testing.expectEqualStrings(expected, case.text[group.start..group.end]);
        } else try std.testing.expectEqual(@as(?Range, null), match.groups[1]);
    }
    var contextual = try Matcher.init(a, "(?m:^(foo)$)", .{}, 2_000_000);
    defer contextual.deinit();
    try std.testing.expect((try contextual.matchAt("x\nfoo\n", 2)) != null);
    try std.testing.expectEqual(@as(?Match, null), try contextual.matchAt("xfoo", 1));
    try std.testing.expectError(error.InvalidQuery, contextual.matchAt("한", 1));
    contextual.engine.max_work = contextual.engine.work;
    try std.testing.expectError(error.QueryTooComplex, contextual.matchAt("foo", 0));
    for ([_][]const u8{ "\\p{Greek}", "(?-u:\\w)", "(?R:a)", "(?x:a)", "(?U:a)", "[a&&b]", "[a--b]", "[a~~b]", "[[:digit:]]", "(?<한>a)", "\\b{start}" }) |pattern| {
        try std.testing.expectError(error.InvalidQuery, Matcher.init(a, pattern, .{}, 200_000));
    }
}

test "capture regex owns AST bounded search and all allocation failures" {
    const Helpers = struct {
        fn check(a: A) !void {
            const pattern = try a.dupe(u8, "(?<first>a?)+(b|c)");
            defer a.free(pattern);
            var matcher = try Matcher.init(a, pattern, .{}, 200_000);
            defer matcher.deinit();
            @memset(pattern, 'x');
            const matched = (try matcher.findFrom("xxaaab", 0)).?;
            try std.testing.expectEqualDeep(Range{ .start = 2, .end = 6 }, matched.whole());
            try std.testing.expectEqual(@as(u32, 1), matcher.engine.captures.get("first").?);
            try std.testing.expectEqual(@as(?Match, null), try matcher.findFrom("xxxxx", 0));
        }
    };
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Helpers.check, .{});
    var matcher = try Matcher.init(std.testing.allocator, "(a*)z", .{}, 200_000);
    defer matcher.deinit();
    const budget = matcher.engine.memory.limit;
    matcher.engine.memory.limit = matcher.engine.memory.used;
    try std.testing.expectError(error.QueryTooComplex, matcher.findFrom("aaaaaz", 0));
    matcher.engine.memory.limit = budget;
    try std.testing.expectEqualDeep(Range{ .start = 0, .end = 6 }, (try matcher.findFrom("aaaaaz", 0)).?.whole());
    const before = matcher.engine.work;
    const text = @as([1000]u8, @splat('a'));
    try std.testing.expectEqual(@as(?Match, null), try matcher.findFrom(&text, 0));
    try std.testing.expect(matcher.engine.work - before < 30_000);
    try std.testing.expectError(error.QueryTooComplex, Matcher.init(std.testing.allocator, "()()()()()()()()()()()()()()()()()", .{}, 200_000));
}

test "ZS-363 capture regex rejects invalid backward UTF-8 sequences at start boundary" {
    var matcher = try Matcher.init(std.testing.allocator, "\\ba", .{}, 100_000);
    defer matcher.deinit();
    // Overlong run of continuation bytes (>3) and truncated 2-byte lead before start.
    try std.testing.expectError(error.InvalidQuery, matcher.matchAt("\x80\x80\x80\x80\x80a", 5));
    try std.testing.expectError(error.InvalidQuery, matcher.matchAt("\xc3a", 1));
    try std.testing.expectError(error.InvalidQuery, matcher.matchAt("\xffa", 1));
    try std.testing.expect((try matcher.matchAt(" a", 1)) != null);
}
