//! Exact, order-preserving typed tuple keys for multi_terms/composite buckets.
const index_mod = @import("../testing/index.zig");
const schema_mod = @import("../model/schema.zig");
const segment_reader_mod = @import("../index/read/segment_reader.zig");
const source_mod = @import("../json/source.zig");
const spatial_source_mod = @import("../spatial/source.zig");
const histogram_mod = @import("histogram.zig");
const selection_mod = @import("../values/selection.zig");
const values_source_mod = @import("../values/source.zig");
const source_plan_mod = @import("../values/source_plan.zig");
const float_mod = @import("../values/float.zig");
const typed_mod = @import("../values/typed.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");
const timezone_mod = @import("../time/timezone.zig");
const datetime_mod = @import("../time/datetime.zig");
const ranges_mod = @import("ranges.zig");

const std = @import("std");
const TestIndex = index_mod.Index;
const Schema = schema_mod.Schema;
const Segment = segment_reader_mod.SegmentReader;
pub const Source = struct {
    field: u16,
    json: ?source_mod.Binding = null,
    spatial: ?spatial_source_mod.Binding = null,
    desc: bool = false,
    missing_bucket: bool = false,
    missing_first: bool = true,
    transform: union(enum) { terms: void, histogram: histogram_mod.Interval } = .terms,
};
pub const Cursor = struct { snapshot: [32]u8, scope: [32]u8, key_hex: []const u8, parent: ?[32]u8 = null };
pub const Options = struct { sources: []const Source, size: usize = 10, after: ?Cursor = null, after_by_parent: []const Cursor = &.{}, order: enum { key, count_desc } = .key };
pub const Value = union(enum) { missing: void, text: []const u8, numeric: u64, bucket: histogram_mod.Key };
const Ordering = struct {
    desc: bool,
    missing_bucket: bool,
    missing_first: bool,

    fn from(source: Source) Ordering {
        return .{ .desc = source.desc, .missing_bucket = source.missing_bucket, .missing_first = source.missing_first };
    }
};
const PreparedSource = struct {
    values: *const source_plan_mod.Prepared,
    ordering: Ordering,
    transform: ?*const histogram_mod.Bucketing,
    fn valueSource(self: *const PreparedSource) *const source_plan_mod.Prepared {
        return self.values;
    }
};
const PreparedData = struct { sources: []const PreparedSource };

/// Immutable tuple semantics and source bindings, owned by the request arena.
/// It retains no raw Source/JSON path borrow, document row, cursor or work state.
/// A calendar's optional timezone keeps its existing immutable borrow contract.
pub const Prepared = opaque {
    fn data(self: *const Prepared) *const PreparedData {
        return @ptrCast(@alignCast(self));
    }
    pub fn document(self: *const Prepared, a: std.mem.Allocator, segment: *Segment, doc: u32, budget: anytype) !Rows {
        return preparedDocument(a, segment, doc, self.data().sources, budget);
    }
    pub fn documentFast(self: *const Prepared, a: std.mem.Allocator, stack_buf: []u8, stack_keys: *[1][]const u8, segment: *Segment, doc: u32, budget: anytype) !Rows {
        return preparedDocumentFast(a, stack_buf, stack_keys, segment, doc, self.data().sources, budget);
    }
};

