//! Date columns use signed Unix microseconds. Parsing never silently loses precision.
const civil_mod = @import("civil.zig");
const index_mod = @import("../testing/index.zig");
const timezone_mod = @import("timezone.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;
pub const day_us: i64 = 86400 * 1000000;
pub const Unit = enum { day, week, month, quarter, year };
pub const Calendar = struct {
    unit: Unit,
    /// Named zone is immutable and borrowed for the duration of aggregation.
    zone: ?*const timezone_mod.Zone = null,
    /// Fixed UTC offset; mutually exclusive with a named zone.
    offset_minutes: i16 = 0,
    pub fn validate(self: Calendar) !void {
        if (self.zone != null and self.offset_minutes != 0) return error.InvalidQuery;
        if (self.offset_minutes < -1439 or self.offset_minutes > 1439) return error.InvalidQuery;
    }
    pub fn index(self: Calendar, micros: i64) !i128 {
        const days: i64 = if (self.zone) |zone| blk: {
            const offset: i64 = try zone.offsetAt(@divFloor(micros, 1000000));
            break :blk @intCast(@divFloor(@as(i128, micros) + @as(i128, offset) * 1000000, day_us));
        } else blk: {
            const offset_us: i64 = @as(i64, self.offset_minutes) * 60_000_000;
            const shifted = @addWithOverflow(micros, offset_us);
            if (shifted[1] == 0) {
                break :blk @divFloor(shifted[0], day_us);
            }
            break :blk @intCast(@divFloor(@as(i128, micros) + @as(i128, offset_us), day_us));
        };
        return switch (self.unit) {
            .day => days,
            // 1970-01-01 was Thursday; weeks start Monday.
            .week => @divFloor(days + 3, 7),
            .month => blk: {
                const date = civil(days);
                break :blk date.year * 12 + date.month - 1;
            },
            .quarter => blk: {
                const date = civil(days);
                break :blk @divFloor(date.year * 12 + date.month - 1, 3);
            },
            .year => civil(days).year,
        };
    }
    pub fn key(self: Calendar, ordinal: i128) !i128 {
        // Values originate from i64 microseconds; reject arbitrary public API coordinates.
        if (ordinal < -1000000000 or ordinal > 1000000000) return error.NumericOverflow;
        const n: i64 = @intCast(ordinal);
        const days: i64 = switch (self.unit) {
            .day => n,
            .week => n * 7 - 3,
            .month, .quarter => blk: {
                const month = n * @as(i64, if (self.unit == .quarter) 3 else 1);
                break :blk daysFromCivil(@divFloor(month, 12), @mod(month, 12) + 1, 1);
            },
            .year => daysFromCivil(n, 1, 1),
        };
        if (self.zone) |zone| return @as(i128, try zone.resolveBoundary(days * 86400)) * 1000000;
        return @as(i128, days) * day_us - @as(i128, self.offset_minutes) * 60000000;
    }
};

pub fn parse(text: []const u8) !i64 {
    if (text.len < 5 or text[4] != '-') return std.fmt.parseInt(i64, text, 10) catch error.InvalidDate;
    if (text.len < 20 or text[7] != '-' or (text[10] != 'T' and text[10] != 't') or text[13] != ':' or text[16] != ':') return error.InvalidDate;
    const y = try digits(text[0..4]);
    const m = try digits(text[5..7]);
    const d = try digits(text[8..10]);
    const h = try digits(text[11..13]);
    const minute = try digits(text[14..16]);
    const second = try digits(text[17..19]);
    if (y == 0 or m < 1 or m > 12 or d < 1 or d > monthDays(y, m) or h > 23 or minute > 59 or second > 59) return error.InvalidDate;
    var pos: usize = 19;
    var fraction: i64 = 0;
    if (text[pos] == '.') {
        pos += 1;
        const start = pos;
        while (pos < text.len and std.ascii.isDigit(text[pos])) : (pos += 1) {
            if (pos - start >= 6) return error.InvalidDate;
            fraction = fraction * 10 + text[pos] - '0';
        }
        if (pos == start) return error.InvalidDate;
        for (pos - start..6) |_| fraction *= 10;
    }
    if (pos == text.len) return error.InvalidDate;
    var offset: i64 = 0;
    if ((text[pos] == 'Z' or text[pos] == 'z') and pos + 1 == text.len) {} else {
        if (text.len - pos != 6 or (text[pos] != '+' and text[pos] != '-') or text[pos + 3] != ':') return error.InvalidDate;
        const oh = try digits(text[pos + 1 .. pos + 3]);
        const om = try digits(text[pos + 4 ..]);
        if (oh > 23 or om > 59) return error.InvalidDate;
        offset = oh * 60 + om;
        // RFC3339 -00:00 means unknown local offset, not a known instant.
        if (text[pos] == '-') {
            if (offset == 0) return error.InvalidDate;
            offset = -offset;
        }
    }
    return daysFromCivil(y, m, d) * day_us + ((h * 60 + minute - offset) * 60 + second) * 1000000 + fraction;
}
fn digits(text: []const u8) !i64 {
    var value: i64 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidDate;
        value = value * 10 + c - '0';
    }
    return value;
}
pub const monthDays = civil_mod.monthDays;
pub const daysFromCivil = civil_mod.daysFromCivil;
pub const civil = civil_mod.civil;

