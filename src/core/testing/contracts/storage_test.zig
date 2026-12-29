const support = @import("support.zig");
const allocation_test_mod = support.allocation_test_mod;
const zs = support.zs;
const writer_mod = support.writer_mod;
const extra_mod = support.extra_mod;
const std = support.std;
const TestIndex = support.TestIndex;
const Query = support.Query;
const gpa = support.gpa;
const io = support.io;
const fresh = support.fresh;
const corruptSegment = support.corruptSegment;
const add = support.add;
const term = support.term;
const sameHits = support.sameHits;
const expectIds = support.expectIds;
const expectHitIds = support.expectHitIds;
const allocatedWriterOpen = support.allocatedWriterOpen;
const allocatedReaderOpen = support.allocatedReaderOpen;
const ConcurrentRead = support.ConcurrentRead;
const transactionFaultCase = support.transactionFaultCase;
const allocatedCheckIndex = support.allocatedCheckIndex;
const renewTestLedger = support.renewTestLedger;
const deletionLedgerFaultCase = support.deletionLedgerFaultCase;

test "segment generation and streaming files cannot overwrite existing immutable names" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .stored = true });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    try add(&w, "alpha");
    try w.commit();
    const id = w.mn.segments.items[0].id;
    try std.testing.expectError(error.PathAlreadyExists, w.dir.writeSegmentFile(&id, "store", "bad"));
    try std.testing.expectError(error.PathAlreadyExists, w.dir.writeSegmentFile(&id, "check.0", "{}"));
    try std.testing.expectError(error.PathAlreadyExists, zs.directory.FileSink.create(gpa, io, &w.dir, &id, "store"));
    try zs.integrity.checkIndex(gpa, io, path);
    try w.commit();
    var r = try w.reader();
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const hit = (try r.search(a, term("alpha"), 1))[0];
    const fields = try r.storedFieldsEncoded(a, hit);
    try std.testing.expectEqualStrings("alpha", fields[0].value);
}

test "later segment query errors cannot publish earlier deletion matches" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    try add(&w, "alpha");
    try w.commit();
    try add(&w, "alpha alphabeta");
    try w.commit();
    const query = Query{ .root = .{ .multi_term = .{ .field = 0, .text = "alpha", .kind = .prefix, .max_expansions = 1 } } };
    try std.testing.expectError(error.TooManyTerms, w.deleteQuery(query));
    try std.testing.expect(w.failed);
    for (w.mn.segments.items) |meta| {
        try std.testing.expectEqual(@as(u32, 0), meta.deleted);
        try std.testing.expectEqual(@as(u32, 0), meta.del_gen);
        try std.testing.expect(!try w.dir.segmentFileExists(meta.idSlice(), "del.1"));
    }
    try std.testing.expectError(error.WriterFailed, w.commit());
    try w.rollback();
    var reader = try w.reader();
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expectEqual(@as(u64, 2), try reader.count(arena.allocator(), .{ .root = .match_all }));
    try std.testing.expectEqual(@as(usize, 0), try w.deleteQuery(.{ .root = .match_none }));
    try std.testing.expectEqual(@as(usize, 2), try w.deleteQuery(.{ .root = .match_all }));
    try w.optimize();
    try zs.integrity.checkIndex(gpa, io, path);
    var empty = try zs.IndexReader.open(gpa, io, path);
    defer empty.deinit();
    try std.testing.expectEqual(@as(u64, 0), empty.numDocs());
}

test "query deletion exhausts posting blocks and preserves prior tombstones" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "id", .type = .string });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    for (0..300) |i| {
        var buf: [24]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "d{d}", .{i});
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "alpha" }, .{ .field_id = 1, .value = id } } });
    }
    try add(&w, "beta");
    try w.commit();
    try std.testing.expectEqual(@as(usize, 1), try w.deleteExactTerm("id", "d0"));
    try std.testing.expectEqual(@as(usize, 299), try w.deleteQuery(term("alpha")));
    try std.testing.expectEqual(@as(usize, 0), try w.deleteQuery(term("alpha")));
    try w.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expectEqual(@as(u64, 1), reader.numDocs());
    try std.testing.expectEqual(@as(u64, 0), try reader.count(arena.allocator(), term("alpha")));
    try std.testing.expectEqual(@as(u64, 1), try reader.count(arena.allocator(), term("beta")));
    try zs.integrity.checkIndex(gpa, io, path);
}

