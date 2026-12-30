const image_mod = @import("../../values/image.zig");
const membership_mod = @import("../../query/membership.zig");
const allocation_test_mod = @import("../../testing/allocations.zig");
const aggregation = @import("../../aggregation/terms.zig");
const index_mod = @import("../../testing/index.zig");
const vector_index = @import("../../vector/index.zig");
const schema_mod = @import("../../model/schema.zig");
const search_mod = @import("../../query/model.zig");
const lib_mod = @import("../../root.zig");
const std = @import("std");
const TestIndex = index_mod.Index;
const Allocator = std.mem.Allocator;
const Schema = schema_mod.Schema;
const IndexReader = @import("reader.zig").IndexReader;
const NativeBase = @import("reader.zig").NativeBase;
const Snapshot = @import("reader.zig").Snapshot;

test "survivor batch count matches source terms across arity boundaries and deletion snapshots" {
    const a = std.testing.allocator;
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    var sources: [513][]const u8 = undefined;
    for (&sources, 0..) |*source, d| {
        // lead and equal have the same DF but different documents. gate has
        // larger DF than lead and leaves only five survivors for dense.
        source.* = try std.fmt.allocPrint(memory.allocator(), "widea wideb widec wided {s} {s} {s} {s} {s} {s} {s} {s} {s} {s} {s}", .{
            if (d < 256 or d == 512) "lead" else "",
            if (d % 64 == 0 or d >= 256) "gate" else "",
            if (d != 128) "dense" else "",
            if (d >= 128 and d < 385) "equal" else "",
            if (d >= 256 and d < 512) "outside" else "",
            if (d < 127) "t127" else "",
            if (d < 128) "t128" else "",
            if (d < 129) "t129" else "",
            if (d < 256) "t256" else "",
            if (d < 257) "t257" else "",
            if (d == 0 or d == 127 or d == 128 or d == 255 or d == 256 or d == 512) "removed" else "",
        });
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = source.* }} });
    }
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    _ = try writer.deleteQuery(.{ .root = .{ .term = .{ .field = 0, .term = "removed" } } });
    try writer.commit();
    var current = try IndexReader.open(a, std.testing.io, fixture.path());
    defer current.deinit();
    const Source = struct {
        fn contains(body: []const u8, wanted: []const u8) bool {
            var words = std.mem.tokenizeScalar(u8, body, ' ');
            while (words.next()) |word| if (std.mem.eql(u8, word, wanted)) return true;
            return false;
        }
    };
    const cases = [_][]const []const u8{
        &.{"lead"},
        &.{ "lead", "dense" },
        &.{ "lead", "gate", "dense" },
        &.{ "dense", "gate", "lead" },
        &.{ "lead", "gate", "dense", "widea", "wideb", "widec", "wided" },
        &.{ "lead", "lead", "gate", "dense" },
        &.{ "lead", "equal" },
        &.{ "equal", "lead" },
        &.{ "lead", "outside" },
        &.{ "lead", "missing" },
        &.{ "t127", "widea" },
        &.{ "t128", "widea" },
        &.{ "t129", "widea" },
        &.{ "t256", "widea" },
        &.{ "t257", "widea" },
    };
    for ([_]*const IndexReader{ &pinned, &current }, 0..) |reader, snapshot| {
        for (cases) |terms| {
            var children: [7]search_mod.Node = undefined;
            for (children[0..terms.len], terms) |*child, term|
                child.* = .{ .term = .{ .field = 0, .term = term } };
            var expected: u64 = 0;
            for (sources) |source| {
                if (snapshot != 0 and Source.contains(source, "removed")) continue;
                var matches = true;
                for (terms) |term| matches = matches and Source.contains(source, term);
                if (matches) expected += 1;
            }
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            const query: search_mod.Query = .{ .root = .{ .boolean = .{ .musts = children[0..terms.len] } } };
            try std.testing.expectEqual(expected, try reader.count(scratch.allocator(), query));
        }
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try std.testing.expectEqual(@as(u64, 0), try reader.count(scratch.allocator(), .{ .root = .{ .boolean = .{ .musts = &.{
            .{ .term = .{ .field = 0, .term = "lead" } }, .match_none,
        } } } }));
    }
}

