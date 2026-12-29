//! Exact type-7 percentiles by default, or explicitly approximate merging t-digest.
const allocation_test_mod = @import("../testing/allocations.zig");
const schema_mod = @import("../model/schema.zig");
const typed_mod = @import("../values/typed.zig");
const source_mod = @import("../json/source.zig");
const selection_mod = @import("../values/selection.zig");
pub const TDigest = @import("tdigest.zig");

// Test-only module dependencies.
const writer_mod = @import("../index/write/writer.zig");
const execution_mod = @import("../runtime/execution.zig");

const std = @import("std");
const Type = schema_mod.FieldType;
pub const Options = struct {
    percents: []const f64 = &.{ 1, 5, 25, 50, 75, 95, 99 },
    /// Total accepted observations, including duplicates, in either mode.
    max_values: usize = 1_000_000,
    mode: enum { exact, tdigest } = .exact,
    /// Used only by tdigest. Public/final compression C; accumulation uses 2C
    /// before final compaction at C. Controls memory/centroid resolution, not an
    /// error guarantee. Exact mode preserves all encoded numeric values.
    compression: u16 = 100,
    pub fn validate(self: Options) !void {
        if (self.max_values == 0 or self.percents.len == 0 or self.percents.len > 1024) return error.InvalidQuery;
        if (self.mode == .tdigest) try TDigest.validateCompression(self.compression);
        for (self.percents, 0..) |p, i| {
            if (!std.math.isFinite(p) or p < 0 or p > 100) return error.InvalidQuery;
            for (self.percents[0..i]) |prior| if (prior == p) return error.InvalidQuery;
        }
    }
    /// Preserve the exact-mode plan/cursor representation. An ignored sketch
    /// compression setting must not invalidate an otherwise identical plan.
    pub fn jsonStringify(self: Options, writer: anytype) !void {
        try writer.beginObject();
        try writer.objectField("percents");
        try writer.write(self.percents);
        try writer.objectField("max_values");
        try writer.write(self.max_values);
        if (self.mode == .tdigest) {
            try writer.objectField("mode");
            try writer.write(self.mode);
            try writer.objectField("compression");
            try writer.write(self.compression);
        }
        try writer.endObject();
    }
};
pub const Value = struct { percent: f64, value: ?f128 };
pub const Partial = union(enum) {
    exact: []const u64,
    tdigest: TDigest.Partial,
};
pub const Collector = struct {
    kind: Type,
    options: Options,
    values: std.ArrayList(u64) = .empty,
    digest: ?*TDigest.Collector = null,
    /// Tree collectors validate shared options once before constructing bucket states.
    pub fn init(kind: Type, options: Options) !Collector {
        if (!kind.isNumeric()) return error.NotNumericField;
        try options.validate();
        return .{ .kind = kind, .options = options };
    }
    pub fn add(self: *Collector, a: std.mem.Allocator, encoded: u64) !void {
        return self.addWithBudget(a, encoded, source_mod.ExecutionBudget{});
    }
    pub fn addWithBudget(self: *Collector, a: std.mem.Allocator, encoded: u64, budget: anytype) !void {
        try budget.charge(1);
        if (!typed_mod.validNumericEncoding(self.kind, encoded)) return error.CorruptFile;
        return self.addValidatedEncoding(a, encoded, budget);
    }
    /// Internal numeric-consumer boundary: the caller must have established
    /// typed_mod.validNumericEncoding(self.kind, encoded) for this exact value
    /// and kind, and charged the observation to the active work/cancel budget.
    /// Tree.Context.numericValue owns both for native rows and
    /// prepared JSON/spatial sources. Raw callers use add/addWithBudget instead.
    /// The proof lasts only for this unchanged value; no persistent trust flag
    /// or unchecked mode is stored in the collector.
    pub fn addValidatedEncoding(self: *Collector, a: std.mem.Allocator, encoded: u64, budget: anytype) !void {
        if (self.count() >= self.options.max_values) return error.QueryTooComplex;
        if (self.options.mode == .tdigest) {
            const digest = try self.getDigest(a);
            if (numberF64Exact(self.kind, encoded)) |f| {
                return digest.addFiniteF64(a, f, budget);
            }
            return digest.addFinite(a, number(self.kind, encoded), budget);
        }
        try self.values.append(a, encoded);
    }
    pub fn merge(self: *Collector, a: std.mem.Allocator, other: *const Collector) !void {
        return self.mergeWithBudget(a, other, source_mod.ExecutionBudget{});
    }
    pub fn mergeWithBudget(self: *Collector, a: std.mem.Allocator, other: *const Collector, budget: anytype) !void {
        if (self == other or self.kind != other.kind or self.options.mode != other.options.mode) return error.InvalidQuery;
        if (other.count() > self.options.max_values -| self.count()) return error.QueryTooComplex;
        if (self.options.mode == .tdigest) {
            if (self.options.compression != other.options.compression) return error.InvalidQuery;
            if (other.digest) |source| try (try self.getDigest(a)).merge(a, source, budget);
            return;
        }
        try budget.charge(other.values.items.len);
        try self.values.appendSlice(a, other.values.items);
    }
    pub fn count(self: *const Collector) u64 {
        return if (self.options.mode == .exact) self.values.items.len else if (self.digest) |digest| digest.count else 0;
    }
    pub fn exportPartial(self: *Collector, a: std.mem.Allocator, budget: anytype) !Partial {
        if (self.options.mode == .tdigest) {
            if (self.digest) |digest| return .{ .tdigest = try digest.exportPartial(a, budget) };
            return .{ .tdigest = .{ .compression = self.options.compression } };
        }
        try budget.charge(1 + self.values.items.len);
        return .{ .exact = try a.dupe(u64, self.values.items) };
    }
    pub fn mergePartial(self: *Collector, a: std.mem.Allocator, partial: Partial, budget: anytype) !void {
        switch (partial) {
            .tdigest => |td| {
                if (self.options.mode != .tdigest or self.options.compression != td.compression) return error.InvalidQuery;
                if (td.count > self.options.max_values -| self.count()) return error.QueryTooComplex;
                if (td.count == 0) {
                    if (td.centroids.len != 0 or td.minimum != null or td.maximum != null) return error.InvalidQuery;
                    return;
                }
                const digest = try self.getDigest(a);
                try digest.mergePartial(a, td, budget);
            },
            .exact => |vals| {
                if (self.options.mode != .exact) return error.InvalidQuery;
                if (vals.len > self.options.max_values -| self.count()) return error.QueryTooComplex;
                try budget.charge(vals.len);
                for (vals) |v| {
                    if (!typed_mod.validNumericEncoding(self.kind, v)) return error.CorruptFile;
                }
                try self.values.appendSlice(a, vals);
            },
        }
    }
    pub fn deinit(self: *Collector, a: std.mem.Allocator) void {
        self.values.deinit(a);
        if (self.digest) |digest| {
            digest.deinit(a);
            a.destroy(digest);
        }
        self.* = undefined;
    }
    fn getDigest(self: *Collector, a: std.mem.Allocator) !*TDigest.Collector {
        if (self.digest) |digest| return digest;
        const digest = try a.create(TDigest.Collector);
        // Options were checked by init or the tree's request-wide preparation.
        digest.* = .{ .compression = self.options.compression };
        self.digest = digest;
        return digest;
    }
    /// No collection after finalization. Standalone callers share the active request scope.
    pub fn finish(self: *Collector, a: std.mem.Allocator) ![]const Value {
        return self.finishWithBudget(a, source_mod.ExecutionBudget{});
    }
    pub fn finishWithBudget(self: *Collector, a: std.mem.Allocator, budget: anytype) ![]const Value {
        try budget.charge(0);
        if (self.options.mode == .tdigest) {
            if (self.digest) |digest| try digest.compress(budget);
            const output = try a.alloc(Value, self.options.percents.len);
            errdefer a.free(output);
            for (output, self.options.percents) |*item, percent| {
                try budget.charge(1);
                item.* = .{ .percent = percent, .value = if (self.digest) |digest| try digest.quantilePrepared(@as(f128, percent) / 100, budget) else null };
            }
            return output;
        }
        try selection_mod.sort(u64, self.values.items, budget);
        const output = try a.alloc(Value, self.options.percents.len);
        errdefer a.free(output);
        for (output, self.options.percents) |*item, p| {
            try budget.charge(1);
            item.* = .{ .percent = p, .value = null };
            if (self.values.items.len == 0) continue;
            const position = @as(f128, p) / 100 * @as(f128, @floatFromInt(self.values.items.len - 1));
            const lower: usize = @intFromFloat(@floor(position));
            const upper = @min(lower + 1, self.values.items.len - 1);
            const left = number(self.kind, self.values.items[lower]);
            const right = number(self.kind, self.values.items[upper]);
            item.value = left + (right - left) * (position - @as(f128, @floatFromInt(lower)));
        }
        return output;
    }
};
fn numberF64Exact(kind: Type, encoded: u64) ?f64 {
    const sign = @as(u64, 1) << 63;
    return switch (kind) {
        .f32, .f64 => @as(f64, @bitCast(if (encoded & sign != 0) encoded ^ sign else ~encoded)),
        .i64, .date => blk: {
            const v: i64 = @bitCast(encoded ^ sign);
            const limit: i64 = @as(i64, 1) << 53;
            if (v >= -limit and v <= limit) break :blk @floatFromInt(v);
            break :blk null;
        },
        .u64, .boolean => if (encoded <= (@as(u64, 1) << 53)) @floatFromInt(encoded) else null,
        else => unreachable,
    };
}
fn number(kind: Type, encoded: u64) f128 {
    const sign = @as(u64, 1) << 63;
    return switch (kind) {
        .u64, .boolean => @floatFromInt(encoded),
        .i64, .date => @floatFromInt(@as(i64, @bitCast(encoded ^ sign))),
        .f32, .f64 => @as(f64, @bitCast(if (encoded & sign != 0) encoded ^ sign else ~encoded)),
        else => unreachable,
    };
}

