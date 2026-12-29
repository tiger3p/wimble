//! Owned, all-or-error collection. Limits cover requested bytes and emitted matches,
//! and internal preparation/scorer/posting/position work checkpoints.
const allocation_test_mod = @import("../testing/allocations.zig");
const index_mod = @import("../testing/index.zig");
const field_order = @import("collect/field_order.zig");
const sort_plan_mod = @import("collect/sort_plan.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");
const query_memory_mod = @import("../runtime/memory.zig");
const execution_mod = @import("../runtime/execution.zig");
const similarity_mod = @import("score/similarity.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

pub const Options = struct {
    /// Exact live matches over the whole query, independent of K and continuation.
    /// Shares preparation and request work/memory limits with top-K collection.
    exact_count: bool = false,
    /// Return an owned continuation for another page. Existing page behavior
    /// stays the default; plain top-K callers can avoid unused cursor work.
    include_cursor: bool = true,
    /// Skip this many ranked matches after any continuation, then return top_k.
    /// Selection retains offset+top_k candidates; exact_count remains unpaged.
    offset: usize = 0,
    max_bytes: usize = 64 * 1024 * 1024,
    max_matches: usize = 10_000_000,
    max_work: usize = 100_000_000,
    cancelled: ?*const std.atomic.Value(bool) = null,
    /// Optional owned column summary, built explicitly for this snapshot/sort.
    sort_plan: ?*const sort_plan_mod.Plan = null,
};
pub const Control = struct {
    options: Options,
    matches: usize = 0,
    /// Internal collector demand: every live match must reach the sink, even
    /// when its score/sort key cannot enter top-K. Not a result-size limit.
    complete_collection: bool = false,
    shared_matches: ?*std.atomic.Value(usize) = null,
    pub fn check(self: *const Control) !void {
        if (self.options.cancelled) |flag| if (flag.load(.acquire)) return error.SearchCancelled;
    }
    pub fn match(self: *Control) !void {
        return self.matchMany(1);
    }
    /// Account an exact bounded set of visited live matches. Result/cursor
    /// filtering happens afterwards; an over-limit set is never partly exposed.
    pub fn matchMany(self: *Control, count: usize) !void {
        try self.check();
        if (count == 0) return;
        if (count > self.options.max_matches -| self.matches) return error.QueryTooComplex;
        if (self.shared_matches) |counter| {
            var used = counter.load(.monotonic);
            while (true) {
                if (count > self.options.max_matches -| used) return error.QueryTooComplex;
                if (counter.cmpxchgWeak(used, used + count, .monotonic, .monotonic)) |observed| used = observed else break;
            }
        }
        self.matches += count;
    }
};
pub const Result = struct {
    allocator: std.mem.Allocator,
    storage: *std.heap.ArenaAllocator,
    page: field_order.SearchPage,
    snapshot: [32]u8,
    /// Visited matches, including those before a continuation anchor. This is a
    /// work counter, not an exact total: competitive pruning may omit matches.
    matches: usize,
    /// Null unless requested; count() semantics, including matches before the cursor.
    total_hits: ?u64 = null,
    work: usize,
    pub fn deinit(self: *Result) void {
        self.storage.deinit();
        self.allocator.destroy(self.storage);
        self.* = undefined;
    }
};

test "owned collection bounded sorted paging and reader lifetime" {
    const zs = lib_mod;
    const search = zs.search;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "tag", .type = .string, .fast = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for ([_][]const u8{ "c", "a", "b" }) |value| {
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = value }} });
        try writer.flushSegment();
    }
    try writer.commit();
    const query: search.Query = .{ .root = .match_all };
    const sorts = [_]search.SortSpec{.{ .field = 0, .kind = .string }};
    var retained: Result = undefined;
    {
        var reader = try zs.IndexReader.open(a, io, path);
        defer reader.deinit();
        retained = try reader.searchOwned(a, query, &sorts, 1, null, .{ .max_matches = 3 });
        errdefer retained.deinit();
        try std.testing.expectEqual(@as(usize, 3), retained.matches);
        try std.testing.expectEqual(@as(u32, 1), retained.page.hits[0].segment_ord);
        var next = try reader.searchOwned(a, query, &sorts, 2, retained.page.next, .{});
        defer next.deinit();
        try std.testing.expectEqual(@as(u32, 2), next.page.hits[0].segment_ord);
        try std.testing.expectEqual(@as(u32, 0), next.page.hits[1].segment_ord);
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &sorts, 1, null, .{ .max_matches = 2 }));
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &sorts, 1, null, .{ .max_bytes = 1 }));
        var cancelled = std.atomic.Value(bool).init(true);
        try std.testing.expectError(error.SearchCancelled, reader.searchOwned(a, query, &.{}, 1, null, .{ .cancelled = &cancelled }));
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const oracle = try reader.searchExhaustive(scratch.allocator(), query, 3);
        var relevance = try reader.searchOwned(a, query, &.{}, 3, null, .{});
        defer relevance.deinit();
        try std.testing.expectEqualSlices(search.Hit, oracle, relevance.page.hits);
        var prepared = try reader.prepare(a, query);
        defer prepared.deinit();
        var owned_prepared = try reader.searchOwnedPrepared(a, &prepared, &sorts, 1, null, .{});
        defer owned_prepared.deinit();
        try std.testing.expectEqualSlices(search.Hit, retained.page.hits, owned_prepared.page.hits);
        var plain = try reader.searchOwned(a, query, &sorts, 1, null, .{ .include_cursor = false });
        defer plain.deinit();
        try std.testing.expectEqualSlices(search.Hit, retained.page.hits, plain.page.hits);
        try std.testing.expect(plain.page.next == null);
        var plain_prepared = try reader.searchOwnedPrepared(a, &prepared, &sorts, 1, null, .{ .include_cursor = false });
        defer plain_prepared.deinit();
        try std.testing.expectEqualSlices(search.Hit, retained.page.hits, plain_prepared.page.hits);
        try std.testing.expect(plain_prepared.page.next == null);
        var final_page = try reader.searchOwned(a, query, &sorts, 2, retained.page.next, .{ .include_cursor = false });
        defer final_page.deinit();
        try std.testing.expectEqualSlices(search.Hit, next.page.hits, final_page.page.hits);
        try std.testing.expect(final_page.page.next == null);
        var invalid = retained.page.next.?;
        invalid.query[0] ^= 1;
        try std.testing.expectError(error.InvalidCursor, reader.searchOwned(a, query, &sorts, 0, invalid, .{ .include_cursor = false }));
    }
    defer retained.deinit();
    try std.testing.expectEqualStrings("a", retained.page.next.?.values[0].text);
    var reopened = try zs.IndexReader.open(a, io, path);
    defer reopened.deinit();
    var page = try reopened.searchOwned(a, query, &sorts, 1, retained.page.next, .{});
    defer page.deinit();
    try std.testing.expectEqual(@as(u32, 2), page.page.hits[0].segment_ord);
    _ = try writer.deleteExactTerm("tag", "a");
    try writer.commit();
    try std.testing.expect(try reopened.refresh());
    try std.testing.expectError(error.StaleCursor, reopened.searchOwned(a, query, &sorts, 1, retained.page.next, .{}));
    try std.testing.expectError(error.StaleCursor, reopened.searchOwned(a, query, &sorts, 0, retained.page.next, .{ .include_cursor = false }));
}

