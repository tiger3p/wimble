//! Position algebra over half-open token intervals. Execution is per document and
//! reuses bounded result buffers; no Cartesian product of occurrence lists.
const execution_mod = @import("../runtime/execution.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Interval = struct {
    start: u32,
    end: u32,
    width: u32 = 0,
    extent: u32 = 1,
    gaps: i64 = 0,
    /// Actual submatch position bounds when matching bounds contain synthetic extension.
    offset_start: ?u32 = null,
    offset_end: ?u32 = null,
};
pub const Source = union(enum) {
    term: []const u8,
    or_sources: []const Source,
    near: Near,
    phrase: []const Source,
    repeating: Repeating,
    filter: Filter,
    position_range: PositionRange,
    excluding: Excluding,
    containing: Pair,
    within: Pair,
    none: void,
    relation: Relation,
    positioned: struct { terms: []const []const u8, positions: []const u32 },
    /// Read positions from this field in the enclosing query's coordinate system.
    /// Callers must align analyzers/value gaps; no offset translation is implied.
    field_mask: struct { field: u16, source: *const Source },
    extend: struct { source: *const Source, before: u32 = 0, after: u32 = 0 },
};
pub const RelationKind = enum { before, after, overlapping, not_overlapping, not_containing, not_contained_by };
pub const Relation = struct { source: *const Source, reference: *const Source, kind: RelationKind };
pub const Repeating = struct { source: *const Source, count: u16 };
pub const Filter = struct { source: *const Source, max_gaps: ?u32 = null, max_width: ?u32 = null };
pub const Near = struct { sources: []const Source, slop: u32 = 0, ordered: bool = true };
pub const PositionRange = struct { source: *const Source, start: u32 = 0, end: u32 };
pub const Excluding = struct { include: *const Source, exclude: *const Source, pre: u32 = 0, post: u32 = 0 };
/// containing returns intervals from big, within returns intervals from little.
pub const Pair = struct { big: *const Source, little: *const Source };
pub const Query = struct { field: u16, source: Source, max_work: usize = 1_000_000, max_intervals: usize = 100_000, max_bytes: usize = 32 * 1024 * 1024 };
pub const Error = error{ OutOfMemory, InvalidQuery, QueryTooComplex, CorruptFile, SearchCancelled };
const OffsetBounds = struct {
    start: u32 = std.math.maxInt(u32),
    end: u32 = 0,
    extended: bool = false,
    fn include(self: *OffsetBounds, interval: Interval) void {
        self.start = @min(self.start, interval.offset_start orelse interval.start);
        self.end = @max(self.end, interval.offset_end orelse interval.end);
        self.extended = self.extended or interval.offset_start != null;
    }
    fn apply(self: OffsetBounds, interval: *Interval) void {
        if (self.extended) {
            interval.offset_start = self.start;
            interval.offset_end = self.end;
        }
    }
};
pub const Limits = struct {
    work: usize = 0,
    bytes: usize = 0,
    max_work: usize,
    max_intervals: usize,
    max_bytes: usize,
    pub fn charge(self: *Limits, amount: usize) Error!void {
        try execution_mod.charge(amount);
        if (amount > self.max_work - @min(self.work, self.max_work)) return error.QueryTooComplex;
        self.work += amount;
    }
};
/// Each compiled node has its own reusable buffer. Every leaf occurrence has an independent posting cursor.
pub const Node = struct {
    operation: Operation,
    results: std.ArrayList(Interval) = .empty,
    interval_mode: bool = false,
    pub const Operation = union(enum) {
        leaf: usize,
        or_nodes: []*Node,
        repeating: struct { child: *Node, count: u16 },
        filter: struct { child: *Node, max_gaps: ?u32, max_width: ?u32 },
        near: struct { children: []*Node, slop: u32, ordered: bool },
        position_range: struct { child: *Node, start: u32, end: u32 },
        excluding: struct { include: *Node, exclude: *Node, pre: u32, post: u32 },
        containing: RuntimePair,
        within: RuntimePair,
        none: void,
        relation: struct { source: *Node, reference: *Node, kind: RelationKind },
        positioned: struct { children: []*Node, positions: []const u32 },
        extend: struct { child: *Node, before: u32, after: u32 },
    };
    pub const RuntimePair = struct { big: *Node, little: *Node };
    fn append(self: *Node, arena: Allocator, limits: *Limits, interval: Interval) Error!void {
        try limits.charge(1);
        if (interval.start >= interval.end) return error.CorruptFile;
        if (self.results.items.len >= limits.max_intervals) return error.QueryTooComplex;
        if (self.results.items.len == self.results.capacity) {
            const capacity = @min(limits.max_intervals, @max(@as(usize, 8), self.results.capacity * 2));
            const bytes = capacity * @sizeOf(Interval);
            if (bytes > limits.max_bytes - @min(limits.bytes, limits.max_bytes)) return error.QueryTooComplex;
            // Count all requested buffers, including old buffers retained by an arena.
            try self.results.ensureTotalCapacityPrecise(arena, capacity);
            limits.bytes += bytes;
        }
        self.results.appendAssumeCapacity(interval);
    }
    fn less(_: void, a: Interval, b: Interval) bool {
        if (a.start != b.start) return a.start < b.start;
        if (a.end != b.end) return a.end < b.end;
        return a.gaps < b.gaps;
    }
    pub fn evaluate(self: *Node, arena: Allocator, limits: *Limits, provider: anytype) ![]const Interval {
        try limits.charge(1);
        self.results.clearRetainingCapacity();
        operation: {
            switch (self.operation) {
                .positioned => |phrase| {
                    var lists: [64][]const Interval = undefined;
                    var cursors: [64]usize = @splat(0);
                    for (phrase.children, 0..) |child, i| {
                        lists[i] = try child.evaluate(arena, limits, provider);
                        if (lists[i].len == 0) break :operation;
                    }
                    for (lists[0]) |first| {
                        var matched = true;
                        for (1..phrase.children.len) |i| {
                            const target = std.math.add(u32, first.start, phrase.positions[i]) catch {
                                matched = false;
                                break;
                            };
                            while (cursors[i] < lists[i].len and lists[i][cursors[i]].start < target) : (cursors[i] += 1) try limits.charge(1);
                            try limits.charge(1);
                            if (cursors[i] == lists[i].len or lists[i][cursors[i]].start != target) {
                                matched = false;
                                break;
                            }
                        }
                        if (matched) {
                            const width = phrase.positions[phrase.positions.len - 1] + 1;
                            const end = std.math.add(u32, first.start, width) catch continue;
                            try self.append(arena, limits, .{ .start = first.start, .end = end, .width = width, .extent = width, .gaps = 0 });
                        }
                    }
                },
                .relation => |relation| {
                    const sources = try relation.source.evaluate(arena, limits, provider);
                    const references = try relation.reference.evaluate(arena, limits, provider);
                    const negative = relation.kind == .not_overlapping or relation.kind == .not_containing or relation.kind == .not_contained_by;
                    for (sources) |source| {
                        var found = false;
                        for (references) |reference| {
                            try limits.charge(1);
                            const matches = switch (relation.kind) {
                                .before => source.end <= reference.start,
                                .after => source.start >= reference.end,
                                .overlapping, .not_overlapping => source.start < reference.end and reference.start < source.end,
                                .not_containing => source.start <= reference.start and reference.end <= source.end,
                                .not_contained_by => reference.start <= source.start and source.end <= reference.end,
                            };
                            if (matches) {
                                found = true;
                                break;
                            }
                        }
                        if (found != negative) try self.append(arena, limits, source);
                    }
                },
                .none => {},
                .extend => |extension| {
                    for (try extension.child.evaluate(arena, limits, provider)) |interval| {
                        var result = interval;
                        result.offset_start = interval.offset_start orelse interval.start;
                        result.offset_end = interval.offset_end orelse interval.end;
                        result.start -|= extension.before;
                        result.end +|= extension.after;
                        result.extent +|= (interval.start - result.start);
                        result.extent +|= (result.end - interval.end);
                        try self.append(arena, limits, result);
                    }
                },
                .leaf => |id| {
                    for (try provider.positions(id)) |pos| {
                        if (pos == std.math.maxInt(u32)) return error.CorruptFile;
                        try self.append(arena, limits, .{ .start = pos, .end = pos + 1 });
                    }
                },
                .or_nodes => |children| {
                    for (children) |child| for (try child.evaluate(arena, limits, provider)) |interval| {
                        var result = interval;
                        // Native interval disjunction exposes physical width to its parent,
                        // while retaining the selected child's gap count for gap filters.
                        if (self.interval_mode) result.extent = interval.end - interval.start;
                        try self.append(arena, limits, result);
                    };
                    // A bounded stable merge rather than reparsing/materializing a dictionary.
                    var units: usize = 0;
                    std.mem.sort(Interval, self.results.items, &units, struct {
                        fn compare(work: *usize, a: Interval, b: Interval) bool {
                            work.* += 1;
                            return less({}, a, b);
                        }
                    }.compare);
                    try limits.charge(units);
                },
                .near => |near| {
                    if (near.children.len == 0) break :operation;
                    if (near.children.len > 64) return error.InvalidQuery;
                    var lists: [64][]const Interval = undefined;
                    var indices: [64]usize = @splat(0);
                    for (near.children, 0..) |child, i| {
                        lists[i] = try child.evaluate(arena, limits, provider);
                        if (lists[i].len == 0) break :operation;
                    }
                    const count = near.children.len;
                    if (near.ordered) {
                        // Lucene NearSpansOrdered stretch-to-order: later cursors never rewind.
                        for (lists[0]) |first| {
                            var previous = first;
                            var gaps: u64 = 0;
                            for (1..count) |i| {
                                while (indices[i] < lists[i].len and lists[i][indices[i]].start < previous.end) : (indices[i] += 1) {
                                    try limits.charge(1);
                                }
                                if (indices[i] == lists[i].len) break :operation;
                                const current = lists[i][indices[i]];
                                gaps += current.start - previous.end;
                                previous = current;
                                try limits.charge(1);
                            }
                            if (self.interval_mode or gaps <= near.slop) {
                                var extent: u64 = first.extent;
                                var offsets = OffsetBounds{};
                                offsets.include(first);
                                for (1..count) |i| {
                                    extent += lists[i][indices[i]].extent;
                                    offsets.include(lists[i][indices[i]]);
                                }
                                var result = Interval{ .start = first.start, .end = previous.end, .width = if (gaps <= std.math.maxInt(u32)) @intCast(gaps) else std.math.maxInt(u32), .extent = previous.end - first.start, .gaps = @as(i64, previous.end) - first.start - @as(i64, @intCast(extent)) };
                                offsets.apply(&result);
                                try self.append(arena, limits, result);
                            }
                        }
                    } else {
                        // Ordered min window, matching Lucene's overlap-allowing unordered spans.
                        // Monotonic max end is intentional even for variable-width subspans.
                        var max_end: u32 = 0;
                        var total_length: i64 = 0;
                        for (lists[0..count]) |list| {
                            max_end = @max(max_end, list[0].end);
                            total_length += if (self.interval_mode) list[0].extent else list[0].end - list[0].start;
                        }
                        while (true) {
                            var minimum: usize = 0;
                            for (1..count) |i| {
                                try limits.charge(1);
                                const a = lists[i][indices[i]];
                                const b = lists[minimum][indices[minimum]];
                                if (if (self.interval_mode) a.start < b.start or (a.start == b.start and a.end > b.end) else less({}, a, b)) minimum = i;
                            }
                            const first = lists[minimum][indices[minimum]];
                            const gaps = @as(i64, max_end) - first.start - total_length;
                            if (self.interval_mode or gaps <= near.slop) {
                                var offsets = OffsetBounds{};
                                for (0..count) |i| {
                                    try limits.charge(1);
                                    offsets.include(lists[i][indices[i]]);
                                }
                                var result = Interval{ .start = first.start, .end = max_end, .width = max_end - first.start, .extent = max_end - first.start, .gaps = gaps };
                                offsets.apply(&result);
                                try self.append(arena, limits, result);
                            }
                            total_length -= if (self.interval_mode) first.extent else first.end - first.start;
                            indices[minimum] += 1;
                            if (indices[minimum] == lists[minimum].len) break;
                            const next = lists[minimum][indices[minimum]];
                            total_length += if (self.interval_mode) next.extent else next.end - next.start;
                            max_end = @max(max_end, next.end);
                        }
                    }
                },
                .repeating => |repeat| {
                    const children = try repeat.child.evaluate(arena, limits, provider);
                    const count: usize = repeat.count;
                    if (children.len < count) break :operation;
                    for (0..children.len) |i| {
                        var previous = children[i];
                        var extent: u64 = previous.extent;
                        var offsets = OffsetBounds{};
                        offsets.include(previous);
                        try limits.charge(1);
                        var matched: usize = 1;
                        var cursor = i + 1;
                        while (matched < count and cursor < children.len) : (cursor += 1) {
                            try limits.charge(1);
                            const next = children[cursor];
                            if (next.start < previous.end) continue;
                            previous = next;
                            extent += next.extent;
                            offsets.include(next);
                            matched += 1;
                        }
                        if (matched < count) break;
                        const start = children[i].start;
                        const end = previous.end;
                        var result = Interval{ .start = start, .end = end, .extent = end - start, .gaps = @as(i64, end) - start - @as(i64, @intCast(extent)) };
                        offsets.apply(&result);
                        try self.append(arena, limits, result);
                    }
                },
                .filter => |filter| {
                    for (try filter.child.evaluate(arena, limits, provider)) |interval| {
                        try limits.charge(1);
                        if (filter.max_width) |width| if (interval.end - interval.start > width) continue;
                        if (filter.max_gaps) |gaps| if (interval.gaps > gaps) continue;
                        try self.append(arena, limits, interval);
                    }
                },
                .position_range => |range| {
                    for (try range.child.evaluate(arena, limits, provider)) |interval| {
                        try limits.charge(1);
                        if (interval.start >= range.start and interval.end <= range.end) try self.append(arena, limits, interval);
                    }
                },
                .excluding => |exclude| {
                    const include = try exclude.include.evaluate(arena, limits, provider);
                    const excluded = try exclude.exclude.evaluate(arena, limits, provider);
                    var j: usize = 0;
                    for (include) |interval| {
                        const start = @as(i64, interval.start) - exclude.pre;
                        const end = @as(u64, interval.end) + exclude.post;
                        while (j < excluded.len and @as(i64, excluded[j].end) <= start) : (j += 1) {
                            try limits.charge(1);
                        }
                        var k = j;
                        var rejected = false;
                        while (k < excluded.len and excluded[k].start < end) : (k += 1) {
                            try limits.charge(1);
                            if (@as(i64, excluded[k].end) > start) {
                                rejected = true;
                                break;
                            }
                        }
                        if (!rejected) try self.append(arena, limits, interval);
                    }
                },
                .containing, .within => |pair| {
                    const big = try pair.big.evaluate(arena, limits, provider);
                    const little = try pair.little.evaluate(arena, limits, provider);
                    const containing = self.operation == .containing;
                    const primary = if (containing) big else little;
                    const secondary = if (containing) little else big;
                    // Sorted start allows early termination; work limit rejects adversarial products.
                    for (primary) |interval| {
                        for (secondary) |other| {
                            try limits.charge(1);
                            const outer = if (containing) interval else other;
                            const inner = if (containing) other else interval;
                            if (outer.start <= inner.start and outer.end >= inner.end) {
                                try self.append(arena, limits, interval);
                                break;
                            }
                            if (containing and other.start >= interval.end) break;
                            if (!containing and other.start > interval.start) break;
                        }
                    }
                },
            }
        }
        // Extension is a one-for-one wrapper. Clamping can give different
        // child matches an equal start; minimizing here loses their actual
        // offsets/frequency. A combining parent selects its own minimal windows.
        if (self.interval_mode and self.operation != .extend) {
            // Strictly minimal physical windows, preserving start ordering.
            var write = self.results.items.len;
            var minimum_end: u64 = std.math.maxInt(u64);
            var i = self.results.items.len;
            while (i > 0) {
                i -= 1;
                try limits.charge(1);
                // For an equal start only the shortest physical window (and, on
                // equal window, minimum gaps) can be minimal.
                var best = self.results.items[i];
                while (i > 0 and self.results.items[i - 1].start == best.start) {
                    i -= 1;
                    try limits.charge(1);
                    const candidate = self.results.items[i];
                    if (candidate.end < best.end or (candidate.end == best.end and candidate.gaps < best.gaps)) {
                        best = candidate;
                    }
                }
                if (best.end >= minimum_end) continue;
                minimum_end = best.end;
                write -= 1;
                self.results.items[write] = best;
            }
            const count = self.results.items.len - write;
            std.mem.copyForwards(Interval, self.results.items[0..count], self.results.items[write..]);
            self.results.shrinkRetainingCapacity(count);
            if (self.operation == .near) {
                write = 0;
                for (self.results.items) |interval| {
                    if (interval.gaps > self.operation.near.slop) continue;
                    self.results.items[write] = interval;
                    write += 1;
                }
                self.results.shrinkRetainingCapacity(write);
            }
        }
        return self.results.items;
    }
};
