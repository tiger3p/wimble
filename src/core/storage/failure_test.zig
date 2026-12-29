const index_mod = @import("../testing/index.zig");
const zs = @import("../root.zig");

// Test-only module dependencies.
const execution_mod = @import("../runtime/execution.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const a = std.testing.allocator;
const io = std.testing.io;
const all: zs.search.Query = .{ .root = .match_all };
const Fault = struct {
    phase: zs.directory.Directory.Phase,
    ordinal: usize = 1,
    calls: usize = 0,
    fn check(ctx: *anyopaque, phase: zs.directory.Directory.Phase) !void {
        const self: *Fault = @ptrCast(@alignCast(ctx));
        if (phase != self.phase) return;
        self.calls += 1;
        if (self.calls == self.ordinal) return error.InjectedIoFailure;
    }
    fn hook(self: *Fault) zs.directory.Directory.Fault {
        return .{ .ctx = self, .check = check };
    }
};
fn definition() !zs.schema.Schema {
    var s = zs.schema.Schema.init(a);
    errdefer s.deinit();
    _ = try s.addField(.{ .name = "id", .type = .string });
    _ = try s.addField(.{ .name = "n", .type = .u64, .fast = true });
    return s;
}
fn add(w: *zs.IndexWriter) !void {
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "a" }, .{ .field_id = 1, .value = "1" } } });
}
fn count(r: *zs.IndexReader, q: zs.search.Query) !u64 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    return r.count(arena.allocator(), q);
}

test "storage manifest failure distinguishes prepublish and published uncertain commit" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    const path = fixture.path();
    var s = try definition();
    defer s.deinit();
    for ([_]zs.directory.Directory.Phase{ .manifest_staged, .manifest_published }) |phase| {
        std.Io.Dir.cwd().deleteTree(io, path) catch {};
        var w = try zs.IndexWriter.create(a, io, path, &s);
        defer w.deinit();
        try add(&w);
        try w.commit();
        var old = try w.reader();
        defer old.deinit();
        try add(&w);
        var fault = Fault{ .phase = phase };
        w.dir.fault = fault.hook();
        const expected_error = if (phase == .manifest_published) error.ManifestPublicationUncertain else error.InjectedIoFailure;
        try std.testing.expectError(expected_error, w.commit());
        try std.testing.expectError(error.WriterFailed, w.commit());
        var disk = try zs.IndexReader.open(a, io, path);
        defer disk.deinit();
        const expected: u64 = if (phase == .manifest_published) 2 else 1;
        try std.testing.expectEqual(expected, try count(&disk, all));
        try std.testing.expectEqual(@as(u64, 1), try count(&old, all));
        w.dir.fault = null;
        try w.rollback();
        try std.testing.expectEqual(expected, w.mn.totalDocs());
        try zs.integrity.checkIndex(a, io, path);
    }
}

test "storage reclamation failure is observable retriable and leaves successful commit usable" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    const path = fixture.path();
    var s = try definition();
    defer s.deinit();
    var w = try zs.IndexWriter.create(a, io, path, &s);
    defer w.deinit();
    try add(&w);
    try w.commit();
    try w.dir.writeSegmentFile("00000000000000000000000000000000", "column", "orphan");
    var fault = Fault{ .phase = .reclaim };
    w.dir.fault = fault.hook();
    try add(&w);
    try w.commit();
    try std.testing.expect(!w.failed);
    try std.testing.expectEqual(error.InjectedIoFailure, w.gc_failure.?);
    var disk = try zs.IndexReader.open(a, io, path);
    defer disk.deinit();
    try std.testing.expectEqual(@as(u64, 2), try count(&disk, all));
    w.dir.fault = null;
    try std.testing.expectEqual(@as(usize, 1), try w.collectGarbage());
    try std.testing.expect(w.gc_failure == null);
}