test "owned ranked offset preserves ties fields continuation count and limits" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "n", .type = .u64, .fast = true });
    _ = try schema.addField(.{ .name = "tag", .type = .string, .fast = true });
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..69) |i| {
        var text: [16]u8 = undefined;
        const value = try std.fmt.bufPrint(&text, "{d:0>3}", .{i});
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = value }, .{ .field_id = 1, .value = value } } });
        if (i % 23 == 22) try writer.flushSegment();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, fixture.path());
    defer reader.deinit();
    try std.testing.expectEqual(@as(usize, 3), reader.segments.len);
    const query: zs.search.Query = .{ .root = .match_all };
    var prepared = try reader.prepare(a, query);
    defer prepared.deinit();
    const numeric_asc = [_]zs.search.SortSpec{.{ .field = 0, .kind = .numeric }};
    const numeric_desc = [_]zs.search.SortSpec{.{ .field = 0, .kind = .numeric, .desc = true }};
    const fixed_numeric = [_]zs.search.SortSpec{ .{ .kind = .score, .desc = true }, .{ .field = 0 } };
    const strings = [_]zs.search.SortSpec{.{ .field = 1, .kind = .string }};
    for ([_][]const zs.search.SortSpec{ &.{}, &numeric_asc, &numeric_desc, &strings, &fixed_numeric }, 0..) |sorts, sort_index| {
        for ([_]usize{ 0, 1, 16, 40, 68, 69, 90 }) |offset| for ([_]usize{ 0, 1, 10, 17, 100 }) |limit| {
            var result = try reader.searchOwnedPrepared(a, &prepared, sorts, limit, null, .{ .offset = offset, .exact_count = true });
            defer result.deinit();
            try std.testing.expectEqual(@as(?u64, 69), result.total_hits);
            try std.testing.expectEqual(@min(limit, 69 -| offset), result.page.hits.len);
            for (result.page.hits, 0..) |hit, i| {
                const rank = offset + i;
                const doc = if (sort_index == 2) 68 - rank else rank;
                try std.testing.expectEqual(@as(u32, @intCast(doc / 23)), hit.segment_ord);
                try std.testing.expectEqual(@as(u32, @intCast(doc % 23)), hit.doc_id);
                try std.testing.expectEqual(@as(f32, 1), hit.score);
            }
            if (result.page.hits.len == 0) try std.testing.expect(result.page.next == null) else try std.testing.expectEqual(result.page.hits[result.page.hits.len - 1], result.page.next.?.last);
            if (sort_index == 4) {
                var terminal = try reader.searchOwnedPrepared(a, &prepared, sorts, limit, null, .{ .offset = offset, .exact_count = true, .include_cursor = false });
                defer terminal.deinit();
                try std.testing.expectEqual(result.total_hits, terminal.total_hits);
                try std.testing.expectEqualSlices(zs.search.Hit, result.page.hits, terminal.page.hits);
                try std.testing.expect(terminal.page.next == null);
            }
        };
        var first = try reader.searchOwned(a, query, sorts, 2, null, .{ .offset = 3 });
        defer first.deinit();
        var next = try reader.searchOwned(a, query, sorts, 1, first.page.next, .{ .offset = 2, .exact_count = true, .include_cursor = false });
        defer next.deinit();
        const expected: u32 = if (sort_index == 2) 61 else 7;
        try std.testing.expectEqual(expected / 23, next.page.hits[0].segment_ord);
        try std.testing.expectEqual(expected % 23, next.page.hits[0].doc_id);
        try std.testing.expectEqual(@as(?u64, 69), next.total_hits);
        try std.testing.expect(next.page.next == null);
    }
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &.{}, 1, null, .{ .offset = std.math.maxInt(usize) }));
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &.{}, 1, null, .{ .offset = 40, .max_work = 1 }));
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &.{}, 1, null, .{ .offset = 40, .max_bytes = 1 }));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, reader.searchOwned(a, query, &.{}, 1, null, .{ .offset = 40, .cancelled = &cancelled }));
    const Failure = struct {
        fn run(allocator: std.mem.Allocator, r: *zs.IndexReader, q: zs.search.Query) !void {
            var result = try r.searchOwned(allocator, q, &.{}, 5, null, .{ .offset = 40, .exact_count = true });
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failure.run, .{ &reader, query });
}

