//! Bounded merging t-digest with the Dunning--Ertl K_1 (arcsine) scale.
//! Reference: https://arxiv.org/abs/1902.04023, sections 2.3--2.6.
//! Compression controls centroid size, not a guaranteed quantile error.
//! Fixed input/order/partitioning is deterministic. Different partitions or
//! merge orders may produce different estimates; this is not an exact reducer.
//! Accumulation uses working compression 2C; explicit compress finalizes at C.
const selection_mod = @import("../values/selection.zig");
const source_mod = @import("../json/source.zig");
const execution_mod = @import("../runtime/execution.zig");
const std = @import("std");

pub const Centroid = struct {
    mean: f128,
    weight: u64,
    // Explicit tie order makes the fallible heap sort stable by centroid mean.
    order: usize = 0,
};

pub const Partial = struct {
    compression: u16 = 100,
    count: u64 = 0,
    minimum: ?f128 = null,
    maximum: ?f128 = null,
    centroids: []const Centroid = &.{},
};

pub fn validateCompression(compression: u16) !void {
    if (compression < 10 or compression > 10000) return error.InvalidQuery;
}

pub const Collector = struct {
    compression: u16 = 100,
    centroids: []Centroid = &.{},
    input: []Centroid = &.{},
    input_f64: []f64 = &.{},
    centroid_count: usize = 0,
    input_count: usize = 0,
    input_f64_count: usize = 0,
    count: u64 = 0,
    minimum: ?f128 = null,
    maximum: ?f128 = null,
    f64_min: f64 = std.math.inf(f64),
    f64_max: f64 = -std.math.inf(f64),
    has_f64_minmax: bool = false,
    reverse: bool = false,
    all_f64: bool = true,
    /// Last successful compaction scale, not a per-observation trust flag.
    /// Allows an idempotent public-C finish after higher-resolution collection.
    compacted_at: u16 = 0,

    pub fn init(compression: u16) !Collector {
        try validateCompression(compression);
        return .{ .compression = compression };
    }

    pub fn deinit(self: *Collector, a: std.mem.Allocator) void {
        a.free(self.centroids);
        a.free(self.input);
        a.free(self.input_f64);
        self.* = undefined;
    }

    /// Allocated once per nonempty digest. Requested bytes exclude allocator
    /// overhead and are also subject to the caller's aggregation byte budget.
    pub fn capacityBytes(compression: u16) usize {
        return (12 * @as(usize, compression) + 48) * @sizeOf(Centroid);
    }

    fn syncMinMax(self: *Collector) void {
        if (!self.has_f64_minmax) return;
        const lo: f128 = self.f64_min;
        const hi: f128 = self.f64_max;
        self.minimum = @min(self.minimum orelse lo, lo);
        self.maximum = @max(self.maximum orelse hi, hi);
        self.f64_min = std.math.inf(f64);
        self.f64_max = -std.math.inf(f64);
        self.has_f64_minmax = false;
    }

    fn allocate(self: *Collector, a: std.mem.Allocator) !void {
        if (self.input.len != 0) return;
        const size: usize = self.compression;
        // In a K1 greedy pass, all adjacent output pairs except the two forced
        // endpoint boundaries have combined K-span >1. Their total span sum
        // is at most twice the full K-span, i.e. delta. Thus m < delta+3.
        // Working delta=2C fits 2C+8, including a floating-boundary margin.
        if (self.centroids.len == 0) {
            self.centroids = try a.alloc(Centroid, 2 * size + 8);
        }
        // Two digest summaries plus a source's full pending batch must fit
        // together. Never compress an incomplete prefix of a source digest.
        self.input = try a.alloc(Centroid, 10 * size + 40);
    }

    fn allocateF64(self: *Collector, a: std.mem.Allocator) !void {
        if (self.input_f64.len != 0) return;
        const size: usize = self.compression;
        if (self.centroids.len == 0) {
            self.centroids = try a.alloc(Centroid, 2 * size + 8);
        }
        self.input_f64 = try a.alloc(f64, 8 * size + 32);
    }

    fn flushInputF64(self: *Collector, a: std.mem.Allocator) !void {
        self.syncMinMax();
        if (self.input_f64_count == 0) return;
        try self.allocate(a);
        if (self.input_count + self.input_f64_count > self.input.len) return error.QueryTooComplex;
        for (self.input_f64[0..self.input_f64_count], self.input[self.input_count .. self.input_count + self.input_f64_count]) |v, *dst| {
            dst.* = .{ .mean = v, .weight = 1 };
        }
        self.input_count += self.input_f64_count;
        self.input_f64_count = 0;
    }

    pub fn add(self: *Collector, a: std.mem.Allocator, value: f128, budget: anytype) !void {
        try budget.charge(1);
        if (!std.math.isFinite(value)) return error.InvalidQuery;
        return self.addFinite(a, value, budget);
    }

    /// Fast exact-f64 ingestion path: buffers raw `f64` observations without
    /// software `f128` conversions, guaranteeing `compactAt` runs on the stack
    /// `f64` path without needing an allocator.
    pub fn addFiniteF64(self: *Collector, a: std.mem.Allocator, value: f64, budget: anytype) !void {
        const collection_limit = 8 * @as(usize, self.compression) + 32;
        if (!self.all_f64 or self.input_count != 0 or collection_limit > 2048 or self.count >= (@as(u64, 1) << 53)) {
            return self.addFinite(a, @as(f128, value), budget);
        }
        const count = std.math.add(u64, self.count, 1) catch return error.NumericOverflow;
        try self.allocateF64(a);
        if (self.input_f64_count + self.centroid_count >= collection_limit) try self.compactAt(2 * self.compression, budget);
        if (self.input_f64_count + self.centroid_count >= collection_limit) return error.QueryTooComplex;
        self.input_f64[self.input_f64_count] = value;
        self.input_f64_count += 1;
        self.count = count;
        if (value < self.f64_min) self.f64_min = value;
        if (value > self.f64_max) self.f64_max = value;
        self.has_f64_minmax = true;
    }

    /// The typed numeric consumer has already checked the encoding. This entry
    /// avoids rechecking that same finite-value guarantee in each tree bucket.
    pub fn addFinite(self: *Collector, a: std.mem.Allocator, value: f128, budget: anytype) !void {
        if (self.input_f64_count != 0 or self.has_f64_minmax) try self.flushInputF64(a);
        if (self.all_f64) {
            const f: f64 = @floatCast(value);
            if (!std.math.isFinite(f) or @as(f128, f) != value) self.all_f64 = false;
        }
        try self.addWeighted(a, .{ .mean = value, .weight = 1 }, budget);
        self.minimum = @min(self.minimum orelse value, value);
        self.maximum = @max(self.maximum orelse value, value);
    }

    fn addWeighted(self: *Collector, a: std.mem.Allocator, value: Centroid, budget: anytype) !void {
        const count = std.math.add(u64, self.count, value.weight) catch return error.NumericOverflow;
        try self.allocate(a);
        const collection_limit = 8 * @as(usize, self.compression) + 32;
        if (self.input_count + self.centroid_count >= collection_limit) try self.compactAt(2 * self.compression, budget);
        if (self.input_count + self.centroid_count >= collection_limit) return error.QueryTooComplex;
        self.input[self.input_count] = value;
        self.input_count += 1;
        self.count = count;
    }

    /// Once both weighted batches are installed, a compression failure retains
    /// their union for retrying compress. Do not retry merge after such failure.
    /// The source remains borrowed and unchanged, including uncompressed input.
    pub fn merge(self: *Collector, a: std.mem.Allocator, other: *const Collector, budget: anytype) !void {
        try budget.charge(0);
        if (self == other or self.compression != other.compression) return error.InvalidQuery;
        const total = std.math.add(u64, self.count, other.count) catch return error.NumericOverflow;
        if (other.count == 0) return;
        const incoming = other.centroid_count + other.input_count + other.input_f64_count;
        try budget.charge(incoming);
        try self.flushInputF64(a);
        try self.allocate(a);
        try self.compactAt(2 * self.compression, budget);
        if (incoming + self.centroid_count > self.input.len) return error.QueryTooComplex;
        @memcpy(self.input[0..other.centroid_count], other.centroids[0..other.centroid_count]);
        @memcpy(self.input[other.centroid_count .. other.centroid_count + other.input_count], other.input[0..other.input_count]);
        const f64_off = other.centroid_count + other.input_count;
        for (other.input_f64[0..other.input_f64_count], self.input[f64_off..incoming]) |v, *dst| {
            dst.* = .{ .mean = v, .weight = 1 };
        }
        self.input_count = incoming;
        self.count = total;
        self.all_f64 = self.all_f64 and other.all_f64;
        if (other.minimum) |value| self.minimum = @min(self.minimum orelse value, value);
        if (other.maximum) |value| self.maximum = @max(self.maximum orelse value, value);
        if (other.has_f64_minmax) {
            const lo: f128 = other.f64_min;
            const hi: f128 = other.f64_max;
            self.minimum = @min(self.minimum orelse lo, lo);
            self.maximum = @max(self.maximum orelse hi, hi);
        }
        try self.compactAt(2 * self.compression, budget);
    }

    /// Buffered merging, alternating directions to reduce directional bias.
    /// A combined centroid is accepted only when its K_1 span is at most one.
    /// Neither first nor last input centroid is merged. Existing weighted
    /// centroids are indivisible. A whole source digest is combined at once,
    /// never under the incomplete mass of a partially imported source. Equal
    /// input means retain order, including the source's existing centroids.
    /// Finalizes at public C, even if the last working-2C pass left no pending
    /// input. Repeating compress without new input leaves the summary unchanged.
    /// Standalone digests may add/merge afterward; percentile Collector.finish
    /// retains its stricter existing no-further-collection caller contract.
    pub fn compress(self: *Collector, budget: anytype) !void {
        return self.compactAt(self.compression, budget);
    }

    /// Compress to <= C+8 centroids and export a self-contained pure-value summary.
    pub fn exportPartial(self: *Collector, a: std.mem.Allocator, budget: anytype) !Partial {
        try self.compress(budget);
        if (self.count == 0) return .{ .compression = self.compression };
        try budget.charge(1 + self.centroid_count);
        const copied = try a.alloc(Centroid, self.centroid_count);
        for (copied, self.centroids[0..self.centroid_count]) |*dst, src| {
            dst.* = .{ .mean = src.mean, .weight = src.weight, .order = 0 };
        }
        return .{
            .compression = self.compression,
            .count = self.count,
            .minimum = self.minimum,
            .maximum = self.maximum,
            .centroids = copied,
        };
    }

    /// Validate and merge an externally exported pure-value partial summary.
    pub fn mergePartial(self: *Collector, a: std.mem.Allocator, partial: Partial, budget: anytype) !void {
        try budget.charge(0);
        if (partial.compression != self.compression) return error.InvalidQuery;
        if (partial.count == 0) {
            if (partial.centroids.len != 0 or partial.minimum != null or partial.maximum != null) return error.InvalidQuery;
            return;
        }
        const lo = partial.minimum orelse return error.InvalidQuery;
        const hi = partial.maximum orelse return error.InvalidQuery;
        if (!std.math.isFinite(lo) or !std.math.isFinite(hi) or lo > hi) return error.InvalidQuery;
        if (partial.centroids.len == 0 or partial.centroids.len > 2 * @as(usize, self.compression) + 8) return error.InvalidQuery;
        var sum_weight: u64 = 0;
        var partial_all_f64 = blk_f64: {
            const lof: f64 = @floatCast(lo);
            const hif: f64 = @floatCast(hi);
            break :blk_f64 std.math.isFinite(lof) and @as(f128, lof) == lo and std.math.isFinite(hif) and @as(f128, hif) == hi;
        };
        for (partial.centroids) |c| {
            if (!std.math.isFinite(c.mean) or c.weight == 0 or c.mean < lo or c.mean > hi) return error.InvalidQuery;
            if (partial_all_f64) {
                const cf: f64 = @floatCast(c.mean);
                if (!std.math.isFinite(cf) or @as(f128, cf) != c.mean) partial_all_f64 = false;
            }
            sum_weight = std.math.add(u64, sum_weight, c.weight) catch return error.NumericOverflow;
        }
        if (sum_weight != partial.count) return error.InvalidQuery;
        const view = Collector{
            .compression = partial.compression,
            .centroids = @constCast(partial.centroids),
            .centroid_count = partial.centroids.len,
            .count = partial.count,
            .minimum = lo,
            .maximum = hi,
            .all_f64 = partial_all_f64,
        };
        try self.merge(a, &view, budget);
    }

    fn compactAt(self: *Collector, compression: u16, budget: anytype) !void {
        try budget.charge(0);
        self.syncMinMax();
        if (self.input_count == 0 and self.input_f64_count == 0 and (self.centroid_count == 0 or self.compacted_at <= compression)) return;
        if (self.input_f64_count != 0) {
            const length = self.input_f64_count + self.centroid_count;
            std.debug.assert(self.input_count == 0 and self.all_f64 and length <= 2048 and self.count <= (@as(u64, 1) << 53));
            const C64 = struct { mean: f64, weight: u64, order: u32 };
            var buf: [2048]C64 = undefined;
            const items = buf[0..length];
            for (self.input_f64[0..self.input_f64_count], 0..) |v, i| {
                items[i] = .{ .mean = v, .weight = 1, .order = @intCast(i) };
            }
            for (self.centroids[0..self.centroid_count], 0..) |c, i| {
                const idx = self.input_f64_count + i;
                items[idx] = .{ .mean = @floatCast(c.mean), .weight = c.weight, .order = @intCast(idx) };
            }
            try selection_mod.sortBy(C64, items, budget, struct {
                fn less(context: @TypeOf(budget), l: C64, r: C64) !bool {
                    try context.charge(1);
                    return l.mean < r.mean or (l.mean == r.mean and l.order < r.order);
                }
            }.less);
            var out_buf: [2048]Centroid = undefined;
            const total: f64 = @floatFromInt(self.count);
            const comp_f: f64 = @floatFromInt(compression);
            var output_count: usize = 0;
            var completed: u64 = 0;
            var current = items[if (self.reverse) length - 1 else 0];
            var weight_limit = nextWeightLimitF64(comp_f, 0, total);
            for (1..length) |step| {
                try budget.charge(1);
                const next = items[if (self.reverse) length - 1 - step else step];
                const weight = std.math.add(u64, current.weight, next.weight) catch return error.NumericOverflow;
                if (step != 1 and step != length - 1 and @as(f64, @floatFromInt(completed + weight)) <= weight_limit) {
                    const frac = @as(f64, @floatFromInt(next.weight)) / @as(f64, @floatFromInt(weight));
                    const merged = current.mean + (next.mean - current.mean) * frac;
                    current.mean = if (std.math.isFinite(merged)) merged else (current.mean * (1.0 - frac) + next.mean * frac);
                    current.weight = weight;
                } else {
                    if (output_count >= self.centroids.len) return error.QueryTooComplex;
                    out_buf[output_count] = .{ .mean = current.mean, .weight = current.weight, .order = 0 };
                    output_count += 1;
                    completed += current.weight;
                    current = next;
                    weight_limit = nextWeightLimitF64(comp_f, completed, total);
                }
            }
            if (output_count >= self.centroids.len) return error.QueryTooComplex;
            out_buf[output_count] = .{ .mean = current.mean, .weight = current.weight, .order = 0 };
            output_count += 1;
            @memcpy(self.centroids[0..output_count], out_buf[0..output_count]);
            if (self.reverse) std.mem.reverse(Centroid, self.centroids[0..output_count]);
            self.centroid_count = output_count;
            self.input_f64_count = 0;
            self.reverse = !self.reverse;
            self.compacted_at = compression;
            return;
        }
        const length = self.input_count + self.centroid_count;
        @memcpy(self.input[self.input_count..length], self.centroids[0..self.centroid_count]);
        // From here the input owns every weighted observation. If sorting or
        // merging fails, retrying cannot lose or duplicate any centroid.
        self.input_count = length;
        self.centroid_count = 0;
        if (self.all_f64 and length <= 2048 and self.count <= (@as(u64, 1) << 53)) {
            const C64 = struct { mean: f64, weight: u64, order: u32 };
            var buf: [2048]C64 = undefined;
            const items = buf[0..length];
            for (self.input[0..length], items, 0..) |c, *dst, order| {
                dst.* = .{ .mean = @floatCast(c.mean), .weight = c.weight, .order = @intCast(order) };
            }
            try selection_mod.sortBy(C64, items, budget, struct {
                fn less(context: @TypeOf(budget), l: C64, r: C64) !bool {
                    try context.charge(1);
                    return l.mean < r.mean or (l.mean == r.mean and l.order < r.order);
                }
            }.less);
            const total: f64 = @floatFromInt(self.count);
            const comp_f: f64 = @floatFromInt(compression);
            var output_count: usize = 0;
            var completed: u64 = 0;
            var current = items[if (self.reverse) length - 1 else 0];
            var weight_limit = nextWeightLimitF64(comp_f, 0, total);
            for (1..length) |step| {
                try budget.charge(1);
                const next = items[if (self.reverse) length - 1 - step else step];
                const weight = std.math.add(u64, current.weight, next.weight) catch return error.NumericOverflow;
                if (step != 1 and step != length - 1 and @as(f64, @floatFromInt(completed + weight)) <= weight_limit) {
                    const frac = @as(f64, @floatFromInt(next.weight)) / @as(f64, @floatFromInt(weight));
                    const merged = current.mean + (next.mean - current.mean) * frac;
                    current.mean = if (std.math.isFinite(merged)) merged else (current.mean * (1.0 - frac) + next.mean * frac);
                    current.weight = weight;
                } else {
                    if (output_count >= self.centroids.len) return error.QueryTooComplex;
                    self.centroids[output_count] = .{ .mean = current.mean, .weight = current.weight, .order = 0 };
                    output_count += 1;
                    completed += current.weight;
                    current = next;
                    weight_limit = nextWeightLimitF64(comp_f, completed, total);
                }
            }
            if (output_count >= self.centroids.len) return error.QueryTooComplex;
            self.centroids[output_count] = .{ .mean = current.mean, .weight = current.weight, .order = 0 };
            output_count += 1;
            if (self.reverse) std.mem.reverse(Centroid, self.centroids[0..output_count]);
            self.centroid_count = output_count;
            self.input_count = 0;
            self.reverse = !self.reverse;
            self.compacted_at = compression;
            return;
        }
        for (self.input[0..length], 0..) |*centroid, order| centroid.order = order;
        try selection_mod.sortBy(Centroid, self.input[0..length], budget, struct {
            fn less(context: @TypeOf(budget), left: Centroid, right: Centroid) !bool {
                try context.charge(1);
                return left.mean < right.mean or (left.mean == right.mean and left.order < right.order);
            }
        }.less);
        const total: f128 = @floatFromInt(self.count);
        var output_count: usize = 0;
        var completed: u64 = 0;
        var current = self.input[if (self.reverse) length - 1 else 0];
        var weight_limit = nextWeightLimit(compression, 0, total);
        for (1..length) |step| {
            try budget.charge(1);
            const next = self.input[if (self.reverse) length - 1 - step else step];
            const weight = std.math.add(u64, current.weight, next.weight) catch return error.NumericOverflow;
            if (step != 1 and step != length - 1 and @as(f128, @floatFromInt(completed + weight)) <= weight_limit) {
                // f128 avoids rounding u64 input through f64 and safely spans
                // the difference between any two finite f64 input values.
                current.mean = interpolate(current.mean, next.mean, @as(f128, @floatFromInt(next.weight)) / @as(f128, @floatFromInt(weight)));
                current.weight = weight;
            } else {
                if (output_count >= self.centroids.len) return error.QueryTooComplex;
                self.centroids[output_count] = current;
                output_count += 1;
                completed += current.weight;
                current = next;
                weight_limit = nextWeightLimit(compression, completed, total);
            }
        }
        if (output_count >= self.centroids.len) return error.QueryTooComplex;
        self.centroids[output_count] = current;
        output_count += 1;
        if (self.reverse) std.mem.reverse(Centroid, self.centroids[0..output_count]);
        self.centroid_count = output_count;
        self.input_count = 0;
        self.reverse = !self.reverse;
        self.compacted_at = compression;
    }

    fn nextWeightLimitF64(compression: f64, completed: u64, total: f64) f64 {
        const q0 = @as(f64, @floatFromInt(completed)) / total;
        const k0 = (compression / (2.0 * std.math.pi)) * std.math.asin(std.math.clamp(2.0 * q0 - 1.0, -1.0, 1.0));
        const k1 = k0 + 1.0;
        const q1 = if (k1 >= compression / 4.0) 1.0 else (std.math.sin((2.0 * std.math.pi * k1) / compression) + 1.0) * 0.5;
        return total * std.math.clamp(q1, 0.0, 1.0);
    }

    /// Quantile interpolation follows centroid midpoint ranks, with singleton
    /// exclusion and observed extrema as in the reference MergingDigest.
    /// This is deliberately not the exact mode's type-7 interpolation.
    pub fn quantile(self: *const Collector, q: f128, budget: anytype) !?f128 {
        if (!std.math.isFinite(q) or q < 0 or q > 1 or self.input_count != 0 or self.input_f64_count != 0) return error.InvalidQuery;
        return self.quantilePrepared(q, budget);
    }

    /// The caller owns the prior q-in-[0,1] validation and successful compress.
    /// Percentile request preparation and finish already establish both facts.
    pub fn quantilePrepared(self: *const Collector, q: f128, budget: anytype) !?f128 {
        try budget.charge(1);
        if (self.count == 0) return null;
        const items = self.centroids[0..self.centroid_count];
        if (items.len == 1) return items[0].mean;
        const total: f128 = @floatFromInt(self.count);
        const index = q * total;
        if (index < 1) return self.minimum.?;
        if (index > total - 1) return self.maximum.?;
        const first_weight: f128 = @floatFromInt(items[0].weight);
        const last_weight: f128 = @floatFromInt(items[items.len - 1].weight);
        if (first_weight > 1 and index < first_weight / 2) return interpolate(self.minimum.?, items[0].mean, (index - 1) / (first_weight / 2 - 1));
        if (last_weight > 1 and total - index <= last_weight / 2) {
            // Weighted merge input can have tied, nonsingleton extrema. At a
            // two-value last centroid the interpolation interval is empty.
            if (last_weight == 2) return self.maximum.?;
            return interpolate(self.maximum.?, items[items.len - 1].mean, (total - index - 1) / (last_weight / 2 - 1));
        }
        var midpoint = first_weight / 2;
        for (items[0 .. items.len - 1], items[1..]) |left, right| {
            try budget.charge(1);
            const distance = @as(f128, @floatFromInt(left.weight + right.weight)) / 2;
            if (midpoint + distance > index) {
                var left_excluded: f128 = 0;
                var right_excluded: f128 = 0;
                if (left.weight == 1) {
                    if (index - midpoint < 0.5) return left.mean;
                    left_excluded = 0.5;
                }
                if (right.weight == 1) {
                    if (midpoint + distance - index <= 0.5) return right.mean;
                    right_excluded = 0.5;
                }
                const from_left = index - midpoint - left_excluded;
                const from_right = midpoint + distance - index - right_excluded;
                return interpolate(left.mean, right.mean, from_left / (from_left + from_right));
            }
            midpoint += distance;
        }
        return self.maximum.?;
    }
};

