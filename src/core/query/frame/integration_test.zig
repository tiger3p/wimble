const std = @import("std");
const zs = @import("../../root.zig");
const api = @import("api.zig");
const m = api.model;
const A = std.mem.Allocator;
const TestIndex = @import("../../testing/index.zig").Index;
const execution = @import("../../runtime/execution.zig");

test "typed frame native local wide order aggregates after and independent owners" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "price", .type = .u64 });
    var writer = try zs.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for ([_][]const u8{ "z", "a", "b", "c" }, [_][]const u8{ "1", "2", "3", "4" }) |key, price| try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = key }, .{ .field_id = 1, .value = price } } });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    const rows = [_]m.values.Row{
        .{ .values = &.{.{ .signed = (@as(i128, 1) << 100) + 4 }} },
        .{ .values = &.{.{ .signed = (@as(i128, 1) << 100) + 3 }} },
        .{ .values = &.{.{ .signed = (@as(i128, 1) << 100) + 2 }} },
        .{},
    };
    var raw: ?api.OwnedColumnSet = try api.OwnedColumnSet.create(a, &addresses, &.{.{ .slot = 0, .type = .{ .kind = .integer }, .rows = &rows }});
    defer if (raw) |*r| r.deinit();
    const columns = try api.PreparedColumns.adopt(a, &reader, &raw);
    var query = try reader.prepare(a, .{ .root = .match_all });
    const local = m.Binding{ .value = .{ .local = 0 } };
    const tie = try api.PreparedTieOrder.prepare(a, &reader, .{ .namespace = "menu", .key = .{ .value = .{ .native = .{ .field = 0 } } }, .domain = &addresses }, null);
    defer tie.release();
    const frame = try api.ExecutionFrame.prepare(a, &reader, .{ .source = .{ .query = &query }, .score_context = @splat(0), .columns = columns, .order = &.{.{ .key = .{ .value = local } }}, .tie = tie });
    defer frame.release();
    columns.release();
    query.deinit();
    var scope = execution.Scope{ .cancelled = null, .max_work = 100000 };
    var first = try api.collect(&reader, frame, .{ .limit = 2, .exact_count = true, .aggregates = &.{ .{ .kind = .sum, .binding = local }, .{ .kind = .avg, .binding = local } }, .projection = &.{.{ .value = .{ .native = .{ .field = 1 } } }} }, null, a, a, &scope);
    defer first.deinit();
    try std.testing.expectEqual(@as(?u64, 4), first.total_hits);
    try std.testing.expectEqual(@as(u32, 2), first.entries[0].hit.doc_id);
    try std.testing.expectEqual(@as(u32, 1), first.entries[1].hit.doc_id);
    try std.testing.expectEqual(@as(u64, 3), first.entries[0].projection[0].?.unsigned);
    try std.testing.expectEqual((@as(i128, 1) << 100) * 3 + 9, first.aggregates[0].sum.?.signed);
    try std.testing.expectEqual(@as(u64, 1), first.aggregates[0].missing);
    const last = first.entries[first.entries.len - 1];
    const after = try api.PreparedAfterKey.prepare(a, frame, last.values, first.namespace, last.key);
    defer after.deinit();
    var second = try api.collect(&reader, frame, .{ .limit = 5, .exact_count = true, .matched_addresses = true }, after, a, a, &scope);
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 2), second.entries.len);
    try std.testing.expectEqualSlices(m.Address, &addresses, second.matched_addresses);
    try std.testing.expectEqual(@as(u32, 0), second.entries[0].hit.doc_id);
    try std.testing.expectEqual(@as(u32, 3), second.entries[1].hit.doc_id);
}

const Fixture = struct {
    index: TestIndex,
    reader: zs.IndexReader,
    fn init() !Fixture {
        return initWithIndexedKeys(true);
    }
    fn initWithIndexedKeys(indexed: bool) !Fixture {
        const a = std.testing.allocator;
        var index = try TestIndex.init();
        errdefer index.deinit();
        var schema = zs.schema.Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "key", .type = .string, .fast = true, .indexed = indexed });
        _ = try schema.addField(.{ .name = "price", .type = .u64 });
        _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .dot });
        _ = try schema.addField(.{ .name = "sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot, .sparse_modifier = .idf });
        var writer = try zs.IndexWriter.create(a, std.testing.io, index.path(), &schema);
        defer writer.deinit();
        for ([_][]const u8{ "z", "b", "a", "c" }, [_][]const u8{ "1", "2", "3", "4" }) |key, price| {
            try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = key }, .{ .field_id = 1, .value = price }, .{ .field_id = 2, .value = "[1,0]" }, .{ .field_id = 3, .value = "{\"indices\":[1],\"values\":[1]}" } } });
        }
        try writer.commit();
        return .{ .index = index, .reader = try zs.IndexReader.open(a, std.testing.io, index.path()) };
    }
    fn deinit(self: *Fixture) void {
        self.reader.deinit();
        self.index.deinit();
    }
};
const addresses = [_]m.Address{ .{ .segment = 0, .doc = 0 }, .{ .segment = 0, .doc = 1 }, .{ .segment = 0, .doc = 2 }, .{ .segment = 0, .doc = 3 } };
fn tieFor(a: A, reader: *const zs.IndexReader, domain: []const m.Address) !*api.PreparedTieOrder {
    return api.PreparedTieOrder.prepare(a, reader, .{ .namespace = "B", .key = .{ .value = .{ .native = .{ .field = 0 } } }, .domain = domain }, null);
}

test "typed native key order bounds backing shares value snapshots and rejects changed keys" {
    const a = std.testing.allocator;
    var budget = @import("../../runtime/memory.zig").Budget{ .backing = a, .max_bytes = try api.PreparedTieOrder.nativeKeysHeapBound(0, 4, 4, 1), .refund = true };
    var retained: ?*api.PreparedTieOrder = null;
    defer if (retained) |order| order.release();
    {
        var fixture = try Fixture.initWithIndexedKeys(false);
        defer fixture.deinit();
        const reader = &fixture.reader;
        const generic = try tieFor(a, reader, &addresses);
        defer generic.release();
        const original = try api.PreparedTieOrder.prepareNativeKeys(budget.allocator(), reader, 0, "B");
        defer original.release();
        try std.testing.expect(budget.peak_bytes <= budget.max_bytes);
        try std.testing.expectEqual(generic.identity(), original.identity());
        for (addresses) |address| try std.testing.expectEqualStrings(try generic.key(address), try original.key(address));
        const images = @import("../../values/image.zig");
        const Snapshot = @import("../../index/read/query_snapshot.zig").Snapshot;
        const base = reader.native_base;
        const initial = try images.ValueImage.empty(a, base);
        defer initial.release();
        const live = try images.LiveImage.baseLiveness(a, base);
        defer live.release();
        const price = try @import("../../values/prepared_row.zig").PreparedRow.prepare(a, base.schemaBinding(), 1, &.{.{ .field = 1, .value = .{ .u64 = 91 } }});
        defer price.release();
        const changed = try initial.withRows(a, &.{.{ .address = .{ .segment = 0, .doc = 0 }, .field = 1, .row = price }});
        defer changed.release();
        const deleted = try live.withLiveness(a, &.{.{ .address = .{ .segment = 0, .doc = 1 }, .live = false }});
        defer deleted.release();
        const snapshot = try Snapshot.derive(a, base, changed, deleted);
        defer snapshot.release();
        retained = try original.rebindNativeKeys(a, snapshot.reader());
        try std.testing.expectEqual(snapshot.reader().snapshot_hash, retained.?.snapshot());
        try std.testing.expect(!std.mem.eql(u8, &original.snapshot(), &retained.?.snapshot()));
        // The key of a deleted physical row remains available as evidence;
        // the frame's liveness, not key storage, excludes it from results.
        try std.testing.expectEqualStrings("b", try retained.?.key(addresses[1]));
        var query = try snapshot.reader().prepare(a, .{ .root = .match_all });
        defer query.deinit();
        const frame = try api.ExecutionFrame.prepare(a, snapshot.reader(), .{ .source = .{ .query = &query }, .score_context = @splat(3), .tie = retained.? });
        defer frame.release();
        var scope = execution.Scope{ .cancelled = null, .max_work = 100000 };
        try std.testing.expectEqual(@as(u64, 4), reader.numDocs());
        try std.testing.expectEqual(@as(u64, 3), snapshot.reader().numDocs());
        var found = try api.collect(snapshot.reader(), frame, .{ .limit = 2, .exact_count = true }, null, a, a, &scope);
        defer found.deinit();
        try std.testing.expectEqual(@as(?u64, 3), found.total_hits);
        try std.testing.expectEqual(@as(usize, 2), found.entries.len);
        try std.testing.expectEqualStrings("a", found.entries[0].key);
        try std.testing.expectEqualStrings("c", found.entries[1].key);
        for (found.entries) |entry| try std.testing.expectEqual(@as(f32, 1), entry.hit.score);
        const new_key = try @import("../../values/prepared_row.zig").PreparedRow.prepare(a, base.schemaBinding(), 0, &.{.{ .field = 0, .value = .{ .string = "different" } }});
        defer new_key.release();
        const key_changed = try initial.withRows(a, &.{.{ .address = .{ .segment = 0, .doc = 0 }, .field = 0, .row = new_key }});
        defer key_changed.release();
        const invalid = try Snapshot.derive(a, base, key_changed, live);
        defer invalid.release();
        try std.testing.expectError(error.StaleTie, original.rebindNativeKeys(a, invalid.reader()));
    }
    try std.testing.expectEqualStrings("a", try retained.?.key(addresses[2]));
    retained.?.release();
    retained = null;
    try std.testing.expectEqual(@as(usize, 0), budget.requested);
}

test "typed native key order rejects duplicate opaque binary keys before sharing" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .binary, .fast = true, .indexed = false });
    var writer = try zs.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    for (0..2) |_| try writer.addDocument(.{ .fields = &.{.{ .field = 0, .value = .{ .binary = &.{ 0xff, 0 } } }} });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    try std.testing.expectError(error.InvalidTieOrder, api.PreparedTieOrder.prepareNativeKeys(a, &reader, 0, "binary"));
}

