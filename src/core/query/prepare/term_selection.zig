//! Snapshot-wide bounded multi-term selection. Evicted strings are freed immediately.
const allocation_test_mod = @import("../../testing/allocations.zig");
const locations = @import("term_sources.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Error = error{ OutOfMemory, InvalidQuery, TooManyTerms, QueryTooComplex, CorruptFile };

pub const Source = locations.Source;
pub const Candidate = struct {
    term: []const u8,
    boost: f32,
    doc_freq: u64,
    first_source: ?Source = null,
    more_sources: std.ArrayList(Source) = .empty,

    pub fn source(self: *const Candidate, segment: usize) ?Source {
        return (locations.View{ .first = self.first_source, .more = self.more_sources.items }).find(segment);
    }
    pub fn destroy(self: *Candidate, gpa: Allocator) void {
        self.more_sources.deinit(gpa);
        gpa.free(self.term);
        gpa.destroy(self);
    }
};
fn byteOrder(work: *usize, a: []const u8, b: []const u8) std.math.Order {
    for (a[0..@min(a.len, b.len)], b[0..@min(a.len, b.len)]) |left, right| {
        work.* += 1;
        if (left != right) return std.math.order(left, right);
    }
    return std.math.order(a.len, b.len);
}
fn compare(work: *usize, a: *Candidate, b: *Candidate) std.math.Order {
    work.* += 1;
    const score = std.math.order(a.boost, b.boost);
    return if (score != .eq) score else byteOrder(work, b.term, a.term);
}
pub const Selection = struct {
    gpa: Allocator,
    capacity: usize,
    truncate: bool,
    max_terms: usize,
    max_bytes: usize,
    term_bytes: usize = 0,
    last_work: usize = 0,
    // The same reserved storage is an append-only list when truncate is false.
    // Only top-term selection uses heap ordering, peek, or pop. Count, sorting,
    // and cleanup need only the owned item slice in either mode.
    queue: std.PriorityQueue(*Candidate, *usize, compare) = .initContext(undefined),
    selected: std.StringHashMapUnmanaged(*Candidate) = .empty,
    pub fn init(gpa: Allocator, capacity: usize, truncate: bool, max_terms: usize, max_bytes: usize) Error!Selection {
        if (capacity == 0 or max_terms == 0) return error.QueryTooComplex;
        return .{ .gpa = gpa, .capacity = capacity, .truncate = truncate, .max_terms = max_terms, .max_bytes = max_bytes };
    }
    pub fn deinit(self: *Selection) void {
        for (self.queue.items) |candidate| candidate.destroy(self.gpa);
        self.queue.deinit(self.gpa);
        self.selected.deinit(self.gpa);
    }
    /// Per-operation hashing/copy byte allowance plus actual heap/sort comparisons.
    /// Reader charges this after each bounded offer/sort; exceeding the budget aborts
    /// the complete query before any result is returned.
    pub fn work(self: *const Selection) usize {
        return self.last_work;
    }
    pub fn offer(self: *Selection, term: []const u8, boost: f32, doc_freq: u32) Error!void {
        return self.offerSource(term, boost, doc_freq, null);
    }
    pub fn offerSource(self: *Selection, term: []const u8, boost: f32, doc_freq: u32, location: ?Source) Error!void {
        self.last_work = 1 + 4 * term.len;
        if (self.truncate) self.queue.context = &self.last_work;
        if (std.math.isNan(boost) or boost == std.math.inf(f32)) return error.InvalidQuery;
        if (self.selected.get(term)) |candidate| {
            if (candidate.boost != boost) return error.InvalidQuery;
            const combined = std.math.add(u64, candidate.doc_freq, doc_freq) catch return error.CorruptFile;
            if (location) |value| {
                if (candidate.first_source == null) {
                    candidate.first_source = value;
                } else {
                    const previous = if (candidate.more_sources.items.len == 0) candidate.first_source.?.segment else candidate.more_sources.items[candidate.more_sources.items.len - 1].segment;
                    if (value.segment <= previous) return error.CorruptFile;
                    try candidate.more_sources.append(self.gpa, value);
                }
            }
            candidate.doc_freq = combined;
            return;
        }
        const full = self.queue.count() == self.capacity;
        if (full) {
            if (!self.truncate) return error.TooManyTerms;
            const candidate = Candidate{ .term = term, .boost = boost, .doc_freq = doc_freq };
            if (compare(&self.last_work, @constCast(&candidate), self.queue.peek().?) != .gt) return;
        } else if (self.queue.count() >= self.max_terms) return error.QueryTooComplex;
        const old_length = if (full) self.queue.peek().?.term.len else 0;
        const base = self.term_bytes - old_length;
        if (term.len > self.max_bytes - base) return error.QueryTooComplex;
        // Reserve and allocate before changing membership; failure preserves all existing candidates.
        try self.queue.ensureUnusedCapacity(self.gpa, 1);
        try self.selected.ensureUnusedCapacity(self.gpa, 1);
        const owned = try self.gpa.dupe(u8, term);
        errdefer self.gpa.free(owned);
        const added = try self.gpa.create(Candidate);
        errdefer self.gpa.destroy(added);
        added.* = .{ .term = owned, .boost = boost, .doc_freq = doc_freq, .first_source = location };
        if (full) {
            const removed = self.queue.pop().?;
            self.last_work += 2 * removed.term.len;
            std.debug.assert(self.selected.remove(removed.term));
            removed.destroy(self.gpa);
        }
        if (self.truncate) {
            self.queue.push(self.gpa, added) catch unreachable; // Capacity reserved above.
        } else {
            // Every admitted term is retained: maintaining a priority here has
            // no consumer. Keep the already reserved slice and sort only once.
            std.debug.assert(self.queue.items.len < self.queue.capacity());
            self.queue.items.len += 1;
            self.queue.items[self.queue.items.len - 1] = added;
        }
        self.selected.putAssumeCapacity(owned, added);
        self.term_bytes = base + term.len;
    }
    /// Transfer all candidate allocations to the caller after it has retained
    /// the sorted pointers. Preparation uses its owning arena; other callers
    /// must destroy each transferred Candidate themselves.
    pub fn releaseAll(self: *Selection) void {
        self.queue.items.len = 0;
        self.selected.clearRetainingCapacity();
    }
    pub fn sorted(self: *Selection, arena: Allocator) ![]*const Candidate {
        const result = try arena.alloc(*const Candidate, self.queue.count());
        self.last_work = 0;
        var ordered = true;
        for (self.queue.items, result, 0..) |candidate, *out, i| {
            out.* = candidate;
            if (i != 0 and ordered) {
                self.last_work += 1;
                ordered = byteOrder(&self.last_work, result[i - 1].term, candidate.term) != .gt;
            }
        }
        // Terms are unique by the membership map, so stability has no effect.
        // Avoid block sort's fixed scratch initialization for tiny selections.
        if (!ordered) std.mem.sortUnstable(*const Candidate, result, &self.last_work, struct {
            fn less(work_units: *usize, a: *const Candidate, b: *const Candidate) bool {
                work_units.* += 1;
                return byteOrder(work_units, a.term, b.term) == .lt;
            }
        }.less);
        return result;
    }
};

fn sourceOwnership(a: Allocator) !void {
    var selection = try Selection.init(a, 4, false, 4, 128);
    defer selection.deinit();
    for (0..17) |segment| try selection.offerSource("alpha", 1, 1, .{ .segment = segment * 2, .offset = segment + 42, .doc_freq = 1 });
    try selection.offerSource("beta", 1, 3, .{ .segment = 1, .offset = 999, .doc_freq = 3 });
    const candidates = try selection.sorted(a);
    defer a.free(candidates);
    try std.testing.expectEqual(@as(u64, 17), candidates[0].doc_freq);
    for (0..34) |segment| {
        const location = candidates[0].source(segment);
        if (segment % 2 == 0) {
            try std.testing.expectEqual(segment / 2 + 42, location.?.offset);
        } else try std.testing.expect(location == null);
    }
    try std.testing.expect(candidates[1].source(0) == null);
    try std.testing.expectEqual(@as(u64, 999), candidates[1].source(1).?.offset);
    selection.releaseAll();
    // Selection cleanup must not destroy transferred strings or metadata.
    for (candidates) |candidate| @constCast(candidate).destroy(a);
}

test "enumerated term locations transfer ownership preserve absence and clean allocation failures" {
    try sourceOwnership(std.testing.allocator);
    try allocation_test_mod.checkAllFailures(std.testing.allocator, sourceOwnership, .{});
}

test "top terms select distance boost then bytes, aggregate duplicate df, retain zero negative boosts" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |reverse| {
        var selection = try Selection.init(a, 2, true, 16, 1024);
        defer selection.deinit();
        const candidates = [_]Candidate{ .{ .term = "za", .boost = 0.5, .doc_freq = 2 }, .{ .term = "aa", .boost = 0.5, .doc_freq = 1 }, .{ .term = "exact", .boost = 1, .doc_freq = 4 }, .{ .term = "bad", .boost = -std.math.inf(f32), .doc_freq = 3 } };
        for (0..candidates.len) |i| {
            const c = candidates[if (reverse) candidates.len - i - 1 else i];
            try selection.offer(c.term, c.boost, @intCast(c.doc_freq));
        }
        try selection.offer("aa", 0.5, 10);
        const result = try selection.sorted(a);
        defer a.free(result);
        try std.testing.expectEqualStrings("aa", result[0].term);
        try std.testing.expectEqual(@as(u64, 11), result[0].doc_freq);
        try std.testing.expectEqualStrings("exact", result[1].term);
    }
    var all = try Selection.init(a, 1, false, 10, 100);
    defer all.deinit();
    try all.offer("a", 1, 1);
    try all.offer("a", 1, 2);
    try std.testing.expectError(error.TooManyTerms, all.offer("b", 1, 1));
}
fn failureSelection(a: Allocator) !void {
    var selection = try Selection.init(a, 2, true, 10, 1000);
    defer selection.deinit();
    try selection.offer("worse", -1, 3);
    try selection.offer("a", 0, 1);
    try selection.offer("a", 0, 2);
    try selection.offer("best", 1, 2);
    try selection.offer("b", 0.5, 4);
    const result = try selection.sorted(a);
    defer a.free(result);
    if (result.len != 2 or !std.mem.eql(u8, result[0].term, "b") or !std.mem.eql(u8, result[1].term, "best")) return error.WrongTerms;
}
test "top terms release replaced candidates and every failed allocation" {
    try allocation_test_mod.checkAllFailures(std.testing.allocator, failureSelection, .{});
    var bytes: [65536]u8 = undefined;
    var memory = std.heap.FixedBufferAllocator.init(&bytes);
    var selection = try Selection.init(memory.allocator(), 4, true, 16, 256);
    defer selection.deinit();
    // A fixed buffer does not recycle arbitrary frees, so use decreasing quality: only K clones.
    var buf: [32]u8 = undefined;
    for (0..10000) |i| try selection.offer(try std.fmt.bufPrint(&buf, "term{d:0>5}", .{i}), 1, 1);
    try std.testing.expectEqual(@as(usize, 4), selection.queue.count());
    var tracking = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var churn = try Selection.init(tracking.allocator(), 4, true, 16, 256);
    defer churn.deinit();
    for (0..10000) |i| {
        try churn.offer(try std.fmt.bufPrint(&buf, "replacement{d:0>5}", .{i}), @floatFromInt(i), 1);
        try std.testing.expect(tracking.allocated_bytes - tracking.freed_bytes < 32768);
    }
    const result = try churn.sorted(std.testing.allocator);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("replacement09996", result[0].term);
    try std.testing.expectEqualStrings("replacement09999", result[3].term);
}