/// Checked construction; a is the request arena, including on partial failure,
/// and must outlive every document consumer and joined worker. Document output
/// continues to use each caller's own scratch allocator.
pub fn prepare(a: std.mem.Allocator, schema: *const Schema, sources: []const Source, budget: anytype) !*const Prepared {
    if (sources.len == 0 or sources.len > 16) return error.InvalidQuery;
    const prepared_sources = try a.alloc(PreparedSource, sources.len);
    for (sources, prepared_sources) |source, *prepared| prepared.* = try prepareSource(a, schema, source, budget);
    const result = try a.create(PreparedData);
    result.* = .{ .sources = prepared_sources };
    return @ptrCast(result);
}
fn prepareSource(a: std.mem.Allocator, schema: *const Schema, source: Source, budget: anytype) !PreparedSource {
    const values = try source_plan_mod.prepare(a, schema, source.field, source.json, source.spatial, budget);
    const kind = values.kind();
    if (!kind.isNumeric() and ((kind != .text and kind != .string) or (!values.isProjected() and !schema.field(values.field()).fast))) return error.InvalidQuery;
    return .{
        .values = values,
        .ordering = Ordering.from(source),
        .transform = if (source.transform == .histogram)
            try histogram_mod.Bucketing.prepare(a, kind, source.transform.histogram)
        else
            null,
    };
}
/// Cursor/page policy is separate from checked source preparation. The request
/// tree uses this plus prepare; raw callers of validate still receive both.
pub fn validateOptions(options: Options, composite: bool) !void {
    if (options.sources.len == 0 or options.sources.len > 16 or options.size == 0) return error.InvalidQuery;
    if ((composite and options.order != .key) or (!composite and (options.after != null or options.after_by_parent.len != 0))) return error.InvalidQuery;
    if (options.after_by_parent.len > 4096) return error.QueryTooComplex;
}
pub fn parentScope(name: []const u8, sources: []const Source, query: [32]u8, parent: ?[32]u8) [32]u8 {
    const base = scope(name, sources, query);
    if (parent) |value| {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update("nested-tuple-cursor-v1");
        h.update(&base);
        h.update(&value);
        return h.finalResult();
    }
    return base;
}
pub fn scope(name: []const u8, sources: []const Source, query: [32]u8) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("tuple-cursor-v2");
    h.update(&query);
    var length: [8]u8 = undefined;
    h.update(&sourcesHash(sources));
    std.mem.writeInt(u64, &length, name.len, .little);
    h.update(&length);
    h.update(name);
    return h.finalResult();
}
/// Stable semantic identity; named zone content is hashed, allocator/pointers are excluded.
pub fn sourcesHash(sources: []const Source) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("tuple-sources-v2");
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, sources.len, .little);
    h.update(&length);
    for (sources) |s| {
        var bytes: [5]u8 = undefined;
        std.mem.writeInt(u16, bytes[0..2], s.field, .little);
        bytes[2] = @intFromBool(s.desc);
        bytes[3] = @intFromBool(s.missing_bucket);
        bytes[4] = @intFromBool(s.missing_first);
        h.update(&bytes);
        if (s.spatial) |binding| binding.hash(&h);
        if (s.json) |binding| {
            h.update("json-tuple-source-v1");
            h.update(&.{@backingInt(binding.type)});
            std.mem.writeInt(u64, &length, binding.path.len, .little);
            h.update(&length);
            for (binding.path) |part| {
                std.mem.writeInt(u64, &length, part.len, .little);
                h.update(&length);
                h.update(part);
            }
        }
        h.update(&.{@backingInt(s.transform)});
        if (s.transform == .histogram) {
            const interval = s.transform.histogram;
            h.update(&.{@backingInt(interval)});
            var payload: [16]u8 = @splat(0);
            switch (interval) {
                .integer => |v| {
                    std.mem.writeInt(u64, payload[0..8], v.width, .little);
                    std.mem.writeInt(i64, payload[8..16], v.offset, .little);
                },
                .float => |v| {
                    std.mem.writeInt(u64, payload[0..8], @bitCast(v.width), .little);
                    std.mem.writeInt(u64, payload[8..16], @bitCast(v.offset), .little);
                },
                .calendar => |v| {
                    payload[0] = @backingInt(v.unit);
                    std.mem.writeInt(i16, payload[1..3], v.offset_minutes, .little);
                    payload[3] = @intFromBool(v.zone != null);
                    if (v.zone) |zone| h.update(&zone.sha256);
                },
            }
            h.update(&payload);
        }
    }
    return h.finalResult();
}
fn component(a: std.mem.Allocator, source: Ordering, value: Value) ![]const u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    try bytes.append(a, if (value == .missing) (if (source.missing_first) @as(u8, 0) else 2) else 1);
    switch (value) {
        .missing => {},
        .numeric => |n| {
            var encoded: [8]u8 = undefined;
            std.mem.writeInt(u64, &encoded, n, .big);
            try bytes.appendSlice(a, &encoded);
        },
        .bucket => |key| switch (key) {
            .integer => |n| {
                var encoded: [16]u8 = undefined;
                std.mem.writeInt(u128, &encoded, @as(u128, @bitCast(n)) ^ (@as(u128, 1) << 127), .big);
                try bytes.appendSlice(a, &encoded);
            },
            .float => |n| {
                var encoded: [8]u8 = undefined;
                std.mem.writeInt(u64, &encoded, float_mod.encode(n), .big);
                try bytes.appendSlice(a, &encoded);
            },
        },
        .text => |text| {
            for (text) |byte| {
                try bytes.append(a, byte);
                if (byte == 0) try bytes.append(a, 255);
            }
            try bytes.appendSlice(a, &.{ 0, 0 });
        },
    }
    if (source.desc) for (bytes.items[1..]) |*byte| {
        byte.* = ~byte.*;
    };
    return bytes.toOwnedSlice(a);
}
pub fn appendTextKey(buf: []u8, pos: *usize, desc: bool, text: []const u8) bool {
    return appendComponentToBuf(buf, pos, .{ .desc = desc, .missing_bucket = false, .missing_first = true }, .{ .text = text });
}
fn appendComponentToBuf(buf: []u8, pos: *usize, source: Ordering, value: Value) bool {
    const start = pos.*;
    if (start >= buf.len) return false;
    buf[start] = if (value == .missing) (if (source.missing_first) @as(u8, 0) else 2) else 1;
    var at = start + 1;
    switch (value) {
        .missing => {},
        .numeric => |n| {
            if (at + 8 > buf.len) return false;
            std.mem.writeInt(u64, buf[at..][0..8], n, .big);
            at += 8;
        },
        .bucket => |key| switch (key) {
            .integer => |n| {
                if (at + 16 > buf.len) return false;
                std.mem.writeInt(u128, buf[at..][0..16], @as(u128, @bitCast(n)) ^ (@as(u128, 1) << 127), .big);
                at += 16;
            },
            .float => |n| {
                if (at + 8 > buf.len) return false;
                std.mem.writeInt(u64, buf[at..][0..8], float_mod.encode(n), .big);
                at += 8;
            },
        },
        .text => |text| {
            for (text) |byte| {
                if (byte == 0) {
                    if (at + 2 > buf.len) return false;
                    buf[at] = 0;
                    buf[at + 1] = 255;
                    at += 2;
                } else {
                    if (at + 1 > buf.len) return false;
                    buf[at] = byte;
                    at += 1;
                }
            }
            if (at + 2 > buf.len) return false;
            buf[at] = 0;
            buf[at + 1] = 0;
            at += 2;
        },
    }
    if (source.desc) {
        for (buf[start + 1 .. at]) |*byte| byte.* = ~byte.*;
    }
    pos.* = at;
    return true;
}