test "typed frame candidates expressions multi predicates terms and chunk after" {
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    const value_rows = [_]m.values.Row{
        .{ .values = &.{ .{ .unsigned = 9 }, .{ .unsigned = 1 }, .{ .unsigned = 1 } } },
        .{ .values = &.{ .{ .unsigned = 3 }, .{ .unsigned = 5 } } },
        .{ .values = &.{.{ .unsigned = 2 }} },
        .{},
    };
    var raw: ?api.OwnedColumnSet = try api.OwnedColumnSet.create(a, &addresses, &.{.{ .slot = 0, .type = .{ .kind = .u64, .multi = true }, .rows = &value_rows }});
    defer if (raw) |*r| r.deinit();
    const columns = try api.PreparedColumns.adopt(a, &f.reader, &raw);
    defer columns.release();
    var raw_rows: ?api.OwnedRows = try api.OwnedRows.create(a, &addresses, &.{ 7, 7, 7, 7 });
    defer if (raw_rows) |*r| r.deinit();
    const rows = try api.CandidateRows.adopt(a, &f.reader, @splat(1), @splat(2), &raw_rows);
    defer rows.release();
    const tie = try tieFor(a, &f.reader, &addresses);
    defer tie.release();
    const input = m.FrameInputs{ .source = .{ .rows = rows }, .score_context = @splat(2), .columns = columns, .expressions = &.{ .{ .value = .{ .value = .{ .local = 0 }, .selector = .middle_max } }, .{ .constant = .{ .type = .{ .kind = .integer }, .value = .{ .signed = 10 } } }, .{ .arithmetic = .{ .op = .add, .left = 0, .right = 1 } } }, .predicates = &.{ .{ .exists = .{ .value = .{ .local = 0 } } }, .{ .compare = .{ .left = .{ .value = .{ .computed = 2 } }, .right = .{ .signed = 11 }, .op = .ge } }, .{ .conjunction = .{ .left = 0, .right = 1 } } }, .order = &.{.{ .key = .{ .value = .{ .value = .{ .computed = 2 } } }, .desc = true }}, .tie = tie };
    const frame = try api.ExecutionFrame.prepare(a, &f.reader, input);
    defer frame.release();
    var scope = execution.Scope{ .cancelled = null, .max_work = 100000 };
    var result = try api.collect(&f.reader, frame, .{ .limit = 1, .exact_count = true, .matched_addresses = true, .aggregates = &.{ .{ .kind = .sum, .binding = .{ .value = .{ .local = 0 } }, .population = .all_values }, .{ .kind = .terms, .binding = .{ .value = .{ .local = 0 } }, .population = .all_values } } }, null, a, a, &scope);
    defer result.deinit();
    try std.testing.expectEqual(@as(?u64, 3), result.total_hits);
    try std.testing.expectEqualSlices(m.Address, addresses[0..3], result.matched_addresses);
    try std.testing.expectEqual(@as(u32, 1), result.entries[0].hit.doc_id);
    try std.testing.expectEqual(@as(i128, 15), result.entries[0].values[0].?.signed);
    try std.testing.expectEqual(@as(u128, 21), result.aggregates[0].sum.?.unsigned);
    try std.testing.expectEqual(@as(usize, 5), result.aggregates[1].terms.len);
    try std.testing.expectEqual(@as(u64, 1), result.aggregates[1].terms[0].documents);
    var no_selector = input;
    no_selector.order = &.{.{ .key = .{ .value = .{ .value = .{ .local = 0 } } } }};
    try std.testing.expectError(error.SelectorRequired, api.ExecutionFrame.prepare(a, &f.reader, no_selector));
    var wrong_context = input;
    wrong_context.score_context = @splat(3);
    try std.testing.expectError(error.StaleCandidates, api.ExecutionFrame.prepare(a, &f.reader, wrong_context));
    var chunk_raw: ?api.OwnedColumnSet = try api.OwnedColumnSet.create(a, addresses[2..], &.{.{ .slot = 0, .type = .{ .kind = .u64, .multi = true }, .rows = value_rows[2..] }});
    defer if (chunk_raw) |*r| r.deinit();
    const chunk_columns = try api.PreparedColumns.adopt(a, &f.reader, &chunk_raw);
    defer chunk_columns.release();
    var chunk_source: ?api.OwnedRows = try api.OwnedRows.create(a, addresses[2..], &.{ 7, 7 });
    defer if (chunk_source) |*r| r.deinit();
    const chunk_rows = try api.CandidateRows.adopt(a, &f.reader, @splat(1), @splat(2), &chunk_source);
    defer chunk_rows.release();
    var chunk_input = input;
    chunk_input.source = .{ .rows = chunk_rows };
    chunk_input.columns = chunk_columns;
    const chunk_frame = try api.ExecutionFrame.prepare(a, &f.reader, chunk_input);
    defer chunk_frame.release();
    const after = try api.PreparedAfterKey.prepare(a, chunk_frame, result.entries[0].values, result.namespace, result.entries[0].key);
    defer after.deinit();
    var page = try api.collect(&f.reader, chunk_frame, .{ .limit = 5, .exact_count = true, .matched_addresses = true }, after, a, a, &scope);
    defer page.deinit();
    try std.testing.expectEqual(@as(usize, 1), page.entries.len);
    try std.testing.expectEqual(@as(u32, 2), page.entries[0].hit.doc_id);
    try std.testing.expectEqualSlices(m.Address, addresses[2..3], page.matched_addresses);
}

test "typed frame vector dense and global sparse keep canonical tie before K" {
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    const tie = try tieFor(a, &f.reader, &addresses);
    defer tie.release();
    for (0..2) |mode| {
        const vector = if (mode == 0) try api.PreparedVectorQuery.prepare(a, &f.reader, .{ .local = .{ .field = 2, .query = .{ .nearest = .{ .dense = &.{ 1, 0 } } } } }, .{}) else blk: {
            const sparse = try zs.PreparedSparseQuery.create(a, f.reader.native_base.schemaBinding(), 3, .{ .nearest = .{ .sparse = .{ .indices = &.{1}, .values = &.{1} } } }, .{ .binding = @splat(4), .documents = 4, .dimensions = &.{.{ .dimension = 1, .documents = 4 }} }, .{});
            defer sparse.destroy();
            break :blk try api.PreparedVectorQuery.prepare(a, &f.reader, .{ .global_sparse = sparse }, .{});
        };
        const frame = try api.ExecutionFrame.prepare(a, &f.reader, .{ .source = .{ .vector = vector }, .score_context = @splat(0), .order = &.{.{ .key = .score, .desc = true }}, .tie = tie });
        defer frame.release();
        vector.release();
        var scope = execution.Scope{ .cancelled = null, .max_work = 100000 };
        var result = try api.collect(&f.reader, frame, .{ .limit = 2, .exact_count = true }, null, a, a, &scope);
        defer result.deinit();
        try std.testing.expectEqual(@as(?u64, 4), result.total_hits);
        try std.testing.expectEqualStrings("a", result.entries[0].key);
        try std.testing.expectEqualStrings("b", result.entries[1].key);
        const after = try api.PreparedAfterKey.prepare(a, frame, result.entries[1].values, result.namespace, result.entries[1].key);
        defer after.deinit();
        var page = try api.collect(&f.reader, frame, .{ .limit = 2 }, after, a, a, &scope);
        defer page.deinit();
        try std.testing.expectEqualStrings("c", page.entries[0].key);
        try std.testing.expectEqualStrings("z", page.entries[1].key);
    }
}

test "typed frame failure ownership cancellation and reader independent destruction" {
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.index.deinit();
    // Reader lifetime is ended explicitly before frame, after and result teardown.
    var reader_live = true;
    defer if (reader_live) f.reader.deinit();
    const query = try f.reader.prepare(a, .{ .root = .match_all });
    var retained_query = query;
    defer retained_query.deinit();
    const tie = try tieFor(a, &f.reader, &addresses);
    defer tie.release();
    const input = m.FrameInputs{ .source = .{ .query = &retained_query }, .score_context = @splat(0), .order = &.{.{ .key = .{ .value = .{ .value = .{ .native = .{ .field = 1 } } } } }}, .tie = tie };
    const Failure = struct {
        fn run(allocator: A, reader: *const zs.IndexReader, inputs: m.FrameInputs) !void {
            const vector = try api.PreparedVectorQuery.prepare(allocator, reader, .{ .local = .{ .field = 2, .query = .{ .nearest = .{ .dense = &.{ 1, 0 } } } } }, .{});
            defer vector.release();
            const frame = try api.ExecutionFrame.prepare(allocator, reader, inputs);
            defer frame.release();
            var scope = execution.Scope{ .cancelled = null, .max_work = 100000 };
            var result = try api.collect(reader, frame, .{ .limit = 2, .matched_addresses = true, .aggregates = &.{.{ .kind = .terms, .binding = .{ .value = .{ .native = .{ .field = 0 } } } }} }, null, allocator, allocator, &scope);
            defer result.deinit();
            const after = try api.PreparedAfterKey.prepare(allocator, frame, result.entries[0].values, result.namespace, result.entries[0].key);
            defer after.deinit();
        }
    };
    try @import("../../testing/allocations.zig").checkAllFailures(a, Failure.run, .{ &f.reader, input });
    const frame = try api.ExecutionFrame.prepare(a, &f.reader, input);
    var cancelled = std.atomic.Value(bool).init(true);
    var scope = execution.Scope{ .cancelled = &cancelled, .max_work = 100000 };
    try std.testing.expectError(error.SearchCancelled, api.collect(&f.reader, frame, .{ .limit = 2 }, null, a, a, &scope));
    cancelled.store(false, .release);
    var result = try api.collect(&f.reader, frame, .{ .limit = 2 }, null, a, a, &scope);
    defer result.deinit();
    const after = try api.PreparedAfterKey.prepare(a, frame, result.entries[0].values, result.namespace, result.entries[0].key);
    defer after.deinit();
    f.reader.deinit();
    reader_live = false;
    frame.release();
    try std.testing.expectEqualStrings("z", result.entries[0].key);
}

test "typed frame raw adoption errors keep input and reject invalid domains" {
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    const duplicate = [_]m.Address{ addresses[0], addresses[0] };
    var raw_rows: ?api.OwnedRows = try api.OwnedRows.create(a, &duplicate, null);
    defer if (raw_rows) |*r| r.deinit();
    try std.testing.expectError(error.InvalidCandidates, api.CandidateRows.adopt(a, &f.reader, @splat(0), @splat(0), &raw_rows));
    try std.testing.expect(raw_rows != null);
    var raw: ?api.OwnedColumnSet = try api.OwnedColumnSet.create(a, &addresses, &.{.{ .slot = 0, .type = .{ .kind = .u64 }, .rows = &.{.{ .values = &.{.{ .signed = 1 }} }} }});
    defer if (raw) |*r| r.deinit();
    try std.testing.expectError(error.InvalidColumns, api.PreparedColumns.adopt(a, &f.reader, &raw));
    try std.testing.expect(raw != null);
    var valid: ?api.OwnedColumnSet = try api.OwnedColumnSet.create(a, addresses[0..1], &.{.{ .slot = 0, .type = .{ .kind = .u64 }, .rows = &.{.{ .values = &.{.{ .unsigned = 1 }} }} }});
    defer if (valid) |*r| r.deinit();
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, api.PreparedColumns.adopt(failing.allocator(), &f.reader, &valid));
    try std.testing.expect(valid != null);
    const vector_input = api.PreparedVectorQuery.Input{ .local = .{ .field = 2, .query = .{ .nearest = .{ .dense = &.{ 1, 0 } } } } };
    try std.testing.expectError(error.QueryTooComplex, api.PreparedVectorQuery.prepare(a, &f.reader, vector_input, .{ .max_workspace_bytes = 1 }));
    try std.testing.expectError(error.QueryTooComplex, api.PreparedVectorQuery.prepare(a, &f.reader, vector_input, .{ .max_work = 0 }));
}

