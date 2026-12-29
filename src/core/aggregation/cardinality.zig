//! Exact distinct typed keys. Hash collisions are resolved by byte equality.
const index_mod = @import("../testing/index.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");

const std = @import("std");
const hll = @import("../hll.zig");
const TestIndex = index_mod.Index;
pub const Options = struct { max_values: usize = 1_000_000, missing_bucket: bool = false, mode: enum { exact, hll } = .exact, precision: u5 = hll.default_precision };
pub const Partial = union(enum) {
    exact: []const []const u8,
    hll: struct { precision: u5, registers: []const u8 },
};
pub const Collector = struct {
    options: Options,
    keys: std.StringHashMapUnmanaged(void) = .empty,
    registers: []u8 = &.{},
    pub fn add(self: *Collector, a: std.mem.Allocator, key: []const u8, budget: anytype) !void {
        try budget.charge(1 + key.len);
        if (self.options.mode == .hll) {
            if (self.registers.len == 0) {
                const size = @as(usize, 1) << self.options.precision;
                try budget.charge(size);
                self.registers = try a.alloc(u8, size);
                @memset(self.registers, 0);
            }
            hll.addHash(self.registers, self.options.precision, std.hash.Wyhash.hash(0, key));
            return;
        }
        if (self.keys.contains(key)) return;
        if (self.keys.count() >= self.options.max_values) return error.QueryTooComplex;
        const owned = try a.dupe(u8, key);
        errdefer a.free(owned);
        try self.keys.put(a, owned, {});
    }
    pub fn merge(self: *Collector, a: std.mem.Allocator, other: *const Collector, budget: anytype) !void {
        if (self.options.mode != other.options.mode or self.options.precision != other.options.precision) return error.InvalidQuery;
        if (self.options.mode == .hll) {
            try budget.charge(other.registers.len);
            if (self.registers.len == 0) self.registers = try a.dupe(u8, other.registers) else if (other.registers.len != 0) {
                try hll.mergeRegisters(self.registers, other.registers);
            }
            return;
        }
        var it = other.keys.keyIterator();
        while (it.next()) |key| try self.add(a, key.*, budget);
    }
    pub fn count(self: *const Collector) !u64 {
        if (self.options.mode == .exact) return self.keys.count();
        return hll.estimateRegistersChecked(self.registers);
    }
    pub fn exportPartial(self: *const Collector, a: std.mem.Allocator, budget: anytype) !Partial {
        if (self.options.mode == .hll) {
            try budget.charge(1 + self.registers.len);
            return .{ .hll = .{ .precision = self.options.precision, .registers = try a.dupe(u8, self.registers) } };
        }
        const keys = try a.alloc([]const u8, self.keys.count());
        var it = self.keys.keyIterator();
        var i: usize = 0;
        while (it.next()) |key| : (i += 1) {
            try budget.charge(1 + key.*.len);
            keys[i] = try a.dupe(u8, key.*);
        }
        return .{ .exact = keys };
    }
    pub fn mergePartial(self: *Collector, a: std.mem.Allocator, partial: Partial, budget: anytype) !void {
        switch (partial) {
            .hll => |sk| {
                if (self.options.mode != .hll or self.options.precision != sk.precision) return error.InvalidQuery;
                try hll.validateRegisters(@intCast(sk.precision), sk.registers);
                try budget.charge(1 + sk.registers.len);
                if (sk.registers.len == 0) return;
                if (self.registers.len == 0) {
                    self.registers = try a.dupe(u8, sk.registers);
                } else {
                    try hll.mergeRegisters(self.registers, sk.registers);
                }
            },
            .exact => |keys| {
                if (self.options.mode != .exact) return error.InvalidQuery;
                for (keys) |key| try self.add(a, key, budget);
            },
        }
    }
};

