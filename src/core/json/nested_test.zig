//! Independent source-tree oracle plus actual Writer/Reader lifecycle contracts.
const allocation_test_mod = @import("../testing/allocations.zig");
const std = @import("std");
const zs = @import("../root.zig");
const fixture_mod = @import("../testing/index.zig");
const codec = @import("codec.zig");
const budget_mod = @import("../query/prepare/budget.zig");
const execution = @import("../runtime/execution.zig");
const A = std.mem.Allocator;
const Filter = zs.json_nested.Filter;
const a = std.testing.allocator;
const io = std.testing.io;

// This oracle only navigates std.json's original object/array tree. It does not
// consume encoded paths/events, use the execution state machine or call matches.
fn compare(value: std.json.Value, want: zs.json_fields.Value) ?std.math.Order {
    if (value == .string and want == .string) return std.mem.order(u8, value.string, want.string);
    if (value == .bool and want == .boolean) return std.math.order(@intFromBool(value.bool), @intFromBool(want.boolean));
    const number: f128 = switch (value) {
        .number_string => |s| std.fmt.parseFloat(f128, s) catch return null,
        .integer => |n| @floatFromInt(n),
        .float => |n| @floatCast(n),
        else => return null,
    };
    const wanted_number: f128 = switch (want) {
        .i64 => |n| @floatFromInt(n),
        .u64 => |n| @floatFromInt(n),
        .f64 => |n| @floatCast(n),
        else => return null,
    };
    return std.math.order(number, wanted_number);
}
fn leaf(value: std.json.Value, predicate: zs.json_fields.Predicate) bool {
    if (value == .null or value == .object or value == .array) return false;
    switch (predicate) {
        .exists => return true,
        .equal => |want| return (compare(value, want) orelse return false) == .eq,
        .range => |r| {
            if (r.min) |v| {
                const c = compare(value, v) orelse return false;
                if (c == .lt or (c == .eq and !r.include_min)) return false;
            }
            if (r.max) |v| {
                const c = compare(value, v) orelse return false;
                if (c == .gt or (c == .eq and !r.include_max)) return false;
            }
            return true;
        },
    }
}
fn scalarAt(value: std.json.Value, path: []const []const u8, predicate: zs.json_fields.Predicate) bool {
    if (value == .array) {
        for (value.array.items) |child| if (scalarAt(child, path, predicate)) return true;
        return false;
    }
    if (path.len == 0) return leaf(value, predicate);
    if (value != .object) return false;
    return scalarAt(value.object.get(path[0]) orelse return false, path[1..], predicate);
}
fn objectAt(value: std.json.Value, path: []const []const u8, filter: Filter) bool {
    if (value == .array) {
        for (value.array.items) |child| if (objectAt(child, path, filter)) return true;
        return false;
    }
    if (value != .object) return false;
    if (path.len == 0) return objectFilter(value, filter);
    return objectAt(value.object.get(path[0]) orelse return false, path[1..], filter);
}
fn objectFilter(value: std.json.Value, filter: Filter) bool {
    return switch (filter) {
        // This independent oracle covers scalar object correlation. Token
        // matching has separate hand-authored expectations in api_test.zig.
        .text => @panic("text filter outside scalar oracle"),
        .path => |p| scalarAt(value, p.path, p.predicate),
        .nested => |n| objectAt(value, n.path, n.filter.*),
        .boolean => |b| blk: {
            for (b.musts) |child| if (!objectFilter(value, child)) break :blk false;
            for (b.must_nots) |child| if (objectFilter(value, child)) break :blk false;
            var count: u32 = 0;
            for (b.shoulds) |child| if (objectFilter(value, child)) {
                count += 1;
            };
            const minimum = b.minimum_should_match orelse @as(u32, if (b.musts.len == 0 and b.shoulds.len != 0) 1 else 0);
            break :blk count >= minimum;
        },
    };
}
const Document = struct { rows: []const []const u8 };
const documents = [_]Document{
    .{ .rows = &.{"{\"arr\":[{\"x\":1,\"y\":10},{\"x\":10,\"y\":1}]}"} },
    .{ .rows = &.{"{\"arr\":[{\"x\":1,\"y\":1},{\"x\":10,\"y\":10}]}"} },
    .{ .rows = &.{"{\"arr\":[{},null,1,\"x\",[]]}"} },
    .{ .rows = &.{"{\"arr\":[]}"} },
    .{ .rows = &.{"{\"arr\":{\"x\":1,\"y\":1}}"} },
    .{ .rows = &.{"{\"arr\":null}"} },
    .{ .rows = &.{"{}"} },
    .{ .rows = &.{ "{\"arr\":[{\"x\":1}]}", "{\"arr\":[{\"y\":1}]}" } },
    .{ .rows = &.{"{\"parents\":[{\"kind\":\"a\",\"children\":[{\"x\":1,\"y\":10},{\"x\":10,\"y\":1}]},{\"kind\":\"b\",\"children\":[{\"x\":1,\"y\":1}]}]}"} },
    .{ .rows = &.{"{\"parents\":[{\"kind\":\"a\",\"children\":[{\"x\":1,\"y\":1}]}]}"} },
    .{ .rows = &.{"{\"arr\":[[{\"x\":[1,2],\"y\":1}]],\"a.b\":{\"\":9007199254740993}}"} },
};
const pair: Filter = .{ .boolean = .{ .musts = &.{
    .{ .path = .{ .path = &.{"x"}, .predicate = .{ .equal = .{ .i64 = 1 } } } },
    .{ .path = .{ .path = &.{"y"}, .predicate = .{ .equal = .{ .i64 = 1 } } } },
} } };
const pair_query: zs.search.Query = .{ .root = .{ .json_nested = .{ .field = 0, .path = &.{"arr"}, .filter = pair } } };
// One range binds both endpoints to a scalar. Separate object clauses may
// match different scalar array values inside the same selected object.
const scalar_range: zs.json_nested.Query = .{ .field = 0, .path = &.{"arr"}, .filter = .{ .path = .{ .path = &.{"x"}, .predicate = .{ .range = .{ .min = .{ .f64 = 1.25 }, .max = .{ .f64 = 1.75 } } } } } };
const scalar_clauses: zs.json_nested.Query = .{ .field = 0, .path = &.{"arr"}, .filter = .{ .boolean = .{ .musts = &.{
    .{ .path = .{ .path = &.{"x"}, .predicate = .{ .range = .{ .min = .{ .f64 = 1.25 } } } } },
    .{ .path = .{ .path = &.{"x"}, .predicate = .{ .range = .{ .max = .{ .f64 = 1.75 } } } } },
} } } };
const queries = [_]zs.json_nested.Query{
    scalar_range,
    scalar_clauses,
    pair_query.root.json_nested,
    .{ .field = 0, .path = &.{"arr"}, .filter = .{ .boolean = .{ .musts = pair.boolean.musts[0..1], .must_nots = pair.boolean.musts[1..] } } },
    .{ .field = 0, .path = &.{"arr"}, .filter = .{ .boolean = .{ .shoulds = pair.boolean.musts, .minimum_should_match = 2 } } },
    .{ .field = 0, .path = &.{"arr"}, .filter = .{ .boolean = .{} } },
    .{ .field = 0, .path = &.{}, .filter = .{ .nested = .{ .path = &.{"arr"}, .filter = &pair } } },
    .{ .field = 0, .path = &.{"parents"}, .filter = .{ .boolean = .{ .musts = &.{
        .{ .path = .{ .path = &.{"kind"}, .predicate = .{ .equal = .{ .string = "a" } } } },
        .{ .nested = .{ .path = &.{"children"}, .filter = &pair } },
    } } } },
    .{ .field = 0, .path = &.{"a.b"}, .filter = .{ .path = .{ .path = &.{""}, .predicate = .{ .range = .{ .min = .{ .u64 = 9007199254740993 }, .max = .{ .u64 = 9007199254740993 } } } } } },
    .{ .field = 0, .path = &.{"arr"}, .filter = .{ .boolean = .{ .must_nots = &.{.{ .path = .{ .path = &.{"missing"} } }} } } },
    .{ .field = 0, .path = &.{"arr"}, .filter = .{ .boolean = .{ .shoulds = pair.boolean.musts, .minimum_should_match = 3 } } },
};
fn expected(doc: Document, query: zs.json_nested.Query) !bool {
    for (doc.rows) |raw| {
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{ .parse_numbers = false });
        defer parsed.deinit();
        if (objectAt(parsed.value, query.path, query.filter)) return true;
    }
    return false;
}
fn id(reader: *zs.IndexReader, alloc: A, hit: zs.search.Hit) !usize {
    for (try reader.storedFieldsEncoded(alloc, hit)) |field| if (field.field_id == 1) return std.fmt.parseInt(usize, field.value, 10);
    return error.MissingId;
}
fn verify(reader: *zs.IndexReader, docs: []const Document, live: []const bool, query: zs.json_nested.Query) !void {
    var stage: []const u8 = "oracle";
    errdefer std.debug.print("nested verify stage={s} query={any}\n", .{ stage, query });
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const want = try alloc.alloc(bool, docs.len);
    var count: u64 = 0;
    for (docs, live, want) |doc, valid, *matched| {
        matched.* = valid and try expected(doc, query);
        count += @intFromBool(matched.*);
    }
    const q: zs.search.Query = .{ .root = .{ .json_nested = query } };
    stage = "count";
    try std.testing.expectEqual(count, try reader.count(alloc, q));
    stage = "prepare";
    var prepared = try reader.prepare(a, q);
    defer prepared.deinit();
    stage = "countPrepared";
    try std.testing.expectEqual(count, try reader.countPrepared(alloc, &prepared));
    stage = "searchPrepared";
    const hits = try reader.searchPrepared(alloc, &prepared, docs.len);
    try std.testing.expectEqual(count, hits.len);
    const seen = try alloc.alloc(bool, docs.len);
    @memset(seen, false);
    for (hits) |hit| {
        const ordinal = try id(reader, alloc, hit);
        try std.testing.expect(ordinal < docs.len and want[ordinal] and !seen[ordinal]);
        try std.testing.expectEqual(@as(f32, 1), hit.score);
        seen[ordinal] = true;
    }
    try std.testing.expectEqualSlices(bool, want, seen);
    stage = "searchOwnedPrepared";
    var owned = try reader.searchOwnedPrepared(a, &prepared, &.{}, docs.len, null, .{ .exact_count = true });
    defer owned.deinit();
    try std.testing.expectEqual(count, owned.total_hits.?);
    try std.testing.expectEqual(count, owned.page.hits.len);
}
fn populate(writer: *zs.IndexWriter) !void {
    for (documents, 0..) |doc, ordinal| {
        var storage = std.heap.ArenaAllocator.init(a);
        defer storage.deinit();
        const alloc = storage.allocator();
        const fields = try alloc.alloc(zs.schema.DocField, doc.rows.len + 1);
        for (doc.rows, fields[0..doc.rows.len]) |raw, *field| field.* = .{ .field_id = 0, .value = raw };
        fields[doc.rows.len] = .{ .field_id = 1, .value = try std.fmt.allocPrint(alloc, "{d}", .{ordinal}) };
        const vector = [_]f32{ @floatFromInt(ordinal), 0 };
        try writer.addEncodedDocument(.{ .fields = fields, .vectors = &.{.{ .field_id = 2, .values = &vector }} });
        if (ordinal == 2 or ordinal == 7) try writer.flushSegment();
    }
    try writer.commit();
}
fn schema() !zs.schema.Schema {
    var result = zs.schema.Schema.init(a);
    errdefer result.deinit();
    _ = try result.addField(.{ .name = "meta", .type = .json, .multi_valued = true, .json_options = .{ .indexed_paths = &.{ &.{ "arr", "x" }, &.{ "arr", "y" } } } });
    _ = try result.addField(.{ .name = "id", .type = .string, .fast = true });
    _ = try result.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .l2 });
    return result;
}

