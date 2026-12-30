//! Bounded top documents per bucket, using the ordinary search sort comparator.
const allocation_test_mod = @import("../testing/allocations.zig");
const model = @import("model.zig");
const index_mod = @import("../testing/index.zig");
const search = @import("../query/model.zig");
const reader_mod = @import("../index/read/reader.zig");
const segment_reader_mod = @import("../index/read/segment_reader.zig");
const field_order = @import("../query/collect/field_order.zig");
const schema_mod = @import("../model/schema.zig");
const source_mod = @import("../json/source.zig");
const spatial_source_mod = @import("../spatial/source.zig");
const multiterm_mod = @import("../query/multiterm.zig");
const source_plan = @import("../values/source_plan.zig");
const typed_mod = @import("../values/typed.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const Reader = reader_mod.IndexReader;
const Segment = segment_reader_mod.SegmentReader;

const Schema = schema_mod.Schema;
pub const Projection = model.TopHits.Projection;
/// Expand exact names first, otherwise bounded case-sensitive Unicode globs.
/// Output borrows the binding; its storage belongs to the caller request arena.
pub fn expandFields(a: std.mem.Allocator, schema: *const Schema, output: *std.ArrayList(Projection), name: []const u8, binding: ?source_mod.Binding, stored: bool) !void {
    return expandSources(a, schema, output, name, binding, null, stored);
}
pub fn expandSources(a: std.mem.Allocator, schema: *const Schema, output: *std.ArrayList(Projection), name: []const u8, binding: ?source_mod.Binding, spatial: ?spatial_source_mod.Binding, stored: bool) !void {
    if (name.len > 16384) return error.QueryTooComplex;
    const before = output.items.len;
    if (schema.fieldByName(name)) |fid| {
        try output.append(a, .{ .field = fid, .json = binding, .spatial = spatial, .stored = stored });
    } else {
        var matcher = try multiterm_mod.Matcher.init(a, .{ .field = 0, .kind = .wildcard, .text = name, .max_work = 1_000_000 });
        defer matcher.deinit();
        for (schema.fields.items, 0..) |f, fid| {
            matcher.resetPath();
            var live = true;
            for (f.name) |byte| if (!try matcher.push(byte)) {
                live = false;
                break;
            };
            if (live and matcher.accept()) {
                if (output.items.len == 64) return error.InvalidQuery;
                try output.append(a, .{ .field = @intCast(fid), .json = binding, .spatial = spatial, .stored = stored });
            }
        }
    }
    if (output.items.len == before) return error.UnknownField;
    if (output.items.len > 64) return error.InvalidQuery;
}
pub const Options = model.TopHits.Options;
pub const Value = model.TopHits.Value;
pub const Field = model.TopHits.Field;
pub const Hit = model.TopHits.Hit;
const SavedScope = struct {
    field: u16,
    row_index: u32,
    start: u32,
    end: u32,
};
fn hasActiveJsonScope(comptime B: type) bool {
    return @typeInfo(B) == .pointer and @hasField(@typeInfo(B).pointer.child, "active_json_scope");
}
// Every retained slot owns a reusable key buffer. Arena allocation can retain
// old growth buffers, so grow geometrically rather than copying on every hit.
const Entry = struct {
    sorted: field_order.Entry,
    text: []u8,
    json_scope: ?SavedScope = null,
    fn compare(context: field_order.Context, left: Entry, right: Entry) std.math.Order {
        const base = field_order.Context.compare(context, left.sorted, right.sorted);
        if (base != .eq) return base;
        if (left.json_scope) |l| if (right.json_scope) |r| {
            const row_ord = std.math.order(r.row_index, l.row_index);
            if (row_ord != .eq) return row_ord;
            const start_ord = std.math.order(r.start, l.start);
            if (start_ord != .eq) return start_ord;
            return std.math.order(r.end, l.end);
        };
        return .eq;
    }
};
const Heap = std.PriorityQueue(Entry, field_order.Context, Entry.compare);
const PreparedData = struct {
    options: Options,
    sorts: []const ?*const source_plan.Prepared,
    projections: []const ?*const source_plan.Prepared,
};
/// A checked, request-owned source plan. Mutable collectors borrow it; no bucket
/// owns another path copy. Raw options cannot masquerade as a prepared plan.
pub const Prepared = opaque {
    fn data(self: *const Prepared) *const PreparedData {
        return @ptrCast(@alignCast(self));
    }
};
/// a is the request arena, reclaimed as a whole on success or any partial
/// preparation failure, after every collector borrowing the plan has finished.
pub fn prepare(a: std.mem.Allocator, schema: *const Schema, options: Options, budget: anytype) !*const Prepared {
    try options.validate(schema);
    var owned = options;
    const sorts = try a.alloc(search.SortSpec, options.sorts.len);
    for (sorts, options.sorts) |*dst, src| dst.* = try src.clone(a);
    owned.sorts = sorts;
    owned.fields = try a.dupe(u16, options.fields);
    const projections = try a.dupe(Projection, options.projections);
    for (projections) |*p| if (p.json) |binding| {
        const path = try a.alloc([]const u8, binding.path.len);
        for (path, binding.path) |*dst, part| dst.* = try a.dupe(u8, part);
        p.json.?.path = path;
    };
    owned.projections = projections;
    const has_projected = for (projections) |p| {
        if (p.json != null or p.spatial != null) break true;
    } else false;
    const projected: []const ?*const source_plan.Prepared = if (has_projected) blk: {
        const sources = try a.alloc(?*const source_plan.Prepared, projections.len);
        @memset(sources, null);
        for (projections, sources) |p, *value| if (p.json != null or p.spatial != null) {
            value.* = try source_plan.prepare(a, schema, p.field, p.json, p.spatial, budget);
        };
        break :blk sources;
    } else &.{};
    const result = try a.create(PreparedData);
    result.* = .{ .options = owned, .sorts = try source_plan.prepareSorts(a, schema, owned.sorts, budget), .projections = projected };
    return @ptrCast(result);
}
pub fn cloneHits(a: std.mem.Allocator, hits: []const Hit, budget: anytype) ![]const Hit {
    const copied = try a.dupe(Hit, hits);
    for (copied) |*hit| {
        try budget.charge(1 + hit.sort_values.len + hit.fields.len);
        const keys = try a.dupe(search.SortValue, hit.sort_values);
        for (keys) |*key| {
            try budget.charge(1 + key.text.len);
            key.text = try a.dupe(u8, key.text);
        }
        hit.sort_values = keys;
        const fields = try a.dupe(Field, hit.fields);
        for (fields) |*field| {
            if (field.json) |binding| {
                const path = try a.alloc([]const u8, binding.path.len);
                for (path, binding.path) |*part, text| {
                    try budget.charge(1 + text.len);
                    part.* = try a.dupe(u8, text);
                }
                field.json.?.path = path;
            }
            try budget.charge(field.values.len);
            const values = try a.dupe(Value, field.values);
            for (values) |*value| switch (value.*) {
                .text => |text| {
                    try budget.charge(1 + text.len);
                    value.* = .{ .text = try a.dupe(u8, text) };
                },
                .binary => |bytes| {
                    try budget.charge(1 + bytes.len);
                    value.* = .{ .binary = try a.dupe(u8, bytes) };
                },
                .numeric => {},
            };
            field.values = values;
        }
        hit.fields = fields;
    }
    return copied;
}

pub const Collector = struct {
    plan: *const Prepared,
    heap: Heap,
    pub fn initPrepared(plan: *const Prepared) Collector {
        return .{ .plan = plan, .heap = .initContext(.{ .sorts = plan.data().options.sorts }) };
    }
    pub fn options(self: *const Collector) Options {
        return self.plan.data().options;
    }

    /// Collection borrows only the current segment and schema; original stored
    /// documents are fetched later by finish after global reduction.
    pub fn collectSegment(self: *Collector, a: std.mem.Allocator, transient: std.mem.Allocator, schema: *const Schema, segment: *Segment, ord: usize, doc: u32, score: f32, budget: anytype) !void {
        if (self.options().size == 0) return;
        if (self.options().needsScore() and !std.math.isFinite(score)) return error.InvalidScore;
        var buffer: [64]search.SortValue = undefined;
        const values = buffer[0..self.options().sorts.len];
        var scratch_arena: ?std.heap.ArenaAllocator = null;
        defer if (scratch_arena) |*sa| sa.deinit();
        for (values, self.options().sorts, 0..) |*value, spec, index| {
            if (spec.kind == .score) {
                value.* = .{ .present = true, .encoded = search.encodeSortScore(score) };
            } else if (spec.json != null or spec.spatial != null) {
                if (scratch_arena == null) scratch_arena = std.heap.ArenaAllocator.init(transient);
                const sa = scratch_arena.?.allocator();
                value.* = try self.plan.data().sorts[index].?.sortValue(sa, segment, doc, spec, budget);
            } else if (spec.kind == .string) {
                if (scratch_arena == null) scratch_arena = std.heap.ArenaAllocator.init(transient);
                const text = try (try segment.stringRow(spec.field, doc)).select(scratch_arena.?.allocator(), spec.selector);
                value.* = .{ .present = text != null, .encoded = 0, .text = text orelse "" };
            } else {
                const encoded = try segment.numericSortValue(spec.field, doc, spec.selector);
                if (encoded) |v| if (!typed_mod.validNumericEncoding(schema.field(spec.field).type, v)) return error.CorruptFile;
                value.* = .{ .present = encoded != null, .encoded = encoded orelse 0 };
            }
        }
        const saved_scope: ?SavedScope = if (comptime hasActiveJsonScope(@TypeOf(budget)))
            (if (budget.active_json_scope) |sc| SavedScope{ .field = sc.field, .row_index = sc.row_index, .start = sc.start, .end = sc.end } else null)
        else
            null;
        try self.insert(a, .{ .hit = .{ .segment_ord = @intCast(ord), .doc_id = doc, .score = score }, .values = values }, saved_scope, budget);
    }
    fn retain(a: std.mem.Allocator, entry: field_order.Entry, json_scope: ?SavedScope, previous: ?Entry, budget: anytype) !Entry {
        var bytes: usize = 0;
        for (entry.values) |value| {
            try budget.charge(1 + value.text.len);
            bytes = std.math.add(usize, bytes, value.text.len) catch return error.QueryTooComplex;
        }
        // Private retained entries own these rows; public sort entries only
        // expose read-only keys. All fallible work precedes this owner's write.
        const values = if (previous) |old| @constCast(old.sorted.values) else try a.alloc(search.SortValue, entry.values.len);
        errdefer if (previous == null) a.free(values);
        const old_text: []u8 = if (previous) |old| old.text else &.{};
        var text = old_text;
        if (bytes > text.len) {
            var capacity = @max(@as(usize, 64), text.len);
            while (capacity < bytes) capacity = std.math.mul(usize, capacity, 2) catch bytes;
            text = try a.alloc(u8, capacity);
        }
        // All fallible work finishes before replacing the previous slot's keys.
        var offset: usize = 0;
        for (values, entry.values) |*out, value| {
            const owned = text[offset..][0..value.text.len];
            @memcpy(owned, value.text);
            out.* = value;
            out.text = owned;
            offset += value.text.len;
        }
        if (text.ptr != old_text.ptr) a.free(old_text);
        return .{ .sorted = .{ .hit = entry.hit, .values = values }, .text = text, .json_scope = json_scope };
    }
    fn insert(self: *Collector, a: std.mem.Allocator, entry: field_order.Entry, json_scope: ?SavedScope, budget: anytype) !void {
        if (self.options().size == 0) return;
        const context = field_order.Context{ .sorts = self.options().sorts };
        if (self.heap.count() < try self.options().capacity()) {
            try self.heap.push(a, try retain(a, entry, json_scope, null, budget));
        } else if (Entry.compare(context, .{ .sorted = entry, .text = &.{}, .json_scope = json_scope }, self.heap.peek().?) == .gt) {
            const replacement = try retain(a, entry, json_scope, self.heap.peek().?, budget);
            _ = self.heap.pop();
            try self.heap.push(a, replacement);
        }
    }
    pub fn merge(self: *Collector, a: std.mem.Allocator, other: *Collector, budget: anytype) !void {
        // Only same-request disjoint segment states enter the tree reducer.
        while (other.heap.pop()) |entry| try self.insert(a, entry.sorted, entry.json_scope, budget);
    }
    pub fn finish(self: *Collector, a: std.mem.Allocator, transient: std.mem.Allocator, reader: *const Reader, budget: anytype) ![]const Hit {
        return self.finishImpl(true, a, transient, reader, budget);
    }
    /// Export unpaged top `from + size` local hits so partial/distributed
    /// reducers apply global `from` slicing once after merging all shards.
    pub fn finishPartial(self: *Collector, a: std.mem.Allocator, transient: std.mem.Allocator, reader: *const Reader, budget: anytype) ![]const Hit {
        return self.finishImpl(false, a, transient, reader, budget);
    }
    fn finishImpl(self: *Collector, comptime apply_from: bool, a: std.mem.Allocator, transient: std.mem.Allocator, reader: *const Reader, budget: anytype) ![]const Hit {
        const FinishedEntry = struct {
            sorted: field_order.Entry,
            json_scope: ?SavedScope,
        };
        const entries = try transient.alloc(FinishedEntry, self.heap.count());
        defer transient.free(entries);
        var i = entries.len;
        while (self.heap.pop()) |entry| {
            i -= 1;
            entries[i] = .{ .sorted = entry.sorted, .json_scope = entry.json_scope };
        }
        const begin = if (apply_from) @min(self.options().from, entries.len) else 0;
        const output = try a.alloc(Hit, entries.len - begin);
        var scratch = std.heap.ArenaAllocator.init(transient);
        defer scratch.deinit();
        var scope_scratch = std.heap.ArenaAllocator.init(transient);
        defer scope_scratch.deinit();
        for (output, entries[begin..]) |*hit, fin_entry| {
            _ = scope_scratch.reset(.retain_capacity);
            const entry = fin_entry.sorted;
            // Re-bind the retained ZJS3 nested object scope (if any) so JSON
            // projections on `nested -> top_hits` read only the matched object!
            var saved_budget_scope: ?source_mod.Scope = null;
            var scope_bound = false;
            defer if (scope_bound) {
                if (comptime hasActiveJsonScope(@TypeOf(budget))) budget.active_json_scope = saved_budget_scope;
            };
            if (comptime hasActiveJsonScope(@TypeOf(budget))) {
                if (fin_entry.json_scope) |sc| {
                    const seg = &reader.segments[entry.hit.segment_ord];
                    const jrow = try seg.jsonRow(sc.field, entry.hit.doc_id, reader.schema.field(sc.field).json_options);
                    const ev = try jrow.events(scope_scratch.allocator(), sc.row_index);
                    saved_budget_scope = budget.active_json_scope;
                    scope_bound = true;
                    budget.active_json_scope = .{
                        .field = sc.field,
                        .row_index = sc.row_index,
                        .bytes = ev.bytesSlice(),
                        .start = sc.start,
                        .end = sc.end,
                    };
                }
            }
            // When `apply_from == true`, `tree.zig` copies outputs into the result
            // arena via `ownTopHits`; when `apply_from == false` (`finishPartial`),
            // `a` is already the result arena so clone `sort_values` directly once (`ZS-389`).
            const sort_values: []const search.SortValue = if (apply_from)
                entry.values
            else blk_sv: {
                const keys = try a.dupe(search.SortValue, entry.values);
                for (keys) |*key| {
                    try budget.charge(1 + key.text.len);
                    key.text = try a.dupe(u8, key.text);
                }
                break :blk_sv keys;
            };
            const fields = try a.alloc(Field, self.options().fields.len + self.options().projections.len);
            for (fields[0..self.options().fields.len], self.options().fields) |*field, fid| {
                try budget.charge(1);
                field.* = .{ .field = fid, .values = try project(a, reader, entry.hit, fid, budget) };
            }
            for (fields[self.options().fields.len..], self.options().projections, 0..) |*field, p, index| {
                _ = scratch.reset(.retain_capacity);
                const work = scratch.allocator();
                try budget.charge(1);
                var binding = p.json;
                if (p.json) |b| {
                    const path = try a.alloc([]const u8, b.path.len);
                    for (path, b.path) |*out, part| {
                        try budget.charge(1 + part.len);
                        out.* = try a.dupe(u8, part);
                    }
                    binding.?.path = path;
                }
                const source = if (p.json != null or p.spatial != null) self.plan.data().projections[index] else null;
                field.* = .{ .field = p.field, .json = binding, .spatial = p.spatial, .stored = p.stored, .values = try projectSelected(a, work, reader, entry.hit, p, source, budget) };
            }
            hit.* = .{ .segment_ord = entry.hit.segment_ord, .doc_id = entry.hit.doc_id, .score = if (self.options().needsScore()) entry.hit.score else null, .sort_values = sort_values, .fields = fields };
        }
        return output;
    }
};
fn projectSelected(a: std.mem.Allocator, scratch: std.mem.Allocator, reader: *const Reader, hit: search.Hit, p: Projection, source: ?*const source_plan.Prepared, budget: anytype) ![]const Value {
    var values: std.ArrayList(Value) = .empty;
    if (p.json != null or p.spatial != null) {
        var it = try source.?.iterator(scratch, &reader.segments[hit.segment_ord], hit.doc_id, budget);
        while (try it.next(budget)) |v| {
            if (v == .text) {
                try budget.charge(1 + v.text.len);
                try values.append(a, .{ .text = try a.dupe(u8, v.text) });
            } else try values.append(a, .{ .numeric = v.numeric });
        }
        return values.items;
    }
    if (!p.stored and (reader.schema.field(p.field).type == .binary or reader.schema.field(p.field).type == .json)) {
        const fields = try reader.currentFields(scratch, hit, p.field);
        const output = try a.alloc(Value, fields.len);
        for (fields, output) |field, *value| {
            const bytes = if (field.value == .json) field.value.json else field.value.binary;
            try budget.charge(1 + bytes.len);
            value.* = if (field.value == .json) .{ .text = try a.dupe(u8, bytes) } else .{ .binary = try a.dupe(u8, bytes) };
        }
        return output;
    }
    if (!p.stored) return project(a, reader, hit, p.field, budget);

    for (try reader.storedFieldsEncoded(scratch, hit)) |f| {
        try budget.charge(1 + f.value.len);
        if (f.field_id != p.field) continue;
        const copy = try a.dupe(u8, f.value);
        try values.append(a, if (reader.schema.field(p.field).type == .binary) .{ .binary = copy } else .{ .text = copy });
    }
    return values.items;
}
fn project(a: std.mem.Allocator, reader: *const Reader, hit: search.Hit, fid: u16, budget: anytype) ![]const Value {
    const segment = &reader.segments[hit.segment_ord];
    if (reader.schema.field(fid).type.isNumeric()) {
        const row = try segment.numericRow(fid, hit.doc_id);
        try budget.charge(row.len());
        const output = try a.alloc(Value, row.len());
        for (output, 0..) |*value, i| {
            const encoded = try row.at(i);
            if (!typed_mod.validNumericEncoding(reader.schema.field(fid).type, encoded)) return error.CorruptFile;
            value.* = .{ .numeric = encoded };
        }
        return output;
    }
    const ords = try segment.stringRow(fid, hit.doc_id);
    const output = try a.alloc(Value, ords.len());
    for (output, 0..) |*value, i| {
        const vlen = try ords.byteLen(i);
        try budget.charge(1 + vlen);
        const buf = try a.alloc(u8, vlen);
        _ = try ords.readInto(i, buf);
        value.* = .{ .text = buf };
    }
    return output;
}

test "top hits nested buckets compound field sort partial merge pagination and ownership" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "name", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "n", .type = .u64, .multi_valued = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    for ([_][]const u8{ "c", "a", "b" }) |name| {
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = name }, .{ .field_id = 1, .value = "1" }, .{ .field_id = 1, .value = "9" } } });
        try writer.flushSegment();
    }
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "missing" }} });
    try writer.commit();
    const sorts = [_]search.SortSpec{ .{ .field = 1, .desc = true, .selector = .max }, .{ .field = 0, .kind = .string } };
    const all: search.Query = .{ .root = .match_all };
    const children = [_]zs.aggregation_tree.Request{.{ .name = "hits", .kind = .{ .top_hits = .{ .sorts = &sorts, .fields = &.{ 0, 1 }, .from = 1, .size = 2 } } }};
    const requests = [_]zs.aggregation_tree.Request{.{ .name = "f", .kind = .{ .filters = &.{ .{ .name = "all", .query = all }, .{ .name = "empty", .query = .{ .root = .match_none } } } }, .children = &children }};
    var retained: zs.aggregation_tree.Result = undefined;
    {
        var old = try Reader.open(a, io, path);
        defer old.deinit();
        retained = try old.aggregateTree(a, all, &requests, .{});
        errdefer retained.deinit();
        var partial = try old.aggregateTree(a, all, &requests, .{ .segment_partials = true });
        defer partial.deinit();
        try std.testing.expectEqualDeep(retained.aggregations, partial.aggregations);
        var parallel = try old.aggregateTree(a, all, &requests, .{ .parallel_workers = 2 });
        defer parallel.deinit();
        try std.testing.expectEqualDeep(partial.aggregations, parallel.aggregations);
        const top = retained.aggregations[0].buckets[0].children[0];
        try std.testing.expectEqual(@as(u64, 4), top.matched_docs);
        try std.testing.expectEqualSlices(u8, &old.snapshot_hash, &top.snapshot.?);
        try std.testing.expectEqual(@as(usize, 2), top.top_hits.?.len);
        for (top.top_hits.?, [_][]const u8{ "b", "c" }) |hit, name| {
            try std.testing.expectEqualStrings(name, hit.fields[0].values[0].text);
            try std.testing.expectEqual(@as(u64, 9), hit.sort_values[0].encoded);
            try std.testing.expectEqual(@as(usize, 2), hit.fields[1].values.len);
        }
        try std.testing.expectEqual(@as(usize, 0), retained.aggregations[0].buckets[1].children[0].top_hits.?.len);
        const rank_c: search.Node = .{ .term = .{ .field = 0, .term = "c" } };
        const rank_b: search.Node = .{ .term = .{ .field = 0, .term = "b" } };
        const ranked: search.Query = .{ .root = .{ .boolean = .{ .shoulds = &.{
            .{ .boost = .{ .query = &rank_c, .factor = 3 } },
            .{ .boost = .{ .query = &rank_b, .factor = 2 } },
            .{ .term = .{ .field = 0, .term = "a" } },
        } } } };
        var expected_storage = std.heap.ArenaAllocator.init(a);
        defer expected_storage.deinit();
        const expected = try old.searchExhaustive(expected_storage.allocator(), ranked, 3);
        const score_children = [_]zs.aggregation_tree.Request{.{ .name = "scores", .kind = .{ .top_hits = .{ .from = 1, .size = 2 } } }};
        const score_requests = [_]zs.aggregation_tree.Request{.{ .name = "f", .kind = .{ .filters = &.{.{ .name = "all", .query = all }} }, .children = &score_children }};
        for ([_]zs.aggregation_tree.Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |mode| {
            var scores = try old.aggregateTree(a, ranked, &score_requests, mode);
            defer scores.deinit();
            for (scores.aggregations[0].buckets[0].children[0].top_hits.?, expected[1..]) |hit, correct| {
                try std.testing.expectEqual(correct.segment_ord, hit.segment_ord);
                try std.testing.expectEqual(correct.doc_id, hit.doc_id);
                try std.testing.expectEqual(correct.score, hit.score.?);
            }
        }
        // Constant-score leaves make boost arithmetic independent of BM25.
        // Equal score 2 must use the explicit name key rather than physical order.
        const constant_c: search.Node = .{ .constant_score = &rank_c };
        const constant_b: search.Node = .{ .constant_score = &rank_b };
        const rank_a: search.Node = .{ .term = .{ .field = 0, .term = "a" } };
        const tied: search.Query = .{ .root = .{ .boolean = .{ .shoulds = &.{
            .{ .boost = .{ .query = &constant_c, .factor = 2 } },
            .{ .boost = .{ .query = &constant_b, .factor = 2 } },
            .{ .constant_score = &rank_a },
        } } } };
        const mixed_sorts = [_]search.SortSpec{ .{ .kind = .score, .desc = true }, .{ .kind = .string, .field = 0 } };
        const mixed_children = [_]zs.aggregation_tree.Request{.{ .name = "mixed", .kind = .{ .top_hits = .{ .sorts = &mixed_sorts, .fields = &.{0}, .size = 3 } } }};
        const mixed_requests = [_]zs.aggregation_tree.Request{.{ .name = "f", .kind = .{ .filters = &.{.{ .name = "all", .query = all }} }, .children = &mixed_children }};
        for ([_]zs.aggregation_tree.Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |mode| {
            var mixed = try old.aggregateTree(a, tied, &mixed_requests, mode);
            defer mixed.deinit();
            const hits = mixed.aggregations[0].buckets[0].children[0].top_hits.?;
            try std.testing.expectEqual(@as(usize, 3), hits.len);
            for (hits, [_][]const u8{ "b", "c", "a" }, [_]f32{ 2, 2, 1 }) |hit, name, score| {
                try std.testing.expectEqual(score, hit.score.?);
                try std.testing.expectEqualStrings(name, hit.sort_values[1].text);
                try std.testing.expectEqualStrings(name, hit.fields[0].values[0].text);
            }
        }
        _ = try writer.deleteExactTerm("name", "a");
        _ = try writer.deleteExactTerm("name", "b");
        _ = try writer.deleteExactTerm("name", "c");
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "b" }, .{ .field_id = 1, .value = "4" } } });
        try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "c" }, .{ .field_id = 1, .value = "4" } } });
        try writer.optimize();
        try writer.commit();
        var current = try Reader.open(a, io, path);
        defer current.deinit();
        var updated = try current.aggregateTree(a, all, &requests, .{ .parallel_workers = 2 });
        defer updated.deinit();
        try std.testing.expectEqualStrings("c", updated.aggregations[0].buckets[0].children[0].top_hits.?[0].fields[0].values[0].text);
        try std.testing.expect(!std.mem.eql(u8, &top.snapshot.?, &updated.aggregations[0].buckets[0].children[0].snapshot.?));
        var previous = try old.aggregateTree(a, all, &requests, .{});
        defer previous.deinit();
        try std.testing.expectEqualDeep(retained.aggregations, previous.aggregations);
        try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &requests, .{ .max_bytes = 1 }));
        try std.testing.expectError(error.QueryTooComplex, old.aggregateTree(a, all, &requests, .{ .max_work = 1 }));
        try (Options{ .sorts = &.{.{ .kind = .score }} }).validate(&schema);
        try std.testing.expectError(error.QueryTooComplex, (Options{ .sorts = &sorts, .from = 10000, .size = 1 }).validate(&schema));
    }
    defer retained.deinit();
    try std.testing.expectEqualStrings("b", retained.aggregations[0].buckets[0].children[0].top_hits.?[0].fields[0].values[0].text);
}