fn interpolate(left: f128, right: f128, fraction: f128) f128 {
    // Opposite-sign finite f128 endpoints can overflow their difference even
    // though the convex combination is finite. Numeric field inputs are at
    // most f64/u64, but the standalone digest accepts finite f128 as well.
    if ((left < 0) != (right < 0)) return left * (1 - fraction) + right * fraction;
    return left + (right - left) * fraction;
}

/// Invert k(q_left)+1 once per emitted centroid, rather than computing arcsine
/// for every candidate merge. This is the reference K-size merging rule.
fn nextWeightLimit(compression: u16, completed: u64, total: f128) f128 {
    const q: f64 = @floatCast(@as(f128, @floatFromInt(completed)) / total);
    const theta = std.math.asin(@max(-1, @min(1, 2 * q - 1))) + 2 * std.math.pi / @as(f64, @floatFromInt(compression));
    const limit: f64 = if (theta >= std.math.pi / 2.0) 1 else (@sin(theta) + 1) / 2;
    return total * @as(f128, limit);
}

fn expectK1Invariant(digest: *const Collector) !void {
    try std.testing.expectEqual(@as(usize, 0), digest.input_count);
    var completed: u64 = 0;
    var previous: f128 = -std.math.inf(f128);
    for (digest.centroids[0..digest.centroid_count]) |centroid| {
        try std.testing.expect(centroid.weight > 0);
        try std.testing.expect(std.math.isFinite(centroid.mean));
        try std.testing.expect(centroid.mean >= previous);
        previous = centroid.mean;
        // Independent forward-scale oracle. The merge implementation uses an
        // inverse cutoff, so this does not repeat its acceptance computation.
        const left: f64 = @floatCast(@as(f128, @floatFromInt(completed)) / @as(f128, @floatFromInt(digest.count)));
        completed += centroid.weight;
        const right: f64 = @floatCast(@as(f128, @floatFromInt(completed)) / @as(f128, @floatFromInt(digest.count)));
        const span = @as(f64, @floatFromInt(digest.compression)) / (2 * std.math.pi) * (std.math.asin(2 * right - 1) - std.math.asin(2 * left - 1));
        // Single observations are the canonical exception. Whole weighted
        // merges get no blanket exception for a large indivisible centroid.
        if (centroid.weight != 1) try std.testing.expect(span <= 1 + 1e-9);
    }
    try std.testing.expectEqual(digest.count, completed);
}