test "percentiles exact samples merge extremes and constraints" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const memory = arena.allocator();
    var c = Collector{ .kind = .u64, .options = .{ .percents = &.{ 0, 25, 50, 75, 100 }, .max_values = 4 } };
    var other = c;
    for ([_]u64{ 0, 0 }) |v| try c.add(memory, v);
    for ([_]u64{ 10, 100 }) |v| try other.add(memory, v);
    try c.merge(memory, &other);
    const result = try c.finish(memory);
    for (result, [_]f128{ 0, 0, 5, 32.5, 100 }) |actual, expected| try std.testing.expectEqual(expected, actual.value.?);
    try std.testing.expectError(error.QueryTooComplex, c.add(memory, 1));
    try std.testing.expectError(error.QueryTooComplex, c.merge(memory, &other));
    var large = Collector{ .kind = .u64, .options = .{ .percents = &.{50} } };
    try large.add(memory, std.math.maxInt(u64) - 1);
    try large.add(memory, std.math.maxInt(u64));
    try std.testing.expectEqual(@as(f128, 18446744073709551614.5), (try large.finish(memory))[0].value.?);
    var empty = Collector{ .kind = .f64, .options = .{} };
    for (try empty.finish(memory)) |item| try std.testing.expect(item.value == null);
    try std.testing.expectError(error.InvalidQuery, (Options{ .percents = &.{ 50, 50 } }).validate());
    try std.testing.expectError(error.InvalidQuery, (Options{ .percents = &.{std.math.nan(f64)} }).validate());
    for ([_]Type{ .i64, .date, .f32, .f64 }) |kind| {
        var typed = try Collector.init(kind, .{ .percents = &.{25} });
        for ([_][]const u8{ "-10", "10", "30" }) |text| try typed.add(memory, try writer_mod.parseNumeric(kind, text));
        try std.testing.expectEqual(@as(f128, 0), (try typed.finish(memory))[0].value.?);
    }
}