test "complete constant windows count every match while pruning numeric key prefixes" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "text", .type = .text });
    _ = try schema.addField(.{ .name = "primary", .type = .u64, .fast = true });
    _ = try schema.addField(.{ .name = "secondary", .type = .u64, .fast = true });
    _ = try schema.addField(.{ .name = "label", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "id", .type = .string });
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    const documents = 389;
    for (0..documents) |i| {
        var primary_buffer: [24]u8 = undefined;
        var secondary_buffer: [24]u8 = undefined;
        var id_buffer: [24]u8 = undefined;
        const primary = try std.fmt.bufPrint(&primary_buffer, "{d}", .{i / 7});
        const secondary = try std.fmt.bufPrint(&secondary_buffer, "{d}", .{(documents - i) % 17});
        const id = try std.fmt.bufPrint(&id_buffer, "{d}", .{i});
        const text = if (i % 11 == 0) "other" else if (i % 2 == 0) "matcha" else "matchb";
        const label = if (i % 3 == 0) "a" else "b";
        if (i == 67 or i == 201) {
            try writer.addEncodedDocument(.{ .fields = &.{
                .{ .field_id = 0, .value = text },
                .{ .field_id = 2, .value = secondary },
                .{ .field_id = 3, .value = label },
                .{ .field_id = 4, .value = id },
            } });
        } else {
            try writer.addEncodedDocument(.{ .fields = &.{
                .{ .field_id = 0, .value = text },
                .{ .field_id = 1, .value = primary },
                .{ .field_id = 2, .value = secondary },
                .{ .field_id = 3, .value = label },
                .{ .field_id = 4, .value = id },
            } });
        }
    }
    try writer.commit();
    _ = try writer.deleteExactTerm("id", "13");
    try writer.commit();
    var reader = try writer.reader();
    defer reader.deinit();
    const query: zs.search.Query = .{ .root = .{ .multi_term = .{ .field = 0, .kind = .prefix, .text = "match" } } };
    var prepared = try reader.prepare(a, query);
    defer prepared.deinit();
    const Oracle = struct {
        // Sort the original fixture values, without reading engine columns or
        // reusing the collector's bounds, comparison or candidate production.
        fn less(sorts: []const zs.search.SortSpec, left: u32, right: u32) bool {
            for (sorts) |spec| {
                if (spec.kind == .score) continue;
                const left_missing = spec.field == 1 and (left == 67 or left == 201);
                const right_missing = spec.field == 1 and (right == 67 or right == 201);
                if (left_missing != right_missing) return if (spec.missing_first) left_missing else !left_missing;
                if (left_missing) continue;
                const l: u32 = switch (spec.field) {
                    1 => left / 7,
                    2 => (documents - left) % 17,
                    3 => if (left % 3 == 0) 0 else 1,
                    else => unreachable,
                };
                const r: u32 = switch (spec.field) {
                    1 => right / 7,
                    2 => (documents - right) % 17,
                    3 => if (right % 3 == 0) 0 else 1,
                    else => unreachable,
                };
                if (l != r) return if (spec.desc) l > r else l < r;
            }
            return left < right;
        }
        fn check(hits: []const zs.search.Hit, expected: []const u32) !void {
            try std.testing.expectEqual(expected.len, hits.len);
            for (hits, expected) |hit, doc| {
                try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
                try std.testing.expectEqual(doc, hit.doc_id);
                try std.testing.expectEqual(@as(f32, 1), hit.score);
            }
        }
    };
    const sort_sets = [_][]const zs.search.SortSpec{
        &.{.{ .field = 1 }},
        &.{ .{ .kind = .score, .desc = true }, .{ .field = 1 } },
        &.{ .{ .kind = .score }, .{ .field = 1, .desc = true, .missing_first = true } },
        &.{ .{ .kind = .score }, .{ .field = 1, .desc = true }, .{ .field = 2 } },
        &.{ .{ .field = 1 }, .{ .field = 2, .desc = true }, .{ .kind = .score }, .{ .field = 3, .kind = .string } },
        &.{ .{ .kind = .score }, .{ .field = 1, .missing_first = true }, .{ .field = 3, .kind = .string, .desc = true } },
        &.{ .{ .field = 3, .kind = .string }, .{ .field = 1 } },
        &.{ .{ .kind = .score }, .{ .kind = .score, .desc = true } },
    };
    var expected: [documents]u32 = undefined;
    var total: usize = 0;
    for (0..documents) |i| if (i % 11 != 0 and i != 13) {
        expected[total] = @intCast(i);
        total += 1;
    };
    for (sort_sets) |sorts| {
        std.mem.sort(u32, expected[0..total], sorts, Oracle.less);
        for ([_]usize{ 1, 7, 33 }) |limit| {
            var result = try reader.searchOwned(a, query, sorts, limit, null, .{ .offset = 3, .exact_count = true });
            defer result.deinit();
            try std.testing.expectEqual(@as(?u64, @intCast(total)), result.total_hits);
            try std.testing.expectEqual(total, result.matches);
            try Oracle.check(result.page.hits, expected[3..][0..limit]);
            var terminal = try reader.searchOwned(a, query, sorts, limit, null, .{ .offset = 3, .exact_count = true, .include_cursor = false });
            defer terminal.deinit();
            try Oracle.check(terminal.page.hits, expected[3..][0..limit]);
            try std.testing.expectEqual(result.total_hits, terminal.total_hits);
            try std.testing.expectEqual(result.matches, terminal.matches);
            try std.testing.expect(terminal.page.next == null);
            var terminal_prepared = try reader.searchOwnedPrepared(a, &prepared, sorts, limit, null, .{ .offset = 3, .include_cursor = false });
            defer terminal_prepared.deinit();
            try Oracle.check(terminal_prepared.page.hits, expected[3..][0..limit]);
            try std.testing.expect(terminal_prepared.page.next == null);
        }
        var first = try reader.searchOwned(a, query, sorts, 7, null, .{ .offset = 2, .exact_count = true });
        defer first.deinit();
        var next = try reader.searchOwned(a, query, sorts, 5, first.page.next, .{ .offset = 1, .exact_count = true, .include_cursor = false });
        defer next.deinit();
        try std.testing.expectEqual(@as(?u64, @intCast(total)), next.total_hits);
        try std.testing.expectEqual(total, next.matches);
        try Oracle.check(next.page.hits, expected[10..15]);
        try std.testing.expect(next.page.next == null);
    }
    const sorts = sort_sets[1];
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, sorts, 1, null, .{ .exact_count = true, .max_matches = total - 1 }));
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, sorts, 1, null, .{ .exact_count = true, .max_work = 1 }));
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, reader.searchOwned(a, query, sorts, 1, null, .{ .exact_count = true, .cancelled = &cancelled }));
}