test "tdigest bounded K1 merging preserves exact extremes mass duplicates and deterministic partition" {
    const a = std.testing.allocator;
    const budget = source_mod.ExecutionBudget{};
    var whole = try Collector.init(100);
    defer whole.deinit(a);
    var left = try Collector.init(100);
    defer left.deinit(a);
    var right = try Collector.init(100);
    defer right.deinit(a);
    var repeated = try Collector.init(100);
    defer repeated.deinit(a);
    for (0..20000) |i| {
        const number: f128 = @floatFromInt((i * 7919) % 20000);
        try whole.add(a, number, budget);
        try (if (i % 2 == 0) &left else &right).add(a, number, budget);
        try repeated.add(a, 17, budget);
    }
    try left.merge(a, &right, budget);
    try whole.compress(budget);
    try left.compress(budget);
    try repeated.compress(budget);
    try expectK1Invariant(&whole);
    try expectK1Invariant(&left);
    try expectK1Invariant(&repeated);
    for ([_]*Collector{ &whole, &left }) |digest| {
        var mass: u64 = 0;
        for (digest.centroids[0..digest.centroid_count]) |centroid| mass += centroid.weight;
        try std.testing.expectEqual(@as(u64, 20000), mass);
        try std.testing.expectEqual(@as(f128, 0), (try digest.quantile(0, budget)).?);
        try std.testing.expectEqual(@as(f128, 19999), (try digest.quantile(1, budget)).?);
        for ([_]f128{ 0.001, 0.01, 0.25, 0.5, 0.75, 0.99, 0.999 }) |q| {
            // The independent uniform-data CDF gives rank directly. This is a
            // regression envelope for this fixture, not a public error bound.
            const value = (try digest.quantile(q, budget)).?;
            try std.testing.expect(@abs(value / 20000 - q) < 0.01);
            try std.testing.expectEqual(@as(f128, 17), (try repeated.quantile(q, budget)).?);
        }
        try std.testing.expectEqual(Collector.capacityBytes(100), (digest.input.len + digest.centroids.len) * @sizeOf(Centroid));
    }
    var empty = try Collector.init(100);
    defer empty.deinit(a);
    try std.testing.expectEqual(@as(?f128, null), try empty.quantile(0.5, budget));
    try std.testing.expectError(error.InvalidQuery, Collector.init(9));
    try std.testing.expectError(error.InvalidQuery, whole.add(a, std.math.nan(f128), budget));
}