test "typed frame float expression cancellation precision and missing coverage" {
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    const tie = try tieFor(a, &f.reader, &addresses);
    defer tie.release();
    var query = try f.reader.prepare(a, .{ .root = .match_all });
    defer query.deinit();
    const input = m.FrameInputs{ .source = .{ .query = &query }, .score_context = @splat(0), .tie = tie, .expressions = &.{ .{ .constant = .{ .type = .{ .kind = .real }, .value = .{ .real = 0x1p80 } } }, .{ .constant = .{ .type = .{ .kind = .real }, .value = .{ .real = 1 } } }, .{ .arithmetic = .{ .op = .add, .left = 0, .right = 1 } } }, .order = &.{.{ .key = .{ .value = .{ .value = .{ .computed = 2 } } } }} };
    const frame = try api.ExecutionFrame.prepare(a, &f.reader, input);
    defer frame.release();
    var scope = execution.Scope{ .cancelled = null, .max_work = 100000 };
    var result = try api.collect(&f.reader, frame, .{ .limit = 2 }, null, a, a, &scope);
    defer result.deinit();
    try std.testing.expectEqual(@as(f128, 0x1p80 + 1), result.entries[0].values[0].?.real);
    try std.testing.expectEqualStrings("a", result.entries[0].key);
    try std.testing.expectError(error.NumericPrecisionLoss, (m.Scalar{ .signed = (@as(i128, 1) << 120) + 1 }).number());
    var raw: ?api.OwnedColumnSet = try api.OwnedColumnSet.create(a, addresses[0..1], &.{.{ .slot = 0, .type = .{ .kind = .real }, .rows = &.{.{ .values = &.{.{ .real = 1 }} }} }});
    defer if (raw) |*r| r.deinit();
    const columns = try api.PreparedColumns.adopt(a, &f.reader, &raw);
    defer columns.release();
    const incomplete = try api.ExecutionFrame.prepare(a, &f.reader, .{ .source = .{ .query = &query }, .score_context = @splat(0), .columns = columns, .order = &.{.{ .key = .{ .value = .{ .value = .{ .local = 0 } } } }}, .tie = tie });
    defer incomplete.release();
    try std.testing.expectError(error.UnpreparedValue, api.collect(&f.reader, incomplete, .{ .limit = 2 }, null, a, a, &scope));
    var changed = input;
    changed.order = &.{.{ .key = .{ .value = .{ .value = .{ .computed = 2 } } }, .desc = true }};
    const changed_frame = try api.ExecutionFrame.prepare(a, &f.reader, changed);
    defer changed_frame.release();
    const after = try api.PreparedAfterKey.prepare(a, frame, result.entries[0].values, result.namespace, result.entries[0].key);
    defer after.deinit();
    try std.testing.expectError(error.InvalidAfterKey, api.collect(&f.reader, changed_frame, .{ .limit = 2 }, after, a, a, &scope));
}

test "typed after key owns final arena chunks and unwinds allocation failure" {
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    var query = try f.reader.prepare(a, .{ .root = .match_all });
    defer query.deinit();
    const tie = try api.PreparedTieOrder.prepare(a, &f.reader, .{ .namespace = "menu", .key = .{ .value = .{ .native = .{ .field = 0 } } }, .domain = &addresses }, null);
    defer tie.release();
    const frame = try api.ExecutionFrame.prepare(a, &f.reader, .{ .source = .{ .query = &query }, .score_context = @splat(0), .tie = tie });
    defer frame.release();
    try std.testing.checkAllAllocationFailures(a, struct {
        fn run(allocator: A, prepared: *const api.ExecutionFrame) !void {
            const after = try api.PreparedAfterKey.prepare(allocator, prepared, &.{}, "menu", "a");
            defer after.deinit();
            try std.testing.expectEqualStrings("menu", after.borrow().namespace);
            try std.testing.expectEqualStrings("a", after.borrow().key);
        }
    }.run, .{frame});
}

test "typed frame native vector window canonical ties and sparse zero population" {
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    const tie = try tieFor(a, &f.reader, &addresses);
    defer tie.release();
    var query = try f.reader.prepare(a, .{ .root = .match_all });
    defer query.deinit();
    for (0..3) |mode| {
        const input: api.PreparedVectorQuery.Input = if (mode == 0)
            .{ .local = .{ .field = 2, .query = .{ .nearest = .{ .dense = &.{ 1, 0 } } } } }
        else
            .{ .local = .{ .field = 3, .query = .{ .nearest = .{ .sparse = .{ .indices = if (mode == 1) &.{1} else &.{2}, .values = &.{1} } } } } };
        const vector = try api.PreparedVectorQuery.prepare(a, &f.reader, input, .{});
        defer vector.release();
        const result = try api.vectorWindow(&f.reader, vector, &query, tie, 2, .{ .mode = .exact }, a, a);
        defer a.free(result.hits);
        try std.testing.expectEqual(@as(usize, 2), result.hits.len);
        try std.testing.expectEqual(@as(u32, 2), result.hits[0].doc_id);
        try std.testing.expectEqual(@as(u32, 1), result.hits[1].doc_id);
        if (mode == 2) try std.testing.expectEqual(@as(f32, 0), result.hits[0].score);
        if (mode == 0) {
            const ann = try api.vectorWindow(&f.reader, vector, &query, tie, 2, .{ .mode = .ann, .ef_search = 4 }, a, a);
            defer a.free(ann.hits);
            try std.testing.expectEqualSlices(@import("../model.zig").Hit, result.hits, ann.hits);
            try std.testing.expect(ann.stats.ann_segments > 0);
            const incomplete = try tieFor(a, &f.reader, addresses[0..1]);
            defer incomplete.release();
            try std.testing.expectError(error.UnpreparedTie, api.vectorWindow(&f.reader, vector, &query, incomplete, 2, .{ .mode = .exact }, a, a));
        }
        var cancelled = std.atomic.Value(bool).init(true);
        try std.testing.expectError(error.SearchCancelled, api.vectorWindow(&f.reader, vector, &query, tie, 2, .{ .cancelled = &cancelled }, a, a));
        try std.testing.expectError(error.QueryTooComplex, api.vectorWindow(&f.reader, vector, &query, tie, 2, .{ .max_work = 0 }, a, a));
    }
    var domain: ?@import("../membership.zig").OwnedDomain = try @import("../membership.zig").OwnedDomain.create(a, &.{.{ .docs = 4, .values = .{ .ids = &.{1} } }});
    defer if (domain) |*d| d.deinit();
    const membership = try m.PreparedMembership.adopt(a, &f.reader, &domain);
    defer membership.release();
    var filtered = try f.reader.prepareWith(a, .{ .root = .match_all }, .{ .membership = membership });
    defer filtered.deinit();
    const vector = try api.PreparedVectorQuery.prepare(a, &f.reader, .{ .local = .{ .field = 2, .query = .{ .nearest = .{ .dense = &.{ 1, 0 } } } } }, .{});
    defer vector.release();
    const selected = try api.vectorWindow(&f.reader, vector, &filtered, tie, 2, .{ .mode = .exact }, a, a);
    defer a.free(selected.hits);
    try std.testing.expectEqual(@as(usize, 1), selected.hits.len);
    try std.testing.expectEqual(@as(u32, 1), selected.hits[0].doc_id);
}

test "typed frame unary wide precision missing and overflow" {
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    var query = try f.reader.prepare(a, .{ .root = .match_all });
    defer query.deinit();
    const tie = try tieFor(a, &f.reader, &addresses);
    defer tie.release();
    const expressions = [_]m.Expression{
        .{ .constant = .{ .type = .{ .kind = .integer }, .value = .{ .signed = -((@as(i128, 1) << 100) + 1) } } },
        .{ .unary = .{ .op = .abs, .input = 0 } },
        .{ .unary = .{ .op = .negate, .input = 1 } },
        .{ .constant = .{ .type = .{ .kind = .real }, .value = .{ .real = -(0x1p80 + 1) } } },
        .{ .unary = .{ .op = .abs, .input = 3 } },
        .{ .constant = .{ .type = .{ .kind = .integer }, .value = null } },
        .{ .unary = .{ .op = .abs, .input = 5 } },
    };
    const frame = try api.ExecutionFrame.prepare(a, &f.reader, .{ .source = .{ .query = &query }, .score_context = @splat(0), .tie = tie, .expressions = &expressions });
    defer frame.release();
    var scope = execution.Scope{ .cancelled = null, .max_work = 100000 };
    var result = try api.collect(&f.reader, frame, .{ .limit = 1, .projection = &.{ .{ .value = .{ .computed = 1 } }, .{ .value = .{ .computed = 2 } }, .{ .value = .{ .computed = 4 } }, .{ .value = .{ .computed = 6 } } } }, null, a, a, &scope);
    defer result.deinit();
    const v = result.entries[0].projection;
    try std.testing.expectEqual((@as(i128, 1) << 100) + 1, v[0].?.signed);
    try std.testing.expectEqual(-((@as(i128, 1) << 100) + 1), v[1].?.signed);
    try std.testing.expectEqual(@as(f128, 0x1p80 + 1), v[2].?.real);
    try std.testing.expect(v[3] == null);
    for ([_]@FieldType(@FieldType(m.Expression, "unary"), "op"){ .negate, .abs }) |op| {
        const overflow = try api.ExecutionFrame.prepare(a, &f.reader, .{ .source = .{ .query = &query }, .score_context = @splat(0), .tie = tie, .expressions = &.{ .{ .constant = .{ .type = .{ .kind = .integer }, .value = .{ .signed = std.math.minInt(i128) } } }, .{ .unary = .{ .op = op, .input = 0 } } } });
        defer overflow.release();
        try std.testing.expectError(error.NumericOverflow, api.collect(&f.reader, overflow, .{ .limit = 1 }, null, a, a, &scope));
    }
}