test "percentiles sorting observes active cancellation and parent work without changing samples" {
    const a = std.testing.allocator;
    var collector = try Collector.init(.u64, .{ .percents = &.{ 0, 50, 100 } });
    defer collector.values.deinit(a);
    for ([_]u64{ 8, 7, 6, 5, 4, 3, 2, 1 }) |value| try collector.add(a, value);
    const execution = execution_mod;
    const CancelDuringSort = struct {
        flag: *std.atomic.Value(bool),
        comparisons: usize = 0,
        pub fn charge(self: *@This(), amount: usize) !void {
            if (amount != 0) self.comparisons += 1;
            if (self.comparisons == 4) self.flag.store(true, .release);
            try execution.charge(amount);
        }
    };
    var cancelled = std.atomic.Value(bool).init(false);
    var budget = CancelDuringSort{ .flag = &cancelled };
    {
        var scope = execution.Scope{ .cancelled = &cancelled, .max_work = 1000 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.SearchCancelled, collector.finishWithBudget(a, &budget));
        try std.testing.expectEqual(@as(usize, 4), budget.comparisons);
        try std.testing.expectEqual(@as(usize, 3), scope.work.load(.monotonic));
    }
    {
        var scope = execution.Scope{ .cancelled = null, .max_work = 2 };
        scope.enter();
        defer scope.leave();
        try std.testing.expectError(error.QueryTooComplex, collector.finish(a));
    }
    {
        var empty = try Collector.init(.u64, .{ .percents = &.{ 0, 50, 100 } });
        var scope = execution.Scope{ .cancelled = null, .max_work = 1 };
        scope.enter();
        defer scope.leave();
        // Failure while producing percentile outputs must release the allocated result.
        try std.testing.expectError(error.QueryTooComplex, empty.finish(a));
    }
    // Failed in-place heap comparisons retain the same multiset; retry is exact.

    const result = try collector.finish(a);
    defer a.free(result);
    for (result, [_]f128{ 1, 4.5, 8 }) |actual, expected| try std.testing.expectEqual(expected, actual.value.?);
}