fn preparedDocumentFast(a: std.mem.Allocator, stack_buf: []u8, stack_keys: *[1][]const u8, segment: *Segment, doc: u32, sources: []const PreparedSource, budget: anytype) !Rows {
    for (sources) |*source| {
        if (source.valueSource().isProjected()) return preparedDocument(a, segment, doc, sources, budget);
    }
    var pos: usize = 0;
    var absent = false;
    var pending_work: usize = 0;
    for (sources) |*source| {
        const value_source = source.valueSource();
        const kind = value_source.kind();
        const transform = source.transform;
        if (kind.isNumeric()) {
            const row = try segment.numericRow(value_source.field(), doc);
            if (row.len() > 1) return preparedDocument(a, segment, doc, sources, budget);
            if (row.len() == 0) {
                absent = true;
                if (!source.ordering.missing_bucket) return .{ .keys = &.{}, .missing = true };
                if (!appendComponentToBuf(stack_buf, &pos, source.ordering, .missing)) return preparedDocument(a, segment, doc, sources, budget);
            } else {
                const n = try row.at(0);
                if (!typed_mod.validNumericEncoding(kind, n)) return error.CorruptFile;
                pending_work += 1;
                const val: Value = if (transform) |t| .{ .bucket = try t.key(try t.bucketIndex(n)) } else .{ .numeric = n };
                if (!appendComponentToBuf(stack_buf, &pos, source.ordering, val)) return preparedDocument(a, segment, doc, sources, budget);
            }
        } else {
            const row = try segment.stringRow(value_source.field(), doc);
            if (row.len() > 1) return preparedDocument(a, segment, doc, sources, budget);
            if (row.len() == 0) {
                absent = true;
                if (!source.ordering.missing_bucket) return .{ .keys = &.{}, .missing = true };
                if (!appendComponentToBuf(stack_buf, &pos, source.ordering, .missing)) return preparedDocument(a, segment, doc, sources, budget);
            } else {
                const is_paged = switch (row) {
                    .strings => |v| v.field.paged != null,
                    .overlay => |v| v.paged != null,
                    else => false,
                };
                var term_buf: [512]u8 = undefined;
                const text: []const u8 = if (is_paged) blk_t: {
                    const tlen = try row.byteLen(0);
                    if (tlen <= term_buf.len) break :blk_t try row.readInto(0, &term_buf);
                    break :blk_t try row.at(a, 0);
                } else try row.at(a, 0);
                pending_work += 1 + text.len;
                if (!appendComponentToBuf(stack_buf, &pos, source.ordering, .{ .text = text })) return preparedDocument(a, segment, doc, sources, budget);
            }
        }
    }
    try budget.charge(pending_work + 1 + pos);
    stack_keys[0] = stack_buf[0..pos];
    return .{ .keys = stack_keys[0..1], .missing = absent };
}

