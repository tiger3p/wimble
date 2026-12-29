pub const index_mod = @import("../index.zig");
pub const allocation_test_mod = @import("../allocations.zig");
pub const zs = @import("../../root.zig");

// Test-only module dependencies.
pub const similarity_mod = @import("../../query/score/similarity.zig");
pub const execution_mod = @import("../../runtime/execution.zig");
pub const writer_mod = @import("../../index/write/writer.zig");
pub const extra_mod = @import("../../vector/extra.zig");
pub const query_memory_mod = @import("../../runtime/memory.zig");
pub const lowering_mod = @import("../../query/prepare/lowering.zig");
pub const prepare_mod = @import("../../query/prepare/context.zig");

pub const std = @import("std");
pub const TestIndex = index_mod.Index;

pub const Query = zs.search.Query;
pub const Node = zs.search.Node;
pub const gpa = std.testing.allocator;
pub const io = std.testing.io;

pub fn fresh(path: []const u8) !void {
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, path);
}
// Deliberately bypass immutable creation only for codec/checksum corruption fixtures.
pub fn corruptSegment(dir: *zs.directory.Directory, id: []const u8, extension: []const u8, bytes: []const u8) !void {
    var name: [80]u8 = undefined;
    const file = try dir.dir.createFile(io, try std.fmt.bufPrint(&name, "segments/{s}.{s}", .{ id, extension }), .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
}

pub fn add(w: *zs.IndexWriter, body: []const u8) !void {
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = body }} });
}
pub fn term(text: []const u8) Query {
    return .{ .root = .{ .term = .{ .field = 0, .term = text } } };
}
// White-box rewrite/statistics assertions use the real internal preparation
// entry with test-owned arena storage, never an escape from an owned proof.
pub fn inspectQuery(reader: *const zs.IndexReader, arena: std.mem.Allocator, query: Query) !prepare_mod.Prepared {
    return (prepare_mod.Context{ .schema = &reader.schema, .segments = reader.segments }).prepareQuery(arena, query);
}
pub fn sameHits(a: []const zs.search.Hit, b: []const zs.search.Hit) !void {
    try std.testing.expectEqual(a.len, b.len);
    for (a, b) |left, right| {
        try std.testing.expectEqual(left.segment_ord, right.segment_ord);
        try std.testing.expectEqual(left.doc_id, right.doc_id);
        try std.testing.expectApproxEqAbs(left.score, right.score, 0.000001);
    }
}

pub fn expectIds(reader: *zs.IndexReader, arena: std.mem.Allocator, expected: []const []const u8) !void {
    const hits = try reader.searchExhaustive(arena, .{ .root = .match_all }, 1000);
    try expectHitIds(reader, arena, hits, expected);
}

pub fn expectHitIds(reader: *zs.IndexReader, arena: std.mem.Allocator, hits: []const zs.search.Hit, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, hits.len);
    const id_field = reader.schema.fieldByName("id").?;
    var ids: std.ArrayList([]const u8) = .empty;
    for (hits) |hit| {
        const before = ids.items.len;
        for (try reader.storedFieldsEncoded(arena, hit)) |field| {
            if (field.field_id == id_field) try ids.append(arena, field.value);
        }
        try std.testing.expectEqual(before + 1, ids.items.len);
    }
    try std.testing.expectEqual(expected.len, ids.items.len);
    std.mem.sort([]const u8, ids.items, {}, struct {
        pub fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (expected, ids.items) |want, got| try std.testing.expectEqualStrings(want, got);
}

pub fn allocatedWriterOpen(alloc: std.mem.Allocator, path: []const u8) !void {
    var writer = try zs.IndexWriter.open(alloc, io, path);
    defer writer.deinit();
}

pub fn allocatedReaderOpen(alloc: std.mem.Allocator, path: []const u8) !void {
    var reader = try zs.IndexReader.open(alloc, io, path);
    defer reader.deinit();
}

pub const ConcurrentRead = struct {
    reader: *zs.IndexReader,
    worker: u32,
    failure: ?anyerror = null,
    pub fn run(ctx: *@This()) void {
        execute(ctx) catch |err| {
            ctx.failure = err;
        };
    }
    pub fn execute(ctx: *@This()) !void {
        for (0..200) |i| {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const doc: u32 = @intCast((i * 73 + ctx.worker) % 150);
            const fields = try ctx.reader.storedFieldsEncoded(a, .{ .segment_ord = 0, .doc_id = doc, .score = 0 });
            var buf: [32]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "alpha doc{d}", .{doc}), fields[0].value);
            const hits = try ctx.reader.search(a, term("alpha"), 10);
            try std.testing.expectEqual(@as(usize, 10), hits.len);
        }
    }
};