test "top hits replacement memory stays bounded across sequential partial and parallel collection" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "rank", .type = .u64 });
    _ = try schema.addField(.{ .name = "text", .type = .string, .indexed = false, .fast = true });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const Format = struct {
        fn text(buffer: []u8, id: usize) ![]const u8 {
            @memset(buffer, 'x');
            const prefix = try std.fmt.bufPrint(buffer[0..8], "{d:0>4}:", .{id});
            // Different key widths exercise slot growth as well as reuse.
            return buffer[0 .. prefix.len + 256 + (id % 4) * 128];
        }
    };
    for (0..1024) |id| {
        var number: [16]u8 = undefined;
        var text: [1024]u8 = undefined;
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = try std.fmt.bufPrint(&number, "{d}", .{id}) },
            .{ .field_id = 1, .value = try Format.text(&text, id) },
        } });
        if (id % 256 == 255) try writer.flushSegment();
    }
    try writer.commit();
    const sorts = [_]search.SortSpec{ .{ .field = 0, .kind = .numeric, .desc = true }, .{ .field = 1, .kind = .string } };
    const requests = [_]zs.aggregation_tree.Request{.{ .name = "hits", .kind = .{ .top_hits = .{ .sorts = &sorts, .fields = &.{1}, .from = 1, .size = 2 } } }};
    var retained: ?zs.aggregation_tree.Result = null;
    defer if (retained) |*result| result.deinit();
    {
        var reader = try Reader.open(a, io, path);
        defer reader.deinit();
        for ([_]zs.aggregation_tree.Options{
            .{ .max_bytes = 96 * 1024 },
            .{ .max_bytes = 96 * 1024, .segment_partials = true },
            .{ .max_bytes = 96 * 1024, .parallel_workers = 2 },
        }) |options| {
            var result = try reader.aggregateTree(a, .{ .root = .match_all }, &requests, options);
            errdefer result.deinit();
            const hits = result.aggregations[0].top_hits.?;
            try std.testing.expectEqual(@as(usize, 2), hits.len);
            for (hits, [_]usize{ 1022, 1021 }) |hit, id| {
                var expected: [1024]u8 = undefined;
                try std.testing.expectEqual(@as(u32, 3), hit.segment_ord);
                try std.testing.expectEqual(@as(u32, @intCast(id % 256)), hit.doc_id);
                try std.testing.expectEqual(@as(u64, id), hit.sort_values[0].encoded);
                try std.testing.expectEqualStrings(try Format.text(&expected, id), hit.sort_values[1].text);
                try std.testing.expectEqualStrings(hit.sort_values[1].text, hit.fields[0].values[0].text);
            }
            if (retained) |*old| old.deinit();
            retained = result;
        }
    }
    var expected: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(try Format.text(&expected, 1022), retained.?.aggregations[0].top_hits.?[0].sort_values[1].text);
}