pub const Rows = struct { keys: []const []const u8, missing: bool };
fn preparedDocument(a: std.mem.Allocator, segment: *Segment, doc: u32, sources: []const PreparedSource, budget: anytype) !Rows {
    var lists: [16][]const []const u8 = undefined;
    var absent = false;
    var combinations: usize = 1;
    for (sources, 0..) |*source, index| {
        var values: std.ArrayList([]const u8) = .empty;
        const value_source = source.valueSource();
        const kind = value_source.kind();
        const transform = source.transform;
        if (value_source.isProjected()) {
            var it = try value_source.iterator(a, segment, doc, budget);
            while (try it.next(budget)) |value| {
                const part = if (value == .text) blk: {
                    break :blk try component(a, source.ordering, .{ .text = value.text });
                } else blk: {
                    const n = value.numeric;
                    break :blk try component(a, source.ordering, if (transform) |t| .{ .bucket = try t.key(try t.bucketIndex(n)) } else .{ .numeric = n });
                };
                try budget.charge(1 + part.len);
                try values.append(a, part);
            }
        } else if (kind.isNumeric()) {
            const row = try segment.numericRow(value_source.field(), doc);
            var previous: ?u64 = null;
            for (0..row.len()) |i| {
                try budget.charge(1);
                const n = try row.at(i);
                if (!typed_mod.validNumericEncoding(kind, n)) return error.CorruptFile;
                if (previous != null and previous.? == n) continue;
                previous = n;
                const part = try component(a, source.ordering, if (transform) |t| .{ .bucket = try t.key(try t.bucketIndex(n)) } else .{ .numeric = n });
                if (values.items.len > 0 and std.mem.eql(u8, values.items[values.items.len - 1], part)) continue;
                try values.append(a, part);
            }
        } else {
            const row = try segment.stringRow(value_source.field(), doc);
            for (0..row.len()) |i| {
                const text = try row.at(a, i);
                try budget.charge(1 + text.len);
                try values.append(a, try component(a, source.ordering, .{ .text = text }));
            }
        }
        // Projected rows, native multi-valued strings, and calendar histograms
        // across midnight DST fallback transitions can emit unsorted or repeated
        // tuple keys; normalize and deduplicate once for all sources.
        const needs_dedup = values.items.len > 1 and (value_source.isProjected() or !kind.isNumeric() or transform != null);
        if (needs_dedup) {
            try selection_mod.sort([]const u8, values.items, budget);
            var unique: usize = 0;
            for (values.items) |part| {
                if (unique > 0 and std.mem.eql(u8, values.items[unique - 1], part)) continue;
                values.items[unique] = part;
                unique += 1;
            }
            values.items.len = unique;
        }
        if (values.items.len == 0) {
            absent = true;
            if (!source.ordering.missing_bucket) return .{ .keys = &.{}, .missing = true };
            try values.append(a, try component(a, source.ordering, .missing));
        }
        combinations = std.math.mul(usize, combinations, values.items.len) catch return error.QueryTooComplex;
        if (combinations > 65536) return error.QueryTooComplex;
        lists[index] = values.items;
    }
    try budget.charge(combinations);
    const keys = try a.alloc([]const u8, combinations);
    for (keys, 0..) |*key, ordinal| {
        var offset = ordinal;
        var bytes: std.ArrayList(u8) = .empty;
        for (sources, 0..) |_, i| {
            const part = lists[i][offset % lists[i].len];
            offset /= lists[i].len;
            try budget.charge(part.len);
            try bytes.appendSlice(a, part);
        }
        key.* = try bytes.toOwnedSlice(a);
    }
    return .{ .keys = keys, .missing = absent };
}
pub fn decode(a: std.mem.Allocator, schema: *const Schema, sources: []const Source, key: []const u8) ![]Value {
    return decodeCore(a, key, SchemaDecode{ .schema = schema, .sources = sources });
}
/// Self-contained key layout, without schema or calendar-provider borrows.
pub const KeyEncoding = struct {
    kind: schema_mod.FieldType,
    desc: bool,
    missing_bucket: bool,
    missing_first: bool,
    transform: enum { terms, integer, float },
};
const SchemaDecode = struct {
    schema: *const Schema,
    sources: []const Source,
    fn len(self: @This()) usize {
        return self.sources.len;
    }
    fn source(self: @This(), i: usize) Source {
        return self.sources[i];
    }
    fn kind(self: @This(), i: usize) !schema_mod.FieldType {
        const s = self.sources[i];
        return (try values_source_mod.field(self.schema, s.field, s.json, s.spatial)).type;
    }
};
const EncodedDecode = struct {
    encodings: []const KeyEncoding,
    fn len(self: @This()) usize {
        return self.encodings.len;
    }
    fn source(self: @This(), i: usize) Source {
        const e = self.encodings[i];
        return .{ .field = 0, .desc = e.desc, .missing_bucket = e.missing_bucket, .missing_first = e.missing_first, .transform = switch (e.transform) {
            .terms => .terms,
            .integer => .{ .histogram = .{ .integer = .{ .width = 1 } } },
            .float => .{ .histogram = .{ .float = .{ .width = 1 } } },
        } };
    }
    fn kind(self: @This(), i: usize) !schema_mod.FieldType {
        return self.encodings[i].kind;
    }
};
pub fn decodeEncoded(a: std.mem.Allocator, encodings: []const KeyEncoding, key: []const u8) ![]Value {
    return decodeCore(a, key, EncodedDecode{ .encodings = encodings });
}
fn decodeCore(a: std.mem.Allocator, key: []const u8, context: anytype) ![]Value {
    const out = try a.alloc(Value, context.len());
    var position: usize = 0;
    for (out, 0..) |*value, i| {
        const source = context.source(i);
        if (position == key.len) return error.InvalidCursor;
        const marker = key[position];
        position += 1;
        if (marker != 1) {
            if (!source.missing_bucket or marker != (if (source.missing_first) @as(u8, 0) else 2)) return error.InvalidCursor;
            value.* = .missing;
            continue;
        }
        const kind = try context.kind(i);
        if (source.transform == .histogram) {
            const is_float = source.transform.histogram == .float;
            const size: usize = if (is_float) 8 else 16;
            if (key.len - position < size) return error.InvalidCursor;
            var bytes: [16]u8 = undefined;
            for (bytes[0..size], key[position..][0..size]) |*dst, byte| dst.* = if (source.desc) ~byte else byte;
            position += size;
            value.* = .{ .bucket = if (is_float) blk: {
                const n = std.mem.readInt(u64, bytes[0..8], .big);
                if (!float_mod.valid(n, false)) return error.InvalidCursor;
                break :blk .{ .float = float_mod.decode(n) };
            } else .{ .integer = @bitCast(std.mem.readInt(u128, &bytes, .big) ^ (@as(u128, 1) << 127)) } };
            continue;
        }
        if (kind.isNumeric()) {
            if (key.len - position < 8) return error.InvalidCursor;
            var bytes: [8]u8 = undefined;
            for (&bytes, key[position..][0..8]) |*dst, byte| dst.* = if (source.desc) ~byte else byte;
            position += 8;
            const n = std.mem.readInt(u64, &bytes, .big);
            if (!typed_mod.validNumericEncoding(kind, n)) return error.InvalidCursor;
            value.* = .{ .numeric = n };
        } else {
            var bytes: std.ArrayList(u8) = .empty;
            while (true) {
                if (position == key.len) return error.InvalidCursor;
                const byte = if (source.desc) ~key[position] else key[position];
                position += 1;
                if (byte == 0) {
                    if (position == key.len) return error.InvalidCursor;
                    const next = if (source.desc) ~key[position] else key[position];
                    position += 1;
                    if (next == 0) break;
                    if (next != 255) return error.InvalidCursor;
                }
                try bytes.append(a, byte);
            }
            if (!std.unicode.utf8ValidateSlice(bytes.items)) return error.InvalidCursor;
            value.* = .{ .text = try bytes.toOwnedSlice(a) };
        }
    }
    if (position != key.len) return error.InvalidCursor;
    return out;
}