test "owned snapshot rejects impossible document counts before query preparation" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "tag", .type = .string, .multi_valued = true });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "a" }, .{ .field_id = 0, .value = "b" } } });
    try writer.commit();
    var source = try writer.mn.clone(a);
    defer source.deinit();
    // Two posting DFs do not prove two physical documents. This field has no
    // norm table; the manifest is supplied directly rather than JSON-loaded.
    source.segments.items[0].doc_counts[0] = 2;
    try std.testing.expectError(error.CorruptFile, IndexReader.openSnapshot(a, std.testing.io, &writer.dir, &source));
}

test "native base survives refresh writer teardown and independent reader views" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const arena = memory.allocator();
    const all = search_mod.Query{ .root = .match_all };
    const term = search_mod.Query{ .root = .{ .term = .{ .field = 0, .term = "alpha" } } };
    const base = retained: {
        var schema = Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "body", .type = .text, .stored = true });
        var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "alpha" }} });
        try writer.commit();
        var original = try IndexReader.open(a, std.testing.io, fixture.path());
        defer original.deinit();
        const captured = try original.captureBase();
        errdefer captured.release();
        var sibling = try captured.reader();
        defer sibling.deinit();
        try std.testing.expect(original.segments.ptr == sibling.segments.ptr);
        try std.testing.expect(original.default_norm_tables.ptr == sibling.default_norm_tables.ptr);
        const hits = try sibling.search(arena, term, 10);
        try std.testing.expectEqual(@as(usize, 1), hits.len);
        const fields = try sibling.storedFieldsEncoded(arena, hits[0]);
        try std.testing.expectEqualStrings("alpha", fields[0].value);
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "beta" }} });
        try writer.commit();
        try std.testing.expect(try original.refresh());
        try std.testing.expectEqual(@as(u64, 2), try original.count(arena, all));
        try std.testing.expectEqual(@as(u64, 1), try sibling.count(arena, all));
        try std.testing.expect(!std.mem.eql(u8, &original.snapshot_hash, &sibling.snapshot_hash));
        break :retained captured;
    };
    // These views own the final references; neither retains an outer reader.
    var last = view: {
        defer base.release();
        break :view try base.reader();
    };
    defer last.deinit();
    {
        const captured = try last.captureBase();
        defer captured.release();
        var first = try captured.reader();
        defer first.deinit();
        try std.testing.expect(first.segments.ptr == last.segments.ptr);
        try std.testing.expectEqual(@as(u64, 1), try first.count(arena, all));
    }
    const hits = try last.search(arena, term, 10);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    const fields = try last.storedFieldsEncoded(arena, hits[0]);
    try std.testing.expectEqualStrings("alpha", fields[0].value);
}

test "native base open releases partial resources on allocation failure" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .stored = true });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "alpha" }} });
    try writer.commit();
    const Case = struct {
        fn run(gpa: Allocator, path: []const u8) !void {
            var original = try IndexReader.open(gpa, std.testing.io, path);
            defer original.deinit();
            const base = try original.captureBase();
            defer base.release();
            var sibling = try base.reader();
            defer sibling.deinit();
            try std.testing.expect(original.segments.ptr == sibling.segments.ptr);
        }
    };
    try allocation_test_mod.checkAllFailures(a, Case.run, .{fixture.path()});
}