test "writer open releases ownership and lock at every allocation failure" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    {
        var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
        defer writer.deinit();
        try add(&writer, "alpha beta");
        try writer.commit();
    }
    try allocation_test_mod.checkAllFailures(gpa, allocatedWriterOpen, .{path});
    try allocation_test_mod.checkAllFailures(gpa, allocatedReaderOpen, .{path});
}

test "exact term updates and analyzed deletes never truncate tokens" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    const long = &@as([8 * 20:0]u8, comptime repeat: {
        @setEvalBranchQuota(1080);
        var bytes: [8 * 20:0]u8 = undefined;
        for (0..20) |i| @memcpy(bytes[i * 8 ..][0..8], "longterm");
        bytes[8 * 20] = 0;
        break :repeat bytes;
    });
    try add(&writer, long);
    try add(&writer, "last");
    try add(&writer, "alpha beta");
    try writer.commit();
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteExactTerm("body", long));
    try std.testing.expectEqual(@as(usize, 0), try writer.updateEncodedDocument("body", "alpha beta", .{ .fields = &.{.{ .field_id = 0, .value = "replacement" }} }));
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteTerm("body", "a b c d e f g h i j k l m n o p q r s last"));
    try writer.commit();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expectEqual(@as(u64, 2), try reader.count(arena.allocator(), .{ .root = .match_all }));
}

test "full long tokens survive commit NRT delete merge and bounded rejection" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    const long = &@as([5 * 1000:0]u8, comptime repeat: {
        @setEvalBranchQuota(5000);
        var bytes: [5 * 1000:0]u8 = undefined;
        for (0..1000) |i| @memcpy(bytes[i * 5 ..][0..5], "ABCDE");
        bytes[5 * 1000] = 0;
        break :repeat bytes;
    });
    const lower = &@as([5 * 1000:0]u8, comptime repeat: {
        @setEvalBranchQuota(5000);
        var bytes: [5 * 1000:0]u8 = undefined;
        for (0..1000) |i| @memcpy(bytes[i * 5 ..][0..5], "abcde");
        bytes[5 * 1000] = 0;
        break :repeat bytes;
    });
    const boundary = try gpa.alloc(u8, zs.formats.max_term_len);
    defer gpa.free(boundary);
    @memset(boundary, 'z');
    const invalid = try gpa.alloc(u8, zs.formats.max_term_len + 1);
    defer gpa.free(invalid);
    @memset(invalid, 'y');
    try add(&writer, long);
    try writer.commit();
    try add(&writer, boundary);
    try std.testing.expectError(error.TermTooLong, add(&writer, invalid));
    try std.testing.expectError(error.InvalidUtf8, add(&writer, &.{0xff}));
    try std.testing.expect(!writer.failed);
    try add(&writer, &@as([3 * 2000:0]u8, comptime repeat: {
        @setEvalBranchQuota(9000);
        var bytes: [3 * 2000:0]u8 = undefined;
        for (0..2000) |i| @memcpy(bytes[i * 3 ..][0..3], "가");
        bytes[3 * 2000] = 0;
        break :repeat bytes;
    }));
    var snapshot = try writer.reader();
    defer snapshot.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(u64, 3), try snapshot.count(a, .{ .root = .match_all }));
    try std.testing.expectEqual(@as(u64, 1), try snapshot.count(a, term(lower)));
    try std.testing.expectEqual(@as(u64, 0), try snapshot.count(a, term(lower[0..128])));
    try std.testing.expectEqual(@as(u64, 1), try snapshot.count(a, term(boundary)));
    const cjk = try zs.analysis.tokenizeAll(a, &zs.analysis.default_analyzer, &@as([3 * 2000:0]u8, comptime repeat: {
        @setEvalBranchQuota(9000);
        var bytes: [3 * 2000:0]u8 = undefined;
        for (0..2000) |i| @memcpy(bytes[i * 3 ..][0..3], "가");
        bytes[3 * 2000] = 0;
        break :repeat bytes;
    }));
    try std.testing.expectEqual(@as(usize, 1999), cjk.len);
    try std.testing.expectEqual(@as(u32, 1998), cjk[cjk.len - 1].pos);
    try std.testing.expectEqual(@as(u32, 6000), cjk[cjk.len - 1].end);
    try std.testing.expectEqual(@as(usize, 1), try writer.deleteExactTerm("body", lower));
    try writer.commit();
    try writer.optimize();
    var reader = try zs.IndexReader.open(gpa, io, path);
    defer reader.deinit();
    try std.testing.expectEqual(@as(u64, 2), try reader.count(a, .{ .root = .match_all }));
    try std.testing.expectEqual(@as(u64, 1), try reader.count(a, term(boundary)));
    try std.testing.expectEqual(@as(u64, 1), try snapshot.count(a, term(lower)));
    const hits = try snapshot.search(a, term(lower), 1);
    const fields = try snapshot.storedFieldsEncoded(a, hits[0]);
    try std.testing.expectEqualStrings(long, fields[0].value);
    try zs.integrity.checkIndex(gpa, io, path);
}