test "selector work counts compared bytes instead of poisoning short offers with longest retained term" {
    const a = std.testing.allocator;
    const long = try a.alloc(u8, 16000);
    defer a.free(long);
    @memset(long, 's');
    var selection = try Selection.init(a, 4, true, 16, 65536);
    defer selection.deinit();
    try selection.offer(long, 1, 1);
    try std.testing.expect(selection.work() >= 4 * long.len);
    for ([_][]const u8{ "z1", "z2", "z3" }) |term| try selection.offer(term, 1, 1);
    try selection.offer("zz", 1, 1);
    try std.testing.expect(selection.work() < 64);
    const sorted = try selection.sorted(a);
    defer a.free(sorted);
    try std.testing.expectEqual(@as(usize, 4), sorted.len);
    try std.testing.expect(selection.work() < 64);
}

test "exhaustive selection preserves global limits duplicate DF boost checks and lexical results" {
    const a = std.testing.allocator;
    const candidates = [_]Candidate{
        .{ .term = "zeta", .boost = 0.25, .doc_freq = 2 },
        .{ .term = "alpha", .boost = 0.75, .doc_freq = 1 },
        .{ .term = "mu", .boost = -std.math.inf(f32), .doc_freq = 4 },
        .{ .term = "alpha", .boost = 0.75, .doc_freq = 3 },
    };
    for ([_]bool{ false, true }) |reverse| {
        var all = try Selection.init(a, 3, false, 3, 11);
        defer all.deinit();
        for (0..candidates.len) |i| {
            const candidate = candidates[if (reverse) candidates.len - 1 - i else i];
            try all.offer(candidate.term, candidate.boost, @intCast(candidate.doc_freq));
            try std.testing.expectEqual(1 + 4 * candidate.term.len, all.work());
        }
        try std.testing.expectEqual(@as(usize, 3), all.queue.count());
        try std.testing.expectEqual(@as(usize, 11), all.term_bytes);
        // Duplicates still aggregate when both distinct-term and byte limits
        // are full; neither their order nor their boost ranks the membership.
        const result = try all.sorted(a);
        defer a.free(result);
        try std.testing.expect(all.work() > 0);
        const names = [_][]const u8{ "alpha", "mu", "zeta" };
        const dfs = [_]u64{ 4, 4, 2 };
        const boosts = [_]f32{ 0.75, -std.math.inf(f32), 0.25 };
        for (result, names, dfs, boosts) |candidate, name, df, boost| {
            try std.testing.expectEqualStrings(name, candidate.term);
            try std.testing.expectEqual(df, candidate.doc_freq);
            try std.testing.expectEqual(boost, candidate.boost);
        }
        try std.testing.expectError(error.TooManyTerms, all.offer("omega", 1, 1));
        try std.testing.expectError(error.InvalidQuery, all.offer("alpha", 0.5, 1));
        try std.testing.expectError(error.InvalidQuery, all.offer("alpha", std.math.nan(f32), 1));
        try std.testing.expectError(error.InvalidQuery, all.offer("alpha", std.math.inf(f32), 1));
        try std.testing.expectEqual(@as(u64, 4), all.selected.get("alpha").?.doc_freq);
        try std.testing.expectEqual(@as(usize, 3), all.queue.count());
        try std.testing.expectEqual(@as(usize, 11), all.term_bytes);
    }
    var nodes = try Selection.init(a, 3, false, 2, 32);
    defer nodes.deinit();
    try nodes.offer("a", 1, 1);
    try nodes.offer("b", 1, 1);
    try std.testing.expectError(error.QueryTooComplex, nodes.offer("c", 1, 1));
    try std.testing.expectEqual(@as(usize, 2), nodes.queue.count());
    var bytes = try Selection.init(a, 3, false, 3, 5);
    defer bytes.deinit();
    try bytes.offer("aa", 1, 2);
    try bytes.offer("bbb", 1, 3);
    try std.testing.expectError(error.QueryTooComplex, bytes.offer("c", 1, 1));
    try bytes.offer("aa", 1, 4);
    try std.testing.expectEqual(@as(u64, 6), bytes.selected.get("aa").?.doc_freq);
    try std.testing.expectEqual(@as(usize, 5), bytes.term_bytes);
}