test "query deletion write failure leaves metadata unchanged until rollback" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    var w = try zs.IndexWriter.create(a, io, path, &schema);
    defer w.deinit();
    for (0..2) |_| {
        try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "alpha" }} });
        try w.commit();
    }
    // The first bitmap and its ledger succeed; the next segment fails.
    var fault = Fault{ .phase = .segment_created, .ordinal = 3 };
    w.dir.fault = fault.hook();
    try std.testing.expectEqual(@as(usize, 2), try w.deleteQuery(all));
    try std.testing.expectError(error.InjectedIoFailure, w.flushPendingDeletes());
    try std.testing.expectEqual(@as(usize, 3), fault.calls);
    try std.testing.expect(w.failed);
    try std.testing.expect(try w.dir.segmentFileExists(w.mn.segments.items[0].idSlice(), "del.1"));
    for (w.mn.segments.items) |meta| {
        try std.testing.expectEqual(@as(u32, 0), meta.del_gen);
        try std.testing.expectEqual(@as(u32, 0), meta.deleted);
    }
    var old = try zs.IndexReader.open(a, io, path);
    defer old.deinit();
    try std.testing.expectEqual(@as(u64, 2), old.numDocs());
    try std.testing.expectError(error.WriterFailed, w.reader());
    w.dir.fault = null;
    try w.rollback();
    try std.testing.expect(!try w.dir.segmentFileExists(w.mn.segments.items[0].idSlice(), "del.1"));
    try std.testing.expectEqual(@as(usize, 2), try w.deleteQuery(.{ .root = .match_all }));
    try w.commit();
    try std.testing.expectEqual(@as(u64, 2), old.numDocs());
    try std.testing.expect(try old.refresh());
    try std.testing.expectEqual(@as(u64, 0), old.numDocs());
    try zs.integrity.checkIndex(a, io, path);
}

test "storage deletion retries after rollback reclamation failure preserve snapshots" {
    for (std.enums.values(enum { both, bitmap, ledger })) |remaining| {
        var fixture = try TestIndex.init();
        defer fixture.deinit();
        var s = try definition();
        defer s.deinit();
        var w = try zs.IndexWriter.create(a, io, fixture.path(), &s);
        defer w.deinit();
        try add(&w);
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "b" }, .{ .field_id = 1, .value = "2" } } });
        try w.commit();
        var committed = try zs.IndexReader.open(a, io, fixture.path());
        defer committed.deinit();
        const first: zs.search.Query = .{ .root = .{ .term = .{ .field = 0, .term = "a" } } };
        const second: zs.search.Query = .{ .root = .{ .term = .{ .field = 0, .term = "b" } } };
        try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(first));
        var abandoned = try w.reader();
        defer abandoned.deinit();
        var fault = Fault{ .phase = .reclaim };
        w.dir.fault = fault.hook();
        try w.rollback();
        try std.testing.expectEqual(error.InjectedIoFailure, w.gc_failure.?);
        try std.testing.expect(!w.failed);
        w.dir.fault = null;
        const id = w.mn.segments.items[0].idSlice();
        if (remaining == .bitmap) try w.dir.deleteSegmentFileChecked(id, "check.1");
        if (remaining == .ledger) try w.dir.deleteSegmentFileChecked(id, "del.1");
        const orphan_ext = if (remaining == .ledger) "check.1" else "del.1";
        const orphan = try w.dir.readSegmentFileAlloc(a, id, orphan_ext);
        defer a.free(orphan);
        try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(second));
        try w.flushPendingDeletes();
        try std.testing.expectEqual(@as(u32, 2), w.mn.segments.items[0].del_gen);
        const unchanged = try w.dir.readSegmentFileAlloc(a, id, orphan_ext);
        defer a.free(unchanged);
        try std.testing.expectEqualSlices(u8, orphan, unchanged);
        var current = try w.reader();
        defer current.deinit();
        try std.testing.expectEqual(@as(u64, 2), try count(&committed, all));
        try std.testing.expectEqual(@as(u64, 0), try count(&abandoned, first));
        try std.testing.expectEqual(@as(u64, 1), try count(&abandoned, second));
        try std.testing.expectEqual(@as(u64, 1), try count(&current, first));
        try std.testing.expectEqual(@as(u64, 0), try count(&current, second));
        try w.commit();
        try zs.integrity.checkIndex(a, io, fixture.path());
        try std.testing.expect(try committed.refresh());
        try std.testing.expectEqual(@as(u64, 1), try count(&committed, first));
        try std.testing.expectEqual(@as(u64, 0), try count(&committed, second));
        try w.optimize();
        try std.testing.expectEqual(@as(u64, 0), try count(&abandoned, first));
        try std.testing.expectEqual(@as(u64, 1), try count(&abandoned, second));
    }
}