test "owned collection releases rewrite and anchor storage before results are released" {
    const zs = lib_mod;
    const search = zs.search;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    _ = try schema.addField(.{ .name = "tag", .type = .string, .fast = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for (0..256) |i| {
        var buffer: [32]u8 = undefined;
        const term = try std.fmt.bufPrint(&buffer, "term{d:0>3}", .{i});
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = term }, .{ .field_id = 1, .value = term } } });
    }
    try writer.commit();
    const query: search.Query = .{ .root = .{ .multi_term = .{ .field = 0, .kind = .prefix, .text = "term", .max_expansions = 256 } } };
    const sorts = [_]search.SortSpec{.{ .field = 1, .kind = .string }};
    var tracking = query_memory_mod.Budget{ .backing = a, .max_bytes = std.math.maxInt(usize), .refund = true };
    var retained: Result = undefined;
    {
        var reader = try zs.IndexReader.open(a, io, path);
        defer reader.deinit();
        retained = try reader.searchOwned(tracking.allocator(), query, &sorts, 1, null, .{ .exact_count = true });
        errdefer retained.deinit();
        try std.testing.expectEqual(@as(?u64, 256), retained.total_hits);
        try std.testing.expectEqual(@as(u32, 0), retained.page.hits[0].doc_id);
        // Bound retained result storage without requiring preparation to allocate
        // a minimum amount. Reducing transient memory must remain valid.
        try std.testing.expect(tracking.requested < 4096);
        const first_bytes = tracking.requested;
        var prepared = try reader.prepare(a, query);
        defer prepared.deinit();
        var second = try reader.searchOwnedPrepared(tracking.allocator(), &prepared, &sorts, 1, retained.page.next, .{ .exact_count = true });
        try std.testing.expectEqual(@as(?u64, 256), second.total_hits);
        try std.testing.expectEqual(@as(u32, 1), second.page.hits[0].doc_id);
        try std.testing.expectEqualStrings("term001", second.page.next.?.values[0].text);
        try std.testing.expect(tracking.requested - first_bytes < 4096);
        second.deinit();
        try std.testing.expectEqual(first_bytes, tracking.requested);
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(tracking.allocator(), query, &sorts, 1, null, .{ .max_bytes = 1 }));
        try std.testing.expectEqual(first_bytes, tracking.requested);
        const Failure = struct {
            fn run(allocator: std.mem.Allocator, r: *zs.IndexReader, q: search.Query, order: []const search.SortSpec, cursor: ?search.PageCursor) !void {
                var result = try r.searchOwned(allocator, q, order, 1, cursor, .{ .exact_count = true });
                defer result.deinit();
                try std.testing.expectEqual(@as(u32, 1), result.page.hits[0].doc_id);
            }
        };
        try allocation_test_mod.checkAllFailures(a, Failure.run, .{ &reader, query, @as([]const search.SortSpec, &sorts), retained.page.next });
    }
    try std.testing.expectEqualStrings("term000", retained.page.next.?.values[0].text);
    retained.deinit();
    try std.testing.expectEqual(@as(usize, 0), tracking.requested);
}

test "internal execution bounds nonmatching ranges and positional work and restores request state" {
    const zs = lib_mod;
    const search = zs.search;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "n", .type = .u64, .fast = true });
    _ = try schema.addField(.{ .name = "body", .type = .text });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    // The gap 2..3 cannot be excluded by the immutable 1..4 bounds: proving
    // absence still needs real predicate work and must obey the same budget.
    for (0..128) |doc| try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = if (doc % 2 == 0) "1" else "4" }, .{ .field_id = 1, .value = "alpha beta alpha beta alpha beta" } } });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    const range: search.Query = .{ .root = .{ .range = .{ .field = 0, .min = 2, .max = 3 } } };
    var prepared = try reader.prepare(a, range);
    defer prepared.deinit();
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwnedPrepared(a, &prepared, &.{}, 1, null, .{ .max_work = 16 }));
    var empty = try reader.searchOwnedPrepared(a, &prepared, &.{}, 1, null, .{ .max_work = 200 });
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.matches);
    try std.testing.expect(empty.work >= 128);
    // A disjoint native summary needs no row scan; the request still checks
    // its active budget/cancellation and owns an ordinary empty result.
    const disjoint: search.Query = .{ .root = .{ .range = .{ .field = 0, .min = 5, .max = 6 } } };
    var proven_empty = try reader.searchOwned(a, disjoint, &.{}, 1, null, .{ .max_work = 16 });
    defer proven_empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), proven_empty.matches);
    try std.testing.expectEqual(@as(usize, 0), proven_empty.page.hits.len);
    try std.testing.expect(proven_empty.work < 16);
    const phrase: search.Query = .{ .root = .{ .phrase = .{ .field = 1, .terms = &.{ "alpha", "beta" } } } };
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, phrase, &.{}, 2, null, .{ .max_work = 50 }));
    var complete = try reader.searchOwned(a, phrase, &.{}, 2, null, .{});
    defer complete.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const oracle = try reader.searchExhaustive(scratch.allocator(), phrase, 2);
    try std.testing.expectEqualSlices(search.Hit, oracle, complete.page.hits);
    // Cancellation can arrive inside a single advance with no emitted matches.
    var flag = std.atomic.Value(bool).init(false);
    var scope = execution_mod.Scope{ .cancelled = &flag, .max_work = 200 };
    {
        scope.enter();
        defer scope.leave();
        flag.store(true, .release);
        try std.testing.expectError(error.SearchCancelled, reader.searchPage(scratch.allocator(), range, &.{}, 1, null));
    }
    var recovered = try reader.searchOwned(a, .{ .root = .match_all }, &.{}, 1, null, .{});
    defer recovered.deinit();
    try std.testing.expectEqual(@as(usize, 1), recovered.page.hits.len);
    try std.testing.expectEqual(@as(u32, 0), recovered.page.hits[0].doc_id);
    // Competitive collection may stop after K; matches is a visit counter.
    try std.testing.expect(recovered.matches >= recovered.page.hits.len);
    try std.testing.expectEqual(@as(u64, 128), try reader.count(scratch.allocator(), .{ .root = .match_all }));
}