test "typed frame computed score precedes top k and binds page identity" {
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    var query = try f.reader.prepare(a, .{ .root = .match_all });
    defer query.deinit();
    const tie = try tieFor(a, &f.reader, &addresses);
    defer tie.release();
    const expr = [_]m.Expression{ .score, .{ .value = .{ .value = .{ .native = .{ .field = 1 } } } }, .{ .arithmetic = .{ .op = .mul, .left = 0, .right = 1 } } };
    const score = m.Binding{ .value = .{ .computed = 2 } };
    var input = m.FrameInputs{ .source = .{ .query = &query }, .score_context = @splat(0), .tie = tie, .expressions = &expr, .score = score, .order = &.{.{ .key = .score, .desc = true }} };
    const frame = try api.ExecutionFrame.prepare(a, &f.reader, input);
    defer frame.release();
    var scope = execution.Scope{ .cancelled = null, .max_work = 100000 };
    var result = try api.collect(&f.reader, frame, .{ .limit = 1, .exact_count = true }, null, a, a, &scope);
    defer result.deinit();
    try std.testing.expectEqual(@as(?u64, 4), result.total_hits);
    try std.testing.expectEqualStrings("c", result.entries[0].key);
    try std.testing.expectEqual(@as(f32, 4), result.entries[0].hit.score);
    const after = try api.PreparedAfterKey.prepare(a, frame, result.entries[0].values, result.namespace, result.entries[0].key);
    defer after.deinit();
    var next = try api.collect(&f.reader, frame, .{ .limit = 1 }, after, a, a, &scope);
    defer next.deinit();
    try std.testing.expectEqualStrings("a", next.entries[0].key);
    try std.testing.expectEqual(@as(f32, 3), next.entries[0].hit.score);
    input.score = null;
    const changed = try api.ExecutionFrame.prepare(a, &f.reader, input);
    defer changed.release();
    try std.testing.expectError(error.InvalidAfterKey, api.collect(&f.reader, changed, .{ .limit = 1 }, after, a, a, &scope));
    input.expressions = &.{.{ .constant = .{ .type = .{ .kind = .real }, .value = null } }};
    input.score = .{ .value = .{ .computed = 0 } };
    const missing = try api.ExecutionFrame.prepare(a, &f.reader, input);
    defer missing.release();
    try std.testing.expectError(error.MissingScore, api.collect(&f.reader, missing, .{ .limit = 1 }, null, a, a, &scope));
}

test "typed canonical tie consumes opaque native binary keys and owns them past reader close" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .binary, .indexed = false, .fast = true });
    var writer = try zs.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    const high = [_]u8{ 0, 255 };
    const low = [_]u8{ 0, 128 };
    for ([_][]const u8{ &high, &low }) |key| try writer.addDocument(.{ .fields = &.{.{ .field = 0, .value = .{ .binary = key } }} });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, std.testing.io, fixture.path());
    var reader_live = true;
    defer if (reader_live) reader.deinit();
    const domain = [_]m.Address{ .{ .segment = 0, .doc = 0 }, .{ .segment = 0, .doc = 1 } };
    const tie = try api.PreparedTieOrder.prepare(a, &reader, .{ .namespace = "opaque", .key = .{ .value = .{ .native = .{ .field = 0 } } }, .domain = &domain }, null);
    defer tie.release();
    var query = try reader.prepare(a, .{ .root = .match_all });
    const frame = try api.ExecutionFrame.prepare(a, &reader, .{ .source = .{ .query = &query }, .score_context = @splat(0), .tie = tie });
    query.deinit();
    var scope = execution.Scope{ .cancelled = null, .max_work = 10000 };
    var result = try api.collect(&reader, frame, .{ .limit = 2 }, null, a, a, &scope);
    defer result.deinit();
    try std.testing.expectEqualSlices(u8, &low, result.entries[0].key);
    try std.testing.expectEqualSlices(u8, &high, result.entries[1].key);
    frame.release();
    const repeated = [_]m.values.Row{ .{ .values = &.{.{ .bytes = &high }} }, .{ .values = &.{.{ .bytes = &high }} } };
    var raw: ?api.OwnedColumnSet = try api.OwnedColumnSet.create(a, &domain, &.{.{ .slot = 0, .type = .{ .kind = .binary }, .rows = &repeated }});
    defer if (raw) |*r| r.deinit();
    const columns = try api.PreparedColumns.adopt(a, &reader, &raw);
    defer columns.release();
    try std.testing.expectError(error.InvalidTieOrder, api.PreparedTieOrder.prepare(a, &reader, .{ .namespace = "opaque", .key = .{ .value = .{ .local = 0 } }, .domain = &domain }, columns));
    reader.deinit();
    reader_live = false;
    try std.testing.expectEqualSlices(u8, &high, try tie.key(domain[0]));
}

test "typed ranked collector shares top k owns rows and delivers complete input partials" {
    const a = std.testing.allocator;
    var fixture = try Fixture.init();
    var live = true;
    defer if (live) fixture.deinit();
    const tie = try api.PreparedTieOrder.prepareNativeKeys(a, &fixture.reader, 0, "B");
    defer tie.release();
    const request = m.CollectRequest{ .limit = 1, .exact_count = true, .matched_addresses = true, .projection = &.{.{ .value = .{ .native = .{ .field = 1 } } }}, .aggregates = &.{.{ .kind = .sum, .binding = .{ .value = .{ .native = .{ .field = 1 } } } }} };
    var ranking = api.RankedCollector.init(a, request);
    defer ranking.deinit();
    const Receiver = struct {
        seen: usize = 0,
        total: u128 = 0,
        pub fn accept(self: *@This(), partial: api.Partial) !void {
            try std.testing.expectEqual(self.seen, partial.source);
            try std.testing.expectEqual(@as(u64, 1), partial.count);
            try std.testing.expectEqual(@as(usize, 1), partial.matched_addresses.len);
            var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer storage.deinit();
            const aggregates = try partial.aggregates(&storage);
            self.total += aggregates[0].sum.?.unsigned;
            self.seen += 1;
        }
    };
    var receiver: Receiver = .{};
    var scope = execution.Scope{ .cancelled = null, .max_work = 100000, .local_only = true };
    var transient = std.heap.ArenaAllocator.init(a);
    defer transient.deinit();
    for ([_][]const u8{ "z", "a" }, 0..) |text, source| {
        defer _ = transient.reset(.retain_capacity);
        var query = try fixture.reader.prepare(a, .{ .root = .{ .term = .{ .field = 0, .term = text } } });
        defer query.deinit();
        const frame = try api.ExecutionFrame.prepare(a, &fixture.reader, .{ .source = .{ .query = &query }, .score_context = @splat(7), .tie = tie });
        defer frame.release();
        try std.testing.expectEqual(@as(u64, 1), try ranking.append(&fixture.reader, frame, null, transient.allocator(), &scope, &receiver));
        if (source == 0) {
            const Stop = struct {
                pub fn accept(_: *@This(), _: api.Partial) !void {
                    return error.ConsumerStopped;
                }
            };
            var stopped = api.RankedCollector.init(a, request);
            defer stopped.deinit();
            var stop: Stop = .{};
            try std.testing.expectError(error.ConsumerStopped, stopped.append(&fixture.reader, frame, null, transient.allocator(), &scope, &stop));
            try std.testing.expectError(error.InvalidCollectionState, stopped.finishInto(a, &scope));
            const other = try api.ExecutionFrame.prepare(a, &fixture.reader, .{ .source = .{ .query = &query }, .score_context = @splat(8), .tie = tie });
            defer other.release();
            var incompatible = api.RankedCollector.init(a, request);
            defer incompatible.deinit();
            var one: Receiver = .{};
            _ = try incompatible.append(&fixture.reader, frame, null, transient.allocator(), &scope, &one);
            try std.testing.expectError(error.IncompatibleFrameReduction, incompatible.append(&fixture.reader, other, null, transient.allocator(), &scope, &one));
            try std.testing.expectError(error.InvalidCollectionState, incompatible.finishInto(a, &scope));
        }
    }
    fixture.deinit();
    live = false;
    var found = try ranking.finishInto(a, &scope);
    defer found.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), receiver.seen);
    try std.testing.expectEqual(@as(u128, 4), receiver.total);
    try std.testing.expectEqual(@as(?u64, 2), found.total_hits);
    try std.testing.expectEqual(@as(usize, 1), found.entries.len);
    try std.testing.expectEqualStrings("a", found.entries[0].key);
    try std.testing.expectEqual(@as(usize, 1), found.entries[0].source);
    try std.testing.expectEqual(@as(u64, 3), found.entries[0].projection[0].?.unsigned);
}