test "date calendar strict precision leap offsets and negative epoch" {
    const t = std.testing;
    try t.expectEqual(@as(i64, 0), try parse("1970-01-01T09:00:00+09:00"));
    try t.expectEqual(@as(i64, -1), try parse("1969-12-31T23:59:59.999999Z"));
    try t.expectEqual(@as(i64, 951782400000000), try parse("2000-02-29T00:00:00Z"));
    for ([_][]const u8{ "1900-02-29T00:00:00Z", "2000-02-30T00:00:00Z", "2000-01-01T24:00:00Z", "2000-01-01T00:00:60Z", "2000-01-01T00:00:00-00:00", "2000-01-01T00:00:00.1234567Z" }) |s| try t.expectError(error.InvalidDate, parse(s));
    const c = Calendar{ .unit = .month, .offset_minutes = 540 };
    const value = try parse("2024-02-29T20:00:00Z");
    try t.expectEqual(@as(i128, try parse("2024-03-01T00:00:00+09:00")), try c.key(try c.index(value)));
    const w = Calendar{ .unit = .week };
    try t.expectEqual(@as(i128, -3 * day_us), try w.key(try w.index(0)));
    for ([_]i64{ std.math.minInt(i64), -1, 0, std.math.maxInt(i64) }) |v| {
        for (std.enums.values(Unit)) |unit| {
            const cal = Calendar{ .unit = unit };
            const i = try cal.index(v);
            try t.expect(try cal.key(i) <= v);
            try t.expect(try cal.key(i + 1) > v);
        }
    }
}

test "date calendar persisted ranges recursive buckets updates and snapshot" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "when", .type = .date, .multi_valued = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "2024-01-31T23:00:00Z" }, .{ .field_id = 0, .value = "2024-01-31T23:00:00Z" } } });
    try writer.flushSegment();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "2024-03-15T00:00:00Z" }} });
    try writer.commit();
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    try std.testing.expectEqual(zs.schema.FieldType.date, old.schema.field(0).type);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const query = try zs.query_parser.parse(arena.allocator(), &old.schema, "when:[2024-01-01T00:00:00Z TO \"2024-02-01T00:00:00Z\"]");
    try std.testing.expectEqual(@as(u64, 1), try old.count(arena.allocator(), query));
    const requests = [_]zs.aggregation_tree.Request{.{ .name = "months", .field = 0, .kind = .{ .histogram = .{ .interval = .{ .calendar = .{ .unit = .month } }, .min_doc_count = 0 } }, .children = &.{.{ .name = "dates", .field = 0, .kind = .{ .stats = .{} } }} }};
    var result = try old.aggregateTree(a, .{ .root = .match_all }, &requests, .{});
    defer result.deinit();
    const buckets = result.aggregations[0].buckets;
    try std.testing.expectEqual(@as(usize, 3), buckets.len);
    try std.testing.expectEqual(@as(u64, 2), buckets[0].value_count);
    try std.testing.expectEqual(@as(u64, 1), buckets[0].doc_count);
    try std.testing.expectEqual(@as(u64, 0), buckets[1].doc_count);
    try std.testing.expectEqual(@as(i128, try parse("2024-02-01T00:00:00Z")), buckets[1].key.histogram.integer);
    try std.testing.expectEqual(@as(u64, 2), buckets[0].children[0].stats.?.count);
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteQuery(query));
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "2025-01-01T00:00:00Z" }} });
    try writer.optimize();
    try writer.commit();
    var current = try zs.IndexReader.open(a, io, path);
    defer current.deinit();
    try std.testing.expectEqual(@as(u64, 0), try current.count(arena.allocator(), query));
    try std.testing.expectEqual(@as(u64, 1), try old.count(arena.allocator(), query));
    const stats = try current.aggregateStats(a, .{ .root = .match_all }, 0, .{});
    try std.testing.expectEqual(@as(i128, try parse("2025-01-01T00:00:00Z")) + try parse("2024-03-15T00:00:00Z"), stats.sum.signed);
}