test "percentiles tdigest independent sorted rank oracle ordered skewed duplicate and partitioned samples" {
    const a = std.testing.allocator;
    const percents = [_]f64{ 0, 0.1, 1, 10, 25, 50, 75, 90, 99, 99.9, 100 };
    const n = 4096;
    for (0..5) |distribution| {
        var expected: [n]u64 = undefined;
        var sketch = try Collector.init(.u64, .{ .mode = .tdigest, .compression = 100, .percents = &percents });
        defer sketch.deinit(a);
        var first = try Collector.init(.u64, sketch.options);
        defer first.deinit(a);
        var second = try Collector.init(.u64, sketch.options);
        defer second.deinit(a);
        var repeat = try Collector.init(.u64, sketch.options);
        defer repeat.deinit(a);
        for (&expected, 0..) |*value, i| {
            value.* = switch (distribution) {
                0 => i,
                1 => n - i - 1,
                2 => (i * 2053) % n,
                3 => if (i % 100 < 97) 0 else @as(u64, 1) << @as(u6, @intCast(i % 63)),
                else => (i % 7) * 100,
            };
            try sketch.add(a, value.*);
            try (if (i % 2 == 0) &first else &second).add(a, value.*);
            try repeat.add(a, value.*);
        }
        try first.merge(a, &second);
        std.sort.heap(u64, &expected, {}, std.sort.asc(u64));
        const result = try sketch.finish(a);
        defer a.free(result);
        const repeated = try repeat.finish(a);
        defer a.free(repeated);
        try std.testing.expectEqualDeep(result, repeated);
        const partitioned = try first.finish(a);
        defer a.free(partitioned);
        for ([_][]const Value{ result, partitioned }, 0..) |values, partition| {
            var previous: f128 = -std.math.inf(f128);
            for (values) |item| {
                const value = item.value.?;
                try std.testing.expect(value >= previous);
                previous = value;
                try std.testing.expect(value >= @as(f128, @floatFromInt(expected[0])));
                try std.testing.expect(value <= @as(f128, @floatFromInt(expected[n - 1])));
                // Empirical CDF rank interval is an independent oracle, with
                // ties covering their full probability mass. It does not use
                // the implementation's centroids or interpolation formula.
                var lower: usize = 0;
                var upper: usize = 0;
                for (expected) |sample| {
                    const number_value: f128 = @floatFromInt(sample);
                    if (number_value < value) lower += 1;
                    if (number_value <= value) upper += 1;
                }
                const target = @as(f128, item.percent) / 100 * n;
                const error_rank = @max(@as(f128, @floatFromInt(lower)) - target, @max(target - @as(f128, @floatFromInt(upper)), 0));
                if (error_rank / n >= 0.02) {
                    std.debug.print("tdigest rank oracle: distribution={d} partition={d} percent={d} value={d} rank=[{d},{d}] target={d} normalized_error={d}\n", .{ distribution, partition, item.percent, value, lower, upper, target, error_rank / n });
                    const digest = (if (partition == 0) sketch.digest else first.digest).?;
                    var cumulative: u64 = 0;
                    for (digest.centroids[0..digest.centroid_count], 0..) |centroid, ci| {
                        if (@as(f128, @floatFromInt(cumulative + centroid.weight)) >= target - 250 and @as(f128, @floatFromInt(cumulative)) <= target + 250) std.debug.print("centroid={d} lower_rank={d} mean={d} weight={d}\n", .{ ci, cumulative, centroid.mean, centroid.weight });
                        cumulative += centroid.weight;
                    }
                    std.debug.print("digest mass={d} min={d} max={d}\n", .{ cumulative, digest.minimum.?, digest.maximum.? });
                }
                // A fixture regression threshold, never advertised as a
                // worst-case guarantee for t-digest or other distributions.
                try std.testing.expect(error_rank / n < 0.02);
            }
            try std.testing.expectEqual(@as(f128, @floatFromInt(expected[0])), values[0].value.?);
            try std.testing.expectEqual(@as(f128, @floatFromInt(expected[n - 1])), values[values.len - 1].value.?);
        }
        try std.testing.expectEqual(@as(u64, n), sketch.count());
        try std.testing.expectEqual(@as(u64, n), first.count());
        try std.testing.expectEqual(@as(usize, 0), sketch.values.items.len);
    }
}