test "tdigest failed compression retains weighted observations for retry and enforces parent cancellation" {
    const a = std.testing.allocator;
    const budget = source_mod.ExecutionBudget{};
    var digest = try Collector.init(10);
    defer digest.deinit(a);
    for (0..300) |i| try digest.add(a, @floatFromInt(i), budget);
    {
        var scope = execution_mod.Scope{ .cancelled = null, .max_work = 3 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.QueryTooComplex, digest.compress(budget));
        try std.testing.expectEqual(@as(usize, 0), digest.centroid_count);
        try std.testing.expect(digest.input_count > 0);
        var retained_mass: u64 = 0;
        for (digest.input[0..digest.input_count]) |centroid| retained_mass += centroid.weight;
        try std.testing.expectEqual(@as(u64, 300), retained_mass);
    }
    try digest.compress(budget);
    var mass: u64 = 0;
    for (digest.centroids[0..digest.centroid_count]) |centroid| mass += centroid.weight;
    try std.testing.expectEqual(@as(u64, 300), mass);
    try std.testing.expectEqual(@as(f128, 0), (try digest.quantile(0, budget)).?);
    try std.testing.expectEqual(@as(f128, 299), (try digest.quantile(1, budget)).?);
    var cancelled = std.atomic.Value(bool).init(true);
    var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = 10000 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.SearchCancelled, digest.compress(budget));
}