test "timezone calendar recursive partials skipped dates bounds updates and owned result" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var result: zs.aggregation_tree.Result = undefined;
    {
        var zone = try zs.timezone.Zone.load(a, io, "testdata/fixtures/timezone", "Pacific/Apia");
        defer zone.deinit();
        var schema = zs.schema.Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "when", .type = .date, .multi_valued = true });
        var writer = try zs.IndexWriter.create(a, io, path, &schema);
        defer writer.deinit();
        const values = [_][]const u8{ "2011-12-29T12:00:00-10:00", "2011-12-31T12:00:00+14:00" };
        for (values) |value| {
            try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = value }, .{ .field_id = 0, .value = value } } });
            try writer.flushSegment();
        }
        try writer.commit();
        var old = try zs.IndexReader.open(a, io, path);
        defer old.deinit();
        const all: zs.search.Query = .{ .root = .match_all };
        const options = zs.histogram.Options{ .interval = .{ .calendar = .{ .unit = .day, .zone = &zone } }, .min_doc_count = 0 };
        const requests = [_]zs.aggregation_tree.Request{.{ .name = "days", .field = 0, .kind = .{ .histogram = options }, .children = &.{.{ .name = "dates", .field = 0, .kind = .{ .stats = .{} } }} }};
        var direct = try old.aggregateTree(a, all, &requests, .{});
        defer direct.deinit();
        result = try old.aggregateTree(a, all, &requests, .{ .segment_partials = true });
        errdefer result.deinit();
        try std.testing.expectEqualDeep(direct.aggregations, result.aggregations);
        const buckets = result.aggregations[0].buckets;
        try std.testing.expectEqual(@as(usize, 2), buckets.len); // No fictitious December 30 bucket.
        try std.testing.expectEqual(@as(i128, try parse("2011-12-29T00:00:00-10:00")), buckets[0].key.histogram.integer);
        try std.testing.expectEqual(@as(i128, try parse("2011-12-31T00:00:00+14:00")), buckets[1].key.histogram.integer);
        try std.testing.expectEqual(@as(u64, 1), buckets[0].doc_count);
        try std.testing.expectEqual(@as(u64, 2), buckets[0].value_count);
        try std.testing.expectEqual(@as(u64, 2), buckets[0].children[0].stats.?.count);
        var extended = options;
        extended.extended_bounds = .{ .min = try zs.range_aggregation.parseBoundary(.date, "2011-12-28T12:00:00-10:00"), .max = try zs.range_aggregation.parseBoundary(.date, "2012-01-01T12:00:00+14:00") };
        var empty = try old.aggregateHistogram(a, .{ .root = .match_none }, 0, extended);
        defer empty.deinit();
        try std.testing.expectEqual(@as(usize, 4), empty.buckets.len);
        for (empty.buckets) |bucket| try std.testing.expectEqual(@as(u64, 0), bucket.doc_count);
        try std.testing.expectEqual(@as(usize, 2), try writer.deleteQuery(all));
        for (0..2) |_| try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "2012-01-02T12:00:00+14:00" }} });
        try writer.optimize();
        try writer.commit();
        var current = try zs.IndexReader.open(a, io, path);
        defer current.deinit();
        var after = try current.aggregateTree(a, all, &requests, .{});
        defer after.deinit();
        try std.testing.expectEqual(@as(usize, 1), after.aggregations[0].buckets.len);
        try std.testing.expectEqual(@as(u64, 2), after.aggregations[0].buckets[0].doc_count);
        var again = try old.aggregateTree(a, all, &requests, .{});
        defer again.deinit();
        try std.testing.expectEqualDeep(result.aggregations, again.aggregations);
        try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &requests, .{ .max_bytes = 1 }));
        try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &requests, .{ .max_work = 1 }));
        try std.testing.expectError(error.InvalidQuery, (Calendar{ .unit = .day, .zone = &zone, .offset_minutes = 60 }).validate());
    }
    defer result.deinit();
    // Neither the reader nor the provider is needed by an already materialized result.
    try std.testing.expectEqual(@as(i128, try parse("2011-12-31T00:00:00+14:00")), result.aggregations[0].buckets[1].key.histogram.integer);
}