test "lexical collection shares limits merges deterministically and handles cancellation" {
    const zs = lib_mod;
    const search = zs.search;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    _ = try schema.addField(.{ .name = "tag", .type = .string, .fast = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for (0..6) |_| {
        for (0..32) |i| try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = if (i % 3 == 0) "alpha alpha beta" else "alpha beta beta" },
            .{ .field_id = 1, .value = if (i % 3 == 0) "a" else if (i % 3 == 1) "b" else "c" },
        } });
        try writer.flushSegment();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    const query: search.Query = .{ .root = .{ .boolean = .{ .shoulds = &.{ .{ .term = .{ .field = 0, .term = "alpha" } }, .{ .term = .{ .field = 0, .term = "beta" } } } } } };
    const fields = [_]search.SortSpec{.{ .kind = .string, .field = 1 }};
    for ([_][]const search.SortSpec{ &.{}, &fields }) |sorts| {
        var sequential = try reader.searchOwned(a, query, sorts, 9, null, .{});
        defer sequential.deinit();
        try std.testing.expectEqual(@as(usize, 9), sequential.page.hits.len);
        var next_serial = try reader.searchOwned(a, query, sorts, 17, sequential.page.next, .{});
        defer next_serial.deinit();
        try std.testing.expectEqual(@as(usize, 17), next_serial.page.hits.len);
    }
    for ([_]search.Query{
        .{ .root = .match_all },
        .{ .root = .{ .exists = 0 } },
        .{ .root = .{ .constant_score = &query.root } },
    }) |fixed| {
        var first = try reader.searchOwned(a, fixed, &.{}, 31, null, .{});
        defer first.deinit();
        var sequential = try reader.searchOwned(a, fixed, &.{}, 17, first.page.next, .{});
        defer sequential.deinit();
        for (sequential.page.hits, 31..) |hit, expected| {
            try std.testing.expectEqual(@as(u32, @intCast(expected / 32)), hit.segment_ord);
            try std.testing.expectEqual(@as(u32, @intCast(expected % 32)), hit.doc_id);
            try std.testing.expectEqual(@as(f32, 1), hit.score);
        }
        try std.testing.expectEqual(@as(usize, 17), sequential.page.hits.len);
    }
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &fields, 1, null, .{ .max_matches = 100 }));
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &fields, 1, null, .{ .max_work = 30 }));
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &fields, 1, null, .{ .max_bytes = 1 }));
    const InvalidProvider = struct {
        fn score(_: []const u8, _: similarity_mod.Inputs) f32 {
            return std.math.nan(f32);
        }
    };
    var invalid = query;
    invalid.similarity.provider = .{ .name = "invalid score", .score = InvalidProvider.score };
    try std.testing.expectError(error.InvalidScore, reader.searchOwned(a, invalid, &fields, 1, null, .{}));
    var prepared = try reader.prepare(a, query);
    defer prepared.deinit();
    try std.testing.expectError(error.QueryTooComplex, reader.searchOwnedPrepared(a, &prepared, &fields, 1, null, .{ .max_bytes = 1 }));
    // These budgets may become sufficient as preparation/worker storage shrinks.
    // Success must return the same independently known first hit and cursor.
    for ([_]usize{ 1024, 4096 }) |max_bytes| {
        for ([_]bool{ false, true }) |use_prepared| {
            const options: Options = .{ .max_bytes = max_bytes };
            const attempt = if (use_prepared)
                reader.searchOwnedPrepared(a, &prepared, &fields, 1, null, options)
            else
                reader.searchOwned(a, query, &fields, 1, null, options);
            if (attempt) |value| {
                var result = value;
                defer result.deinit();
                try std.testing.expectEqual(@as(usize, 1), result.page.hits.len);
                try std.testing.expectEqual(@as(u32, 0), result.page.hits[0].segment_ord);
                try std.testing.expectEqual(@as(u32, 0), result.page.hits[0].doc_id);
                try std.testing.expectEqualStrings("a", result.page.next.?.values[0].text);
            } else |err| {
                try std.testing.expectEqual(error.QueryTooComplex, err);
            }
        }
    }
    var flag = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, reader.searchOwned(a, query, &fields, 1, null, .{ .cancelled = &flag }));
    flag.store(false, .release);
    var parent = execution_mod.Scope{ .cancelled = &flag, .max_work = 100 };
    {
        parent.enter();
        defer parent.leave();
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &fields, 1, null, .{}));
    }
    try std.testing.expect(parent.work.load(.monotonic) <= 100);
    var recovered = try reader.searchOwned(a, query, &fields, 3, null, .{});
    defer recovered.deinit();
    try std.testing.expectEqual(@as(usize, 192), recovered.matches);
    try std.testing.expectEqual(@as(usize, 3), recovered.page.hits.len);
    const Failures = struct {
        fn run(alloc: std.mem.Allocator, r: *zs.IndexReader, q: search.Query, sorts: []const search.SortSpec) !void {
            var result = try r.searchOwned(alloc, q, sorts, 2, null, .{});
            defer result.deinit();
            try std.testing.expectEqual(@as(usize, 2), result.page.hits.len);
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failures.run, .{ &reader, query, @as([]const search.SortSpec, &fields) });
}