test "tdigest raw add rejects cancellation and zero work before allocation or mutation" {
    const a = std.testing.allocator;
    const budget = source_mod.ExecutionBudget{};
    for ([_]bool{ false, true }) |cancel| {
        var digest = try Collector.init(100);
        defer digest.deinit(a);
        var cancelled = std.atomic.Value(bool).init(cancel);
        var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = if (cancel) 100 else 0 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(if (cancel) error.SearchCancelled else error.QueryTooComplex, digest.add(a, 1, budget));
        try std.testing.expectEqual(@as(usize, 0), digest.input.len);
        try std.testing.expectEqual(@as(usize, 0), digest.centroids.len);
        try std.testing.expectEqual(@as(u64, 0), digest.count);
        try std.testing.expect(digest.minimum == null and digest.maximum == null);
    }
}

test "tdigest whole weighted merge observes budget and cancellation inside compression preserves source and retries union" {
    const a = std.testing.allocator;
    const unlimited = source_mod.ExecutionBudget{};
    const DuringMerge = struct {
        cancelled: *std.atomic.Value(bool),
        cancel: bool,
        imported: bool = false,
        comparisons: usize = 0,
        pub fn charge(self: *@This(), amount: usize) !void {
            if (amount > 1) self.imported = true;
            if (self.imported and amount == 1) {
                self.comparisons += 1;
                if (self.cancel and self.comparisons == 3) self.cancelled.store(true, .release);
            }
            try execution_mod.charge(amount);
        }
    };
    for ([_]bool{ false, true }) |cancel| {
        var left = try Collector.init(20);
        defer left.deinit(a);
        var right = try Collector.init(20);
        defer right.deinit(a);
        for (0..100) |i| {
            try left.add(a, @floatFromInt(i), unlimited);
            try right.add(a, @floatFromInt(i + 100), unlimited);
        }
        try left.compress(unlimited);
        try right.compress(unlimited);
        const saved = try a.dupe(Centroid, right.centroids[0..right.centroid_count]);
        defer a.free(saved);
        const source_units = right.centroid_count;
        var cancelled = std.atomic.Value(bool).init(false);
        var observation = DuringMerge{ .cancelled = &cancelled, .cancel = cancel };
        {
            var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = if (cancel) 100000 else source_units + 2 };
            scope.enter();
            defer scope.leave();
            try std.testing.expectError(if (cancel) error.SearchCancelled else error.QueryTooComplex, left.merge(a, &right, &observation));
            // Both failures are the third heap-sort comparison after the whole
            // source was imported, not request preparation or a pre-cancel.
            try std.testing.expect(observation.imported);
            try std.testing.expectEqual(@as(usize, 3), observation.comparisons);
            try std.testing.expectEqual(@as(usize, 0), left.centroid_count);
            try std.testing.expect(left.input_count > source_units);
            try std.testing.expectEqual(@as(u64, 200), left.count);
            var retained_mass: u64 = 0;
            for (left.input[0..left.input_count]) |centroid| retained_mass += centroid.weight;
            try std.testing.expectEqual(@as(u64, 200), retained_mass);
        }
        try std.testing.expectEqualDeep(saved, right.centroids[0..right.centroid_count]);
        try std.testing.expectEqual(@as(u64, 100), right.count);
        try left.compress(unlimited);
        try expectK1Invariant(&left);
        try std.testing.expectEqual(@as(f128, 0), (try left.quantile(0, unlimited)).?);
        try std.testing.expectEqual(@as(f128, 199), (try left.quantile(1, unlimited)).?);
    }
}