// Only test IO vtable entries are replaced. Production code has no fault switches.
threadlocal var active_io_fault: ?*TransactionIoFault = null;
pub const TransactionIoFault = struct {
    base: std.Io = io,
    table: std.Io.VTable = undefined,
    enabled: bool = false,
    at: usize = 0,
    calls: usize = 0,
    fired: bool = false,
    pub fn wrap(self: *TransactionIoFault) std.Io {
        self.table = self.base.vtable.*;
        self.table.operate = operate;
        self.table.fileWritePositional = positional;
        self.table.fileSync = sync;
        self.table.dirRename = rename;
        // All other callbacks retain the real backend userdata.
        return .{ .userdata = self.base.userdata, .vtable = &self.table };
    }
    pub fn hit(self: *TransactionIoFault) bool {
        if (!self.enabled) return false;
        self.calls += 1;
        if (self.calls == self.at) {
            self.fired = true;
            return true;
        }
        return false;
    }
    pub fn operate(ctx: ?*anyopaque, op: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const self = active_io_fault.?;
        if (op == .file_write_streaming and self.hit()) return .{ .file_write_streaming = error.InputOutput };
        return self.base.vtable.operate(ctx, op);
    }
    pub fn positional(ctx: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
        const self = active_io_fault.?;
        if (self.hit()) return error.InputOutput;
        return self.base.vtable.fileWritePositional(ctx, file, header, data, splat, offset);
    }
    pub fn sync(ctx: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
        const self = active_io_fault.?;
        if (self.hit()) return error.InputOutput;
        return self.base.vtable.fileSync(ctx, file);
    }
    pub fn rename(ctx: ?*anyopaque, old: std.Io.Dir, old_path: []const u8, new: std.Io.Dir, new_path: []const u8) std.Io.Dir.RenameError!void {
        const self = active_io_fault.?;
        if (self.hit()) return error.AccessDenied;
        return self.base.vtable.dirRename(ctx, old, old_path, new, new_path);
    }
};

pub fn transactionFaultCase(path: []const u8, optimize: bool, at: usize) !usize {
    try fresh(path);
    var fault: TransactionIoFault = .{ .at = at };
    active_io_fault = &fault;
    defer active_io_fault = null;
    const fault_io = fault.wrap();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .stored = true });
    _ = try schema.addField(.{ .name = "id", .type = .string, .stored = true });
    _ = try schema.addField(.{ .name = "price", .type = .i64, .stored = true });
    _ = try schema.addField(.{ .name = "embedding", .type = .vector, .dimensions = 2, .metric = .cosine, .stored = false });
    var w = try zs.IndexWriter.create(gpa, fault_io, path, &schema);
    defer w.deinit();
    for ([_][]const u8{ "d0", "d1" }) |id| {
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "alpha" }, .{ .field_id = 1, .value = id }, .{ .field_id = 2, .value = "1" } }, .vectors = &.{.{ .field_id = 3, .values = &.{ 1, 0 } }} });
        try w.commit();
    }
    var original = try w.reader();
    defer original.deinit();
    _ = try w.updateEncodedDocument("id", "d0", .{ .fields = &.{ .{ .field_id = 0, .value = "beta" }, .{ .field_id = 1, .value = "d0" }, .{ .field_id = 2, .value = "-9" } }, .vectors = &.{.{ .field_id = 3, .values = &.{ 0, 1 } }} });
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "gamma" }, .{ .field_id = 1, .value = "d2" }, .{ .field_id = 2, .value = "20" } }, .vectors = &.{.{ .field_id = 3, .values = &.{ 1, 1 } }} });
    fault.enabled = true;
    if (optimize) {
        if (w.optimize()) |_| {
            try std.testing.expect(at == 0);
        } else |_| {
            try std.testing.expect(at > 0 and fault.fired and w.failed);
        }
    } else {
        if (w.commit()) |_| {
            try std.testing.expect(at == 0);
        } else |_| {
            try std.testing.expect(at > 0 and fault.fired and w.failed);
        }
    }
    fault.enabled = false;
    const calls = fault.calls;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(u64, 2), try original.count(a, term("alpha")));
    try std.testing.expectEqual(@as(u64, 0), try original.count(a, term("beta")));
    try zs.integrity.checkIndex(gpa, io, path);
    var committed = try zs.IndexReader.open(gpa, io, path);
    defer committed.deinit();
    const new_visible = try committed.count(a, term("beta")) == 1;
    if (optimize and new_visible) try std.testing.expectEqual(@as(usize, 1), committed.segments.len);
    try std.testing.expectEqual(if (new_visible) @as(u64, 3) else 2, try committed.count(a, .{ .root = .match_all }));
    try std.testing.expectEqual(if (new_visible) @as(u64, 1) else 2, try committed.count(a, term("alpha")));
    try std.testing.expectEqual(if (new_visible) @as(u64, 1) else 0, try committed.count(a, term("gamma")));
    const filter = Query{ .root = .{ .term = .{ .field = 1, .term = "d0" } } };
    const hit = (try committed.search(a, filter, 1))[0];
    try std.testing.expectEqualDeep(@as([]const zs.formats.StoredField, &.{
        .{ .field_id = 0, .value = if (new_visible) "beta" else "alpha" },
        .{ .field_id = 1, .value = "d0" },
        .{ .field_id = 2, .value = if (new_visible) "-9" else "1" },
    }), try committed.storedFieldsEncoded(a, hit));
    const vector = try committed.knn(a, 3, &.{ 0, 1 }, 1, filter);
    try std.testing.expectEqual(@as(usize, 1), vector.len);
    try std.testing.expectEqual(if (new_visible) @as(f32, 1) else 0.5, vector[0].score);
    try std.testing.expectEqual(if (new_visible) @as(usize, 3) else 2, (try committed.searchSorted(a, .{ .root = .match_all }, .{ .field = 2 }, 10)).len);
    if (at > 0) {
        try std.testing.expectError(error.WriterFailed, w.commit());
        try w.rollback();
        try w.commit();
        try zs.integrity.checkIndex(gpa, io, path);
    }
    return calls;
}