test "composite transformed numeric calendar sources deduplicate tuples paginate and reduce" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var definition = Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "date", .type = .date });
    _ = try definition.addField(.{ .name = "n", .type = .i64, .multi_valued = true });
    var writer = try zs.IndexWriter.create(a, io, path, &definition);
    defer writer.deinit();
    for (0..2) |_| {
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "2024-01-02T10:00:00Z" }, .{ .field_id = 1, .value = "-2" }, .{ .field_id = 1, .value = "-1" }, .{ .field_id = 1, .value = "6" } } });
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "2024-01-03T10:00:00Z" }, .{ .field_id = 1, .value = "2" } } });
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "2024-02-03T10:00:00Z" }, .{ .field_id = 1, .value = "-1" } } });
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 1, .value = "0" }} });
        try writer.flushSegment();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    var sources = [_]Source{
        .{ .field = 0, .missing_bucket = true, .missing_first = false, .transform = .{ .histogram = .{ .calendar = .{ .unit = .month } } } },
        .{ .field = 1, .transform = .{ .histogram = .{ .integer = .{ .width = 5, .offset = 1 } } } },
    };
    const all = zs.search.Query{ .root = .match_all };
    var request = zs.aggregation_tree.Request{ .name = "page", .kind = .{ .composite = .{ .sources = &sources, .size = 20 } }, .children = &.{.{ .name = "stats", .field = 1, .kind = .{ .stats = .{} } }} };
    var full = try reader.aggregateTree(a, all, &.{request}, .{});
    defer full.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const expected_dates: []const ?i128 = &.{ try zs.datetime.parse("2024-01-01T00:00:00Z"), try zs.datetime.parse("2024-01-01T00:00:00Z"), try zs.datetime.parse("2024-01-01T00:00:00Z"), try zs.datetime.parse("2024-02-01T00:00:00Z"), null };
    try std.testing.expectEqual(@as(usize, 5), full.aggregations[0].buckets.len);
    for (full.aggregations[0].buckets, expected_dates, [_]i128{ -4, 1, 6, -4, -4 }) |bucket, day, number| {
        const values = try decode(scratch.allocator(), &definition, &sources, bucket.key.tuple);
        if (day) |d| try std.testing.expectEqual(d, values[0].bucket.integer) else try std.testing.expect(values[0] == .missing);
        try std.testing.expectEqual(number, values[1].bucket.integer);
        try std.testing.expectEqual(@as(u64, 2), bucket.doc_count);
        try std.testing.expectEqual(@as(u64, 2), bucket.value_count);
    }
    for ([_]zs.aggregation_tree.Options{ .{ .segment_partials = true }, .{ .parallel_workers = 2 }, .{ .streaming_composite = true } }) |options| {
        var result = try reader.aggregateTree(a, all, &.{request}, options);
        defer result.deinit();
        try std.testing.expectEqualDeep(full.aggregations[0].buckets, result.aggregations[0].buckets);
    }
    request.kind.composite.size = 2;
    var first = try reader.aggregateTree(a, all, &.{request}, .{ .streaming_composite = true });
    defer first.deinit();
    request.kind.composite.after = first.aggregations[0].next;
    var second = try reader.aggregateTree(a, all, &.{request}, .{ .streaming_composite = true });
    defer second.deinit();
    try std.testing.expectEqualDeep(full.aggregations[0].buckets[2..4], second.aggregations[0].buckets);
    sources[1].transform.histogram.integer.width = 6;
    try std.testing.expectError(error.StaleCursor, reader.aggregateTree(a, all, &.{request}, .{}));
    request.kind.composite.after = null;
    sources[1].transform.histogram.integer.width = 0;
    try std.testing.expectError(error.InvalidQuery, reader.aggregateTree(a, all, &.{request}, .{}));
    sources[0].transform = .{ .histogram = .{ .integer = .{ .width = 10 } } };
    sources[1].transform = .{ .histogram = .{ .calendar = .{ .unit = .day } } };
    try std.testing.expectError(error.InvalidQuery, reader.aggregateTree(a, all, &.{request}, .{}));
}