test "exhaustive selection removes insertion heap work and retains charged final ordering" {
    const a = std.testing.allocator;
    var all = try Selection.init(a, 64, false, 64, 4096);
    defer all.deinit();
    var ranked = try Selection.init(a, 64, true, 64, 4096);
    defer ranked.deinit();
    var all_work: usize = 0;
    var ranked_work: usize = 0;
    var text: [32]u8 = undefined;
    for (0..64) |i| {
        const key = try std.fmt.bufPrint(&text, "shared-prefix-{d:0>2}", .{i});
        try all.offer(key, 1, @intCast(i + 1));
        try ranked.offer(key, 1, @intCast(i + 1));
        try std.testing.expectEqual(1 + 4 * key.len, all.work());
        all_work += all.work();
        ranked_work += ranked.work();
    }
    // Equal-score ascending terms repeatedly become the worst top-term heap
    // candidate. Exhaustive admission performs none of those comparisons.
    try std.testing.expect(ranked_work > all_work);
    const result = try all.sorted(a);
    defer a.free(result);
    try std.testing.expect(all.work() > 0);
    try std.testing.expectEqual(@as(usize, 64), result.len);
    for (result, 0..) |candidate, i| {
        const expected = try std.fmt.bufPrint(&text, "shared-prefix-{d:0>2}", .{i});
        try std.testing.expectEqualStrings(expected, candidate.term);
        try std.testing.expectEqual(@as(u64, @intCast(i + 1)), candidate.doc_freq);
    }
}