test "tdigest K1 weighted and full pending source invariants across compression and skew" {
    const a = std.testing.allocator;
    const budget = source_mod.ExecutionBudget{};
    for ([_]u16{ 10, 20, 100 }) |compression| {
        for (0..3) |distribution| {
            var left = try Collector.init(compression);
            defer left.deinit(a);
            var right = try Collector.init(compression);
            defer right.deinit(a);
            for (0..4096) |i| {
                const value: f128 = switch (distribution) {
                    0 => @floatFromInt(4095 - i),
                    1 => if (i % 100 < 97) 0 else @floatFromInt(@as(u64, 1) << @as(u6, @intCast(i % 63))),
                    else => @floatFromInt(i % 7),
                };
                try (if (i % 2 == 0) &left else &right).add(a, value, budget);
            }
            try left.compress(budget);
            try right.compress(budget);
            try expectK1Invariant(&left);
            try expectK1Invariant(&right);
            try left.merge(a, &right, budget);
            try expectK1Invariant(&left);
            try std.testing.expectEqual(@as(u64, 4096), left.count);
        }
        var target = try Collector.init(compression);
        defer target.deinit(a);
        var pending = try Collector.init(compression);
        defer pending.deinit(a);
        const collection_limit = 8 * @as(usize, compression) + 32;
        for (0..collection_limit) |i| {
            try target.add(a, @floatFromInt(i), budget);
            try pending.add(a, @floatFromInt(collection_limit + i), budget);
        }
        try std.testing.expectEqual(collection_limit, pending.input_count);
        try std.testing.expectEqual(@as(usize, 0), pending.centroid_count);
        try target.merge(a, &pending, budget);
        try expectK1Invariant(&target);
        try std.testing.expectEqual(@as(u64, 2 * collection_limit), target.count);
        // A compacted target has at most 2C+8 slots, while any successful
        // source has at most 8C+32 active input+centroid slots. Their union
        // needs 10C+40 slots, including a completely full pending source.
        try std.testing.expectEqual(10 * @as(usize, compression) + 40, target.input.len);
    }
}