test "transformed tuple keys preserve wide integer float descending and timezone identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var definition = Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "n", .type = .u64 });
    _ = try definition.addField(.{ .name = "f", .type = .f32 });
    _ = try definition.addField(.{ .name = "d", .type = .date });
    const integer = Source{ .field = 0, .transform = .{ .histogram = .{ .integer = .{ .width = 10, .offset = -1 } } } };
    const wide = try component(a, Ordering.from(integer), .{ .bucket = .{ .integer = 18446744073709551619 } });
    try std.testing.expectEqual(@as(i128, 18446744073709551619), (try decode(a, &definition, &.{integer}, wide))[0].bucket.integer);
    const float = Source{ .field = 1, .desc = true, .transform = .{ .histogram = .{ .float = .{ .width = 0.5, .offset = 0.25 } } } };
    const low = try component(a, Ordering.from(float), .{ .bucket = .{ .float = -0.75 } });
    const high = try component(a, Ordering.from(float), .{ .bucket = .{ .float = 1.25 } });
    try std.testing.expect(std.mem.lessThan(u8, high, low));
    try std.testing.expectEqual(@as(f64, -0.75), (try decode(a, &definition, &.{float}, low))[0].bucket.float);
    try std.testing.expectError(error.InvalidCursor, decode(a, &definition, &.{integer}, wide[0..8]));
    var zone = try timezone_mod.Zone.load(a, std.testing.io, "testdata/fixtures/timezone", "America/New_York");
    defer zone.deinit();
    var zone_copy = zone;
    const calendar = Source{ .field = 2, .transform = .{ .histogram = .{ .calendar = .{ .unit = .day, .zone = &zone } } } };
    var copy = calendar;
    copy.transform.histogram.calendar.zone = &zone_copy;
    try std.testing.expectEqual(sourcesHash(&.{calendar}), sourcesHash(&.{copy}));
    zone_copy.sha256[0] ^= 1;
    try std.testing.expect(!std.mem.eql(u8, &sourcesHash(&.{calendar}), &sourcesHash(&.{copy})));
    const bucketing = try histogram_mod.Bucketing.prepare(a, .date, calendar.transform.histogram);
    const spring = @as(u64, @bitCast(try datetime_mod.parse("2024-03-10T12:00:00Z"))) ^ (@as(u64, 1) << 63);
    const next_day = @as(u64, @bitCast(try datetime_mod.parse("2024-03-11T12:00:00Z"))) ^ (@as(u64, 1) << 63);
    const day_one = try bucketing.key(try bucketing.bucketIndex(spring));
    const day_two = try bucketing.key(try bucketing.bucketIndex(next_day));
    try std.testing.expectEqual(@as(i128, 23 * 3600 * 1000000), day_two.integer - day_one.integer);
}