test "shared segment keeps mappings schema proof and cache after base teardown" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var shared = captured: {
        var schema = Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "value", .type = .u64, .stored = true, .filter_index = true });
        var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "42" }} });
        var reader = try writer.reader();
        defer reader.deinit();
        break :captured try reader.segments[0].share();
    };
    defer shared.deinit(a);
    var sibling = try shared.share();
    defer sibling.deinit(a);
    try std.testing.expect(shared.base == sibling.base);
    try std.testing.expect(shared.column_owner == sibling.column_owner);
    try std.testing.expect(shared.docstore_mutex == sibling.docstore_mutex);
    try std.testing.expectEqual(@as(u64, 42), try shared.columnValue(0, 0));
    try std.testing.expectEqual(@as(u64, 42), try sibling.columnValue(0, 0));
    var storage = std.heap.ArenaAllocator.init(a);
    defer storage.deinit();
    const fields = try sibling.docstore.getDoc(storage.allocator(), 0);
    try std.testing.expectEqualStrings("42", fields[0].value);
    try std.testing.expectEqualStrings("value", sibling.payload.fields[0].def.name);
}

test "RAM snapshot query uses current values and liveness without changing native readers" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "number", .type = .u64, .filter_index = true });
    _ = try schema.addField(.{ .name = "label", .type = .string, .indexed = false, .fast = true });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..130) |i| {
        var bytes: [24]u8 = undefined;
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = try std.fmt.bufPrint(&bytes, "{d}", .{i}) },
            .{ .field_id = 1, .value = "old" },
            .{ .field_id = 2, .value = "alpha" },
        } });
    }
    try writer.commit();
    var original = try writer.reader();
    defer original.deinit();
    const base = try original.captureBase();
    defer base.release();
    const values = try image_mod.ValueImage.empty(a, base);
    defer values.release();
    const live = try image_mod.LiveImage.baseLiveness(a, base);
    defer live.release();
    const Row = @import("../../values/prepared_row.zig").PreparedRow;
    const number = try Row.prepare(a, base.schemaBinding(), 0, &.{.{ .field = 0, .value = .{ .u64 = 1000 } }});
    defer number.release();
    const clear = try Row.prepare(a, base.schemaBinding(), 0, &.{});
    defer clear.release();
    const label = try Row.prepare(a, base.schemaBinding(), 1, &.{.{ .field = 1, .value = .{ .string = "new" } }});
    defer label.release();
    const changed = try values.withRows(a, &.{
        .{ .address = .{ .segment = 0, .doc = 1 }, .field = 0, .row = number },
        .{ .address = .{ .segment = 0, .doc = 2 }, .field = 0, .row = clear },
        .{ .address = .{ .segment = 0, .doc = 1 }, .field = 1, .row = label },
    });
    defer changed.release();
    const deleted = try live.withLiveness(a, &.{
        .{ .address = .{ .segment = 0, .doc = 63 }, .live = false },
        .{ .address = .{ .segment = 0, .doc = 64 }, .live = false },
        .{ .address = .{ .segment = 0, .doc = 129 }, .live = false },
    });
    defer deleted.release();
    const snapshot = try Snapshot.derive(a, base, changed, deleted);
    defer snapshot.release();
    const current = snapshot.reader();
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const arena = memory.allocator();
    const all = search_mod.Query{ .root = .match_all };
    try std.testing.expectEqual(@as(u64, 130), try original.count(arena, all));
    try std.testing.expectEqual(@as(u64, 127), try current.count(arena, all));
    const high = search_mod.Query{ .root = .{ .range = .{ .field = 0, .min = 900, .max = 1100 } } };
    try std.testing.expectEqual(@as(u64, 0), try original.count(arena, high));
    try std.testing.expectEqual(@as(u64, 1), try current.count(arena, high));
    try std.testing.expectEqual(@as(u64, 126), try current.count(arena, .{ .root = .{ .exists = 0 } }));
    try std.testing.expectEqual(@as(u64, 0), try current.count(arena, .{ .root = .{ .range = .{ .field = 0, .min = 1, .max = 2 } } }));
    const numeric = try current.aggregateStats(a, all, 0, .{});
    try std.testing.expectEqual(@as(u64, 126), numeric.count);
    try std.testing.expectEqual(@as(u128, 9126), numeric.sum.unsigned);
    const sorted = try current.searchSorted(arena, all, .{ .field = 0, .desc = true }, 1);
    try std.testing.expectEqual(@as(u32, 1), sorted[0].doc_id);
    try std.testing.expectEqualStrings("new", try (try current.segments[0].stringRow(1, 1)).at(arena, 0));
    try std.testing.expectEqualStrings("old", try (try original.segments[0].stringRow(1, 1)).at(arena, 0));
    const lexical = search_mod.Query{ .root = .{ .term = .{ .field = 2, .term = "alpha" } } };
    const hits = try current.search(arena, lexical, 130);
    try std.testing.expectEqual(@as(usize, 127), hits.len);
    const filtered = try current.searchFiltered(arena, lexical, 1, high);
    try std.testing.expectEqual(@as(usize, 1), filtered.len);
    try std.testing.expectEqual(@as(u32, 1), filtered[0].doc_id);
    try std.testing.expectEqual(@as(u64, 127), try current.count(arena, .{ .root = .{ .boolean = .{ .shoulds = &.{ lexical.root, high.root } } } }));
    var prepared = try original.prepare(a, all);
    defer prepared.deinit();
    try std.testing.expectError(error.StalePreparedQuery, current.countPrepared(arena, &prepared));
    try std.testing.expectEqual((@as(u64, 1) << 63), current.segments[0].del.?.word(u64, 0));
    try std.testing.expectEqual(@as(u64, 1), current.segments[0].del.?.word(u64, 64));
    try std.testing.expectEqual((@as(u128, 1) << 66) | 3, current.segments[0].del.?.word(u128, 63));
    const fields = try current.currentFields(arena, sorted[0], 0);
    try std.testing.expectEqual(@as(u64, 1000), fields[0].value.u64);
    const Failure = struct {
        fn run(allocator: Allocator, physical: *NativeBase, rows: *const image_mod.ValueImage, living: *const image_mod.LiveImage) !void {
            const owned = try Snapshot.derive(allocator, physical, rows, living);
            defer owned.release();
            const held = try owned.retain();
            defer held.release();
            try std.testing.expectEqual(@as(usize, 1), owned.reader().segments.len);
        }
    };
    try allocation_test_mod.checkAllFailures(a, Failure.run, .{ base, changed, deleted });
}