pub fn allocatedCheckIndex(allocator: std.mem.Allocator, path: []const u8) !void {
    try zs.integrity.checkIndex(allocator, io, path);
}

pub fn renewTestLedger(w: *zs.IndexWriter) !void {
    const meta = &w.mn.segments.items[0];
    w.dir.deleteSegmentFile(meta.idSlice(), "check.0");
    try zs.integrity.write(gpa, &w.dir, meta, &w.mn.schema);
    // Physical hashes are deliberately valid: semantic verification must reject.
    try zs.integrity.check(gpa, &w.dir, meta, &w.mn.schema);
}

pub const PageRow = struct { ordinal: u32, first: ?i64, second: ?u64, third: ?f64 };
pub const PageOracle = struct {
    sorts: []const zs.search.SortSpec,
    pub fn less(ctx: @This(), a: PageRow, b: PageRow) bool {
        for (ctx.sorts) |spec| {
            // Score-bearing fixtures for this oracle use constant-score queries.
            if (spec.kind == .score) continue;
            const order: std.math.Order = switch (spec.field) {
                2 => compareOptional(i64, a.first, b.first, spec),
                3 => compareOptional(u64, a.second, b.second, spec),
                4 => compareOptional(f64, a.third, b.third, spec),
                else => unreachable,
            };
            if (order != .eq) return order == .lt;
        }
        return a.ordinal < b.ordinal;
    }
    pub fn compareOptional(comptime T: type, a: ?T, b: ?T, spec: zs.search.SortSpec) std.math.Order {
        if ((a == null) != (b == null)) return if ((a == null) == spec.missing_first) .lt else .gt;
        if (a == null) return .eq;
        const order = std.math.order(a.?, b.?);
        return if (spec.desc) order.invert() else order;
    }
};
pub fn pageSchema() !zs.schema.Schema {
    var schema = zs.schema.Schema.init(gpa);
    errdefer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .stored = false });
    _ = try schema.addField(.{ .name = "id", .type = .string, .stored = true });
    _ = try schema.addField(.{ .name = "first", .type = .i64, .stored = false });
    _ = try schema.addField(.{ .name = "second", .type = .u64, .stored = false });
    _ = try schema.addField(.{ .name = "third", .type = .f64, .stored = false });
    return schema;
}
pub fn verifyPages(r: *zs.IndexReader, query: Query, sorts: []const zs.search.SortSpec, rows: []const PageRow) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const expected = try a.dupe(PageRow, rows);
    std.mem.sort(PageRow, expected, PageOracle{ .sorts = sorts }, PageOracle.less);
    for ([_]usize{ 1, 7, 64, 512 }) |k| {
        var cursor: ?zs.search.PageCursor = null;
        var ordinal: usize = 0;
        while (true) {
            const result = try r.searchPage(a, query, sorts, k, cursor);
            if (result.hits.len == 0) {
                try std.testing.expect(result.next == null);
                break;
            }
            try std.testing.expect(result.hits.len <= k);
            for (result.hits) |hit| {
                if (ordinal >= expected.len) return error.UnexpectedDocument;
                const fields = try r.storedFieldsEncoded(a, hit);
                try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "d{d:0>4}", .{expected[ordinal].ordinal}), fields[0].value);
                ordinal += 1;
            }
            cursor = result.next orelse return error.MissingCursor;
        }
        try std.testing.expectEqual(expected.len, ordinal);
    }
    const full = try r.searchSortedMulti(a, query, sorts, rows.len + 1);
    try std.testing.expectEqual(rows.len, full.len);
    const top = try r.searchPage(a, query, sorts, 7, null);
    try sameHits(top.hits, full[0..top.hits.len]);
}