test "Q-EXT core expressions math, clamp, decay, short-circuit conditional, collapse, histogram, date_histogram, and cardinality" {
    const a = std.testing.allocator;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "brand", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "views", .type = .u64 });
    _ = try schema.addField(.{ .name = "price", .type = .f64 });
    _ = try schema.addField(.{ .name = "ts", .type = .date });

    var writer = try zs.IndexWriter.create(a, std.testing.io, index_fixture.path(), &schema);
    defer writer.deinit();

    // Docs with varied brands (including missing brand), views (including 0 for short-circuit), price, and dates
    const DocRow = struct { key: []const u8, brand: ?[]const u8, views: []const u8, price: []const u8, ts: []const u8 };
    const rows = [_]DocRow{
        .{ .key = "d1", .brand = "acme", .views = "0", .price = "12.5", .ts = "1700000000000" },
        .{ .key = "d2", .brand = "acme", .views = "100", .price = "17.5", .ts = "1700000003600" },
        .{ .key = "d3", .brand = "acme", .views = "1000", .price = "22.0", .ts = "1700000007200" },
        .{ .key = "d4", .brand = "beta", .views = "10", .price = "25.0", .ts = "1700000003600" },
        .{ .key = "d5", .brand = "beta", .views = "500", .price = "31.0", .ts = "1700000000000" },
        .{ .key = "d6", .brand = null, .views = "50", .price = "15.0", .ts = "1700000003600" },
        .{ .key = "d7", .brand = null, .views = "200", .price = "19.0", .ts = "1700000007200" },
    };
    for (rows) |r| {
        if (r.brand) |b| {
            try writer.addEncodedDocument(.{ .fields = &.{
                .{ .field_id = 0, .value = r.key },
                .{ .field_id = 1, .value = b },
                .{ .field_id = 2, .value = r.views },
                .{ .field_id = 3, .value = r.price },
                .{ .field_id = 4, .value = r.ts },
            } });
        } else {
            try writer.addEncodedDocument(.{ .fields = &.{
                .{ .field_id = 0, .value = r.key },
                .{ .field_id = 2, .value = r.views },
                .{ .field_id = 3, .value = r.price },
                .{ .field_id = 4, .value = r.ts },
            } });
        }
    }
    try writer.commit();

    var reader = try zs.IndexReader.open(a, std.testing.io, index_fixture.path());
    defer reader.deinit();
    const tie = try api.PreparedTieOrder.prepareNativeKeys(a, &reader, 0, "prod");
    defer tie.release();
    var query = try reader.prepare(a, .{ .root = .match_all });
    defer query.deinit();
    var scope = execution.Scope{ .cancelled = null, .max_work = 1_000_000 };

    // 1. Short-circuit conditional (`if views > 0 then clamp(ln(views), 0, 6) else 0`) + decay (exp/gauss/linear) + math ops
    const exprs = [_]m.Expression{
        .{ .value = .{ .value = .{ .native = .{ .field = 2 } } } }, // 0: views
        .{ .constant = .{ .type = .{ .kind = .integer }, .value = .{ .signed = 0 } } }, // 1: 0
        .{ .unary = .{ .op = .ln, .input = 0 } }, // 2: ln(views) -- would fault on views=0 if eager!
        .{ .clamp = .{ .input = 2, .min = 0.0, .max = 6.0 } }, // 3: clamp(ln(views), 0, 6)
        .{ .constant = .{ .type = .{ .kind = .real }, .value = .{ .real = 0.0 } } }, // 4: 0.0
        .{ .conditional = .{ .left = 0, .op = .gt, .right = 1, .then_expr = 3, .else_expr = 4 } }, // 5: safe log score
        .{ .value = .{ .value = .{ .native = .{ .field = 3 } } } }, // 6: price
        .{ .decay = .{ .kind = .exp, .input = 6, .origin = 20.0, .scale = 5.0, .offset = 0.0, .decay = 0.5 } }, // 7: exp decay
        .{ .decay = .{ .kind = .gauss, .input = 6, .origin = 20.0, .scale = 5.0, .offset = 0.0, .decay = 0.5 } }, // 8: gauss decay
        .{ .decay = .{ .kind = .linear, .input = 6, .origin = 20.0, .scale = 5.0, .offset = 0.0, .decay = 0.5 } }, // 9: linear decay
        .{ .unary = .{ .op = .log1p, .input = 0 } }, // 10: log1p(views)
        .{ .unary = .{ .op = .sqrt, .input = 0 } }, // 11: sqrt(views)
        .{ .unary = .{ .op = .exp, .input = 4 } }, // 12: exp(0) = 1.0
        .{ .unary = .{ .op = .log10, .input = 12 } }, // 13: log10(1) = 0.0
    };
    const frame = try api.ExecutionFrame.prepare(a, &reader, .{
        .source = .{ .query = &query },
        .score_context = @splat(0),
        .tie = tie,
        .expressions = &exprs,
        .score = .{ .value = .{ .computed = 5 } },
        .order = &.{.{ .key = .score, .desc = true }},
    });
    defer frame.release();

    // Collect with Collapse(brand, inner_hits=2) + histogram(price, 10) + date_histogram(ts, 3600) + cardinality(brand, 12)
    var res = try api.collect(&reader, frame, .{
        .limit = 10,
        .exact_count = true,
        .collapse = .{ .binding = .{ .value = .{ .native = .{ .field = 1 } } }, .inner_hits = 2 },
        .projection = &.{
            .{ .value = .{ .computed = 5 } },
            .{ .value = .{ .computed = 7 } },
            .{ .value = .{ .computed = 8 } },
            .{ .value = .{ .computed = 9 } },
            .{ .value = .{ .computed = 10 } },
            .{ .value = .{ .computed = 11 } },
            .{ .value = .{ .computed = 12 } },
            .{ .value = .{ .computed = 13 } },
        },
        .aggregates = &.{
            .{ .kind = .histogram, .binding = .{ .value = .{ .native = .{ .field = 3 } } }, .interval = 10.0, .offset = 0.0 },
            .{ .kind = .date_histogram, .binding = .{ .value = .{ .native = .{ .field = 4 } } }, .interval = 3600.0, .offset = 0.0 },
            .{ .kind = .cardinality, .binding = .{ .value = .{ .native = .{ .field = 1 } } }, .precision = 12 },
        },
    }, null, a, a, &scope);
    defer res.deinit();

    // Total matched population is all 7 docs (before collapse!)
    try std.testing.expectEqual(@as(?u64, 7), res.total_hits);
    // Groups: acme (top 2 of 3: d3 views=1000 clamped=6.0, d2 views=100), beta (d5 views=500, d4 views=10),
    // null singleton d7 (views=200), null singleton d6 (views=50) -> 6 entries total!
    try std.testing.expectEqual(@as(usize, 6), res.entries.len);
    // Group 0: acme (head d3 clamped to 6.0, second d2)
    try std.testing.expectEqualStrings("d3", res.entries[0].key);
    try std.testing.expectEqualStrings("acme", res.entries[0].collapse_key.?.bytes);
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), res.entries[0].hit.score, 1e-4);
    try std.testing.expectEqualStrings("d2", res.entries[1].key);
    try std.testing.expectEqualStrings("acme", res.entries[1].collapse_key.?.bytes);
    // Group 1: beta (head d5 views=500 -> ln(500) ≈ 6.21 clamped to 6.0; ties with d3 on score 6.0, d3 < d5)
    try std.testing.expectEqualStrings("d5", res.entries[2].key);
    try std.testing.expectEqualStrings("beta", res.entries[2].collapse_key.?.bytes);
    try std.testing.expectEqualStrings("d4", res.entries[3].key);
    // For d4 (price=25.0, origin=20, scale=5, decay=0.5): exp/gauss/linear decay ALL equal 0.5 exactly!
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), @as(f64, @floatCast(res.entries[3].projection[1].?.real)), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), @as(f64, @floatCast(res.entries[3].projection[2].?.real)), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), @as(f64, @floatCast(res.entries[3].projection[3].?.real)), 1e-6);
    // exp(0) = 1.0, log10(1) = 0.0
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), @as(f64, @floatCast(res.entries[3].projection[6].?.real)), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), @as(f64, @floatCast(res.entries[3].projection[7].?.real)), 1e-6);
    // Missing brand docs d7 and d6 are independent singletons (collapse_key == null)
    try std.testing.expectEqualStrings("d7", res.entries[4].key);
    try std.testing.expect(res.entries[4].collapse_key == null);
    try std.testing.expectEqualStrings("d6", res.entries[5].key);
    try std.testing.expect(res.entries[5].collapse_key == null);

    // Histogram (price, interval 10): [10: 4 docs (12.5, 17.5, 15, 19)], [20: 2 docs (22, 25)], [30: 1 doc (31)]
    const hist = res.aggregates[0];
    try std.testing.expectEqual(@as(usize, 3), hist.terms.len);
    try std.testing.expectEqual(@as(f128, 10.0), hist.terms[0].value.real);
    try std.testing.expectEqual(@as(u64, 4), hist.terms[0].documents);
    try std.testing.expectEqual(@as(f128, 20.0), hist.terms[1].value.real);
    try std.testing.expectEqual(@as(u64, 2), hist.terms[1].documents);
    try std.testing.expectEqual(@as(f128, 30.0), hist.terms[2].value.real);
    try std.testing.expectEqual(@as(u64, 1), hist.terms[2].documents);

    // Date histogram (ts, interval 3600): exact i128 buckets without float loss
    const dhist = res.aggregates[1];
    try std.testing.expectEqual(@as(usize, 3), dhist.terms.len);
    try std.testing.expectEqual(@as(i128, @divFloor(@as(i128, 1700000000000), 3600) * 3600), dhist.terms[0].value.signed);
    try std.testing.expectEqual(@as(u64, 2), dhist.terms[0].documents);
    try std.testing.expectEqual(@as(u64, 3), dhist.terms[1].documents);
    try std.testing.expectEqual(@as(u64, 2), dhist.terms[2].documents);

    // Cardinality (brand, precision=12): 2 distinct non-null brands ("acme", "beta") + 4096 HLL registers
    const card = res.aggregates[2];
    try std.testing.expectEqual(@as(u64, 2), card.missing);
    try std.testing.expectEqual(@as(u64, 5), card.count);
    try std.testing.expectEqual(@as(?u64, 2), card.cardinality);
    try std.testing.expectEqual(@as(usize, 4096), card.hll_registers.len);

    // 2. Unguarded ln(0) MUST fault with ScriptNumericOverflow!
    const bad_exprs = [_]m.Expression{
        .{ .value = .{ .value = .{ .native = .{ .field = 2 } } } },
        .{ .unary = .{ .op = .ln, .input = 0 } },
    };
    const bad_frame = try api.ExecutionFrame.prepare(a, &reader, .{
        .source = .{ .query = &query },
        .score_context = @splat(0),
        .tie = tie,
        .expressions = &bad_exprs,
        .score = .{ .value = .{ .computed = 1 } },
        .order = &.{.{ .key = .score, .desc = true }},
    });
    defer bad_frame.release();
    try std.testing.expectError(error.ScriptNumericOverflow, api.collect(&reader, bad_frame, .{ .limit = 5 }, null, a, a, &scope));

    // 3. Edge guards: extreme decay scales (1e-308, 1e200, dist==0), large f128 clamp (1e500, -1e500),
    //    boolean-preserving conditional, and saturating collapse limit = maxInt(u64).
    const edge_exprs = [_]m.Expression{
        .{ .value = .{ .value = .{ .native = .{ .field = 3 } } } }, // 0: price
        .{ .decay = .{ .kind = .gauss, .input = 0, .origin = 15.0, .scale = 1e-308, .offset = 0.0, .decay = 0.5 } }, // 1: dist==0 -> 1.0, else 0.0 (no NaN)
        .{ .decay = .{ .kind = .exp, .input = 0, .origin = 15.0, .scale = 1e200, .offset = 0.0, .decay = 0.5 } }, // 2: huge scale -> ~1.0 (no NaN)
        .{ .decay = .{ .kind = .linear, .input = 0, .origin = 15.0, .scale = 1e-308, .offset = 0.0, .decay = 0.5 } }, // 3: dist==0 -> 1.0, else 0.0
        .{ .constant = .{ .type = .{ .kind = .real }, .value = .{ .real = 1e500 } } }, // 4: huge +f128
        .{ .clamp = .{ .input = 4, .min = -10.0, .max = 10.0 } }, // 5: clamped to 10.0 without f64 overflow
        .{ .constant = .{ .type = .{ .kind = .real }, .value = .{ .real = -1e500 } } }, // 6: huge -f128
        .{ .clamp = .{ .input = 6, .min = -10.0, .max = 10.0 } }, // 7: clamped to -10.0 without f64 overflow
        .{ .constant = .{ .type = .{ .kind = .real }, .value = .{ .real = 20.0 } } }, // 8: threshold 20.0
        .{ .constant = .{ .type = .{ .kind = .boolean }, .value = .{ .boolean = true } } }, // 9: true
        .{ .constant = .{ .type = .{ .kind = .boolean }, .value = .{ .boolean = false } } }, // 10: false
        .{ .conditional = .{ .left = 0, .op = .ge, .right = 8, .then_expr = 9, .else_expr = 10 } }, // 11: boolean conditional!
    };
    const edge_frame = try api.ExecutionFrame.prepare(a, &reader, .{
        .source = .{ .query = &query },
        .score_context = @splat(0),
        .tie = tie,
        .expressions = &edge_exprs,
        .order = &.{.{ .key = .{ .value = .{ .value = .{ .native = .{ .field = 3 } } } }, .desc = false }},
    });
    defer edge_frame.release();

    var edge_res = try api.collect(&reader, edge_frame, .{
        .limit = std.math.maxInt(u64),
        .collapse = .{ .binding = .{ .value = .{ .native = .{ .field = 1 } } }, .inner_hits = 1 },
        .projection = &.{
            .{ .value = .{ .computed = 1 } },
            .{ .value = .{ .computed = 2 } },
            .{ .value = .{ .computed = 3 } },
            .{ .value = .{ .computed = 5 } },
            .{ .value = .{ .computed = 7 } },
            .{ .value = .{ .computed = 11 } },
        },
    }, null, a, a, &scope);
    defer edge_res.deinit();
    try std.testing.expectEqual(@as(usize, 4), edge_res.entries.len);
    for (edge_res.entries) |ent| {
        const g = @as(f64, @floatCast(ent.projection[0].?.real));
        const e = @as(f64, @floatCast(ent.projection[1].?.real));
        const l = @as(f64, @floatCast(ent.projection[2].?.real));
        try std.testing.expect(std.math.isFinite(g) and g >= 0.0 and g <= 1.0);
        try std.testing.expect(std.math.isFinite(e) and e >= 0.0 and e <= 1.0);
        try std.testing.expect(std.math.isFinite(l) and l >= 0.0 and l <= 1.0);
        try std.testing.expectEqual(@as(f128, 10.0), ent.projection[3].?.real);
        try std.testing.expectEqual(@as(f128, -10.0), ent.projection[4].?.real);
        // Boolean conditional MUST return `.boolean`, not `.real`!
        try std.testing.expect(ent.projection[5].? == .boolean);
        if (std.mem.eql(u8, ent.key, "d6")) { // price == 15.0 -> dist == 0
            try std.testing.expectEqual(@as(f64, 1.0), g);
            try std.testing.expectEqual(@as(f64, 1.0), l);
            try std.testing.expectEqual(false, ent.projection[5].?.boolean);
        } else if (std.mem.eql(u8, ent.key, "d4")) { // price == 25.0 >= 20.0
            try std.testing.expectEqual(@as(f64, 0.0), g);
            try std.testing.expectEqual(@as(f64, 0.0), l);
            try std.testing.expectEqual(true, ent.projection[5].?.boolean);
        } else { // d1 (12.5), d7 (19.0) < 20.0
            try std.testing.expectEqual(@as(f64, 0.0), g);
            try std.testing.expectEqual(@as(f64, 0.0), l);
            try std.testing.expectEqual(false, ent.projection[5].?.boolean);
        }
    }
}