test "storage reclamation preserves streaming memtable files before flush" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    const path = fixture.path();
    var s = zs.schema.Schema.init(a);
    defer s.deinit();
    _ = try s.addField(.{ .name = "body", .type = .text, .positions = true, .offsets = true });
    var w = try zs.IndexWriter.create(a, io, path, &s);
    defer w.deinit();
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "alpha beta" }} });
    try w.dir.writeSegmentFile("0000000000000000", "column", "orphan");
    try std.testing.expectEqual(@as(usize, 1), try w.collectGarbage());
    var pending = try w.reader();
    defer pending.deinit();
    try std.testing.expectEqual(@as(u64, 1), try count(&pending, all));
    const query: zs.search.Query = .{ .root = .{ .term = .{ .field = 0, .term = "alpha" } } };
    var highlighted = try pending.highlight(a, query, .{ .segment_ord = 0, .doc_id = 0 }, 0, .{});
    defer highlighted.deinit();
    try std.testing.expectEqualStrings("<mark>alpha</mark> beta", highlighted.passages[0].html);
    try w.commit();
    var disk = try zs.IndexReader.open(a, io, path);
    defer disk.deinit();
    try std.testing.expectEqual(@as(u64, 1), try count(&disk, query));
}

test "storage deletion snapshot identity survives rollback and writer reopen" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    const path = fixture.path();
    var s = try definition();
    defer s.deinit();
    var old = blk: {
        var w = try zs.IndexWriter.create(a, io, path, &s);
        defer w.deinit();
        for ([_][]const u8{ "a", "b", "c" }, [_][]const u8{ "1", "2", "3" }) |id, n| {
            try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = id }, .{ .field_id = 1, .value = n } } });
        }
        try w.commit();
        try std.testing.expectEqual(@as(usize, 1), try w.deleteExactTerm("id", "a"));
        var snapshot = try w.reader();
        errdefer snapshot.deinit();
        try w.rollback();
        break :blk snapshot;
    };
    defer old.deinit();
    var prepared = try old.prepare(a, all);
    defer prepared.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const sorts = [_]zs.search.SortSpec{.{ .field = 1 }};
    const cursor = (try old.searchPage(arena.allocator(), all, &sorts, 1, null)).next.?;
    var w = try zs.IndexWriter.open(a, io, path);
    defer w.deinit();
    try std.testing.expectEqual(@as(usize, 1), try w.deleteExactTerm("id", "c"));
    var current = try w.reader();
    defer current.deinit();
    // Same physical segment, generation and deleted count; the live documents differ.
    try std.testing.expectEqual(old.segments[0].meta.del_gen, current.segments[0].meta.del_gen);
    try std.testing.expectEqual(old.segments[0].meta.deleted, current.segments[0].meta.deleted);
    const a_query: zs.search.Query = .{ .root = .{ .term = .{ .field = 0, .term = "a" } } };
    const c_query: zs.search.Query = .{ .root = .{ .term = .{ .field = 0, .term = "c" } } };
    try std.testing.expectEqual(@as(u64, 0), try count(&old, a_query));
    try std.testing.expectEqual(@as(u64, 1), try count(&old, c_query));
    try std.testing.expectEqual(@as(u64, 1), try count(&current, a_query));
    try std.testing.expectEqual(@as(u64, 0), try count(&current, c_query));
    try std.testing.expectError(error.StalePreparedQuery, current.searchPrepared(arena.allocator(), &prepared, 1));
    try std.testing.expectError(error.StaleCursor, current.searchPage(arena.allocator(), all, &sorts, 1, cursor));
    try w.commit();
    var disk = try zs.IndexReader.open(a, io, path);
    defer disk.deinit();
    try std.testing.expectEqualSlices(u8, &current.snapshot_hash, &disk.snapshot_hash);
    try std.testing.expect(try old.refresh());
    try std.testing.expectEqual(@as(u64, 1), try count(&old, a_query));
    try std.testing.expectEqual(@as(u64, 0), try count(&old, c_query));
}

