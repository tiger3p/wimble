//! Zero-score membership leaf; ordinary conjunction owns combination and TopK.
const domain = @import("../membership.zig");
const SegmentReader = @import("../../index/read/segment_reader.zig").SegmentReader;
const scorer = @import("scorer.zig");
const presence = @import("../../values/presence.zig");
const execution = @import("../../runtime/execution.zig");
const std = @import("std");

pub const Scorer = struct {
    view: domain.SegmentView,
    segment: *const SegmentReader,
    current: u32 = std.math.maxInt(u32),
    index: usize = 0,
    done: bool = false,

    pub fn handle(self: *@This()) scorer.Scorer {
        return scorer.Scorer.initNative(self, .generic, .{
            .approx_df = self.view.selected,
            .nextFn = next,
            .advanceFn = advance,
            .docFn = doc,
            .scoreFn = scorer.zeroScore,
            .boundFn = bound,
            .probeFn = probe,
            .retainFn = retain,
            .pure_score = true,
        });
    }
    fn nextSparse(self: *@This()) execution.Error!bool {
        while (self.index < self.view.bytes.len / 4) {
            try execution.charge(1);
            const found = std.mem.readInt(u32, self.view.bytes[self.index * 4 ..][0..4], .little);
            self.index += 1;
            if (!self.segment.isDeleted(found)) {
                self.current = found;
                return true;
            }
        }
        self.done = true;
        self.current = std.math.maxInt(u32);
        return false;
    }
    pub fn next(ctx: *anyopaque) execution.Error!bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.done) return false;
        if (self.view.dense) return self.seek(if (self.current == std.math.maxInt(u32)) 0 else self.current + 1);
        const count = self.view.bytes.len / 4;
        const target: u32 = if (self.current == std.math.maxInt(u32))
            0
        else
            std.math.add(u32, self.current, 1) catch {
                self.done = true;
                self.current = std.math.maxInt(u32);
                return false;
            };
        if (self.index > 0 and self.index <= count and std.mem.readInt(u32, self.view.bytes[(self.index - 1) * 4 ..][0..4], .little) >= target) {
            return advance(ctx, target);
        }
        return self.nextSparse();
    }
    pub fn advance(ctx: *anyopaque, target: u32) execution.Error!bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.done) return false;
        if (self.current != std.math.maxInt(u32) and self.current >= target) return true;
        if (!self.view.dense) {
            const count = self.view.bytes.len / 4;
            var low = self.index;
            if (low > 0 and low <= count and std.mem.readInt(u32, self.view.bytes[(low - 1) * 4 ..][0..4], .little) >= target) {
                low = 0;
            }
            var step: usize = 1;
            while (low + step < count and std.mem.readInt(u32, self.view.bytes[(low + step) * 4 ..][0..4], .little) < target) {
                try execution.charge(1);
                low += step;
                step <<= 1;
            }
            var high = @min(count, low + step + 1);
            while (low < high) {
                try execution.charge(1);
                const mid = low + (high - low) / 2;
                if (std.mem.readInt(u32, self.view.bytes[mid * 4 ..][0..4], .little) < target) low = mid + 1 else high = mid;
            }
            self.index = low;
            return self.nextSparse();
        }
        return self.seek(target);
    }
    /// Exact O(1) dense / galloping-sparse membership probe for conjunction followers.
    /// Success positions doc() at target; rejection never searches past target.
    pub fn probe(ctx: *anyopaque, target: u32) execution.Error!bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.done or target >= self.view.docs) return false;
        if (self.view.dense) {
            if (!self.view.contains(target) or self.segment.isDeleted(target)) return false;
            self.current = target;
            return true;
        }
        const count = self.view.bytes.len / 4;
        var low = self.index;
        if (low > 0 and low <= count and std.mem.readInt(u32, self.view.bytes[(low - 1) * 4 ..][0..4], .little) >= target) {
            low = 0;
        }
        if (low >= count) return false;
        var step: usize = 1;
        while (low + step < count and std.mem.readInt(u32, self.view.bytes[(low + step) * 4 ..][0..4], .little) < target) {
            try execution.charge(1);
            low += step;
            step <<= 1;
        }
        var high = @min(count, low + step + 1);
        while (low < high) {
            try execution.charge(1);
            const mid = low + (high - low) / 2;
            if (std.mem.readInt(u32, self.view.bytes[mid * 4 ..][0..4], .little) < target) low = mid + 1 else high = mid;
        }
        self.index = low;
        if (low >= count) return false;
        const found = std.mem.readInt(u32, self.view.bytes[low * 4 ..][0..4], .little);
        if (found != target or self.segment.isDeleted(target)) return false;
        self.index = low + 1;
        self.current = target;
        return true;
    }
    /// Intersect a 64-document address window [first, first + 64) against this
    /// membership domain and segment deletions in a single word operation.
    pub fn retain(ctx: *anyopaque, first: u32, source: u64) execution.Error!u64 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (source == 0 or self.done or first >= self.view.docs) return 0;
        if (self.view.dense) {
            var bits = source & presence.word(u64, self.view.bytes, first);
            const avail = self.view.docs - first;
            if (avail < 64) bits &= (@as(u64, 1) << @as(u6, @intCast(avail))) - 1;
            if (bits != 0) if (self.segment.del) |*del| {
                bits &= ~del.word(u64, first);
            };
            return bits;
        }
        const count = self.view.bytes.len / 4;
        var low = self.index;
        if (low > 0 and low <= count and std.mem.readInt(u32, self.view.bytes[(low - 1) * 4 ..][0..4], .little) >= first) {
            low = 0;
        }
        if (low >= count) return 0;
        var step: usize = 1;
        while (low + step < count and std.mem.readInt(u32, self.view.bytes[(low + step) * 4 ..][0..4], .little) < first) {
            try execution.charge(1);
            low += step;
            step <<= 1;
        }
        var high = @min(count, low + step + 1);
        while (low < high) {
            try execution.charge(1);
            const mid = low + (high - low) / 2;
            if (std.mem.readInt(u32, self.view.bytes[mid * 4 ..][0..4], .little) < first) low = mid + 1 else high = mid;
        }
        const limit = @min(@as(u64, self.view.docs), @as(u64, first) + 64);
        var bits: u64 = 0;
        var i = low;
        while (i < count) : (i += 1) {
            const id = std.mem.readInt(u32, self.view.bytes[i * 4 ..][0..4], .little);
            if (id >= limit) break;
            const mask = @as(u64, 1) << @as(u6, @intCast(id - first));
            if (source & mask != 0) bits |= mask;
        }
        self.index = i;
        if (bits != 0) if (self.segment.del) |*del| {
            bits &= ~del.word(u64, first);
        };
        return bits;
    }
    fn seek(self: *@This(), target: u32) execution.Error!bool {
        var wanted = target;
        while (try self.view.nextDense(wanted)) |found| {
            if (!self.segment.isDeleted(found)) {
                self.current = found;
                return true;
            }
            wanted = found + 1;
        }
        self.done = true;
        self.current = std.math.maxInt(u32);
        return false;
    }
    pub fn doc(ctx: *anyopaque) u32 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.current;
    }
    fn bound(_: *anyopaque) error{}!?scorer.ScoreBound {
        return .{ .score = 0, .end_doc = std.math.maxInt(u32) };
    }
};