test "cardinality tree exact typed missing reduction ordering and lifetime" {
    const zs = lib_mod;
    const tree = zs.aggregation_tree;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "tag", .type = .string, .fast = true, .multi_valued = true });
    _ = try schema.addField(.{ .name = "n", .type = .u64, .multi_valued = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "a" }, .{ .field_id = 1, .value = "1" }, .{ .field_id = 1, .value = "1" } } });
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "b" }, .{ .field_id = 1, .value = "2" } } });
    try writer.flushSegment();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "a" }, .{ .field_id = 1, .value = "1" }, .{ .field_id = 1, .value = "18446744073709551615" } } });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "" }} });
    try writer.addEncodedDocument(.{ .fields = &.{} });
    try writer.commit();
    const query: zs.search.Query = .{ .root = .match_all };
    const requests = [_]tree.Request{
        .{ .name = "numeric", .field = 1, .kind = .{ .cardinality = .{} } },
        .{ .name = "text", .field = 0, .kind = .{ .cardinality = .{ .missing_bucket = true } } },
        .{ .name = "groups", .field = 0, .kind = .{ .terms = .{ .metric_order = .{ .child = "distinct", .metric = .cardinality } } }, .children = &.{.{ .name = "distinct", .field = 1, .kind = .{ .cardinality = .{} } }} },
    };
    var retained: tree.Result = undefined;
    {
        var reader = try zs.IndexReader.open(a, io, path);
        defer reader.deinit();
        for ([_]tree.Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |options| {
            var approximate = requests;
            approximate[0].kind.cardinality.mode = .hll;
            var sketch = try tree.aggregate(&reader, a, query, &approximate, options);
            defer sketch.deinit();
            try std.testing.expect(sketch.aggregations[0].cardinality_approximate);
            try std.testing.expectEqual(@as(u64, 3), sketch.aggregations[0].cardinality.?);
            var result = try tree.aggregate(&reader, a, query, &requests, options);
            defer result.deinit();
            try std.testing.expectEqual(@as(u64, 3), result.aggregations[0].cardinality.?);
            try std.testing.expectEqual(@as(u64, 2), result.aggregations[0].missing_docs);
            try std.testing.expectEqual(@as(u64, 4), result.aggregations[1].cardinality.?);
            const buckets = result.aggregations[2].buckets;
            try std.testing.expectEqualStrings("a", buckets[0].key.term);
            try std.testing.expectEqual(@as(u64, 2), buckets[0].children[0].cardinality.?);
            try std.testing.expectEqual(@as(u64, 1), buckets[1].children[0].cardinality.?);
            try std.testing.expectEqual(@as(u64, 0), buckets[2].children[0].cardinality.?);
        }
        const limited = [_]tree.Request{.{ .name = "n", .field = 1, .kind = .{ .cardinality = .{ .max_values = 2 } } }};
        for ([_]tree.Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |options| try std.testing.expectError(error.QueryTooComplex, tree.aggregate(&reader, a, query, &limited, options));
        try std.testing.expectError(error.QueryTooComplex, tree.aggregate(&reader, a, query, &requests, .{ .max_bytes = 1 }));
        try std.testing.expectError(error.QueryTooComplex, tree.aggregate(&reader, a, query, &requests, .{ .max_work = 1 }));
        retained = try tree.aggregate(&reader, a, query, &requests, .{});
        errdefer retained.deinit();
        _ = try writer.deleteExactTerm("tag", "a");
        try writer.commit();
        try writer.optimize();
        var merged = try zs.IndexReader.open(a, io, path);
        defer merged.deinit();
        var after = try tree.aggregate(&merged, a, query, &requests, .{});
        defer after.deinit();
        try std.testing.expectEqual(@as(u64, 1), after.aggregations[0].cardinality.?);
        var old = try tree.aggregate(&reader, a, query, &requests, .{});
        defer old.deinit();
        try std.testing.expectEqual(@as(u64, 3), old.aggregations[0].cardinality.?);
    }
    defer retained.deinit();
    try std.testing.expectEqualStrings("groups", retained.aggregations[2].name);
    try std.testing.expectEqual(@as(u64, 3), retained.aggregations[0].cardinality.?);
}

test "cardinality hll bounded register union duplicates and deterministic estimate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Work = struct {
        fn charge(_: *@This(), _: usize) !void {}
    };
    var work = Work{};
    var whole = Collector{ .options = .{ .mode = .hll } };
    var left = whole;
    var right = whole;
    for (0..10000) |i| {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, i, .little);
        try whole.add(a, &bytes, &work);
        try whole.add(a, &bytes, &work);
        try (if (i % 2 == 0) &left else &right).add(a, &bytes, &work);
    }
    try left.merge(a, &right, &work);
    try std.testing.expectEqualSlices(u8, whole.registers, left.registers);
    const count = try whole.count();
    try std.testing.expect(count > 9500 and count < 10500);
    try std.testing.expectEqual(@as(usize, 4096), whole.registers.len);
    try std.testing.expectEqual(@as(u32, 0), whole.keys.count());
}