test "top hits growing owned keys unwind allocation failures" {
    const Run = struct {
        fn run(a: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const memory = arena.allocator();
            const sorts = [_]search.SortSpec{ .{ .kind = .numeric, .desc = true }, .{ .kind = .string } };
            const plan = try memory.create(PreparedData);
            plan.* = .{ .options = .{ .size = 2, .sorts = &sorts }, .sorts = &.{}, .projections = &.{} };
            var collector = Collector.initPrepared(@ptrCast(plan));
            const Work = struct {
                pub fn charge(_: @This(), _: usize) !void {}
            };
            var text: [4096]u8 = @splat('a');
            for ([_]usize{ 1, 64, 128, 257, 1024, 4096 }, 0..) |len, id| {
                const values = [_]search.SortValue{ .{ .present = true, .encoded = id }, .{ .present = true, .encoded = 0, .text = text[0..len] } };
                try collector.insert(memory, .{ .hit = .{ .segment_ord = 0, .doc_id = @intCast(id), .score = 1 }, .values = @constCast(&values) }, null, Work{});
            }
            @memset(&text, 'b');
            try std.testing.expectEqual(@as(usize, 2), collector.heap.count());
            for ([_]u32{ 4, 5 }, [_]usize{ 1024, 4096 }) |doc, length| {
                const entry = collector.heap.pop().?;
                try std.testing.expectEqual(doc, entry.sorted.hit.doc_id);
                try std.testing.expectEqual(length, entry.sorted.values[1].text.len);
                for (entry.sorted.values[1].text) |byte| try std.testing.expectEqual(@as(u8, 'a'), byte);
            }
        }
    };
    try allocation_test_mod.checkAllFailures(std.testing.allocator, Run.run, .{});
}