test "JSON nested independent object oracle search count page explain and vector prefilter" {
    var fixture = try fixture_mod.Index.init();
    defer fixture.deinit();
    var definition = try schema();
    defer definition.deinit();
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &definition);
    defer writer.deinit();
    try populate(&writer);
    var reader = try zs.IndexReader.open(a, io, fixture.path());
    defer reader.deinit();
    const live = @as([documents.len]bool, @splat(true));
    for (queries) |query| try verify(&reader, &documents, &live, query);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    // The cross-object fixture deliberately remains a flat-query match.
    const flat = try zs.query_parser.parse(alloc, &reader.schema, "meta.arr.x:1 AND meta.arr.y:1");
    try std.testing.expectEqual(@as(u64, 5), try reader.count(alloc, flat));
    try std.testing.expectEqual(@as(u64, 3), try reader.count(alloc, pair_query));
    try std.testing.expectEqual(@as(u64, 0), try reader.count(alloc, .{ .root = .{ .json_nested = scalar_range } }));
    try std.testing.expectEqual(@as(u64, 1), try reader.count(alloc, .{ .root = .{ .json_nested = scalar_clauses } }));
    var prepared = try reader.prepare(a, pair_query);
    defer prepared.deinit();
    const page = try reader.searchPagePrepared(alloc, &prepared, &.{}, 1, null);
    try std.testing.expectEqual(@as(usize, 1), page.hits.len);
    const next = try reader.searchPagePrepared(alloc, &prepared, &.{}, 10, page.next);
    try std.testing.expectEqual(@as(usize, 2), next.hits.len);
    var explanation = try reader.explain(a, pair_query, .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer explanation.deinit();
    try std.testing.expect(!explanation.root.matched);
    for ([_]zs.vector_index.Options{ .{ .mode = .exact }, .{ .mode = .ann, .visit_limit = 1 } }) |options| {
        const result = try reader.knnSearchPrepared(alloc, 2, &.{ 0, 0 }, 1, &prepared, options);
        try std.testing.expectEqual(@as(usize, 1), result.hits.len);
        try std.testing.expectEqual(@as(usize, 1), try id(&reader, alloc, result.hits[0]));
    }
    // Relative query data belongs to PreparedQuery after preparation.
    var key = [_]u8{'x'};
    const filters = [_]Filter{ .{ .path = .{ .path = &.{&key}, .predicate = .{ .equal = .{ .i64 = 1 } } } }, pair.boolean.musts[1] };
    var owned = try reader.prepare(a, .{ .root = .{ .json_nested = .{ .field = 0, .path = &.{"arr"}, .filter = .{ .boolean = .{ .musts = &filters } } } } });
    defer owned.deinit();
    key[0] = 'z';
    try std.testing.expectEqual(@as(u64, 3), try reader.countPrepared(alloc, &owned));
}