test "prepared tuple sources own paths ordering and transforms across document scratch" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "meta", .type = .json });
    _ = try schema.addField(.{ .name = "number", .type = .i64, .multi_valued = true });
    var writer = try zs.IndexWriter.create(a, io, index_fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "{\"n\":[5,1,5]}" },
        .{ .field_id = 1, .value = "2" },
        .{ .field_id = 1, .value = "3" },
        .{ .field_id = 1, .value = "3" },
        .{ .field_id = 1, .value = "6" },
    } });
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "{}" },
        .{ .field_id = 1, .value = "9" },
    } });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, index_fixture.path());
    defer reader.deinit();
    const Budget = struct {
        work: usize = 0,
        limit: usize = std.math.maxInt(usize),
        pub fn charge(self: *@This(), count: usize) !void {
            if (count > self.limit -| self.work) return error.QueryTooComplex;
            self.work += count;
        }
    };
    const original = [_]Source{
        .{ .field = 0, .json = .{ .path = &.{"n"}, .type = .u64 }, .desc = true, .missing_bucket = true, .missing_first = false, .transform = .{ .histogram = .{ .integer = .{ .width = 2 } } } },
        .{ .field = 1, .transform = .{ .histogram = .{ .integer = .{ .width = 5, .offset = 1 } } } },
    };
    var path_bytes = [_]u8{'n'};
    var path_parts = [_][]const u8{&path_bytes};
    var sources = original;
    sources[0].json.?.path = &path_parts;
    var request_arena = std.heap.ArenaAllocator.init(a);
    defer request_arena.deinit();
    var preparation: Budget = .{};
    const prepared = try prepare(request_arena.allocator(), &reader.schema, &sources, &preparation);
    try std.testing.expectEqual(@as(usize, 2), preparation.work);

    // Mutating every caller-owned descriptor must not change the prepared plan.
    path_bytes[0] = 'x';
    path_parts[0] = "ignored";
    sources[0].json.?.type = .string;
    sources[0].desc = false;
    sources[0].missing_bucket = false;
    sources[0].missing_first = true;
    sources[1].transform.histogram.integer.width = 0;
    for ([_]u32{ 0, 1, 0 }) |doc| {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var prepared_budget: Budget = .{};
        const rows = try prepared.document(scratch.allocator(), &reader.segments[0], doc, &prepared_budget);
        if (doc == 0) {
            try std.testing.expectEqual(@as(usize, 4), rows.keys.len);
            try std.testing.expect(!rows.missing);
            for (rows.keys, [_]i128{ 4, 0, 4, 0 }, [_]i128{ 1, 1, 6, 6 }) |key, projected, native| {
                const tuple = try decode(scratch.allocator(), &reader.schema, &original, key);
                try std.testing.expectEqual(projected, tuple[0].bucket.integer);
                try std.testing.expectEqual(native, tuple[1].bucket.integer);
            }
        } else {
            try std.testing.expectEqual(@as(usize, 1), rows.keys.len);
            try std.testing.expect(rows.missing);
            try std.testing.expectEqual(@as(u8, 2), rows.keys[0][0]);
            const tuple = try decode(scratch.allocator(), &reader.schema, &original, rows.keys[0]);
            try std.testing.expect(tuple[0] == .missing);
            try std.testing.expectEqual(@as(i128, 6), tuple[1].bucket.integer);
        }
        var exhausted: Budget = .{ .limit = 0 };
        try std.testing.expectError(error.QueryTooComplex, prepared.document(scratch.allocator(), &reader.segments[0], doc, &exhausted));
    }
    var validation: Budget = .{};
    const too_many: [17]Source = @splat(original[0]);
    try std.testing.expectError(error.InvalidQuery, prepare(request_arena.allocator(), &reader.schema, &.{}, &validation));
    try std.testing.expectError(error.InvalidQuery, prepare(request_arena.allocator(), &reader.schema, &too_many, &validation));
    try std.testing.expectError(error.UnknownField, prepare(request_arena.allocator(), &reader.schema, &.{.{ .field = 99 }}, &validation));
    try std.testing.expectError(error.InvalidQuery, prepare(request_arena.allocator(), &reader.schema, &.{sources[1]}, &validation));
}