test "top hits prepared sources own raw options and share paths across bucket workers" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "meta", .type = .json });
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &schema);
    defer writer.deinit();
    for ([_][]const u8{ "{\"n\":2,\"tag\":\"b\"}", "{\"n\":1,\"tag\":\"a\"}" }) |json| {
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = json }} });
        try writer.flushSegment();
    }
    try writer.commit();
    var reader = try Reader.open(a, io, fixture.path());
    defer reader.deinit();
    const Budget = source_mod.ExecutionBudget;
    var work = std.heap.ArenaAllocator.init(a);
    defer work.deinit();
    var path = [_]u8{'n'};
    const parts = [_][]const u8{&path};
    var sorts = [_]search.SortSpec{.{ .field = 0, .json = .{ .path = &parts, .type = .u64 } }};
    var projections = [_]Projection{.{ .field = 0, .json = .{ .path = &.{"tag"}, .type = .string } }};
    const plan = try prepare(work.allocator(), &reader.schema, .{ .sorts = &sorts, .projections = &projections, .size = 2 }, Budget{});
    path[0] = 'x';
    sorts[0].desc = true;
    projections[0].json.?.path = &.{"missing"};
    var collector = Collector.initPrepared(plan);
    for (reader.segments, 0..) |*segment, ord| try collector.collectSegment(work.allocator(), a, &reader.schema, segment, ord, 0, 0, Budget{});
    const hits = try collector.finish(work.allocator(), a, &reader, Budget{});
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    try std.testing.expectEqual(@as(u32, 1), hits[0].segment_ord);
    try std.testing.expectEqual(@as(u64, 1), hits[0].sort_values[0].encoded);
    try std.testing.expectEqualStrings("a", hits[0].fields[0].values[0].text);
    try std.testing.expectEqualStrings("tag", hits[0].fields[0].json.?.path[0]);

    const raw_sorts = [_]search.SortSpec{.{ .field = 0, .json = .{ .path = &.{"n"}, .type = .u64 } }};
    const raw_projections = [_]Projection{.{ .field = 0, .json = .{ .path = &.{"tag"}, .type = .string } }};
    const children = [_]zs.aggregation_tree.Request{.{ .name = "hits", .kind = .{ .top_hits = .{ .sorts = &raw_sorts, .projections = &raw_projections, .size = 2 } } }};
    const requests = [_]zs.aggregation_tree.Request{.{ .name = "bucket", .field = 0, .json = .{ .path = &.{"tag"}, .type = .string }, .kind = .{ .terms = .{ .order = .key_asc } }, .children = &children }};
    for ([_]zs.aggregation_tree.Options{ .{}, .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |options| {
        var result = try reader.aggregateTree(a, .{ .root = .match_all }, &requests, options);
        defer result.deinit();
        const buckets = result.aggregations[0].buckets;
        try std.testing.expectEqual(@as(usize, 2), buckets.len);
        for (buckets, [_][]const u8{ "a", "b" }, [_]u64{ 1, 2 }) |bucket, text, number| {
            const hit = bucket.children[0].top_hits.?[0];
            try std.testing.expectEqualStrings(text, hit.fields[0].values[0].text);
            try std.testing.expectEqual(number, hit.sort_values[0].encoded);
        }
    }
    const Failures = struct {
        fn run(allocator: std.mem.Allocator, r: *const Reader, req: []const zs.aggregation_tree.Request) !void {
            var result = try r.aggregateTree(allocator, .{ .root = .match_all }, req, .{});
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failures.run, .{ &reader, &requests });
}

test "nested top hits preserves matched ZJS3 object scope during finish projection" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    var definition = Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "doc", .type = .json });
    _ = try definition.addField(.{ .name = "k", .type = .string, .indexed = false, .fast = true });
    var writer = try zs.IndexWriter.create(a, io, index_fixture.path(), &definition);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "{\"items\":[{\"sku\":\"cheap\",\"price\":10},{\"sku\":\"luxury\",\"price\":500}]}" },
        .{ .field_id = 1, .value = "d0" },
    } });
    try writer.commit();
    var reader = try Reader.open(a, io, index_fixture.path());
    defer reader.deinit();

    const nested_filter = zs.json_nested.Filter{ .path = .{
        .path = &.{"price"},
        .predicate = .{ .range = .{ .min = .{ .i64 = 100 } } },
    } };
    const projs = [_]Projection{
        .{ .field = 0, .json = .{ .path = &.{ "items", "sku" }, .type = .string } },
        .{ .field = 0, .json = .{ .path = &.{ "items", "price" }, .type = .u64 } },
    };
    const sorts = [_]search.SortSpec{.{ .field = 0, .json = .{ .path = &.{ "items", "price" }, .type = .u64 }, .desc = true }};
    const children = [_]zs.aggregation_tree.Request{.{
        .name = "best_item",
        .kind = .{ .top_hits = .{ .sorts = &sorts, .projections = &projs, .size = 2 } },
    }};
    const reqs = [_]zs.aggregation_tree.Request{.{
        .name = "expensive_items",
        .field = 0,
        .kind = .{ .nested = .{ .path = &.{"items"}, .filter = nested_filter } },
        .children = &children,
    }};

    // 1. Standalone Core `aggregateTree`
    var result = try reader.aggregateTree(a, .{ .root = .match_all }, &reqs, .{});
    defer result.deinit();
    const hits = result.aggregations[0].buckets[0].children[0].top_hits.?;
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    // Must project ONLY the matched nested object ("luxury", 500), never the sibling ("cheap", 10)!
    try std.testing.expectEqual(@as(usize, 1), hits[0].fields[0].values.len);
    try std.testing.expectEqualStrings("luxury", hits[0].fields[0].values[0].text);
    try std.testing.expectEqual(@as(usize, 1), hits[0].fields[1].values.len);
    try std.testing.expectEqual(@as(u64, 500), hits[0].fields[1].values[0].numeric);

    // 2. Single-pass `Frame.collect(.doc_visitor)` + `PartialSession` parity!
    const tie = try zs.typed_query.PreparedTieOrder.prepareNativeKeys(a, &reader, 1, "test");
    defer tie.release();
    var pq = try reader.prepare(a, .{ .root = .match_all });
    defer pq.deinit();
    const frame = try zs.typed_query.ExecutionFrame.prepare(a, &reader, .{
        .source = .{ .query = &pq },
        .score_context = @splat(1),
        .tie = tie,
    });
    defer frame.release();
    var session = try zs.aggregation_tree.PartialSession.init(&reader, a, &reqs, @splat(2), .{});
    defer session.deinit();
    var scope = @import("../runtime/execution.zig").Scope{ .cancelled = null, .max_work = 1_000_000 };
    var collected = try zs.typed_query.collect(&reader, frame, .{ .limit = 1, .exact_count = true, .doc_visitor = session.docVisitor() }, null, a, a, &scope);
    defer collected.deinit();
    var pres = try session.finishPartial();
    defer pres.deinit();
    const phits = pres.nodes[0].payload.buckets[0].children[0].payload.top_hits;
    try std.testing.expectEqual(@as(usize, 1), phits.len);
    try std.testing.expectEqual(@as(usize, 1), phits[0].fields[0].values.len);
    try std.testing.expectEqualStrings("luxury", phits[0].fields[0].values[0].text);
    try std.testing.expectEqual(@as(u64, 500), phits[0].fields[1].values[0].numeric);
}