test "JSON nested updates snapshot clear delete merge and failure ownership" {
    var fixture = try fixture_mod.Index.init();
    defer fixture.deinit();
    var definition = try schema();
    defer definition.deinit();
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &definition);
    defer writer.deinit();
    try populate(&writer);
    var old = try zs.IndexReader.open(a, io, fixture.path());
    defer old.deinit();
    var prepared = try old.prepare(a, pair_query);
    defer prepared.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const target: zs.search.Query = .{ .root = .{ .term = .{ .field = 1, .term = "0" } } };
    const replacement = "{\"arr\":[{\"x\":1,\"y\":1}]}";
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteQuery(target));
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = replacement }, .{ .field_id = 1, .value = "0" } } });
    try writer.commit();
    const OpenCheck = struct {
        fn run(allocator: A, path: []const u8) !void {
            var snapshot = try zs.IndexReader.open(allocator, io, path);
            defer snapshot.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, OpenCheck.run, .{fixture.path()});
    var updated = documents;
    updated[0] = .{ .rows = &.{replacement} };
    var live = @as([documents.len]bool, @splat(true));
    var nrt = try writer.reader();
    defer nrt.deinit();
    for (queries) |query| try verify(&nrt, &updated, &live, query);
    try std.testing.expectEqual(@as(u64, 3), try old.countPrepared(alloc, &prepared));
    try std.testing.expectError(error.StalePreparedQuery, nrt.countPrepared(alloc, &prepared));
    const clear: zs.search.Query = .{ .root = .{ .term = .{ .field = 1, .term = "4" } } };
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteQuery(clear));
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 1, .value = "4" }} });
    updated[4] = .{ .rows = &.{} };
    const deleted: zs.search.Query = .{ .root = .{ .term = .{ .field = 1, .term = "1" } } };
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteQuery(deleted));
    live[1] = false;
    try writer.optimize();
    try writer.commit();
    var merged = try zs.IndexReader.open(a, io, fixture.path());
    defer merged.deinit();
    for (queries) |query| try verify(&merged, &updated, &live, query);
    try zs.integrity.checkIndex(a, io, fixture.path());
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.SearchCancelled, merged.searchOwned(a, pair_query, &.{}, 2, null, .{ .cancelled = &cancelled }));
    try std.testing.expectError(error.QueryTooComplex, merged.searchOwned(a, pair_query, &.{}, 2, null, .{ .max_work = 1 }));
    try std.testing.expectError(error.QueryTooComplex, merged.searchOwned(a, pair_query, &.{}, 2, null, .{ .max_bytes = 1 }));
    const Check = struct {
        fn run(allocator: A, reader: *zs.IndexReader) !void {
            var query = try reader.prepare(allocator, pair_query);
            defer query.deinit();
            var result = try reader.searchOwnedPrepared(allocator, &query, &.{}, 2, null, .{});
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, Check.run, .{&merged});
    try std.testing.expectEqual(@as(usize, 2), try writer.deleteQuery(pair_query));
    try writer.commit();
    var removed = try zs.IndexReader.open(a, io, fixture.path());
    defer removed.deinit();
    try std.testing.expectEqual(@as(u64, 0), try removed.count(alloc, pair_query));
    try std.testing.expectEqual(@as(u64, 3), try old.countPrepared(alloc, &prepared));
}