test "ZS-321 ExecutionFrame exact_count=false uses Block-Max WAND skipping while preserving exact Top-K and canonical key ties" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();

    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "body", .type = .text });
    _ = try schema.addField(.{ .name = "tag", .type = .u64 });

    var writer = try zs.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();

    // Build 2 segments x 640 docs = 1,280 docs (10 full BP128 blocks) so Block-Max WAND
    // actually skips low-scoring 128-doc blocks across segments.
    // Most docs have low TF ("alpha" once in a long filler body).
    // High-TF winners sit at both early and late doc IDs, plus equal-score tie winners
    // whose canonical keys are ordered opposite to doc_id ("tie-00" at high doc_id vs "tie-99" at low doc_id).
    const filler = "alpha x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 x15 x16 x17 x18 x19 x20";
    const filler_beta = "beta y1 y2 y3 y4 y5 y6 y7 y8 y9 y10 y11 y12 y13 y14 y15 y16 y17 y18 y19 y20";
    const hot_alpha = "alpha alpha alpha alpha alpha";
    const hot_beta = "beta beta beta beta beta";
    const tie_body = "alpha alpha alpha alpha beta";

    var key_buf: [32]u8 = undefined;
    var tag_buf: [16]u8 = undefined;
    var doc_addrs: std.ArrayList(m.Address) = .empty;
    defer doc_addrs.deinit(a);

    for (0..2) |seg_ord| {
        for (0..1280) |i| {
            const global_id = seg_ord * 1280 + i;
            const key_s: []const u8 = switch (global_id) {
                20 => "tie-99",
                30 => "tie-50",
                1950 => "tie-10",
                2400 => "tie-00",
                else => std.fmt.bufPrint(&key_buf, "d-{d:0>4}", .{global_id}) catch unreachable,
            };
            const body_s: []const u8 = switch (global_id) {
                5, 10 => hot_alpha,
                15, 25, 35, 45 => hot_beta,
                20, 30, 1950, 2400 => tie_body,
                else => if ((global_id % 3) == 0) filler_beta else filler,
            };
            const tag_s = std.fmt.bufPrint(&tag_buf, "{d}", .{global_id}) catch unreachable;
            try writer.addEncodedDocument(.{ .fields = &.{
                .{ .field_id = 0, .value = key_s },
                .{ .field_id = 1, .value = body_s },
                .{ .field_id = 2, .value = tag_s },
            } });
            try doc_addrs.append(a, .{ .segment = @intCast(seg_ord), .doc = @intCast(i) });
        }
        try writer.commit();
    }

    var reader = try zs.IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    try std.testing.expectEqual(@as(usize, 2), reader.segments.len);

    const tie = try api.PreparedTieOrder.prepare(a, &reader, .{
        .namespace = "doc",
        .key = .{ .value = .{ .native = .{ .field = 0 } } },
        .domain = doc_addrs.items,
    }, null);
    defer tie.release();

    // 1. Single-term WAND vs exact_count=true parity (including out-of-docid equal-score key ties!)
    {
        var q = try reader.prepare(a, .{ .root = .{ .term = .{ .field = 1, .term = "alpha" } } });
        defer q.deinit();
        const frame = try api.ExecutionFrame.prepare(a, &reader, .{
            .source = .{ .query = &q },
            .score_context = @splat(0),
            .tie = tie,
            .order = &.{.{ .key = .score, .desc = true }},
        });
        defer frame.release();

        var exact_scope = execution.Scope{ .cancelled = null, .max_work = 5_000_000 };
        var exact_res = try api.collect(&reader, frame, .{
            .limit = 4, // 2 hot_alpha + best 2 of the 4 equal-score ties ("tie-00", "tie-10")!
            .exact_count = true,
            .projection = &.{.{ .value = .{ .native = .{ .field = 2 } } }},
        }, null, a, a, &exact_scope);
        defer exact_res.deinit();

        var wand_scope = execution.Scope{ .cancelled = null, .max_work = 5_000_000 };
        var wand_res = try api.collect(&reader, frame, .{
            .limit = 4,
            .exact_count = false,
            .projection = &.{.{ .value = .{ .native = .{ .field = 2 } } }},
        }, null, a, a, &wand_scope);
        defer wand_res.deinit();

        try std.testing.expect(exact_res.total_hits.? > 800);
        try std.testing.expect(wand_res.total_hits == null);
        try std.testing.expectEqual(exact_res.entries.len, wand_res.entries.len);
        for (exact_res.entries, wand_res.entries) |e, w| {
            try std.testing.expectEqualStrings(e.key, w.key);
            try std.testing.expectEqual(e.hit.score, w.hit.score);
            try std.testing.expectEqual(e.projection[0].?.unsigned, w.projection[0].?.unsigned);
        }
        // Verify late-doc equal-score tie winners ("tie-00" @ doc 1220, "tie-10" @ doc 950) beat early "tie-99"!
        try std.testing.expectEqualStrings("tie-00", wand_res.entries[2].key);
        try std.testing.expectEqualStrings("tie-10", wand_res.entries[3].key);
        // WAND must do significantly less work than exhaustive scan!
        try std.testing.expect(wand_scope.work.load(.monotonic) * 2 < exact_scope.work.load(.monotonic));

        // limit = 0 with exact_count = false must do near-zero work and return empty + null total_hits.
        var zero_scope = execution.Scope{ .cancelled = null, .max_work = 5_000_000 };
        var zero_res = try api.collect(&reader, frame, .{ .limit = 0, .exact_count = false }, null, a, a, &zero_scope);
        defer zero_res.deinit();
        try std.testing.expectEqual(@as(usize, 0), zero_res.entries.len);
        try std.testing.expect(zero_res.total_hits == null);
        try std.testing.expect(zero_scope.work.load(.monotonic) < 10);
    }

    // 2. Multi-term OR union WAND vs exact_count=true parity + skip proof
    {
        const shoulds = [_]@import("../model.zig").Node{
            .{ .term = .{ .field = 1, .term = "alpha" } },
            .{ .term = .{ .field = 1, .term = "beta" } },
        };
        var q = try reader.prepare(a, .{ .root = .{ .boolean = .{ .shoulds = &shoulds } } });
        defer q.deinit();
        const frame = try api.ExecutionFrame.prepare(a, &reader, .{
            .source = .{ .query = &q },
            .score_context = @splat(0),
            .tie = tie,
            .order = &.{.{ .key = .score, .desc = true }},
        });
        defer frame.release();

        var exact_scope = execution.Scope{ .cancelled = null, .max_work = 5_000_000 };
        var exact_res = try api.collect(&reader, frame, .{ .limit = 6, .exact_count = true }, null, a, a, &exact_scope);
        defer exact_res.deinit();

        var wand_scope = execution.Scope{ .cancelled = null, .max_work = 5_000_000 };
        var wand_res = try api.collect(&reader, frame, .{ .limit = 6, .exact_count = false }, null, a, a, &wand_scope);
        defer wand_res.deinit();

        try std.testing.expectEqual(@as(?u64, 2560), exact_res.total_hits);
        try std.testing.expect(wand_res.total_hits == null);
        try std.testing.expectEqual(exact_res.entries.len, wand_res.entries.len);
        for (exact_res.entries, wand_res.entries) |e, w| {
            try std.testing.expectEqualStrings(e.key, w.key);
            try std.testing.expectEqual(e.hit.score, w.hit.score);
        }
        try std.testing.expect(wand_scope.work.load(.monotonic) * 2 < exact_scope.work.load(.monotonic));
    }

    // 3. Regression for ZS-321 review findings:
    //    (a) `limit = 0` + `exact_count = false` over `.rows` source must NOT OOB-index empty heap.
    //    (b) Multi-source `RankedCollector` where a prior append fills the heap with score > 1.0
    //        followed by a `.match_all` (`score = 1.0`) append must NOT spuriously fail with `CorruptFile`.
    {
        const native_tie = try api.PreparedTieOrder.prepareNativeKeys(a, &reader, 0, "doc");
        defer native_tie.release();

        var owned_rows: ?api.OwnedRows = try api.OwnedRows.create(a, doc_addrs.items[0..4], &.{ 5.0, 4.0, 3.0, 2.0 });
        defer if (owned_rows) |*r| r.deinit();
        const rows = try api.CandidateRows.adopt(a, &reader, @splat(0), @splat(0), &owned_rows);
        defer rows.release();

        const rows_frame = try api.ExecutionFrame.prepare(a, &reader, .{
            .source = .{ .rows = rows },
            .score_context = @splat(0),
            .tie = native_tie,
            .order = &.{.{ .key = .score, .desc = true }},
        });
        defer rows_frame.release();

        var zero_scope = execution.Scope{ .cancelled = null, .max_work = 100_000 };
        var zero_rows = try api.collect(&reader, rows_frame, .{ .limit = 0, .exact_count = false }, null, a, a, &zero_scope);
        defer zero_rows.deinit();
        try std.testing.expectEqual(@as(usize, 0), zero_rows.entries.len);
        try std.testing.expect(zero_rows.total_hits == null);

        var ma_q = try reader.prepare(a, .{ .root = .match_all });
        defer ma_q.deinit();
        const ma_frame = try api.ExecutionFrame.prepare(a, &reader, .{
            .source = .{ .query = &ma_q },
            .score_context = @splat(0),
            .tie = native_tie,
            .order = &.{.{ .key = .score, .desc = true }},
        });
        defer ma_frame.release();

        var ranking = api.RankedCollector.init(a, .{ .limit = 3, .exact_count = false });
        defer ranking.deinit();
        const NoopReceiver = struct {
            pub fn accept(_: *@This(), _: api.Partial) !void {}
        };
        var noop = NoopReceiver{};
        var multi_scope = execution.Scope{ .cancelled = null, .max_work = 500_000 };
        _ = try ranking.append(&reader, rows_frame, null, a, &multi_scope, &noop);
        _ = try ranking.append(&reader, ma_frame, null, a, &multi_scope, &noop);
        var merged = try ranking.finishInto(a, &multi_scope);
        defer merged.deinit(a);
        try std.testing.expectEqual(@as(usize, 3), merged.entries.len);
        try std.testing.expect(merged.total_hits == null);
        try std.testing.expectEqual(@as(f32, 5.0), merged.entries[0].hit.score);
        try std.testing.expectEqual(@as(f32, 3.0), merged.entries[2].hit.score);
    }
}