test "ZS-363 nested top_hits tie-breaks sibling objects deterministically across from/size pages" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    var definition = Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "doc", .type = .json });
    var writer = try zs.IndexWriter.create(a, io, index_fixture.path(), &definition);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "{\"items\":[{\"sku\":\"a\",\"price\":10},{\"sku\":\"b\",\"price\":10},{\"sku\":\"c\",\"price\":10}]}" },
    } });
    try writer.commit();
    var reader = try Reader.open(a, io, index_fixture.path());
    defer reader.deinit();

    const projs = [_]Projection{.{ .field = 0, .json = .{ .path = &.{ "items", "sku" }, .type = .string } }};
    const sorts = [_]search.SortSpec{.{ .field = 0, .json = .{ .path = &.{ "items", "price" }, .type = .u64 }, .desc = true }};
    const expected = [_][]const u8{ "a", "b", "c" };
    for (expected, 0..) |want, page| {
        const children = [_]zs.aggregation_tree.Request{.{
            .name = "item_page",
            .kind = .{ .top_hits = .{ .sorts = &sorts, .projections = &projs, .from = page, .size = 1 } },
        }};
        const reqs = [_]zs.aggregation_tree.Request{.{
            .name = "items",
            .field = 0,
            .kind = .{ .nested = .{ .path = &.{"items"} } },
            .children = &children,
        }};
        var res = try reader.aggregateTree(a, .{ .root = .match_all }, &reqs, .{});
        defer res.deinit();
        const hits = res.aggregations[0].buckets[0].children[0].top_hits.?;
        try std.testing.expectEqual(@as(usize, 1), hits.len);
        try std.testing.expectEqualStrings(want, hits[0].fields[0].values[0].text);
    }
}