test "tdigest merges complete weighted mass before compacting a formerly overflowing source prefix" {
    const a = std.testing.allocator;
    const budget = source_mod.ExecutionBudget{};
    var target = try Collector.init(10);
    defer target.deinit(a);
    for (0..108) |_| try target.add(a, -1, budget);
    var source = try Collector.init(10);
    defer source.deinit(a);
    try source.allocate(a);
    // Independent valid summary: all non-singleton K1 spans are below 0.834.
    const weights = [_]u64{ 1, 6697, 18302, 25000, 25000, 18301, 6698, 1 };
    for (weights, 0..) |weight, i| source.centroids[i] = .{ .mean = @floatFromInt(i), .weight = weight };
    source.centroid_count = weights.len;
    source.count = 100000;
    source.minimum = 0;
    source.maximum = 7;
    try expectK1Invariant(&source);
    // The old per-centroid import filled its 112-entry collection buffer after
    // the first four source centroids (50,000 observations). Compaction then
    // left an indivisible final weight of 25,000 at total 50,108, whose K1 span
    // is >2.49. This is an intermediate-invariant counterexample, not evidence
    // that the old final quantile was wrong after the remaining mass arrived.
    const prefix_span = @as(f64, 10) / (2 * std.math.pi) * (std.math.pi / 2.0 - std.math.asin(2 * @as(f64, 25108) / 50108 - 1));
    try std.testing.expect(prefix_span > 2.49);
    try target.merge(a, &source, budget);
    try expectK1Invariant(&target);
    try std.testing.expectEqual(@as(u64, 100108), target.count);
    try std.testing.expectEqual(@as(u64, 100000), source.count);
    try std.testing.expectEqual(@as(f128, -1), (try target.quantile(0, budget)).?);
    try std.testing.expectEqual(@as(f128, 7), (try target.quantile(1, budget)).?);
}

