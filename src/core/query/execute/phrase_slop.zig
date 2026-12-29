//! Sloppy phrase windows and repeated-term occurrence resolution.
//! The Scorer owns the lists, indices and queue; Matcher borrows that owner.
//! Each occurrence advances monotonically and repeated terms stay distinct.

const execution_mod = @import("../../runtime/execution.zig");
const std = @import("std");

const Entry = struct { adjusted_position: i64, query_position: u32, term_index: usize };
pub const Queue = std.PriorityQueue(Entry, void, compare);
fn compare(_: void, left: Entry, right: Entry) std.math.Order {
    if (left.adjusted_position != right.adjusted_position) return std.math.order(left.adjusted_position, right.adjusted_position);
    if (left.query_position != right.query_position) return std.math.order(left.query_position, right.query_position);
    return std.math.order(left.term_index, right.term_index);
}

/// Owner is phrase.Scorer: query bindings and reusable scratch stay there.
/// Matcher is document-local; best window positions are snapshotted when the
/// minimal distance is established so subsequent lead/repeated-term advances
/// cannot corrupt captured highlight ranges or passage scores.
pub fn Matcher(comptime Owner: type) type {
    return struct {
        owner: *Owner,
        window_end: i64 = std.math.minInt(i64),
        fn snapshotBest(self: *@This()) void {
            if (self.owner.capture == null) return;
            for (self.owner.slop_lists, self.owner.slop_indices, self.owner.slop_best) |list, index, *best| {
                best.* = list[index];
            }
        }
        fn captureMatch(self: *@This()) !void {
            const context = self.owner.capture orelse return;
            var start = self.owner.slop_best[0];
            var end = start;
            for (self.owner.slop_best[1..]) |position| {
                start = @min(start, position);
                end = @max(end, position);
            }
            if (!context.individual_token_ranges) try context.positions(self.owner.capture_tokens, start, end);
            for (self.owner.terms, self.owner.slop_best) |term, position| {
                try context.scorePosition(self.owner.capture_tokens, term.text, position);
            }
        }
        fn queueEntry(self: *@This(), i: usize) Entry {
            const offset = self.owner.terms[i].position;
            return .{ .adjusted_position = @as(i64, self.owner.slop_lists[i][self.owner.slop_indices[i]]) - offset, .query_position = offset, .term_index = i };
        }
        fn advanceOccurrence(self: *@This(), i: usize) !bool {
            try execution_mod.charge(self.owner.terms.len);
            if (self.owner.capture) |context| try context.charge(1);
            if (self.owner.slop_indices[i] + 1 == self.owner.slop_lists[i].len) return false;
            self.owner.slop_indices[i] += 1;
            self.window_end = @max(self.window_end, self.queueEntry(i).adjusted_position);
            return true;
        }
        fn separateRepeatedOccurrences(self: *@This(), popped: usize) !bool {
            var current = popped;
            while (true) {
                const actual = self.owner.slop_lists[current][self.owner.slop_indices[current]];
                var collision: ?usize = null;
                for (self.owner.terms, 0..) |term, j| {
                    if (j == current or !std.mem.eql(u8, term.text, self.owner.terms[current].text)) continue;
                    if (self.owner.slop_lists[j][self.owner.slop_indices[j]] == actual) {
                        collision = j;
                        break;
                    }
                }
                const other = collision orelse return true;
                const move = if (compare({}, self.queueEntry(current), self.queueEntry(other)) == .lt) current else other;
                const before = self.queueEntry(move);
                if (!try self.advanceOccurrence(move)) return false;
                if (move != popped) try self.owner.slop_heap.update(before, self.queueEntry(move));
                current = move;
            }
        }
        fn frequencyTwoDistinct(self: *@This()) !f32 {
            const l0 = self.owner.slop_lists[0];
            const l1 = self.owner.slop_lists[1];
            if (l0.len == 0 or l1.len == 0) return 0;
            const o0: i64 = self.owner.terms[0].position;
            const o1: i64 = self.owner.terms[1].position;
            const slop: i64 = self.owner.slop;
            var idx0: usize = 0;
            var idx1: usize = 0;
            var p0: i64 = @as(i64, l0[0]) - o0;
            var p1: i64 = @as(i64, l1[0]) - o1;
            var cur_is_0 = (p0 < p1) or (p0 == p1 and o0 <= o1);
            var window_end: i64 = if (p0 >= p1) p0 else p1;
            var distance: i64 = window_end - (if (cur_is_0) p0 else p1);
            var successor: i64 = if (cur_is_0) p1 else p0;
            var total: f32 = 0;
            var work_steps: usize = 0;
            var borrowed_lw = execution_mod.borrowLocalWork(execution_mod.borrowCurrent());
            defer {
                if (borrowed_lw) |*lw| lw.finish();
            }
            while (true) {
                work_steps += 2;
                if (work_steps >= 64) {
                    if (borrowed_lw) |*lw| try lw.charge(work_steps) else try execution_mod.charge(work_steps);
                    work_steps = 0;
                }
                if (cur_is_0) {
                    idx0 += 1;
                    if (idx0 == l0.len) break;
                    p0 = @as(i64, l0[idx0]) - o0;
                    if (p0 > window_end) window_end = p0;
                    if (p0 > successor) {
                        if (distance <= slop) total += 1.0 / (1.0 + @as(f32, @floatFromInt(distance)));
                        cur_is_0 = false;
                        successor = p0;
                        distance = window_end - p1;
                    } else {
                        const nd = window_end - p0;
                        if (nd < distance) distance = nd;
                    }
                } else {
                    idx1 += 1;
                    if (idx1 == l1.len) break;
                    p1 = @as(i64, l1[idx1]) - o1;
                    if (p1 > window_end) window_end = p1;
                    if (p1 > successor) {
                        if (distance <= slop) total += 1.0 / (1.0 + @as(f32, @floatFromInt(distance)));
                        cur_is_0 = true;
                        successor = p1;
                        distance = window_end - p0;
                    } else {
                        const nd = window_end - p1;
                        if (nd < distance) distance = nd;
                    }
                }
            }
            if (work_steps != 0) {
                if (borrowed_lw) |*lw| try lw.charge(work_steps) else try execution_mod.charge(work_steps);
            }
            if (distance <= slop) total += 1.0 / (1.0 + @as(f32, @floatFromInt(distance)));
            return total;
        }
        pub fn frequency(self: *@This()) !f32 {
            if (self.owner.terms.len == 2 and !self.owner.has_repeated_terms and self.owner.capture == null) {
                return self.frequencyTwoDistinct();
            }
            const queue = &self.owner.slop_heap;
            queue.items.len = 0;
            const has_rep = self.owner.has_repeated_terms;
            for (self.owner.terms, 0..) |term, i| {
                var repeat: usize = 0;
                if (has_rep) {
                    for (self.owner.terms[0..i]) |previous| if (std.mem.eql(u8, previous.text, term.text)) {
                        repeat += 1;
                    };
                }
                if (repeat >= self.owner.slop_lists[i].len) return 0;
                self.owner.slop_indices[i] = repeat;
                const item = self.queueEntry(i);
                self.window_end = @max(self.window_end, item.adjusted_position);
                try queue.push(self.owner.arena, item);
            }
            if (queue.count() == 1) return @floatFromInt(self.owner.slop_lists[0].len);
            var current = queue.pop().?.term_index;
            var distance = self.window_end - self.queueEntry(current).adjusted_position;
            var successor = queue.peek().?.adjusted_position;
            var total: f32 = 0;
            self.snapshotBest();
            while (try self.advanceOccurrence(current)) {
                if (has_rep and !try self.separateRepeatedOccurrences(current)) break;
                const pos = self.queueEntry(current).adjusted_position;
                if (pos > successor) {
                    try queue.push(self.owner.arena, self.queueEntry(current));
                    if (distance <= self.owner.slop) {
                        total += 1 / (1 + @as(f32, @floatFromInt(distance)));
                        try self.captureMatch();
                    }
                    current = queue.pop().?.term_index;
                    successor = queue.peek().?.adjusted_position;
                    distance = self.window_end - self.queueEntry(current).adjusted_position;
                    self.snapshotBest();
                } else {
                    const next_distance = self.window_end - pos;
                    if (next_distance < distance) {
                        distance = next_distance;
                        self.snapshotBest();
                    }
                }
            }
            if (distance <= self.owner.slop) {
                total += 1 / (1 + @as(f32, @floatFromInt(distance)));
                try self.captureMatch();
            }
            return total;
        }
    };
}