test "storage file sink releases copied patch when queue allocation fails" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    const path = fixture.path();
    var dir = try zs.directory.Directory.create(a, io, path);
    defer dir.close();
    try dir.dir.createDir(io, "segments", .default_dir);
    // Buffer and sink allocate first; fail the list growth after copying a patch.
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 3 });
    {
        const sink = try zs.directory.FileSink.create(failing.allocator(), io, &dir, "0000000000000000", "idx");
        defer sink.abort();
        var output = sink.sink();
        try std.testing.expectError(error.OutOfMemory, output.patch(0, "abcd"));
        try std.testing.expectEqual(@as(usize, 0), sink.patches.items.len);
    }
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}
test "storage deletion final sync cancellation preserves all segment metadata and rollback" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    const path = fixture.path();
    var schema = try definition();
    defer schema.deinit();
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    try add(&writer);
    try writer.flushSegment();
    try add(&writer);
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    const Cancel = struct {
        flag: *std.atomic.Value(bool),
        writes: usize = 0,
        cancel_after: usize,
        fn check(ctx: *anyopaque, phase: zs.directory.Directory.Phase) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (phase != .segment_synced) return;
            self.writes += 1;
            if (self.writes == self.cancel_after) self.flag.store(true, .release);
        }
    };
    var cancelled = std.atomic.Value(bool).init(false);
    // Each segment writes both its deletion bitmap and derived integrity ledger.
    const expected_writes = writer.mn.segments.items.len * 2;
    var hook = Cancel{ .flag = &cancelled, .cancel_after = expected_writes };
    writer.dir.fault = .{ .ctx = &hook, .check = Cancel.check };
    {
        var scope = execution_mod.Scope{ .cancelled = &cancelled, .max_work = std.math.maxInt(usize) };
        scope.enter();
        defer scope.leave();
        try std.testing.expectEqual(@as(usize, 2), try writer.deleteQuery(all));
        try std.testing.expectError(error.SearchCancelled, writer.flushPendingDeletes());
    }
    try std.testing.expectEqual(expected_writes, hook.writes);
    try std.testing.expect(writer.failed);
    for (writer.mn.segments.items) |meta| {
        try std.testing.expectEqual(@as(u32, 0), meta.del_gen);
        try std.testing.expectEqual(@as(u64, 0), meta.del_stamp);
        try std.testing.expectEqual(@as(u32, 0), meta.deleted);
    }
    try std.testing.expectError(error.WriterFailed, writer.commit());
    var disk = try zs.IndexReader.open(a, io, path);
    defer disk.deinit();
    try std.testing.expectEqual(@as(u64, 2), try count(&disk, all));
    try std.testing.expectEqual(@as(u64, 2), try count(&pinned, all));
    writer.dir.fault = null;
    cancelled.store(false, .release);
    try writer.rollback();
    try std.testing.expectEqual(@as(usize, 2), try writer.deleteQuery(all));
    try writer.commit();
    var latest = try zs.IndexReader.open(a, io, path);
    defer latest.deinit();
    try std.testing.expectEqual(@as(u64, 0), try count(&latest, all));
    try std.testing.expectEqual(@as(u64, 2), try count(&pinned, all));
    try zs.integrity.checkIndex(a, io, path);
}