test "RAM snapshot indexed JSON spatial and vector queries share one view" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "json", .type = .json, .json_options = .{ .indexed_paths = &.{&.{"x"}} } });
    _ = try schema.addField(.{ .name = "point", .type = .u64_point, .dimensions = 2 });
    _ = try schema.addField(.{ .name = "geo", .type = .geo_point });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .dot });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..4) |_| try writer.addEncodedDocument(.{
        .fields = &.{
            .{ .field_id = 0, .value = "{\"x\":\"old\"}" },
            .{ .field_id = 1, .value = "[1,1]" },
            .{ .field_id = 2, .value = "[0,0]" },
        },
        .vectors = &.{.{ .field_id = 3, .values = &.{ 1, 0 } }},
    });
    try writer.commit();
    var original = try writer.reader();
    defer original.deinit();
    const base = try original.captureBase();
    defer base.release();
    const empty = try image_mod.ValueImage.empty(a, base);
    defer empty.release();
    const live = try image_mod.LiveImage.baseLiveness(a, base);
    defer live.release();
    const Row = @import("../../values/prepared_row.zig").PreparedRow;
    const json = try Row.prepare(a, base.schemaBinding(), 0, &.{.{ .field = 0, .value = .{ .json = "{\"x\":\"new\"}" } }});
    defer json.release();
    const clear = try Row.prepare(a, base.schemaBinding(), 0, &.{});
    defer clear.release();
    const point = try Row.prepare(a, base.schemaBinding(), 1, &.{.{ .field = 1, .value = .{ .u64_point = &.{ 9, 9 } } }});
    defer point.release();
    const geo = try Row.prepare(a, base.schemaBinding(), 2, &.{.{ .field = 2, .value = .{ .geo_point = .{ .lat = 0, .lon = 179 } } }});
    defer geo.release();
    const rows = try empty.withRows(a, &.{
        .{ .address = .{ .segment = 0, .doc = 0 }, .field = 0, .row = json },
        .{ .address = .{ .segment = 0, .doc = 1 }, .field = 0, .row = clear },
        .{ .address = .{ .segment = 0, .doc = 0 }, .field = 1, .row = point },
        .{ .address = .{ .segment = 0, .doc = 0 }, .field = 2, .row = geo },
    });
    defer rows.release();
    const deleted = try live.withLiveness(a, &.{.{ .address = .{ .segment = 0, .doc = 3 }, .live = false }});
    defer deleted.release();
    const snapshot = try Snapshot.derive(a, base, rows, deleted);
    defer snapshot.release();
    const current = snapshot.reader();
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const arena = memory.allocator();
    const old_json = search_mod.Query{ .root = .{ .json_path = .{ .field = 0, .path = &.{"x"}, .predicate = .{ .equal = .{ .string = "old" } } } } };
    const new_json = search_mod.Query{ .root = .{ .json_path = .{ .field = 0, .path = &.{"x"}, .predicate = .{ .equal = .{ .string = "new" } } } } };
    try std.testing.expectEqual(@as(u64, 4), try original.count(arena, old_json));
    try std.testing.expectEqual(@as(u64, 1), try current.count(arena, old_json));
    try std.testing.expectEqual(@as(u64, 1), try current.count(arena, new_json));
    try std.testing.expectEqual(@as(u64, 2), try current.count(arena, .{ .root = .{ .exists = 0 } }));
    const old_point = search_mod.Query{ .root = .{ .u64_point_range = .{ .field = 1, .min = &.{ 0, 0 }, .max = &.{ 2, 2 } } } };
    const new_point = search_mod.Query{ .root = .{ .u64_point_range = .{ .field = 1, .min = &.{ 8, 8 }, .max = &.{ 10, 10 } } } };
    try std.testing.expectEqual(@as(u64, 2), try current.count(arena, old_point));
    try std.testing.expectEqual(@as(u64, 1), try current.count(arena, new_point));
    const crossing = search_mod.Query{ .root = .{ .geo_box = .{ .field = 2, .min_lat = -1, .max_lat = 1, .min_lon = 170, .max_lon = -170 } } };
    try std.testing.expectEqual(@as(u64, 1), try current.count(arena, crossing));
    try std.testing.expectEqual(@as(u32, 3), try current.segments[0].liveVectorCount(3));
    for ([_]@FieldType(vector_index.Options, "mode"){ .exact, .ann }) |mode| {
        const found = try current.vectorSearch(arena, 3, .{ .dense = &.{ 1, 0 } }, 4, null, .{ .mode = mode });
        try std.testing.expectEqual(@as(usize, 3), found.hits.len);
        for (found.hits) |hit| try std.testing.expect(hit.doc_id != 3);
        const filtered = try current.vectorSearch(arena, 3, .{ .dense = &.{ 1, 0 } }, 4, new_json, .{ .mode = mode });
        try std.testing.expectEqual(@as(usize, 1), filtered.hits.len);
        try std.testing.expectEqual(@as(u32, 0), filtered.hits[0].doc_id);
    }
}