pub fn pagingAllocationTrial(allocator: std.mem.Allocator, path: []const u8) !void {
    var reader = try zs.IndexReader.open(allocator, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const sorts = [_]zs.search.SortSpec{ .{ .field = 2 }, .{ .field = 3 }, .{ .field = 4 } };
    const first = try reader.searchPage(arena.allocator(), .{ .root = .match_all }, &sorts, 1, null);
    const second = try reader.searchPage(arena.allocator(), .{ .root = .match_all }, &sorts, 1, first.next);
    try std.testing.expectEqual(@as(usize, 1), second.hits.len);
}

pub fn assertRegexPhase(r: *zs.IndexReader, arena: std.mem.Allocator, names: []const []const u8) !void {
    const query = Query{ .root = .{ .multi_term = .{ .field = 0, .kind = .regex, .text = "a(lpha|lpine)|가." } } };
    const full = try r.searchExhaustive(arena, query, 1000);
    try expectHitIds(r, arena, full, names);
    for ([_]usize{ 0, 1, 2, 10 }) |k| try sameHits(try r.search(arena, query, k), full[0..@min(k, full.len)]);
    try std.testing.expectEqual(names.len, try r.count(arena, query));
    for (full) |hit| try std.testing.expectEqual(@as(f32, 1), hit.score);
    const parsed = try zs.query_parser.parse(arena, &r.schema, "body:/A(LPHA|LPINE)|가./");
    try sameHits(full, try r.searchExhaustive(arena, parsed, 1000));
}

pub fn fuzzyPolicy(policy: zs.multiterm.Rewrite, cap: usize) Query {
    return .{ .root = .{ .multi_term = .{ .field = 0, .kind = .fuzzy, .text = "alpha", .max_edits = 1, .rewrite = policy, .max_expansions = cap } } };
}
pub fn fuzzyState(reader: *zs.IndexReader, arena: std.mem.Allocator) !void {
    for ([_]zs.multiterm.Rewrite{ .constant_score, .scoring_boolean, .top_terms_scoring, .top_terms_blended, .top_terms_boost }) |policy| {
        const query = fuzzyPolicy(policy, 3);
        if (policy == .constant_score or policy == .scoring_boolean) {
            try std.testing.expectError(error.TooManyTerms, reader.searchExhaustive(arena, query, 100));
            continue;
        }
        const full = try reader.searchExhaustive(arena, query, 100);
        for ([_]usize{ 0, 1, 2, 10 }) |k| try sameHits(try reader.search(arena, query, k), full[0..@min(k, full.len)]);
        try std.testing.expectEqual(full.len, try reader.count(arena, query));
        if (policy == .top_terms_blended) {
            const explicit = Query{ .root = .{ .blended_terms = .{ .field = 0, .terms = &.{ .{ .term = "alpha" }, .{ .term = "alhpa", .boost = 0.5 }, .{ .term = "alphb", .boost = 0.5 } } } } };
            try sameHits(full, try reader.searchExhaustive(arena, explicit, 100));
            var all: std.ArrayList(zs.search.Hit) = .empty;
            var after: ?zs.search.PageCursor = null;
            while (true) {
                const page = try reader.searchPage(arena, query, &.{}, 1, after);
                if (page.hits.len == 0) break;
                try all.appendSlice(arena, page.hits);
                after = page.next;
            }
            try sameHits(full, all.items);
        }
    }
}

pub fn allocatedFuzzyPolicies(allocator: std.mem.Allocator, path: []const u8) !void {
    var reader = try zs.IndexReader.open(allocator, io, path);
    defer reader.deinit();
    var state = std.heap.ArenaAllocator.init(allocator);
    defer state.deinit();
    for ([_]zs.multiterm.Rewrite{ .top_terms_scoring, .top_terms_blended, .top_terms_boost }) |policy| {
        const hits = try reader.search(state.allocator(), fuzzyPolicy(policy, 1), 2);
        if (hits.len != 1) return error.WrongFuzzyResult;
    }
    const prefix = Query{ .root = .{ .multi_term = .{ .field = 0, .kind = .fuzzy_prefix, .text = "alp", .max_edits = 1 } } };
    if ((try reader.search(state.allocator(), prefix, 10)).len != 2) return error.WrongFuzzyResult;
}

pub fn prefixState(reader: *zs.IndexReader, arena: std.mem.Allocator, query: Query, expected: []const []const u8) !void {
    const full = try reader.searchExhaustive(arena, query, 100);
    try expectHitIds(reader, arena, full, expected);
    try std.testing.expectEqual(expected.len, try reader.count(arena, query));
    for (full) |hit| try std.testing.expectEqual(@as(f32, 1), hit.score);
    for ([_]usize{ 0, 1, 2, 100 }) |k| try sameHits(try reader.search(arena, query, k), full[0..@min(k, full.len)]);
    var all: std.ArrayList(zs.search.Hit) = .empty;
    var after: ?zs.search.PageCursor = null;
    while (true) {
        const page = try reader.searchPage(arena, query, &.{}, 1, after);
        if (page.hits.len == 0) break;
        try all.appendSlice(arena, page.hits);
        after = page.next;
    }
    try sameHits(full, all.items);
}

pub fn deletionLedgerFaultCase(at: usize) !usize {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var fault = TransactionIoFault{ .at = at };
    active_io_fault = &fault;
    defer active_io_fault = null;
    const fault_io = fault.wrap();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    var writer = try zs.IndexWriter.create(gpa, fault_io, path, &schema);
    defer writer.deinit();
    for (0..2) |_| {
        try add(&writer, "alpha");
        try writer.commit();
    }
    var pinned = try writer.reader();
    defer pinned.deinit();
    fault.enabled = true;
    if (writer.deleteQuery(.{ .root = .match_all })) |deleted| {
        if (writer.flushPendingDeletes()) |_| {
            try std.testing.expect(at == 0);
            try std.testing.expectEqual(@as(usize, 2), deleted);
        } else |_| {
            try std.testing.expect(at != 0 and fault.fired and writer.failed);
            for (writer.mn.segments.items) |meta| {
                try std.testing.expectEqual(@as(u32, 0), meta.del_gen);
                try std.testing.expectEqual(@as(u32, 0), meta.deleted);
            }
        }
    } else |_| {
        try std.testing.expect(at != 0 and fault.fired and writer.failed);
        for (writer.mn.segments.items) |meta| {
            try std.testing.expectEqual(@as(u32, 0), meta.del_gen);
            try std.testing.expectEqual(@as(u32, 0), meta.deleted);
        }
    }
    fault.enabled = false;
    const calls = fault.calls;
    try zs.integrity.checkIndex(gpa, io, path);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    {
        var committed = try zs.IndexReader.open(gpa, io, path);
        defer committed.deinit();
        try std.testing.expectEqual(@as(u64, 2), try committed.count(scratch.allocator(), term("alpha")));
    }
    if (at != 0) {
        try std.testing.expectError(error.WriterFailed, writer.commit());
        try writer.rollback();
        try std.testing.expectEqual(@as(usize, 2), try writer.deleteQuery(.{ .root = .match_all }));
    }
    try writer.commit();
    try zs.integrity.checkIndex(gpa, io, path);
    var committed = try zs.IndexReader.open(gpa, io, path);
    defer committed.deinit();
    try std.testing.expectEqual(@as(u64, 0), try committed.count(scratch.allocator(), term("alpha")));
    try std.testing.expectEqual(@as(u64, 2), try pinned.count(scratch.allocator(), term("alpha")));
    return calls;
}