test "explicit numeric string sort plans skip deep pages and reject changed snapshots" {
    const zs = lib_mod;
    const search = zs.search;
    const a = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expect(!@hasField(zs.sort_plan.Plan, "segments"));
    try std.testing.expect(!@hasField(zs.sort_plan.Plan, "sorts"));
    try std.testing.expect(!@hasField(zs.sort_plan.Plan, "storage"));
    try std.testing.expect(@typeInfo(@FieldType(zs.sort_plan.Plan, "handle")).pointer.attrs.@"const");
    try std.testing.expect(@typeInfo(@typeInfo(@FieldType(zs.sort_plan.Plan, "handle")).pointer.child) == .@"opaque");
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "tag", .type = .string, .fast = true, .indexed = false });
    _ = try schema.addField(.{ .name = "n", .type = .u64, .fast = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for (0..2048) |i| {
        var text: [8]u8 = undefined;
        const value = try std.fmt.bufPrint(&text, "{d:0>4}", .{i});
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = value }, .{ .field_id = 1, .value = value } } });
        if (i == 1023) try writer.flushSegment();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    const query: search.Query = .{ .root = .match_all };
    const string_sort = [_]search.SortSpec{.{ .kind = .string, .field = 0 }};
    const numeric_sort = [_]search.SortSpec{.{ .kind = .numeric, .field = 1 }};
    for ([_][]const search.SortSpec{ &string_sort, &numeric_sort }) |sorts| {
        var plan = try reader.prepareSort(a, sorts, .{});
        defer plan.deinit();
        const metrics = plan.metrics();
        try std.testing.expect(metrics.bytes > 0 and metrics.work >= 2048);
        try std.testing.expectEqual(reader.segments.len, plan.segmentCount());
        try std.testing.expect(@TypeOf(plan.blocks(0)) == []const zs.sort_plan.Block);
        try std.testing.expect(@FieldType(zs.sort_plan.Entry, "values") == []const search.SortValue);
        try std.testing.expect(@FieldType(search.SortValue, "text") == []const u8);
        try std.testing.expectError(error.InvalidSortPlan, reader.searchOwned(a, query, &.{}, 1, null, .{ .sort_plan = &plan }));
        var anchor = try reader.searchOwned(a, query, sorts, 1536, null, .{});
        defer anchor.deinit();
        var scanned = try reader.searchOwned(a, query, sorts, 8, anchor.page.next, .{});
        defer scanned.deinit();
        var planned = try reader.searchOwned(a, query, sorts, 8, anchor.page.next, .{ .sort_plan = &plan });
        defer planned.deinit();
        try std.testing.expectEqualSlices(search.Hit, scanned.page.hits, planned.page.hits);
        if (sorts[0].kind == .string) {
            try std.testing.expect(planned.work < scanned.work);
            try std.testing.expect(planned.matches < scanned.matches);
        } else {
            // Scalar codec bounds now prune without preparing a sort plan.
            // Both paths must stay within one block of visited matches.
            try std.testing.expect(planned.matches <= 128);
            try std.testing.expect(scanned.matches <= 128);
        }
        // A requested exact count does not replace a supplied plan's traversal
        // proof. Its fallback count still covers matches before the anchor and
        // offset.
        var exact = try reader.searchOwned(a, query, sorts, 8, anchor.page.next, .{ .sort_plan = &plan, .exact_count = true, .offset = 3 });
        defer exact.deinit();
        try std.testing.expectEqual(@as(?u64, 2048), exact.total_hits);
        try std.testing.expectEqual(@as(usize, 8), exact.page.hits.len);
        for (exact.page.hits, 1539..) |hit, expected| {
            try std.testing.expectEqual(@as(u32, @intCast(expected / 1024)), hit.segment_ord);
            try std.testing.expectEqual(@as(u32, @intCast(expected % 1024)), hit.doc_id);
            try std.testing.expectEqual(@as(f32, 1), hit.score);
        }
        const different = [_]search.SortSpec{.{ .kind = sorts[0].kind, .field = sorts[0].field, .desc = true }};
        try std.testing.expectError(error.InvalidSortPlan, reader.searchOwned(a, query, &different, 8, null, .{ .sort_plan = &plan }));
    }
    var retained_plan = blk: {
        var temporary = try zs.IndexReader.open(a, io, path);
        defer temporary.deinit();
        break :blk try temporary.prepareSort(a, &string_sort, .{});
    };
    defer retained_plan.deinit();
    try std.testing.expectEqualStrings("0000", retained_plan.blocks(0)[0].best.?.values[0].text);
    var reused = try reader.searchOwned(a, query, &string_sort, 1, null, .{ .sort_plan = &retained_plan });
    defer reused.deinit();
    try std.testing.expectEqual(@as(u32, 0), reused.page.hits[0].doc_id);
    try std.testing.expectError(error.QueryTooComplex, reader.prepareSort(a, &numeric_sort, .{ .max_bytes = 1 }));
    try std.testing.expectError(error.QueryTooComplex, reader.prepareSort(a, &numeric_sort, .{ .max_work = 10 }));
    try std.testing.expectError(error.InvalidSortPlan, reader.prepareSort(a, &.{.{ .kind = .score }}, .{}));
    var old_plan = try reader.prepareSort(a, &numeric_sort, .{});
    defer old_plan.deinit();
    _ = try writer.deleteQuery(.{ .root = .{ .range = .{ .field = 1, .min = 1536, .max = 1536 } } });
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "1536" }, .{ .field_id = 1, .value = "0" } } });
    try writer.commit();
    var still_old = try reader.searchOwned(a, query, &numeric_sort, 3, null, .{ .sort_plan = &old_plan });
    defer still_old.deinit();
    try std.testing.expectEqual(@as(u32, 1), still_old.page.hits[1].doc_id);
    try std.testing.expect(try reader.refresh());
    try std.testing.expectError(error.StaleSortPlan, reader.searchOwned(a, query, &numeric_sort, 3, null, .{ .sort_plan = &old_plan }));
    var updated = try reader.prepareSort(a, &numeric_sort, .{});
    defer updated.deinit();
    var result = try reader.searchOwned(a, query, &numeric_sort, 3, null, .{ .sort_plan = &updated });
    defer result.deinit();
    try std.testing.expectEqual(@as(u32, 2), result.page.hits[1].segment_ord);
    try std.testing.expectEqual(@as(u32, 0), result.page.hits[1].doc_id);
    const Failures = struct {
        fn run(alloc: std.mem.Allocator, r: *zs.IndexReader, sorts: []const search.SortSpec) !void {
            var plan = try r.prepareSort(alloc, sorts, .{});
            defer plan.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failures.run, .{ &reader, @as([]const search.SortSpec, &string_sort) });
    // A genuinely empty block is the only source of the best=null skip proof.
    // Keep the real builder/reader path across a fully deleted block, without
    // fabricating mutable summaries in a manually assembled Plan.
    try std.testing.expectEqual(@as(usize, 128), try writer.deleteQuery(.{ .root = .{ .range = .{ .field = 1, .min = 256, .max = 383 } } }));
    try writer.commit();
    try std.testing.expect(try reader.refresh());
    var deleted_plan = try reader.prepareSort(a, &string_sort, .{});
    defer deleted_plan.deinit();
    try std.testing.expect(deleted_plan.blocks(0)[2].best == null);
    try std.testing.expect(deleted_plan.blocks(0)[2].worst == null);
    var selected = try reader.searchOwned(a, query, &string_sort, 260, null, .{ .sort_plan = &deleted_plan, .offset = 250, .exact_count = true });
    defer selected.deinit();
    try std.testing.expectEqual(@as(?u64, 1920), selected.total_hits);
    try std.testing.expectEqual(@as(usize, 260), selected.page.hits.len);
    for (selected.page.hits, 250..) |hit, rank| {
        const expected = rank + @as(usize, if (rank >= 256) 128 else 0);
        try std.testing.expectEqual(@as(u32, @intCast(expected / 1024)), hit.segment_ord);
        try std.testing.expectEqual(@as(u32, @intCast(expected % 1024)), hit.doc_id);
    }
}