test "tuple aggregation recursive reducer pagination exact values and snapshot" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "tag", .type = .string, .fast = true, .multi_valued = true });
    _ = try schema.addField(.{ .name = "n", .type = .u64, .multi_valued = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "a" }, .{ .field_id = 0, .value = "b" }, .{ .field_id = 1, .value = "1" }, .{ .field_id = 1, .value = "1" }, .{ .field_id = 1, .value = "2" } } });
    try writer.flushSegment();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "a" }, .{ .field_id = 1, .value = "1" } } });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 1, .value = "18446744073709551615" }} });
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "" }, .{ .field_id = 1, .value = "0" } } });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    const sources = [_]Source{ .{ .field = 0, .missing_bucket = true }, .{ .field = 1 } };
    const children = [_]zs.aggregation_tree.Request{.{ .name = "sum", .field = 1, .kind = .{ .stats = .{} } }};
    var request = [_]zs.aggregation_tree.Request{.{ .name = "pairs", .kind = .{ .composite = .{ .sources = &sources, .size = 20 } }, .children = &children }};
    const all = zs.search.Query{ .root = .match_all };
    var result = try reader.aggregateTree(a, all, &request, .{});
    defer result.deinit();
    var reduced = try reader.aggregateTree(a, all, &request, .{ .segment_partials = true });
    defer reduced.deinit();
    var parallel = try reader.aggregateTree(a, all, &request, .{ .parallel_workers = 2 });
    defer parallel.deinit();
    try std.testing.expectEqualDeep(result.aggregations, reduced.aggregations);
    try std.testing.expectEqualDeep(result.aggregations, parallel.aggregations);
    const buckets = result.aggregations[0].buckets;
    try std.testing.expectEqual(@as(usize, 6), buckets.len);
    try std.testing.expectEqual(@as(u64, 1), result.aggregations[0].missing_docs);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    for (buckets, [_]?[]const u8{ null, "", "a", "a", "b", "b" }, [_]u64{ std.math.maxInt(u64), 0, 1, 2, 1, 2 }, [_]u64{ 1, 1, 2, 1, 1, 1 }) |bucket, tag, number, docs| {
        const values = try decode(scratch.allocator(), &schema, &sources, bucket.key.tuple);
        if (tag) |text| try std.testing.expectEqualStrings(text, values[0].text) else try std.testing.expect(values[0] == .missing);
        try std.testing.expectEqual(number, values[1].numeric);
        try std.testing.expectEqual(docs, bucket.doc_count);
        try std.testing.expectEqual(docs, bucket.value_count);
    }
    try std.testing.expectEqual(@as(u128, 5), buckets[2].children[0].stats.?.sum.unsigned);
    request[0].kind.composite.size = 2;
    var first = try reader.aggregateTree(a, all, &request, .{});
    defer first.deinit();
    request[0].kind.composite.after = first.aggregations[0].next;
    var second = try reader.aggregateTree(a, all, &request, .{ .segment_partials = true });
    defer second.deinit();
    try std.testing.expectEqualDeep(buckets[2..4], second.aggregations[0].buckets);
    request[0].kind.composite.after = second.aggregations[0].next;
    var last = try reader.aggregateTree(a, all, &request, .{});
    defer last.deinit();
    try std.testing.expectEqualDeep(buckets[4..6], last.aggregations[0].buckets);
    try std.testing.expect(last.aggregations[0].next == null);
    try std.testing.expectError(error.StaleCursor, reader.aggregateTree(a, .{ .root = .match_none }, &request, .{}));
    request[0].kind = .{ .multi_terms = .{ .sources = &sources, .size = 1, .order = .count_desc } };
    var top = try reader.aggregateTree(a, all, &request, .{ .parallel_workers = 2 });
    defer top.deinit();
    try std.testing.expectEqualDeep(buckets[2], top.aggregations[0].buckets[0]);
    try std.testing.expectEqual(@as(u64, 5), top.aggregations[0].other_docs);
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, all, &request, .{ .max_buckets = 1 }));
    try std.testing.expectError(error.QueryTooComplex, reader.aggregateTree(a, all, &request, .{ .max_bytes = 1 }));
    var nested_child = [_]zs.aggregation_tree.Request{.{ .name = "numbers", .kind = .{ .composite = .{ .sources = &.{.{ .field = 1 }}, .size = 1 } } }};
    var nested = [_]zs.aggregation_tree.Request{.{ .name = "parents", .kind = .{ .filters = &.{ .{ .name = "all", .query = all }, .{ .name = "a", .query = .{ .root = .{ .term = .{ .field = 0, .term = "a" } } } } } }, .children = &nested_child }};
    var page_one = try reader.aggregateTree(a, all, &nested, .{});
    defer page_one.deinit();
    const parents = page_one.aggregations[0].buckets;
    var cursors = [_]Cursor{ parents[0].children[0].next.?, parents[1].children[0].next.? };
    try std.testing.expect(!std.mem.eql(u8, &cursors[0].parent.?, &cursors[1].parent.?));
    nested_child[0].kind.composite.after_by_parent = &cursors;
    for ([_]zs.aggregation_tree.Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |options| {
        var page_two = try reader.aggregateTree(a, all, &nested, options);
        defer page_two.deinit();
        const next_parents = page_two.aggregations[0].buckets;
        for (next_parents, [_]u64{ 1, 2 }) |parent, expected| {
            const value = try decode(scratch.allocator(), &schema, &.{.{ .field = 1 }}, parent.children[0].buckets[0].key.tuple);
            try std.testing.expectEqual(expected, value[0].numeric);
        }
    }
    const original = cursors[0];
    cursors[0].parent = cursors[1].parent;
    try std.testing.expectError(error.StaleCursor, reader.aggregateTree(a, all, &nested, .{}));
    cursors[0] = original;
    nested[0].name = "renamed";
    try std.testing.expectError(error.StaleCursor, reader.aggregateTree(a, all, &nested, .{}));
    nested[0].name = "parents";
    _ = try writer.deleteExactTerm("tag", "a");
    try writer.optimize();
    try writer.commit();
    var current = try zs.IndexReader.open(a, io, path);
    defer current.deinit();
    request[0].kind = .{ .composite = .{ .sources = &sources, .after = first.aggregations[0].next } };
    try std.testing.expectError(error.StaleCursor, current.aggregateTree(a, all, &request, .{}));
    request[0].kind.composite.after = null;
    var remaining = try current.aggregateTree(a, all, &request, .{});
    defer remaining.deinit();
    try std.testing.expectEqual(@as(usize, 2), remaining.aggregations[0].buckets.len);
    try std.testing.expectEqual(@as(usize, 6), result.aggregations[0].buckets.len);
}

test "tuple aggregation typed ordering escaped zero and descending decode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "s", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "n", .type = .i64 });
    _ = try schema.addField(.{ .name = "f", .type = .f64 });
    for ([_][]const u8{ "", "a", "a\x00", "a\x00b", "한" }) |text| {
        const spec = Source{ .field = 0, .desc = true };
        const key = try component(a, Ordering.from(spec), .{ .text = text });
        const values = try decode(a, &schema, &.{spec}, key);
        try std.testing.expectEqualStrings(text, values[0].text);
    }
    for ([_]u16{ 1, 2 }) |fid| {
        const kind = schema.field(fid).type;
        const spec = Source{ .field = fid, .desc = true };
        var previous: ?[]const u8 = null;
        for ([_][]const u8{ "-7", "0", "3" }) |text| {
            const n = try ranges_mod.parseBoundary(kind, text);
            const key = try component(a, Ordering.from(spec), .{ .numeric = n });
            if (previous) |prior| try std.testing.expect(std.mem.lessThan(u8, key, prior));
            previous = key;
            const values = try decode(a, &schema, &.{spec}, key);
            try std.testing.expectEqual(n, values[0].numeric);
        }
    }
}