test "tdigest two level finalization compacts pending free working summary once and permits standalone continuation" {
    const a = std.testing.allocator;
    const budget = source_mod.ExecutionBudget{};
    var target = try Collector.init(100);
    defer target.deinit(a);
    var source = try Collector.init(100);
    defer source.deinit(a);
    for (0..4096) |i| {
        try target.add(a, @floatFromInt((i * 2053) % 4096), budget);
        try source.add(a, @floatFromInt(i + 4096), budget);
    }
    try target.merge(a, &source, budget);
    try std.testing.expectEqual(@as(usize, 0), target.input_count);
    try std.testing.expectEqual(@as(u16, 200), target.compacted_at);
    try target.compress(budget);
    try std.testing.expectEqual(@as(u16, 100), target.compacted_at);
    try expectK1Invariant(&target);
    const saved = try a.dupe(Centroid, target.centroids[0..target.centroid_count]);
    defer a.free(saved);
    const reverse = target.reverse;
    try target.compress(budget);
    try std.testing.expectEqual(reverse, target.reverse);
    try std.testing.expectEqualDeep(saved, target.centroids[0..target.centroid_count]);
    try target.add(a, -1, budget);
    try target.compress(budget);
    try std.testing.expectEqual(@as(u64, 8193), target.count);
    try std.testing.expectEqual(@as(f128, -1), (try target.quantile(0, budget)).?);
    try std.testing.expectEqual(@as(f128, 8191), (try target.quantile(1, budget)).?);
    try expectK1Invariant(&target);
    // A successful standalone finalization is not an aborted merge: explicitly
    // importing this source again is allowed and counts its observations again.
    try target.merge(a, &source, budget);
    try target.compress(budget);
    try std.testing.expectEqual(@as(u64, 12289), target.count);
    try expectK1Invariant(&target);
    const maximum = try Collector.init(10000);
    try std.testing.expectEqual(@as(u16, 20000), 2 * maximum.compression);
    try std.testing.expectError(error.InvalidQuery, Collector.init(10001));
}