test "ZS-334 Core Phase 1A: embedded prepared_membership OR/NOT, compare_bindings, and min_score" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();

    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "body", .type = .text });
    _ = try schema.addField(.{ .name = "price", .type = .i64 });
    _ = try schema.addField(.{ .name = "list_price", .type = .f64 });
    _ = try schema.addField(.{ .name = "vec", .type = .vector, .dimensions = 2, .metric = .cosine, .vector_index = .{ .algorithm = .flat } });

    var writer = try zs.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    const docs = [_]struct { k: []const u8, b: []const u8, p: []const u8, lp: []const u8, v: []const u8 }{
        .{ .k = "d0", .b = "zig search", .p = "80", .lp = "100.5", .v = "[1.0, 0.0]" },
        .{ .k = "d1", .b = "other text", .p = "120", .lp = "100.0", .v = "[0.8, 0.6]" },
        .{ .k = "d2", .b = "unrelated", .p = "50", .lp = "60.0", .v = "[0.0, 1.0]" },
        .{ .k = "d3", .b = "zig zig zig", .p = "90", .lp = "90.0", .v = "[0.95, 0.31]" },
    };
    for (docs) |d| {
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = d.k },
            .{ .field_id = 1, .value = d.b },
            .{ .field_id = 2, .value = d.p },
            .{ .field_id = 3, .value = d.lp },
            .{ .field_id = 4, .value = d.v },
        } });
    }
    try writer.commit();

    var reader = try zs.IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    const tie = try api.PreparedTieOrder.prepareNativeKeys(a, &reader, 0, "doc");
    defer tie.release();

    // 1. Embedded PreparedMembership inside Boolean.shoulds: OR(term("zig"), membership({d1}))
    const membership_mod = @import("../membership.zig");
    var domain: ?membership_mod.OwnedDomain = try membership_mod.OwnedDomain.create(a, &.{
        .{ .docs = 4, .values = .{ .ids = &.{1} } },
    });
    defer if (domain) |*d| d.deinit();
    const mem = try reader.adoptMembership(a, &domain);
    defer mem.release();

    const shoulds = [_]@import("../model.zig").Node{
        .{ .term = .{ .field = 1, .term = "zig" } },
        .{ .prepared_membership = mem },
    };
    // Raw `prepare()` MUST still reject `.prepared_membership`!
    try std.testing.expectError(error.InvalidQuery, reader.prepare(a, .{ .root = .{ .boolean = .{ .shoulds = &shoulds } } }));

    // Opt-in `prepareWith(..., .{ .allow_embedded_membership = true })` succeeds and returns {d0, d1, d3}!
    var or_q = try reader.prepareWith(a, .{ .root = .{ .boolean = .{ .shoulds = &shoulds } } }, .{ .allow_embedded_membership = true });
    defer or_q.deinit();
    const or_frame = try api.ExecutionFrame.prepare(a, &reader, .{
        .source = .{ .query = &or_q },
        .score_context = @splat(0),
        .tie = tie,
        .order = &.{.{ .key = .score, .desc = true }},
    });
    defer or_frame.release();
    var scope = execution.Scope{ .cancelled = null, .max_work = 1_000_000 };
    var or_res = try api.collect(&reader, or_frame, .{ .limit = 10, .exact_count = true }, null, a, a, &scope);
    defer or_res.deinit();
    try std.testing.expectEqual(@as(?u64, 3), or_res.total_hits);
    try std.testing.expectEqual(@as(usize, 3), or_res.entries.len);
    // d3 ("zig zig zig") > d0 ("zig") > d1 (membership score = 0)
    try std.testing.expectEqualStrings("d3", or_res.entries[0].key);
    try std.testing.expectEqualStrings("d0", or_res.entries[1].key);
    try std.testing.expectEqualStrings("d1", or_res.entries[2].key);
    try std.testing.expectEqual(@as(f32, 0.0), or_res.entries[2].hit.score);

    // 2. min_score on CollectRequest (exact_count=true keeps total_hits=3, filters out d1 score 0.0!)
    const mid_thresh = (or_res.entries[0].hit.score + or_res.entries[1].hit.score) * 0.5;
    var ms_res = try api.collect(&reader, or_frame, .{ .limit = 10, .exact_count = true, .min_score = mid_thresh }, null, a, a, &scope);
    defer ms_res.deinit();
    try std.testing.expectEqual(@as(?u64, 3), ms_res.total_hits);
    try std.testing.expectEqual(@as(usize, 1), ms_res.entries.len);
    try std.testing.expectEqualStrings("d3", ms_res.entries[0].key);

    // Non-finite min_score rejected
    try std.testing.expectError(error.InvalidQuery, api.collect(&reader, or_frame, .{ .limit = 10, .min_score = std.math.nan(f32) }, null, a, a, &scope));

    // 3. Predicate.compare_bindings: price (i64) < list_price (f64) -> matches d0 (80 < 100.5) and d2 (50 < 60.0)
    var ma_q = try reader.prepare(a, .{ .root = .match_all });
    defer ma_q.deinit();
    const cmp_frame = try api.ExecutionFrame.prepare(a, &reader, .{
        .source = .{ .query = &ma_q },
        .score_context = @splat(0),
        .tie = tie,
        .predicates = &.{.{ .compare_bindings = .{
            .left = .{ .value = .{ .native = .{ .field = 2 } } },
            .right = .{ .value = .{ .native = .{ .field = 3 } } },
            .op = .lt,
        } }},
        .order = &.{.{ .key = .{ .value = .{ .value = .{ .native = .{ .field = 2 } } } }, .desc = false }},
    });
    defer cmp_frame.release();
    var cmp_res = try api.collect(&reader, cmp_frame, .{ .limit = 10, .exact_count = true }, null, a, a, &scope);
    defer cmp_res.deinit();
    try std.testing.expectEqual(@as(?u64, 2), cmp_res.total_hits);
    try std.testing.expectEqualStrings("d2", cmp_res.entries[0].key);
    try std.testing.expectEqualStrings("d0", cmp_res.entries[1].key);

    // 4. Vector search Options.min_score: query [1, 0] -> cosine (1+cos)/2: d0=1.0, d3~0.975, d1=0.9, d2=0.5
    var vres = try reader.knnOwned(a, 4, &.{ 1.0, 0.0 }, 10, null, .{ .min_score = 0.92 }, 1024 * 1024);
    defer vres.deinit();
    try std.testing.expectEqual(@as(usize, 2), vres.hits.len);
    for (vres.hits) |h| try std.testing.expect(h.score >= 0.92);
}