test "multivector ANN row scratch is released within the shared workspace limit" {
    const zs = lib_mod;
    const search = zs.search;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "v", .type = .vector, .vector_kind = .multi_dense, .dimensions = 2, .metric = .cosine, .vector_index = .{ .algorithm = .hnsw, .hnsw = .{ .m = 4, .ef_construction = 16 } } });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for (0..64) |i| {
        const x = @as(f32, @floatFromInt(i)) / 64;
        const rows = [_]f32{ 1, x, x, 1 };
        try writer.addEncodedDocument(.{ .multi_vectors = &.{.{ .field_id = 0, .rows = 2, .values = &rows }} });
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    const query = comptime repeat: {
        var values: [96]f32 = undefined;
        for (0..48) |i| {
            values[i * 2] = 1;
            values[i * 2 + 1] = 0;
        }
        break :repeat values;
    };
    const input: zs.vector_search.Input = .{ .multi_dense = .{ .rows = 48, .values = &query } };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const exact = try reader.vectorSearch(arena.allocator(), 0, input, 5, null, .{ .mode = .exact });
    var workspace = query_memory_mod.Budget{ .backing = a, .max_bytes = 96 * 1024, .refund = true };
    const result = try reader.vectorSearchPreparedWithScratch(arena.allocator(), workspace.allocator(), 0, input, 5, null, .{ .mode = .ann, .ef_search = 64, .visit_limit = 256, .max_workspace_bytes = 96 * 1024 });
    try std.testing.expectEqualSlices(search.Hit, exact.hits, result.hits);
    try std.testing.expectEqual(@as(usize, 1), result.stats.ann_segments);
    try std.testing.expectEqual(@as(usize, 0), result.stats.fallback_segments);
    try std.testing.expectEqual(@as(usize, 0), workspace.requested);
    try std.testing.expect(workspace.peak_bytes < 96 * 1024);
}