test "JSON nested checked base detects corrupt tails and malformed scope hierarchy" {
    const raw = "{\"arr\":[{\"x\":1,\"y\":1}],\"tail\":0}";
    const bytes = try zs.json_fields.encode(a, .{}, raw);
    defer a.free(bytes);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var budget: budget_mod.Budget = .{};
    const prepared = try zs.json_nested.prepare(arena.allocator(), pair_query.root.json_nested, .{}, 0, &budget);
    var evaluator = try zs.json_nested.Evaluator.init(arena.allocator(), prepared.prepared.?, null);
    try std.testing.expect(try evaluator.matches(.{ .checked = try codec.Events.init(bytes, .{}) }));
    const corrupt = try a.dupe(u8, bytes);
    defer a.free(corrupt);
    corrupt[std.mem.readInt(u32, corrupt[8..12], .little) - 1] = 99;
    try std.testing.expectError(error.CorruptFile, evaluator.matches(.{ .checked = try codec.Events.init(corrupt, .{}) }));
    for (0..bytes.len) |end| try std.testing.expectError(error.CorruptFile, zs.json_fields.validate(.{}, bytes[0..end]));
    @memcpy(corrupt, bytes);
    corrupt[codec.header_len] = @backingInt(codec.Tag.end);
    try std.testing.expectError(error.CorruptFile, zs.json_fields.validate(.{}, corrupt));
    const hierarchy = try zs.json_fields.encode(a, .{}, "{\"p\":{\"q\":1}}");
    defer a.free(hierarchy);
    var events = try codec.Events.init(hierarchy, .{});
    while (try events.next()) |event| if (event == .leaf) {
        const offset = @intFromPtr(event.leaf.path.ptr) - @intFromPtr(hierarchy.ptr);
        @constCast(hierarchy)[offset + 4] = 'r';
        break;
    };
    try std.testing.expectError(error.CorruptFile, zs.json_fields.validate(.{}, hierarchy));
    var invalid = pair_query.root.json_nested;
    invalid.filter = .{ .nested = .{ .path = &.{}, .filter = &pair } };
    try std.testing.expectError(error.InvalidQuery, zs.json_nested.prepare(arena.allocator(), invalid, .{}, 0, &budget));
    invalid.filter = .{ .path = .{ .path = &.{"x"}, .predicate = .{ .equal = .{ .f64 = std.math.nan(f64) } } } };
    try std.testing.expectError(error.InvalidQuery, zs.json_nested.prepare(arena.allocator(), invalid, .{}, 0, &budget));
    var flag = std.atomic.Value(bool).init(true);
    var scope = execution.Scope{ .cancelled = &flag, .max_work = std.math.maxInt(usize) };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.SearchCancelled, evaluator.matches(.{ .checked = try codec.Events.init(bytes, .{}) }));
}