test "storage optional segment probe distinguishes absence from read failure" {
    const Probe = struct {
        failure: std.Io.File.OpenError,
        calls: usize = 0,
        fn open(context: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            return self.failure;
        }
    };
    var probe = Probe{ .failure = error.FileNotFound };
    var table = io.vtable.*;
    table.dirOpenFile = Probe.open;
    var dir = zs.directory.Directory{ .gpa = a, .io = .{ .userdata = &probe, .vtable = &table }, .dir = std.Io.Dir.cwd() };
    // The probe opens no real file and changes no filesystem permissions.
    try std.testing.expect(!try @as(anyerror!bool, dir.segmentFileExists("0000000000000000", "ledger")));
    probe.failure = error.AccessDenied;
    try std.testing.expectError(error.AccessDenied, @as(anyerror!bool, dir.segmentFileExists("0000000000000000", "ledger")));
    probe.failure = error.SystemResources;
    try std.testing.expectError(error.SystemResources, @as(anyerror!bool, dir.segmentFileExists("0000000000000000", "ledger")));
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
    // The real integrity entry must fail at the optional-ledger probe, before
    // allocating/recomputing checksums or publishing a replacement ledger.
    probe.failure = error.AccessDenied;
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    const meta = zs.segment.SegmentMeta{ .id = "0000000000000000".*, .num_docs = 0, .total_tokens = &.{}, .doc_counts = &.{} };
    try std.testing.expectError(error.AccessDenied, zs.integrity.write(a, &dir, &meta, &schema));
    try std.testing.expectEqual(@as(usize, 4), probe.calls);
}

test "storage uncertain publication defers reclamation until writer recovery" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var s = try definition();
    defer s.deinit();
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &s);
    defer writer.deinit();
    try add(&writer);
    var fault = Fault{ .phase = .manifest_published };
    writer.dir.fault = fault.hook();
    try std.testing.expectError(error.ManifestPublicationUncertain, writer.commit());
    writer.dir.fault = null;
    try std.testing.expectError(error.GarbageCollectionDeferred, writer.collectGarbage());
    try writer.rollback();
    try std.testing.expect(!writer.failed);
    _ = try writer.collectGarbage();
    var recovered = try zs.IndexReader.open(a, io, fixture.path());
    defer recovered.deinit();
    try std.testing.expectEqual(@as(u64, 1), try count(&recovered, all));
}

test "storage rollback preserves failed ownership until manifest namespace is durable" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var s = try definition();
    defer s.deinit();
    var writer = try zs.IndexWriter.create(a, io, fixture.path(), &s);
    defer writer.deinit();
    try add(&writer);
    var fault = Fault{ .phase = .manifest_published };
    writer.dir.fault = fault.hook();
    try std.testing.expectError(error.ManifestPublicationUncertain, writer.commit());
    writer.dir.fault = null;
    // Make the namespace durability step fail without changing the manifest.
    try writer.dir.dir.rename("tmp", writer.dir.dir, "held-tmp", io);
    defer writer.dir.dir.rename("held-tmp", writer.dir.dir, "tmp", io) catch {};
    try std.testing.expectError(error.FileNotFound, writer.rollback());
    try std.testing.expect(writer.failed);
    try std.testing.expectEqual(@as(u64, 1), writer.mn.totalDocs());
    try writer.dir.dir.rename("held-tmp", writer.dir.dir, "tmp", io);
    try writer.rollback();
    try std.testing.expect(!writer.failed);
    var recovered = try zs.IndexReader.open(a, io, fixture.path());
    defer recovered.deinit();
    try std.testing.expectEqual(@as(u64, 1), try count(&recovered, all));
}