test "RAM snapshot retains backing after every input owner closes" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    const snapshot = blk: {
        var schema = Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "number", .type = .u64, .multi_valued = true, .filter_index = true });
        var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "1" }} });
        try writer.commit();
        var original = try writer.reader();
        defer original.deinit();
        const base = try original.captureBase();
        defer base.release();
        const empty = try image_mod.ValueImage.empty(a, base);
        defer empty.release();
        const live = try image_mod.LiveImage.baseLiveness(a, base);
        defer live.release();
        const row = try @import("../../values/prepared_row.zig").PreparedRow.prepare(a, base.schemaBinding(), 0, &.{
            .{ .field = 0, .value = .{ .u64 = 9 } },
            .{ .field = 0, .value = .{ .u64 = 7 } },
        });
        defer row.release();
        const values = try empty.withRows(a, &.{.{ .address = .{ .segment = 0, .doc = 0 }, .field = 0, .row = row }});
        defer values.release();
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "2" }} });
        try writer.commit();
        var different = try writer.reader();
        defer different.deinit();
        const other = try different.captureBase();
        defer other.release();
        try std.testing.expectError(error.BaseMismatch, Snapshot.derive(a, other, values, live));
        break :blk try Snapshot.derive(a, base, values, live);
    };
    defer snapshot.release();
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const current = snapshot.reader();
    try std.testing.expectEqual(@as(u64, 1), try current.count(memory.allocator(), .{ .root = .{ .range = .{ .field = 0, .min = 7, .max = 9 } } }));
    const stats = try current.aggregateStats(a, .{ .root = .match_all }, 0, .{});
    try std.testing.expectEqual(@as(u64, 2), stats.count);
    try std.testing.expectEqual(@as(u128, 16), stats.sum.unsigned);
}