test "owned exact count shares limits preserves pages snapshots and result lifetime" {
    const zs = lib_mod;
    const search = zs.search;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "text", .type = .text });
    _ = try schema.addField(.{ .name = "id", .type = .string });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for (0..12) |i| {
        var buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "{d}", .{i});
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = if (i % 3 == 0) "beta" else "alpha" },
            .{ .field_id = 1, .value = id },
        } });
        if (i % 4 == 3) try writer.flushSegment();
    }
    try writer.commit();
    const query: search.Query = .{ .root = .{ .term = .{ .field = 0, .term = "alpha" } } };
    var pinned = try writer.reader();
    defer pinned.deinit();
    _ = try writer.deleteQuery(.{ .root = .{ .term = .{ .field = 1, .term = "5" } } });
    try writer.commit();
    var retained: Result = undefined;
    {
        var reader = try writer.reader();
        defer reader.deinit();
        var top = try reader.searchOwned(a, query, &.{}, 2, null, .{});
        defer top.deinit();
        try std.testing.expectEqual(@as(?u64, null), top.total_hits);
        retained = try reader.searchOwned(a, query, &.{}, 2, null, .{ .exact_count = true });
        errdefer retained.deinit();
        try std.testing.expectEqual(@as(?u64, 7), retained.total_hits);
        try std.testing.expectEqualSlices(search.Hit, top.page.hits, retained.page.hits);
        try std.testing.expectEqual(@as(usize, 7), retained.matches);
        try std.testing.expect(retained.work > 0);
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &.{}, 2, null, .{ .exact_count = true, .max_work = retained.work - 1 }));
        try std.testing.expectError(error.QueryTooComplex, reader.searchOwned(a, query, &.{}, 2, null, .{ .exact_count = true, .max_matches = 6 }));
        var complete = try reader.searchOwned(a, query, &.{}, 16, null, .{});
        defer complete.deinit();
        var counted_complete = try reader.searchOwned(a, query, &.{}, 16, null, .{ .exact_count = true, .max_work = complete.work });
        defer counted_complete.deinit();
        try std.testing.expectEqual(@as(?u64, 7), counted_complete.total_hits);
        try std.testing.expectEqual(complete.work, counted_complete.work);
        try std.testing.expectEqualSlices(search.Hit, complete.page.hits, counted_complete.page.hits);
        const all: search.Query = .{ .root = .match_all };
        var all_first = try reader.searchOwned(a, all, &.{}, 2, null, .{});
        defer all_first.deinit();
        var all_tail = try reader.searchOwned(a, all, &.{}, 16, all_first.page.next, .{ .exact_count = true });
        defer all_tail.deinit();
        try std.testing.expectEqual(@as(?u64, 11), all_tail.total_hits);
        try std.testing.expectEqual(@as(usize, 11), all_tail.matches);
        try std.testing.expectEqual(@as(usize, 9), all_tail.page.hits.len);
        var prepared = try reader.prepare(a, query);
        defer prepared.deinit();
        var next = try reader.searchOwnedPrepared(a, &prepared, &.{}, 2, retained.page.next, .{ .exact_count = true });
        defer next.deinit();
        try std.testing.expectEqual(@as(?u64, 7), next.total_hits);
        try std.testing.expectEqual(@as(usize, 7), next.matches);
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const oracle = try reader.searchExhaustive(scratch.allocator(), query, 7);
        try std.testing.expectEqualSlices(search.Hit, oracle[2..4], next.page.hits);
        var zero = try reader.searchOwned(a, query, &.{}, 0, null, .{ .exact_count = true });
        defer zero.deinit();
        try std.testing.expectEqual(@as(?u64, 7), zero.total_hits);
        try std.testing.expectEqual(@as(usize, 0), zero.page.hits.len);
        var old = try pinned.searchOwned(a, query, &.{}, 1, null, .{ .exact_count = true });
        defer old.deinit();
        try std.testing.expectEqual(@as(?u64, 8), old.total_hits);
        var empty = try reader.searchOwned(a, .{ .root = .match_none }, &.{}, 1, null, .{ .exact_count = true });
        defer empty.deinit();
        try std.testing.expectEqual(@as(?u64, 0), empty.total_hits);
        var cancelled = std.atomic.Value(bool).init(true);
        try std.testing.expectError(error.SearchCancelled, reader.searchOwned(a, query, &.{}, 2, null, .{ .exact_count = true, .cancelled = &cancelled }));
        const Failures = struct {
            fn run(allocator: std.mem.Allocator, r: *zs.IndexReader, q: search.Query) !void {
                var result = try r.searchOwned(allocator, q, &.{}, 2, null, .{ .exact_count = true });
                defer result.deinit();
                try std.testing.expectEqual(@as(?u64, 7), result.total_hits);
            }
        };
        try allocation_test_mod.checkAllFailures(a, Failures.run, .{ &reader, query });
    }
    defer retained.deinit();
    try std.testing.expectEqual(@as(?u64, 7), retained.total_hits);
    try std.testing.expectEqual(@as(usize, 2), retained.page.hits.len);
}

test "bulk visited matches retain exact local shared and cancellation limits" {
    var cancelled = std.atomic.Value(bool).init(false);
    var local = Control{ .options = .{ .max_matches = 7, .cancelled = &cancelled } };
    try local.matchMany(0);
    try local.matchMany(3);
    try local.matchMany(4);
    try std.testing.expectEqual(@as(usize, 7), local.matches);
    try std.testing.expectError(error.QueryTooComplex, local.matchMany(1));
    try std.testing.expectEqual(@as(usize, 7), local.matches);
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, local.matchMany(0));
    cancelled.store(false, .release);

    var shared = std.atomic.Value(usize).init(0);
    var left = Control{ .options = .{ .max_matches = 7 }, .shared_matches = &shared };
    var right = Control{ .options = .{ .max_matches = 7 }, .shared_matches = &shared };
    try left.matchMany(4);
    try std.testing.expectError(error.QueryTooComplex, right.matchMany(4));
    try std.testing.expectEqual(@as(usize, 0), right.matches);
    try std.testing.expectEqual(@as(usize, 4), shared.load(.monotonic));
    try right.matchMany(3);
    try std.testing.expectEqual(@as(usize, 7), shared.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 7), left.matches + right.matches);
    try std.testing.expectError(error.QueryTooComplex, left.match());
    try std.testing.expectError(error.QueryTooComplex, right.matchMany(std.math.maxInt(usize)));
    try std.testing.expectEqual(@as(usize, 7), shared.load(.monotonic));
}