test "NRT, atomic update visibility, committed refresh, rollback and live count" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "id", .type = .string });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "old" }, .{ .field_id = 1, .value = "A" } } });
    try w.commit();
    var r = try zs.IndexReader.open(gpa, io, path);
    defer r.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try w.updateEncodedDocument("id", "A", .{ .fields = &.{ .{ .field_id = 0, .value = "new" }, .{ .field_id = 1, .value = "A" } } });
    try std.testing.expectEqual(@as(u64, 1), try r.count(arena, term("old")));
    try std.testing.expectEqual(@as(u64, 0), try r.count(arena, term("new")));
    var nrt = try w.reader();
    defer nrt.deinit();
    try std.testing.expectEqual(@as(u64, 0), try nrt.count(arena, term("old")));
    try std.testing.expectEqual(@as(u64, 1), try nrt.count(arena, term("new")));
    try w.commit();
    try std.testing.expect(try r.refresh());
    try std.testing.expect(!try r.refresh());
    try std.testing.expectEqual(@as(u64, 1), try r.count(arena, .{ .root = .match_all }));
    try add(&w, "uncommitted");
    try std.testing.expectEqual(@as(usize, 1), try w.deleteTerm("body", "uncommitted"));
    try w.rollback();
    try w.commit();
    try std.testing.expect(!try r.refresh());
    try std.testing.expectEqual(@as(u64, 0), try r.count(arena, term("uncommitted")));
}

test "exclusive writer, existing index protection, validation and checksum corruption" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "price", .type = .i64 });
    {
        var w = try zs.IndexWriter.create(gpa, io, path, &schema);
        defer w.deinit();
        try std.testing.expectError(error.WriterLocked, zs.IndexWriter.open(gpa, io, path));
        try add(&w, "original");
        try w.commit();
        try std.testing.expectError(error.InvalidNumber, w.updateEncodedDocument("body", "original", .{ .fields = &.{.{ .field_id = 1, .value = "bad" }} }));
        try w.commit();
        try zs.integrity.checkIndex(gpa, io, path);
        _ = try w.deleteTerm("body", "original");
        try w.commit();
        try zs.integrity.checkIndex(gpa, io, path);
        try w.rollback();
    }
    try std.testing.expectError(error.IndexAlreadyExists, zs.IndexWriter.create(gpa, io, path, &schema));
    var dir = try zs.directory.Directory.open(gpa, io, path);
    defer dir.close();
    var mn = (try zs.manifest.read(gpa, &dir)).?;
    defer mn.deinit();
    const meta = &mn.segments.items[0];
    const bytes = try dir.readSegmentFileAlloc(gpa, meta.idSlice(), zs.directory.ext_store);
    defer gpa.free(bytes);
    bytes[bytes.len - 1] ^= 1;
    try corruptSegment(&dir, meta.idSlice(), zs.directory.ext_store, bytes);
    try std.testing.expectError(error.CorruptFile, zs.integrity.checkIndex(gpa, io, path));
}