test "prepared membership filters RAM snapshots before count sort aggregation page and vector TopK" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "number", .type = .u64, .filter_index = true });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .dot });
    var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..130) |i| {
        var bytes: [24]u8 = undefined;
        try writer.addEncodedDocument(.{
            .fields = &.{ .{ .field_id = 0, .value = try std.fmt.bufPrint(&bytes, "{d}", .{i}) }, .{ .field_id = 1, .value = if (i % 2 == 0) "alpha" else "alpha alpha" } },
            .vectors = &.{.{ .field_id = 2, .values = &.{ @as(f32, @floatFromInt(i)), 1 } }},
        });
        if (i == 64) try writer.commit();
    }
    try writer.commit();
    var original = try writer.reader();
    defer original.deinit();
    try std.testing.expectEqual(@as(usize, 2), original.segments.len);
    const base = try original.captureBase();
    defer base.release();
    const empty = try image_mod.ValueImage.empty(a, base);
    defer empty.release();
    const living = try image_mod.LiveImage.baseLiveness(a, base);
    defer living.release();
    const row = try @import("../../values/prepared_row.zig").PreparedRow.prepare(a, base.schemaBinding(), 0, &.{.{ .field = 0, .value = .{ .u64 = 1000 } }});
    defer row.release();
    const changed = try empty.withRows(a, &.{.{ .address = .{ .segment = 0, .doc = 1 }, .field = 0, .row = row }});
    defer changed.release();
    const deleted = try living.withLiveness(a, &.{.{ .address = .{ .segment = 0, .doc = 63 }, .live = false }});
    defer deleted.release();
    const snapshot = try Snapshot.derive(a, base, changed, deleted);
    defer snapshot.release();
    const reader = snapshot.reader();
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const arena = memory.allocator();
    const all = search_mod.Query{ .root = .match_all };
    const lexical = search_mod.Query{ .root = .{ .term = .{ .field = 1, .term = "alpha" } } };
    for ([_]bool{ false, true }) |dense| {
        var bitmap: [9]u8 = @splat(0);
        bitmap[0] = 2;
        bitmap[7] = 128;
        bitmap[8] = 1;
        var domain: ?membership_mod.OwnedDomain = try membership_mod.OwnedDomain.create(a, &.{
            .{ .docs = 65, .values = if (dense) .{ .dense = &bitmap } else .{ .ids = &.{ 1, 63, 64 } } },
            .{ .docs = 65, .values = .{ .ids = &.{ 2, 63 } } },
        });
        defer if (domain) |*owned| owned.deinit();
        const membership = try reader.adoptMembership(a, &domain);
        var caller_owns_membership = true;
        defer if (caller_owns_membership) membership.release();
        try std.testing.expect(domain == null);
        try std.testing.expectError(error.StaleMembership, original.prepareWithMembership(a, all, membership));
        try std.testing.expectError(error.InvalidQuery, reader.prepare(a, .{ .root = .{ .prepared_membership = membership } }));
        var query = try reader.prepareWithMembership(a, all, membership);
        defer query.deinit();
        try std.testing.expectEqual(@as(u64, 4), try reader.countPrepared(arena, &query));
        const stats = try reader.aggregateStatsPrepared(a, &query, 0, .{});
        try std.testing.expectEqual(@as(u128, 1259), stats.sum.unsigned);
        const sorts = [_]search_mod.SortSpec{.{ .field = 0, .desc = true }};
        const first = try reader.searchPagePrepared(arena, &query, &sorts, 1, null);
        try std.testing.expectEqual(@as(u32, 1), first.hits[0].doc_id);
        const second = try reader.searchPagePrepared(arena, &query, &sorts, 1, first.next);
        try std.testing.expectEqual(@as(u32, 1), second.hits[0].segment_ord);
        try std.testing.expectEqual(@as(u32, 63), second.hits[0].doc_id);
        var selected = try reader.prepareWithMembership(a, lexical, membership);
        defer selected.deinit();
        const all_hits = try reader.search(arena, lexical, 130);
        const hits = try reader.searchPrepared(arena, &selected, 130);
        var at: usize = 0;
        for (all_hits) |hit| {
            const accepted = if (hit.segment_ord == 0) hit.doc_id == 1 or hit.doc_id == 64 else hit.doc_id == 2 or hit.doc_id == 63;
            if (accepted) {
                try std.testing.expectEqualDeep(hit, hits[at]);
                at += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 4), at);
        for ([_]@FieldType(vector_index.Options, "mode"){ .exact, .ann }) |mode| {
            const found = try reader.vectorSearchPrepared(arena, 2, .{ .dense = &.{ 1, 0 } }, 1, &query, .{ .mode = mode });
            try std.testing.expectEqual(@as(usize, 1), found.hits.len);
            try std.testing.expectEqual(@as(u32, 1), found.hits[0].segment_ord);
            try std.testing.expectEqual(@as(u32, 63), found.hits[0].doc_id);
        }
        const Case = struct {
            fn run(allocator: Allocator, current: *const IndexReader, set: *const membership_mod.PreparedMembership) !void {
                var prepared = try current.prepareWithMembership(allocator, .{ .root = .match_all }, set);
                defer prepared.deinit();
            }
        };
        if (!dense) try allocation_test_mod.checkAllFailures(a, Case.run, .{ reader, membership });
        var high = try reader.prepareWithMembership(a, .{ .root = .{ .range = .{ .field = 0, .min = 900, .max = 1100 } } }, membership);
        defer high.deinit();
        try std.testing.expectEqual(@as(u64, 1), try reader.countPrepared(arena, &high));
        const filtered = try reader.vectorSearchPrepared(arena, 2, .{ .dense = &.{ 1, 0 } }, 1, &high, .{ .mode = .exact });
        try std.testing.expectEqual(@as(u32, 0), filtered.hits[0].segment_ord);
        try std.testing.expectEqual(@as(u32, 1), filtered.hits[0].doc_id);
        membership.release();
        caller_owns_membership = false;
        try std.testing.expectEqual(@as(u64, 4), try reader.countPrepared(arena, &query));
    }
    var none: ?membership_mod.OwnedDomain = try membership_mod.OwnedDomain.create(a, &.{ .{ .docs = 65, .values = .{ .ids = &.{} } }, .{ .docs = 65, .values = .{ .ids = &.{} } } });
    defer if (none) |*owned| owned.deinit();
    const member = try reader.adoptMembership(a, &none);
    defer member.release();
    var zero = try reader.prepareWithMembership(a, all, member);
    defer zero.deinit();
    try std.testing.expectEqual(@as(u64, 0), try reader.countPrepared(arena, &zero));
    try std.testing.expectEqual(@as(u64, 129), try reader.count(arena, all));
}