test "percentiles tdigest preserves integer precision finite extremes modes limits and allocation cleanup" {
    const a = std.testing.allocator;
    var large = try Collector.init(.u64, .{ .mode = .tdigest, .percents = &.{ 0, 50, 100 }, .max_values = 2 });
    defer large.deinit(a);
    try large.add(a, std.math.maxInt(u64) - 1);
    try large.add(a, std.math.maxInt(u64));
    const result = try large.finish(a);
    defer a.free(result);
    const again = try large.finish(a);
    defer a.free(again);
    try std.testing.expectEqualDeep(result, again);
    try std.testing.expectEqual(@as(f128, 18446744073709551614), result[0].value.?);
    // The t-digest's singleton rank convention is not exact type-7.
    try std.testing.expectEqual(@as(f128, 18446744073709551615), result[1].value.?);
    try std.testing.expectEqual(@as(f128, 18446744073709551615), result[2].value.?);
    try std.testing.expectError(error.QueryTooComplex, large.add(a, 1));
    var exact = try Collector.init(.u64, .{});
    defer exact.deinit(a);
    try std.testing.expectError(error.InvalidQuery, exact.merge(a, &large));
    try std.testing.expectError(error.InvalidQuery, (Options{ .mode = .tdigest, .compression = 9 }).validate());
    for ([_]Type{ .i64, .date, .f32, .f64 }) |kind| {
        var typed = try Collector.init(kind, .{ .mode = .tdigest, .percents = &.{ 0, 50, 100 } });
        defer typed.deinit(a);
        for ([_][]const u8{ "-10", "0", "10" }) |text| try typed.add(a, try writer_mod.parseNumeric(kind, text));
        const output = try typed.finish(a);
        defer a.free(output);
        for (output, [_]f128{ -10, 0, 10 }) |value, expected| try std.testing.expectEqual(expected, value.value.?);
    }
    var floating = try Collector.init(.f64, .{ .mode = .tdigest, .percents = &.{ 0, 50, 100 } });
    defer floating.deinit(a);
    for ([_][]const u8{ "-1.7976931348623157e308", "0", "1.7976931348623157e308" }) |text| try floating.add(a, try writer_mod.parseNumeric(.f64, text));
    const extreme = try floating.finish(a);
    defer a.free(extreme);
    try std.testing.expectEqual(@as(f128, 0), extreme[1].value.?);
    try std.testing.expect(std.math.isFinite(extreme[0].value.?));
    try std.testing.expect(std.math.isFinite(extreme[2].value.?));
    const Allocation = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var collector = try Collector.init(.u64, .{ .mode = .tdigest, .compression = 10 });
            defer collector.deinit(allocator);
            var source = try Collector.init(.u64, collector.options);
            defer source.deinit(allocator);
            for (0..250) |i| try collector.add(allocator, i);
            for (250..500) |i| try source.add(allocator, i);
            try collector.merge(allocator, &source);
            const output = try collector.finish(allocator);
            defer allocator.free(output);
            try std.testing.expectEqual(@as(u64, 500), collector.count());
        }
    };
    try allocation_test_mod.checkAllFailures(a, Allocation.run, .{});
}