test "ZS-377 ExecutionFrame streams vector filter in single pass without bitmap sidecar" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();

    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "body", .type = .text });
    _ = try schema.addField(.{ .name = "vec", .type = .vector, .dimensions = 2, .metric = .cosine, .vector_index = .{ .algorithm = .flat } });

    var writer = try zs.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "d0" },
        .{ .field_id = 1, .value = "zig" },
        .{ .field_id = 2, .value = "[1.0, 0.0]" },
    } });
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "d1" },
        .{ .field_id = 1, .value = "other" },
        .{ .field_id = 2, .value = "[0.99, 0.14]" },
    } });
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "d2" },
        .{ .field_id = 1, .value = "zig" },
        // Missing vector field: must NOT be counted or returned even though text filter matches!
    } });
    try writer.addEncodedDocument(.{ .fields = &.{
        .{ .field_id = 0, .value = "d3" },
        .{ .field_id = 1, .value = "zig" },
        .{ .field_id = 2, .value = "[0.6, 0.8]" },
    } });
    try writer.commit();

    var reader = try zs.IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    const tie = try api.PreparedTieOrder.prepareNativeKeys(a, &reader, 0, "doc");
    defer tie.release();

    const vector = try api.PreparedVectorQuery.prepare(a, &reader, .{ .local = .{ .field = 2, .query = .{ .nearest = .{ .dense = &.{ 1.0, 0.0 } } } } }, .{});
    defer vector.release();
    var filter_q = try reader.prepareWith(a, .{ .root = .{ .term = .{ .field = 1, .term = "zig" } } }, .{ .demand = .membership });
    defer filter_q.deinit();

    // Reject filter on non-vector source
    try std.testing.expectError(error.InvalidQuery, api.ExecutionFrame.prepare(a, &reader, .{
        .source = .{ .query = &filter_q },
        .filter = &filter_q,
        .score_context = @splat(0),
        .tie = tie,
        .order = &.{.{ .key = .score, .desc = true }},
    }));

    const unfiltered = try api.ExecutionFrame.prepare(a, &reader, .{
        .source = .{ .vector = vector },
        .score_context = @splat(0),
        .tie = tie,
        .order = &.{.{ .key = .score, .desc = true }},
    });
    defer unfiltered.release();
    const filtered = try api.ExecutionFrame.prepare(a, &reader, .{
        .source = .{ .vector = vector },
        .filter = &filter_q,
        .score_context = @splat(0),
        .tie = tie,
        .order = &.{.{ .key = .score, .desc = true }},
    });
    defer filtered.release();
    try std.testing.expect(!std.mem.eql(u8, &unfiltered.borrow().identity, &filtered.borrow().identity));

    var scope = execution.Scope{ .cancelled = null, .max_work = 1_000_000 };
    var res = try api.collect(&reader, filtered, .{ .limit = 10, .exact_count = true }, null, a, a, &scope);
    defer res.deinit();
    try std.testing.expectEqual(@as(?u64, 2), res.total_hits);
    try std.testing.expectEqual(@as(usize, 2), res.entries.len);
    try std.testing.expectEqualStrings("d0", res.entries[0].key);
    try std.testing.expectEqualStrings("d3", res.entries[1].key);
    try std.testing.expect(res.entries[0].hit.score > res.entries[1].hit.score);

    // Filter + additional membership intersection: restrict to {d3} only
    const membership_mod = @import("../membership.zig");
    var domain: ?membership_mod.OwnedDomain = try membership_mod.OwnedDomain.create(a, &.{
        .{ .docs = 4, .values = .{ .ids = &.{3} } },
    });
    defer if (domain) |*d| d.deinit();
    const mem = try reader.adoptMembership(a, &domain);
    defer mem.release();
    const both = try api.ExecutionFrame.prepare(a, &reader, .{
        .source = .{ .vector = vector },
        .filter = &filter_q,
        .membership = mem,
        .score_context = @splat(0),
        .tie = tie,
        .order = &.{.{ .key = .score, .desc = true }},
    });
    defer both.release();
    var both_res = try api.collect(&reader, both, .{ .limit = 10, .exact_count = true }, null, a, a, &scope);
    defer both_res.deinit();
    try std.testing.expectEqual(@as(?u64, 1), both_res.total_hits);
    try std.testing.expectEqual(@as(usize, 1), both_res.entries.len);
    try std.testing.expectEqualStrings("d3", both_res.entries[0].key);
}

test "ZS-363 ExecutionFrame short-circuits predicates before eager_expr, enforces PreparedQuery demand, and owns local json_options" {
    const a = std.testing.allocator;
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "key", .type = .string, .fast = true });
    _ = try schema.addField(.{ .name = "views", .type = .i64 });
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .stored = true, .offsets = true });
    var writer = try zs.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "zero" }, .{ .field_id = 1, .value = "0" }, .{ .field_id = 2, .value = "zig" } } });
    try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "ten" }, .{ .field_id = 1, .value = "10" }, .{ .field_id = 2, .value = "zig" } } });
    try writer.commit();
    var reader = try zs.IndexReader.open(a, std.testing.io, fixture.path());
    defer reader.deinit();
    const tie = try api.PreparedTieOrder.prepareNativeKeys(a, &reader, 0, "doc");
    defer tie.release();

    // 1. Short-circuit AND predicate (`views > 0 AND 100 / views > 5`) + eager score (`100 / views`)
    //    must filter out `views == 0` without raising ScriptDivisionByZero.
    var q_col = try reader.prepareWith(a, .{ .root = .{ .term = .{ .field = 2, .term = "zig" } } }, .{ .demand = .collection });
    defer q_col.deinit();
    const exprs = [_]m.Expression{
        .{ .constant = .{ .type = .{ .kind = .integer }, .value = .{ .signed = 100 } } }, // 0: 100
        .{ .value = .{ .value = .{ .native = .{ .field = 1 } } } }, // 1: views
        .{ .arithmetic = .{ .op = .div, .left = 0, .right = 1 } }, // 2: 100 / views
    };
    const and_preds = [_]m.Predicate{
        .{ .compare = .{ .left = .{ .value = .{ .native = .{ .field = 1 } } }, .right = .{ .signed = 0 }, .op = .gt } }, // 0: views > 0
        .{ .compare = .{ .left = .{ .value = .{ .computed = 2 } }, .right = .{ .signed = 5 }, .op = .gt } }, // 1: 100 / views > 5
        .{ .conjunction = .{ .left = 0, .right = 1 } }, // 2: 0 AND 1
    };
    const and_frame = try api.ExecutionFrame.prepare(a, &reader, .{
        .source = .{ .query = &q_col },
        .score_context = @splat(1),
        .expressions = &exprs,
        .predicates = &and_preds,
        .score = .{ .value = .{ .computed = 2 } },
        .order = &.{.{ .key = .score, .desc = true }},
        .tie = tie,
    });
    defer and_frame.release();
    var scope = execution.Scope{ .cancelled = null, .max_work = 1_000_000 };
    var and_res = try api.collect(&reader, and_frame, .{ .limit = 10, .exact_count = true }, null, a, a, &scope);
    defer and_res.deinit();
    try std.testing.expectEqual(@as(?u64, 1), and_res.total_hits);
    try std.testing.expectEqualStrings("ten", and_res.entries[0].key);

    // 2. Short-circuit OR predicate (`views == 0 OR 100 / views > 5`) accepts both docs without ScriptDivisionByZero.
    const or_preds = [_]m.Predicate{
        .{ .compare = .{ .left = .{ .value = .{ .native = .{ .field = 1 } } }, .right = .{ .signed = 0 }, .op = .eq } },
        .{ .compare = .{ .left = .{ .value = .{ .computed = 2 } }, .right = .{ .signed = 5 }, .op = .gt } },
        .{ .disjunction = .{ .left = 0, .right = 1 } },
    };
    const or_frame = try api.ExecutionFrame.prepare(a, &reader, .{
        .source = .{ .query = &q_col },
        .score_context = @splat(2),
        .expressions = &exprs,
        .predicates = &or_preds,
        .order = &.{.{ .key = .score, .desc = true }},
        .tie = tie,
    });
    defer or_frame.release();
    var or_res = try api.collect(&reader, or_frame, .{ .limit = 10, .exact_count = true }, null, a, a, &scope);
    defer or_res.deinit();
    try std.testing.expectEqual(@as(?u64, 2), or_res.total_hits);

    // 3. PreparedQuery demand & fingerprint invariance across .full / .collection / .membership.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const sim = zs.similarity.BM25{ .k1 = 1.5, .b = 0.5 };
    const term_q = zs.search.Query{ .root = .{ .term = .{ .field = 2, .term = "zig" } }, .similarity = sim };
    var q_full = try reader.prepareWith(a, term_q, .{ .demand = .full });
    defer q_full.deinit();
    var q_mem = try reader.prepareWith(a, term_q, .{ .demand = .membership });
    defer q_mem.deinit();
    try std.testing.expectEqualSlices(u8, &q_full.fingerprint(), &q_mem.fingerprint());
    try std.testing.expectEqual(@as(u64, 2), try reader.countPrepared(arena.allocator(), &q_mem));
    try std.testing.expectError(error.UnpreparedScore, reader.searchPrepared(arena.allocator(), &q_mem, 5));
    try std.testing.expectError(error.UnpreparedScore, reader.searchExhaustivePrepared(arena.allocator(), &q_mem, 5));
    try std.testing.expectError(error.UnpreparedScore, reader.searchPagePrepared(arena.allocator(), &q_mem, &.{}, 5, null));
    try std.testing.expectError(error.UnpreparedScore, reader.explainPrepared(a, &q_mem, .{ .segment_ord = 0, .doc_id = 0 }, .{}));
    try std.testing.expectError(error.UnpreparedScore, reader.highlightPrepared(a, &q_mem, .{ .segment_ord = 0, .doc_id = 0 }, 2, .{}));
    try std.testing.expectError(error.UnpreparedScore, api.ExecutionFrame.prepare(a, &reader, .{
        .source = .{ .query = &q_mem },
        .score_context = @splat(0),
        .tie = tie,
    }));
    // .collection is rejected by explain/highlight (.full required), while allowed by search.
    var q_col2 = try reader.prepareWith(a, term_q, .{ .demand = .collection });
    defer q_col2.deinit();
    try std.testing.expectError(error.UnpreparedScore, reader.explainPrepared(a, &q_col2, .{ .segment_ord = 0, .doc_id = 0 }, .{}));
    try std.testing.expectError(error.UnpreparedScore, reader.highlightPrepared(a, &q_col2, .{ .segment_ord = 0, .doc_id = 0 }, 2, .{}));
    try std.testing.expectEqual(@as(usize, 2), (try reader.searchPrepared(arena.allocator(), &q_col2, 5)).len);

    // 4. local.Type.eql compares json_options by value, and OwnedColumnSet clones indexed_paths cleanly.
    const p1 = try a.dupe(u8, "a");
    defer a.free(p1);
    const p2 = try a.dupe(u8, "a");
    defer a.free(p2);
    const seg1 = [_][]const u8{p1};
    const seg2 = [_][]const u8{p2};
    const paths1 = [_][]const []const u8{&seg1};
    const paths2 = [_][]const []const u8{&seg2};
    const t1 = m.Type{ .kind = .json, .json_options = .{ .indexed_paths = &paths1 } };
    const t2 = m.Type{ .kind = .json, .json_options = .{ .indexed_paths = &paths2 } };
    try std.testing.expect(t1.eql(t2));
    var owned_cols = try api.OwnedColumnSet.create(a, &.{.{ .segment = 0, .doc = 0 }}, &.{.{ .slot = 0, .type = t1, .rows = &.{.{}} }});
    defer owned_cols.deinit();
    try std.testing.expect(owned_cols.columns[0].type.json_options.indexed_paths.ptr != paths1[0..].ptr);
    try std.testing.expect(owned_cols.columns[0].type.eql(t2));
}