test "exhaustive selection retains existing candidates and releases every failed allocation" {
    const Case = struct {
        fn run(a: Allocator) !void {
            var all = try Selection.init(a, 24, false, 24, 144);
            defer all.deinit();
            var text: [16]u8 = undefined;
            for (0..24) |i| {
                const key = try std.fmt.bufPrint(&text, "term{d:0>2}", .{i});
                all.offer(key, 1, @intCast(i + 1)) catch |err| {
                    // Includes queue/map growth, copied key, and Candidate
                    // allocation failures. Capacity may grow; membership may not.
                    try std.testing.expectEqual(i, all.queue.count());
                    try std.testing.expectEqual(i * 6, all.term_bytes);
                    try std.testing.expect(!all.selected.contains(key));
                    for (0..i) |old| {
                        const previous = try std.fmt.bufPrint(&text, "term{d:0>2}", .{old});
                        try std.testing.expectEqual(@as(u64, @intCast(old + 1)), all.selected.get(previous).?.doc_freq);
                    }
                    return err;
                };
            }
            try all.offer("term03", 1, 5);
            try std.testing.expectEqual(@as(usize, 144), all.term_bytes);
            const result = try all.sorted(a);
            defer a.free(result);
            try std.testing.expectEqual(@as(usize, 24), result.len);
            for (result, 0..) |candidate, i| {
                const expected = try std.fmt.bufPrint(&text, "term{d:0>2}", .{i});
                try std.testing.expectEqualStrings(expected, candidate.term);
                try std.testing.expectEqual(@as(u64, if (i == 3) 9 else @intCast(i + 1)), candidate.doc_freq);
            }
        }
    };
    try Case.run(std.testing.allocator);
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Case.run, .{});
}