test "merge rejects corrupt committed input without publishing replacement metadata" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .stored = true });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    try add(&w, "alpha");
    try w.commit();
    try add(&w, "beta");
    try w.commit();
    const first = w.mn.segments.items[0].id;
    const second = w.mn.segments.items[1].id;
    const bytes = try w.dir.readSegmentFileAlloc(gpa, &first, "store");
    defer gpa.free(bytes);
    bytes[6] ^= 1;
    try corruptSegment(&w.dir, &first, "store", bytes);
    try std.testing.expectError(error.CorruptFile, w.optimize());
    try std.testing.expect(w.failed);
    try std.testing.expectEqual(@as(usize, 2), w.mn.segments.items.len);
    try std.testing.expectEqualSlices(u8, &first, &w.mn.segments.items[0].id);
    try std.testing.expectEqualSlices(u8, &second, &w.mn.segments.items[1].id);
    try std.testing.expectError(error.WriterFailed, w.commit());
    try std.testing.expectError(error.CorruptFile, zs.integrity.checkIndex(gpa, io, path));
}

test "commit and optimize tolerate failure at every observed write patch sync and rename boundary" {
    for ([_]bool{ false, true }) |optimize| {
        var index_fixture = try TestIndex.init();
        defer index_fixture.deinit();
        const path = index_fixture.path();
        const operations = try transactionFaultCase(path, optimize, 0);
        try std.testing.expect(operations > 10);
        for (1..operations + 1) |at| _ = try transactionFaultCase(path, optimize, at);
    }
}

test "invalid deletion and update terms do not poison a healthy writer" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    try add(&w, "alpha");
    try std.testing.expectError(error.InvalidUtf8, w.deleteTerm("body", "\xffalpha"));
    try std.testing.expectError(error.InvalidUtf8, w.deleteExactTerm("body", "\xffalpha"));
    try std.testing.expectError(error.TermTooLong, w.deleteExactTerm("body", &@as([1 * 32767:0]u8, comptime repeat: {
        @setEvalBranchQuota(132068);
        var bytes: [1 * 32767:0]u8 = undefined;
        for (0..32767) |i| @memcpy(bytes[i * 1 ..][0..1], "x");
        bytes[1 * 32767] = 0;
        break :repeat bytes;
    })));
    try std.testing.expectError(error.UnknownField, w.updateEncodedDocument("missing", "alpha", .{}));
    try std.testing.expectError(error.InvalidUtf8, w.updateEncodedDocument("body", "\xffalpha", .{}));
    // A malformed replacement must fail before deleting the matching old document.
    try std.testing.expectError(error.UnknownField, w.updateEncodedDocument("body", "alpha", .{ .fields = &.{.{ .field_id = 99, .value = "replacement" }} }));
    try std.testing.expectError(error.InvalidUtf8, w.updateEncodedDocument("body", "alpha", .{ .fields = &.{.{ .field_id = 0, .value = "\xff" }} }));
    try std.testing.expect(!w.failed);
    try w.commit();
    var reader = try w.reader();
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expectEqual(@as(u64, 1), try reader.count(arena.allocator(), term("alpha")));
}

test "deep check rejects valid-checksum inconsistent norms and unsafe score bounds" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    for ([_]bool{ false, true }) |score_bound| {
        try fresh(path);
        var schema = zs.schema.Schema.init(gpa);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
        var w = try zs.IndexWriter.create(gpa, io, path, &schema);
        defer w.deinit();
        try add(&w, "alpha alpha beta");
        try w.commit();
        try zs.integrity.checkIndex(gpa, io, path);
        const id = w.mn.segments.items[0].id;
        const ext = if (score_bound) "idx" else "fieldnorm";
        const bytes = try w.dir.readSegmentFileAlloc(gpa, &id, ext);
        defer gpa.free(bytes);
        if (score_bound) {
            // First compact posting's minimum norm exceeds the document's
            // actual norm. Valid physical checksums must not bless this unsafe bound.
            bytes[8] = 127;
        } else {
            bytes[14] = zs.formats.quantizeLen(4); // Actual postings have three tokens.
        }
        try corruptSegment(&w.dir, &id, ext, bytes);
        try renewTestLedger(&w);
        try std.testing.expectError(error.CorruptFile, zs.integrity.checkIndex(gpa, io, path));
    }
}