test "JSON nested event decoding reacquires scopes between events" {
    const bytes = try zs.json_fields.encode(a, .{}, "{\"x\":1}");
    defer a.free(bytes);
    var events = try codec.Events.init(bytes, .{});
    var cancelled = std.atomic.Value(bool).init(false);
    var outer = execution.Scope{ .cancelled = &cancelled, .max_work = 1024 };
    outer.enter();
    defer outer.leave();
    try std.testing.expect((try events.next()).? == .object);
    const previous = outer.work.load(.monotonic);
    {
        var inner = execution.Scope{ .cancelled = null, .max_work = 0 };
        inner.enter();
        defer inner.leave();
        try std.testing.expectError(error.QueryTooComplex, events.next());
    }
    try std.testing.expectEqual(previous, outer.work.load(.monotonic));
    cancelled.store(true, .release);
    try std.testing.expectError(error.SearchCancelled, events.next());
    try std.testing.expectEqual(previous, outer.work.load(.monotonic));
    cancelled.store(false, .release);
    try std.testing.expect((try events.next()).? == .leaf);
    try std.testing.expect((try events.next()).? == .end);
    try std.testing.expect(try events.next() == null);
}

test "JSON nested expanded dotted paths preserve distinct object occurrences" {
    var fixture = try fixture_mod.Index.init();
    defer fixture.deinit();
    var definition = zs.schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "meta", .type = .json, .json_options = .{ .expand_dots = true } });
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &definition);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "{\"a.b\":[{\"x\":1,\"y\":2},{\"x\":2,\"y\":1}]}" }} });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "{\"a.b\":{\"x\":1},\"a\":{\"b\":{\"y\":1}}}" }} });
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "{\"a\":{\"b\":[{\"x\":1,\"y\":1}]}}" }} });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, fixture.path());
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var query = pair_query;
    query.root.json_nested.path = &.{"a.b"};
    const hits = try reader.search(arena.allocator(), query, 10);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqual(@as(u32, 2), hits[0].doc_id);
    // Selecting the two fields independently preserves the existing flattening.
    const flat = try zs.query_parser.parse(arena.allocator(), &reader.schema, "meta.a.b.x:1 AND meta.a.b.y:1");
    try std.testing.expectEqual(@as(u64, 3), try reader.count(arena.allocator(), flat));
}