test "percentiles raw numeric boundary rejects corrupt encodings before exact or tdigest allocation" {
    const a = std.testing.allocator;
    const budget = source_mod.ExecutionBudget{};
    for ([_]@FieldType(Options, "mode"){ .exact, .tdigest }) |mode| {
        var collector = try Collector.init(.f64, .{ .mode = mode });
        defer collector.deinit(a);
        // Sortable encodings of NaN, +infinity and noncanonical negative zero.
        for ([_]u64{ 0xfff8000000000000, 0xfff0000000000000, 0x7fffffffffffffff }) |invalid| {
            try std.testing.expectError(error.CorruptFile, collector.addWithBudget(a, invalid, budget));
            try std.testing.expectEqual(@as(u64, 0), collector.count());
            try std.testing.expectEqual(@as(usize, 0), collector.values.capacity);
            try std.testing.expect(collector.digest == null);
        }
        for ([_]bool{ false, true }) |cancel| {
            var cancelled = std.atomic.Value(bool).init(cancel);
            var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = if (cancel) 100 else 0 };
            scope.enter();
            defer scope.leave();
            try std.testing.expectError(if (cancel) error.SearchCancelled else error.QueryTooComplex, collector.addWithBudget(a, 0x8000000000000000, budget));
            try std.testing.expectEqual(@as(u64, 0), collector.count());
            try std.testing.expect(collector.digest == null);
            try std.testing.expectEqual(@as(usize, 0), collector.values.capacity);
        }
    }
    const options = Options{ .percents = &.{ 0, 50, 100 }, .max_values = 42 };
    const actual = try std.json.Stringify.valueAlloc(a, options, .{});
    defer a.free(actual);
    const prior = try std.json.Stringify.valueAlloc(a, .{ .percents = options.percents, .max_values = options.max_values }, .{});
    defer a.free(prior);
    try std.testing.expectEqualStrings(prior, actual);
}