test "manifest cannot claim deletions without a deletion generation" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    try add(&w, "alpha");
    try w.commit();
    w.mn.segments.items[0].deleted = 1;
    try zs.manifest.write(gpa, &w.dir, &w.mn);
    try std.testing.expectError(error.CorruptManifest, zs.IndexReader.open(gpa, io, path));
}

test "automatic flush merge keeps the committed root until publication" {
    var fixture = try TestIndex.init();
    defer fixture.deinit();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    try fresh(fixture.path());
    var writer = try zs.IndexWriter.create(gpa, io, fixture.path(), &schema);
    defer writer.deinit();
    writer.budget = 0;
    try add(&writer, "alpha");
    try writer.commit();
    var original = try zs.IndexReader.open(gpa, io, fixture.path());
    defer original.deinit();
    for (1..zs.merge.merge_factor) |_| try add(&writer, "alpha");
    try std.testing.expectEqual(@as(usize, 1), writer.mn.segments.items.len);
    _ = try writer.collectGarbage();
    var disk = try zs.IndexReader.open(gpa, io, fixture.path());
    defer disk.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    try std.testing.expectEqual(@as(u64, 1), try disk.count(scratch.allocator(), term("alpha")));
    try writer.commit();
    try std.testing.expect(try disk.refresh());
    try std.testing.expectEqual(@as(u64, zs.merge.merge_factor), try disk.count(scratch.allocator(), term("alpha")));
    try std.testing.expectEqual(@as(u64, 1), try original.count(scratch.allocator(), term("alpha")));
}

test "deletion bitmap and derived ledger failures never publish a partial generation" {
    const calls = try deletionLedgerFaultCase(0);
    try std.testing.expect(calls >= 4);
    for (1..calls + 1) |at| _ = try deletionLedgerFaultCase(at);
}

test "shared immutable reader supports concurrent query and cross block stored field reads" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    var buf: [32]u8 = undefined;
    for (0..150) |i| try add(&w, try std.fmt.bufPrint(&buf, "alpha doc{d}", .{i}));
    try w.commit();
    var r = try w.reader();
    defer r.deinit();
    var contexts: [4]ConcurrentRead = undefined;
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (&contexts, 0..) |*ctx, i| {
        ctx.* = .{ .reader = &r, .worker = @intCast(i) };
        threads[i] = try std.Thread.spawn(.{}, ConcurrentRead.run, .{ctx});
        started += 1;
    }
    for (threads) |thread| thread.join();
    started = 0;
    for (contexts) |ctx| if (ctx.failure) |failure| return failure;
}

test "numeric decode errors propagate and readers reject missing required columns" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "price", .type = .u64 });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "123" }} });
    try w.commit();
    var reader = try w.reader();
    defer reader.deinit();
    const seg = &reader.segments[0];
    try std.testing.expectEqual(@as(u64, 123), try seg.columnValue(0, 0));
    try std.testing.expectError(error.CorruptFile, seg.columnValue(0, 1));
    const saved = seg.column_reader.?;
    const corrupt = try gpa.dupe(u8, saved.image);
    defer gpa.free(corrupt);
    // Header 8, column header 10, then min u64 and packed width.
    corrupt[26] = 65;
    seg.column_reader = try zs.formats.ColumnReader.init(corrupt);
    try std.testing.expectError(error.CorruptFile, seg.columnValue(0, 0));
    seg.column_reader = saved;
    var filename: [64]u8 = undefined;
    try w.dir.dir.deleteFile(io, try std.fmt.bufPrint(&filename, "segments/{s}.column", .{w.mn.segments.items[0].idSlice()}));
    try std.testing.expectError(error.CorruptFile, zs.IndexReader.open(gpa, io, path));
}

test "deep check rejects valid-checksum nonfinite and stored-column disagreement" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    for ([_]bool{ false, true }) |stored| {
        try fresh(path);
        var schema = zs.schema.Schema.init(gpa);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "number", .type = .f64, .stored = stored });
        var w = try zs.IndexWriter.create(gpa, io, path, &schema);
        defer w.deinit();
        try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "1" }} });
        try w.commit();
        try zs.integrity.checkIndex(gpa, io, path);
        var column: std.ArrayList(u8) = .empty;
        defer column.deinit(gpa);
        const value = if (stored) try writer_mod.parseNumeric(.f64, "2") else std.math.maxInt(u64);
        try zs.formats.writeColumns(&column, gpa, 1, &.{.{ .field_id = 0, .values = &.{value} }});
        try corruptSegment(&w.dir, w.mn.segments.items[0].idSlice(), "column", column.items);
        try renewTestLedger(&w);
        try std.testing.expectError(error.CorruptFile, zs.integrity.checkIndex(gpa, io, path));
    }
}