test "JSON nested collectMatches ordinals slices and scoped nested aggregation parity" {
    var combined = try fixture_mod.Index.init();
    defer combined.deinit();
    var shard1 = try fixture_mod.Index.init();
    defer shard1.deinit();
    var shard2 = try fixture_mod.Index.init();
    defer shard2.deinit();

    var def = zs.schema.Schema.init(a);
    defer def.deinit();
    _ = try def.addField(.{ .name = "meta", .type = .json });
    _ = try def.addField(.{ .name = "tag", .type = .string, .fast = true, .multi_valued = true });

    var w_all = try zs.IndexWriter.create(a, io, combined.path(), &def);
    defer w_all.deinit();
    var w1 = try zs.IndexWriter.create(a, io, shard1.path(), &def);
    defer w1.deinit();
    var w2 = try zs.IndexWriter.create(a, io, shard2.path(), &def);
    defer w2.deinit();

    // Cross-object correlation test:
    // Doc 0: items[0]={color:red, price:10}, items[1]={color:blue, price:50}, items[2]={color:red, price:30}
    //        plus orders with nested items, plus duplicate parent tag ["g","g"] to verify saved_serial dedup!
    // Doc 1: items[0]={color:blue, price:20}, items[1]={color:red, price:40}
    // Doc 2: empty {} (tests missing_docs)
    const docs = [_]struct { json: []const u8, tags: []const []const u8 }{
        .{
            .json = "{\"items\":[{\"color\":\"red\",\"price\":10},{\"color\":\"blue\",\"price\":50},{\"color\":\"red\",\"price\":30}],\"orders\":[{\"id\":\"o1\",\"lines\":[{\"sku\":\"s1\",\"qty\":2},{\"sku\":\"s2\",\"qty\":5}]},{\"id\":\"o2\",\"lines\":[{\"sku\":\"s1\",\"qty\":7}]}]}",
            .tags = &.{ "g", "g" },
        },
        .{
            .json = "{\"items\":[{\"color\":\"blue\",\"price\":20},{\"color\":\"red\",\"price\":40}],\"orders\":[{\"id\":\"o3\",\"lines\":[{\"sku\":\"s2\",\"qty\":3}]}]}",
            .tags = &.{"g"},
        },
        .{
            .json = "{}",
            .tags = &.{"h"},
        },
    };
    for (docs, 0..) |d, i| {
        var fields_buf: [4]zs.schema.DocField = undefined;
        var n: usize = 0;
        fields_buf[n] = .{ .field_id = 0, .value = d.json };
        n += 1;
        for (d.tags) |t| {
            fields_buf[n] = .{ .field_id = 1, .value = t };
            n += 1;
        }
        const doc = zs.schema.Document{ .fields = fields_buf[0..n] };
        try w_all.addEncodedDocument(doc);
        if (i == 0) try w_all.flushSegment();
        if (i % 2 == 0) try w1.addEncodedDocument(doc) else try w2.addEncodedDocument(doc);
    }
    try w_all.commit();
    try w1.commit();
    try w2.commit();

    var r_all = try zs.IndexReader.open(a, io, combined.path());
    defer r_all.deinit();
    var r1 = try zs.IndexReader.open(a, io, shard1.path());
    defer r1.deinit();
    var r2 = try zs.IndexReader.open(a, io, shard2.path());
    defer r2.deinit();

    // 1. Verify Evaluator.collectMatches ordinals & slice leaf iteration directly on doc 0
    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var budget = budget_mod.Budget{};
        const red_filter: Filter = .{ .path = .{ .path = &.{"color"}, .predicate = .{ .equal = .{ .string = "red" } } } };
        const q = try zs.json_nested.prepare(arena.allocator(), .{ .field = 0, .path = &.{"items"}, .filter = red_filter }, .{}, 0, &budget);
        var eval = try zs.json_nested.Evaluator.init(arena.allocator(), q.prepared.?, null);
        const row = try r_all.segments[0].jsonRow(0, 0, .{});
        const ev = try row.events(arena.allocator(), 0);
        const row_bytes = ev.bytesSlice();
        var matches: std.ArrayList(zs.json_nested.MatchedScope) = .empty;
        try eval.collectMatches(arena.allocator(), ev, 0, &matches);
        try std.testing.expectEqual(@as(usize, 2), matches.items.len);
        // Ordinal 0 (red, 10) and ordinal 2 (red, 30) — ordinal 1 (blue, 50) skipped!
        try std.testing.expectEqual(@as(u32, 0), matches.items[0].ordinal);
        try std.testing.expectEqual(@as(u32, 2), matches.items[1].ordinal);
        // SliceLeafIterator over match[1] must ONLY see color=red and price=30!
        var lit = codec.SliceLeafIterator.init(row_bytes[matches.items[1].event_start..matches.items[1].event_end]);
        var seen_price: ?i64 = null;
        var leaf_count: usize = 0;
        while (try lit.next()) |entry| {
            leaf_count += 1;
            if (entry.value == .i64) seen_price = entry.value.i64;
        }
        try std.testing.expectEqual(@as(usize, 2), leaf_count);
        try std.testing.expectEqual(@as(?i64, 30), seen_price);
    }

    // 2. Verify scoped nested aggregation tree (correlation, where, nested-in-nested,
    //    composite, scripted_metric, pipelines, parent duplicate-tag dedup, and partial reduction!)
    const tree = zs.aggregation_tree;
    const color_b: zs.json_source.Binding = .{ .path = &.{ "items", "color" }, .type = .string };
    const price_b: zs.json_source.Binding = .{ .path = &.{ "items", "price" }, .type = .i64 };
    const order_id_b: zs.json_source.Binding = .{ .path = &.{ "orders", "id" }, .type = .string };
    const sku_b: zs.json_source.Binding = .{ .path = &.{ "orders", "lines", "sku" }, .type = .string };
    const qty_b: zs.json_source.Binding = .{ .path = &.{ "orders", "lines", "qty" }, .type = .i64 };

    const price_stats_children = [_]tree.Request{
        .{ .name = "price_stats", .field = 0, .json = price_b, .kind = .{ .stats = .{ .extended = true } } },
        .{ .name = "price_p50", .field = 0, .json = price_b, .kind = .{ .percentiles = .{ .percents = &.{50} } } },
    };
    const sm_inputs = [_]zs.script.Field{.{ .field = 0, .json = price_b }};
    const sm_init = [_]?f64{0};
    const sm_map = [_]zs.script.Program{.{ .code = &.{ .{ .input = 0 }, .{ .input = 1 }, .{ .constant = 0 }, .coalesce, .add } }};
    const sm_red = [_]zs.script.Program{.{ .code = &.{ .{ .input = 0 }, .{ .input = 1 }, .add } }};
    const sm_fin = zs.script.Program{ .code = &.{.{ .input = 0 }} };

    const items_children = [_]tree.Request{
        .{
            .name = "by_color",
            .field = 0,
            .json = color_b,
            .kind = .{ .terms = .{ .order = .key_asc } },
            .children = &price_stats_children,
            .pipelines = &.{.{ .name = "total_sum", .source = .{ .metric = .{ .child = "price_stats", .metric = .sum } }, .operation = .sum_bucket }},
        },
        .{
            .name = "distinct_color",
            .field = 0,
            .json = color_b,
            .kind = .{ .cardinality = .{ .mode = .exact } },
        },
        .{
            .name = "comp",
            .kind = .{ .composite = .{ .sources = &.{.{ .field = 0, .json = color_b }}, .size = 10 } },
            .children = &.{.{ .name = "s", .field = 0, .json = price_b, .kind = .{ .stats = .{} } }},
        },
        .{
            .name = "sm_sum",
            .kind = .{ .scripted_metric = .{ .inputs = &sm_inputs, .initial = &sm_init, .map = &sm_map, .reduce = &sm_red, .finalize = sm_fin, .mergeable = true } },
        },
    };
    const expensive_filter: Filter = .{ .path = .{ .path = &.{"price"}, .predicate = .{ .range = .{ .min = .{ .i64 = 25 }, .include_min = true } } } };
    const lines_children = [_]tree.Request{
        .{ .name = "by_sku", .field = 0, .json = sku_b, .kind = .{ .terms = .{ .order = .key_asc } }, .children = &.{
            .{ .name = "qty_stats", .field = 0, .json = qty_b, .kind = .{ .stats = .{} } },
        } },
    };
    const orders_children = [_]tree.Request{
        .{ .name = "by_order", .field = 0, .json = order_id_b, .kind = .{ .terms = .{ .order = .key_asc } }, .children = &.{
            .{ .name = "nested_lines", .field = 0, .kind = .{ .nested = .{ .path = &.{ "orders", "lines" } } }, .children = &lines_children },
        } },
    };

    const requests = [_]tree.Request{
        .{ .name = "nested_items", .field = 0, .kind = .{ .nested = .{ .path = &.{"items"} } }, .children = &items_children },
        .{ .name = "expensive_items", .field = 0, .kind = .{ .nested = .{ .path = &.{"items"}, .filter = expensive_filter } }, .children = &.{
            .{ .name = "by_color", .field = 0, .json = color_b, .kind = .{ .terms = .{ .order = .key_asc } }, .children = &.{
                .{ .name = "s", .field = 0, .json = price_b, .kind = .{ .stats = .{} } },
            } },
            // Same-path filtered child `nested` refining active parent scope (`items` -> `items` with red filter)
            .{ .name = "red_expensive", .field = 0, .kind = .{ .nested = .{
                .path = &.{"items"},
                .filter = .{ .path = .{ .path = &.{"color"}, .predicate = .{ .equal = .{ .string = "red" } } } },
            } }, .children = &.{
                .{ .name = "red_sum", .field = 0, .json = price_b, .kind = .{ .stats = .{} } },
            } },
        } },
        .{ .name = "nested_orders", .field = 0, .kind = .{ .nested = .{ .path = &.{"orders"} } }, .children = &orders_children },
        .{ .name = "parent_tags", .field = 1, .kind = .{ .terms = .{ .order = .key_asc } }, .children = &.{
            .{ .name = "nested_items_under_tag", .field = 0, .kind = .{ .nested = .{ .path = &.{"items"} } }, .children = &.{
                .{ .name = "s", .field = 0, .json = price_b, .kind = .{ .stats = .{} } },
            } },
        } },
    };

    const all: zs.search.Query = .{ .root = .match_all };
    var baseline = try r_all.aggregateTree(a, all, &requests, .{});
    defer baseline.deinit();

    // Check exact object-level correlation!
    // Total items = 5 (3 in doc 0 + 2 in doc 1), doc 2 missing -> missing_docs = 1
    const ni = baseline.aggregations[0];
    try std.testing.expectEqual(@as(u64, 1), ni.missing_docs);
    try std.testing.expectEqual(@as(usize, 1), ni.buckets.len);
    try std.testing.expectEqual(@as(u64, 5), ni.buckets[0].doc_count);
    const by_color = ni.buckets[0].children[0];
    try std.testing.expectEqual(@as(usize, 2), by_color.buckets.len);
    // "blue": price 50 (doc0) + 20 (doc1) = 70 (NOT contaminated by red prices 10, 30, 40!)
    try std.testing.expectEqualStrings("blue", by_color.buckets[0].key.term);
    try std.testing.expectEqual(@as(u64, 2), by_color.buckets[0].doc_count);
    try std.testing.expectEqual(@as(i128, 70), by_color.buckets[0].children[0].stats.?.sum.signed);
    // "red": price 10 + 30 (doc0) + 40 (doc1) = 80, doc_count = 3 (2 in doc0 + 1 in doc1!)
    try std.testing.expectEqualStrings("red", by_color.buckets[1].key.term);
    try std.testing.expectEqual(@as(u64, 3), by_color.buckets[1].doc_count);
    try std.testing.expectEqual(@as(i128, 80), by_color.buckets[1].children[0].stats.?.sum.signed);
    try std.testing.expectEqual(@as(f128, 30), by_color.buckets[1].children[1].percentiles.?[0].value.?);
    try std.testing.expectEqual(@as(f128, 150), by_color.pipelines[0].value.?);
    try std.testing.expectEqual(@as(u64, 2), ni.buckets[0].children[1].cardinality.?);
    try std.testing.expectEqual(@as(usize, 2), ni.buckets[0].children[2].buckets.len);
    try std.testing.expectEqual(@as(f128, 150), ni.buckets[0].children[3].scripted_metric.?.value.?);

    // Filtered nested (price >= 25): blue=50 (1 obj), red=30+40=70 (2 objs) -> total 3 objs
    const exp = baseline.aggregations[1];
    try std.testing.expectEqual(@as(u64, 3), exp.buckets[0].doc_count);
    try std.testing.expectEqual(@as(i128, 50), exp.buckets[0].children[0].buckets[0].children[0].stats.?.sum.signed);
    try std.testing.expectEqual(@as(i128, 70), exp.buckets[0].children[0].buckets[1].children[0].stats.?.sum.signed);
    // Same-path filtered child `nested` (`items` -> `items` where color=red): 2 objs, sum 70!
    const red_exp = exp.buckets[0].children[1];
    try std.testing.expectEqual(@as(u64, 2), red_exp.buckets[0].doc_count);
    try std.testing.expectEqual(@as(i128, 70), red_exp.buckets[0].children[0].stats.?.sum.signed);

    // Nested-within-nested (orders -> by_order -> nested_lines -> by_sku -> qty_stats):
    // o1: s1=2, s2=5; o2: s1=7; o3: s2=3 (strictly isolated per order!)
    const orders = baseline.aggregations[2].buckets[0].children[0].buckets;
    try std.testing.expectEqual(@as(usize, 3), orders.len);
    try std.testing.expectEqualStrings("o1", orders[0].key.term);
    try std.testing.expectEqual(@as(u64, 2), orders[0].children[0].buckets[0].doc_count);
    try std.testing.expectEqual(@as(i128, 2), orders[0].children[0].buckets[0].children[0].buckets[0].children[0].stats.?.sum.signed);
    try std.testing.expectEqual(@as(i128, 5), orders[0].children[0].buckets[0].children[0].buckets[1].children[0].stats.?.sum.signed);
    try std.testing.expectEqualStrings("o2", orders[1].key.term);
    try std.testing.expectEqual(@as(u64, 1), orders[1].children[0].buckets[0].doc_count);
    try std.testing.expectEqual(@as(i128, 7), orders[1].children[0].buckets[0].children[0].buckets[0].children[0].stats.?.sum.signed);

    // Parent duplicate tag ["g","g"] on doc 0 + ["g"] on doc 1 MUST yield doc_count=2 (NOT 3!)
    const ptags = baseline.aggregations[3].buckets;
    try std.testing.expectEqualStrings("g", ptags[0].key.term);
    try std.testing.expectEqual(@as(u64, 2), ptags[0].doc_count);
    try std.testing.expectEqual(@as(i128, 150), ptags[0].children[0].buckets[0].children[0].stats.?.sum.signed);

    // Exact parity across segment_partials, parallel_workers, streaming_composite, and distributed partial reduction!
    for ([_]tree.Options{ .{ .segment_partials = true }, .{ .parallel_workers = 2 } }) |opts| {
        var r = try r_all.aggregateTree(a, all, &requests, opts);
        defer r.deinit();
        try std.testing.expectEqualDeep(baseline.aggregations, r.aggregations);
    }
    {
        var r = try r_all.aggregateTree(a, all, &requests, .{ .streaming_composite = true });
        defer r.deinit();
        try std.testing.expect(!r.aggregations[0].buckets[0].children[2].other_docs_exact);
        try std.testing.expectEqualDeep(baseline.aggregations[0].buckets[0].children[2].buckets, r.aggregations[0].buckets[0].children[2].buckets);
        try std.testing.expectEqualDeep(baseline.aggregations[1..], r.aggregations[1..]);
    }

    var p1 = try r1.prepare(a, all);
    defer p1.deinit();
    var p2 = try r2.prepare(a, all);
    defer p2.deinit();
    var part1 = try r1.aggregateTreePartialPrepared(a, &p1, &requests, .{});
    defer part1.deinit();
    var part2 = try r2.aggregateTreePartialPrepared(a, &p2, &requests, .{});
    defer part2.deinit();
    var reduced = try zs.aggregation_partial.reduceAndFinalize(a, &def, &requests, &.{ part1.nodes, part2.nodes }, .{});
    defer reduced.deinit();
    try std.testing.expectEqualDeep(baseline.aggregations, reduced.aggregations);
}