test "stored field corruption is rejected by public lookup without schema indexing or leaked allocations" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    for (0..3) |mode| {
        try fresh(path);
        var schema = zs.schema.Schema.init(gpa);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "body", .type = .text, .stored = true });
        _ = try schema.addField(.{ .name = "hidden", .type = .string, .stored = false });
        var w = try zs.IndexWriter.create(gpa, io, path, &schema);
        defer w.deinit();
        try add(&w, "alpha");
        try w.commit();
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        var list_sink = zs.formats.ListSink{ .gpa = gpa, .list = &bytes };
        var store = try zs.formats.DocStoreWriter.init(gpa, list_sink.sink());
        defer store.deinit();
        const bad_id: u16 = if (mode == 0) 65535 else if (mode == 1) 1 else 0;
        const fields = [_]zs.formats.StoredField{ .{ .field_id = bad_id, .value = "alpha" }, .{ .field_id = 0, .value = "duplicate" } };
        try store.addDoc(fields[0..if (mode == 2) @as(usize, 2) else 1]);
        try store.finish();
        try corruptSegment(&w.dir, w.mn.segments.items[0].idSlice(), "store", bytes.items);
        try renewTestLedger(&w);
        var r = try w.reader();
        defer r.deinit();
        try std.testing.expectError(error.CorruptFile, r.storedFieldsEncoded(gpa, .{ .segment_ord = 0, .doc_id = 0, .score = 0 }));
        try std.testing.expectError(error.CorruptFile, zs.integrity.checkIndex(gpa, io, path));
    }
}

test "query deletion covers pending matches and preserves commit NRT vector and merge snapshots" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "id", .type = .string });
    _ = try schema.addField(.{ .name = "price", .type = .i64 });
    _ = try schema.addField(.{ .name = "embedding", .type = .vector, .dimensions = 2, .metric = .cosine });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    const bodies = [_][]const u8{ "alpha beta", "alpha gamma", "alpha beta", "alpha beta keep", "alpha beta" };
    const names = [_][]const u8{ "A", "B", "C", "D", "E" };
    const prices = [_][]const u8{ "-5", "-5", "10", "-5", "-10" };
    for (bodies, names, prices, 0..) |body, id, price, i| {
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = body }, .{ .field_id = 1, .value = id }, .{ .field_id = 2, .value = price } }, .vectors = &.{.{ .field_id = 3, .values = &.{ 1, 0 } }} });
        if (i == 1 or i == 3) try w.commit();
    }
    var old = try zs.IndexReader.open(gpa, io, path);
    defer old.deinit();
    var before = try w.reader();
    defer before.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const query = try zs.query_parser.parse(arena, &schema, "body:\"alpha beta\" AND price:[-10 TO 0] AND NOT body:keep");
    try std.testing.expectEqual(@as(usize, 2), try w.deleteQuery(query));
    try std.testing.expectEqual(@as(usize, 0), try w.deleteQuery(query));
    try expectIds(&old, arena, &.{ "A", "B", "C", "D" });
    try expectIds(&before, arena, &.{ "A", "B", "C", "D", "E" });
    var deleted_nrt = try w.reader();
    defer deleted_nrt.deinit();
    try expectIds(&deleted_nrt, arena, &.{ "B", "C", "D" });
    try expectHitIds(&deleted_nrt, arena, try deleted_nrt.knn(arena, 3, &.{ 1, 0 }, 10, null), &.{ "B", "C", "D" });
    try expectHitIds(&deleted_nrt, arena, try deleted_nrt.hybrid(arena, term("alpha"), 3, &.{ 1, 0 }, 10, null, .{}), &.{ "B", "C", "D" });
    // Inserts after the deletion operation must not inherit that query's tombstones.
    try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "alpha beta" }, .{ .field_id = 1, .value = "F" }, .{ .field_id = 2, .value = "-10" } }, .vectors = &.{.{ .field_id = 3, .values = &.{ 1, 0 } }} });
    try w.commit();
    try expectIds(&old, arena, &.{ "A", "B", "C", "D" });
    try std.testing.expect(try old.refresh());
    try expectIds(&old, arena, &.{ "B", "C", "D", "F" });
    try std.testing.expectEqual(@as(usize, 4), try w.deleteQuery(.{ .root = .match_all }));
    try w.rollback();
    try w.optimize();
    var merged = try zs.IndexReader.open(gpa, io, path);
    defer merged.deinit();
    try expectIds(&merged, arena, &.{ "B", "C", "D", "F" });
    try expectHitIds(&merged, arena, try merged.knn(arena, 3, &.{ 1, 0 }, 10, null), &.{ "B", "C", "D", "F" });
    // Old NRT readers retain original document and vector views after GC/merge.
    try expectIds(&before, arena, &.{ "A", "B", "C", "D", "E" });
    try expectIds(&deleted_nrt, arena, &.{ "B", "C", "D" });
    try zs.integrity.checkIndex(gpa, io, path);
}

test "merge aligns stored blocks after partial input and deleted rows with numeric vectors" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .stored = true });
    _ = try schema.addField(.{ .name = "id", .type = .string, .stored = true });
    _ = try schema.addField(.{ .name = "price", .type = .i64, .stored = true });
    _ = try schema.addField(.{ .name = "embedding", .type = .vector, .dimensions = 2, .metric = .dot, .stored = false });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    for (0..260) |i| {
        var id_buffer: [16]u8 = undefined;
        var price_buffer: [16]u8 = undefined;
        const row = [_]f32{ @floatFromInt(i + 1), -@as(f32, @floatFromInt(i)) };
        const vector = [_]zs.schema.VectorField{.{ .field_id = 3, .values = &row }};
        try w.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = "alpha alpha beta" },
            .{ .field_id = 1, .value = try std.fmt.bufPrint(&id_buffer, "d{d}", .{i}) },
            .{ .field_id = 2, .value = try std.fmt.bufPrint(&price_buffer, "{d}", .{@as(i64, @intCast(i)) - 130}) },
        }, .vectors = if (i % 7 == 0) &.{} else &vector });
        if (i == 0 or i == 129 or i == 259) try w.commit();
    }
    try std.testing.expectEqual(@as(usize, 1), try w.deleteExactTerm("id", "d1"));
    try w.commit();
    var original = try w.reader();
    defer original.deinit();
    try w.optimize();
    var merged = try w.reader();
    defer merged.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]*zs.IndexReader{ &original, &merged }) |reader| {
        const hits = try reader.searchSorted(a, .{ .root = .match_all }, .{ .field = 2 }, 300);
        try std.testing.expectEqual(@as(usize, 259), hits.len);
        for (hits, 0..) |hit, ordinal| {
            const expected = if (ordinal == 0) ordinal else ordinal + 1;
            var id: [16]u8 = undefined;
            var price: [16]u8 = undefined;
            const expected_id = try std.fmt.bufPrint(&id, "d{d}", .{expected});
            const expected_price = try std.fmt.bufPrint(&price, "{d}", .{@as(i64, @intCast(expected)) - 130});
            const stored = try reader.storedFieldsEncoded(a, hit);
            try std.testing.expectEqualDeep(@as([]const zs.formats.StoredField, &.{
                .{ .field_id = 0, .value = "alpha alpha beta" },
                .{ .field_id = 1, .value = expected_id },
                .{ .field_id = 2, .value = expected_price },
            }), stored);
            const filter = Query{ .root = .{ .term = .{ .field = 1, .term = expected_id } } };
            const vector_hits = try reader.knn(a, 3, &.{ 1, 0 }, 1, filter);
            if (expected % 7 == 0) {
                try std.testing.expectEqual(@as(usize, 0), vector_hits.len);
            } else {
                try std.testing.expectEqual(@as(usize, 1), vector_hits.len);
                try std.testing.expectEqual(@as(f32, @floatFromInt(expected + 1)), vector_hits[0].score);
            }
        }
        try sameHits(try reader.search(a, term("alpha"), 300), try reader.searchExhaustive(a, term("alpha"), 300));
    }
    try zs.integrity.checkIndex(gpa, io, path);
}

test "checksum and structure checks clean up all allocation failures across stored numeric vector and multiple segments" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    _ = try schema.addField(.{ .name = "number", .type = .f64 });
    _ = try schema.addField(.{ .name = "embedding", .type = .vector, .dimensions = 2 });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    for (0..2) |_| {
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "alpha alpha beta" }, .{ .field_id = 1, .value = "1.25" } }, .vectors = &.{.{ .field_id = 2, .values = &.{ 1, 2 } }} });
        try w.commit();
    }
    try allocation_test_mod.checkAllFailures(gpa, allocatedCheckIndex, .{path});
}

test "deep check rejects valid-checksum vector presence disagreement" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "embedding", .type = .vector, .dimensions = 2, .metric = .dot, .stored = false });
    var w = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer w.deinit();
    try w.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 0, .values = &.{ 1, 2 } }} });
    try w.commit();
    try zs.integrity.checkIndex(gpa, io, path);
    const id = w.mn.segments.items[0].id;
    const bytes = try w.dir.readSegmentFileAlloc(gpa, &id, "presence");
    defer gpa.free(bytes);
    bytes[12] = 0;
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(bytes[0 .. bytes.len - 4]), .little);
    try corruptSegment(&w.dir, &id, "presence", bytes);
    try renewTestLedger(&w);
    try std.testing.expectError(error.CorruptFile, zs.integrity.checkIndex(gpa, io, path));
}

test "dense scalar8 segment rejects checksummed original and quantized presence disagreement" {
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(gpa);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "v", .type = .vector, .dimensions = 2, .metric = .dot, .vector_index = .{ .algorithm = .hnsw, .quantization = .scalar8 } });
    var writer = try zs.IndexWriter.create(gpa, io, path, &schema);
    defer writer.deinit();
    try writer.addEncodedDocument(.{ .vectors = &.{.{ .field_id = 0, .values = &.{ 1, 2 } }} });
    try writer.addEncodedDocument(.{ .fields = &.{} });
    try writer.commit();
    var pinned = try writer.reader();
    defer pinned.deinit();
    const id = writer.mn.segments.items[0].idSlice();
    const original = try writer.dir.readSegmentFileAlloc(gpa, id, "vextra");
    defer gpa.free(original);
    const present: zs.vector_search.Input = .{ .dense = &.{ 1, 2 } };
    const cases = [_][2]?zs.vector_search.Input{ .{ null, present }, .{ null, null }, .{ present, present } };
    for (cases) |rows| {
        var corrupt: std.ArrayList(u8) = .empty;
        defer corrupt.deinit(gpa);
        try extra_mod.write(&corrupt, gpa, 2, &.{.{ .field = 0, .kind = .dense, .dimensions = 2, .metric = .dot, .quantization = .scalar8, .rows = .{ .inputs = &rows } }});
        _ = try extra_mod.Reader.init(corrupt.items); // Each file is valid on its own.
        try writer.dir.deleteSegmentFileChecked(id, "vextra");
        try writer.dir.writeSegmentFile(id, "vextra", corrupt.items);
        try std.testing.expectError(error.CorruptFile, zs.IndexReader.open(gpa, io, path));
    }
    try writer.dir.deleteSegmentFileChecked(id, "vextra");
    try writer.dir.writeSegmentFile(id, "vextra", original);
    var reopened = try zs.IndexReader.open(gpa, io, path);
    defer reopened.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    for ([_]*zs.IndexReader{ &pinned, &reopened }) |reader| {
        const exact = try reader.knnSearch(scratch.allocator(), 0, &.{ 1, 2 }, 1, null, .{ .mode = .exact });
        const ann = try reader.knnSearch(scratch.allocator(), 0, &.{ 1, 2 }, 1, null, .{ .mode = .ann });
        try sameHits(exact.hits, ann.hits);
        try std.testing.expectEqual(@as(f32, 5), exact.hits[0].score);
    }
    try zs.integrity.checkIndex(gpa, io, path);
}
