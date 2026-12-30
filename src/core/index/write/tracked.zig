//! Exclusive append-only single-pass writer.
//! Documents stream directly into `IndexWriter` (`PostingArena` + columns +
//! docstore) with zero intermediate `NativePlan` or `planPreparedCohort` passes,
//! emitting pre-sorted `SegmentStats` for free during flush.
const std = @import("std");
const Writer = @import("writer.zig").IndexWriter;
const segment_stats = @import("segment_stats.zig");
const native = @import("../read/native_base.zig");
const schema = @import("../../model/schema.zig");
const public = @import("../../model/document.zig");
const A = std.mem.Allocator;

pub const DocToken = u64;
pub const TrackedAddress = struct { token: DocToken, layout: native.LayoutId, doc: u32 };
pub const SegmentStats = segment_stats.SegmentStats;

pub const MinimumCosts = struct {
    heap_peak: usize,
    output_bytes_bound: u64,
    mapped_bytes_bound: u64,
};

pub const SealedRun = opaque {
    const Data = struct {
        references: std.atomic.Value(usize) = .init(1),
        allocator: A,
        base: *native.NativeBase,
        addresses: []TrackedAddress,
        stats: []SegmentStats = &.{},
    };
    fn data(self: *const SealedRun) *Data {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    pub fn base(self: *const SealedRun) *const native.NativeBase {
        return self.data().base;
    }
    pub fn addresses(self: *const SealedRun) []const TrackedAddress {
        return self.data().addresses;
    }
    pub fn stats(self: *const SealedRun) []const SegmentStats {
        return self.data().stats;
    }
    pub fn retain(self: *const SealedRun) error{TooManyReaders}!*SealedRun {
        const d = self.data();
        try @import("../../runtime/reference.zig").retain(&d.references);
        return @ptrCast(d);
    }
    pub fn release(self: *SealedRun) void {
        const d = self.data();
        const previous = d.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
        if (previous != 1) return;
        const a = d.allocator;
        d.base.release();
        a.free(d.addresses);
        for (d.stats) |*s| s.deinit();
        if (d.stats.len != 0) a.free(d.stats);
        a.destroy(d);
    }
};

pub const TrackedWriter = opaque {
    pub const Options = struct {
        flush_bytes: usize,
        admission: ?@import("../catalog/directory.zig").Admission = null,
        output_persistence: @import("../catalog/directory.zig").OutputPersistence = .stable,
        paged_blocks: bool = false,
        seal_scope: enum { snapshot, appended } = .snapshot,
        collect_stats: bool = false,
    };
    const Data = struct {
        allocator: A,
        writer: Writer,
        namespace: [32]u8,
        next: u64 = 0,
        delivered: u64 = 0,
        sealed: ?*native.NativeBase = null,
        seal_scope: @FieldType(Options, "seal_scope"),
        opened_segments: usize = 0,
        opened_tokens: u64 = 0,
        collect_stats: bool = false,
        pending_stats: std.ArrayList(SegmentStats) = .empty,
    };
    fn data(self: *TrackedWriter) *Data {
        return @ptrCast(@alignCast(self));
    }
    pub fn setDeferVectorGraphBelowDocs(self: *TrackedWriter, threshold: u32) void {
        self.data().writer.defer_vector_graph_below_docs = threshold;
    }

    pub fn create(a: A, io: std.Io, path: []const u8, definition: *const schema.Schema, flush_bytes: usize) !*TrackedWriter {
        return createAdmitted(a, io, path, definition, flush_bytes, null);
    }

    pub fn createAdmitted(a: A, io: std.Io, path: []const u8, definition: *const schema.Schema, flush_bytes: usize, admission: ?@import("../catalog/directory.zig").Admission) !*TrackedWriter {
        return createWithOptions(a, io, path, definition, .{ .flush_bytes = flush_bytes, .admission = admission });
    }

    pub fn createWithOptions(a: A, io: std.Io, path: []const u8, definition: *const schema.Schema, options: Options) !*TrackedWriter {
        const d = try a.create(Data);
        errdefer a.destroy(d);
        d.* = .{
            .allocator = a,
            .writer = try Writer.create(a, io, path, definition),
            .namespace = undefined,
            .seal_scope = options.seal_scope,
            .collect_stats = options.collect_stats,
        };
        d.writer.budget = options.flush_bytes;
        d.writer.segment_owner = .caller;
        d.writer.dir.resources = options.admission;
        d.writer.dir.output_persistence = options.output_persistence;
        d.writer.dir.paged_blocks = options.paged_blocks;
        if (options.collect_stats) d.writer.stats_collector = &d.pending_stats;
        std.Io.random(io, &d.namespace);
        return @ptrCast(d);
    }

    pub fn createInMemory(a: A, io: std.Io, store: *@import("../catalog/directory.zig").RamStore, definition: *const schema.Schema, options: Options) !*TrackedWriter {
        const d = try a.create(Data);
        errdefer a.destroy(d);
        d.* = .{
            .allocator = a,
            .writer = try Writer.createInRam(a, io, store, definition),
            .namespace = undefined,
            .seal_scope = options.seal_scope,
            .collect_stats = options.collect_stats,
        };
        d.writer.budget = options.flush_bytes;
        d.writer.segment_owner = .caller;
        d.writer.dir.resources = options.admission;
        d.writer.dir.output_persistence = options.output_persistence;
        d.writer.dir.paged_blocks = options.paged_blocks;
        if (options.collect_stats) d.writer.stats_collector = &d.pending_stats;
        std.Io.random(io, &d.namespace);
        return @ptrCast(d);
    }

    /// Pure O(fields) minimum resource floor for indexing one minimal document
    /// under `definition` without constructing any intermediate plan or Writer.
    pub fn minimumDocumentCost(definition: *const schema.Schema) MinimumCosts {
        const nf: usize = @max(@as(usize, 1), definition.numFields());
        const per_field_heap: usize = 16 * 1024;
        const base_heap: usize = 256 * 1024;
        const heap_peak = base_heap +| nf *| per_field_heap;
        const output_bytes: u64 = 64 * 1024 +| @as(u64, nf) *| 4096;
        return .{
            .heap_peak = heap_peak,
            .output_bytes_bound = output_bytes,
            .mapped_bytes_bound = output_bytes,
        };
    }

    pub fn bufferedBytes(self: *TrackedWriter) usize {
        return self.data().writer.memoryUsage();
    }

    pub fn appendDocument(self: *TrackedWriter, doc: public.Document) !DocToken {
        const d = self.data();
        if (d.next == std.math.maxInt(DocToken)) return error.TooManyDocuments;
        if (d.collect_stats) d.writer.stats_collector = &d.pending_stats;
        try d.writer.addDocument(doc);
        const token = d.next;
        d.next += 1;
        return token;
    }

    /// Single-pass append for already boundary-validated typed documents.
    pub fn appendValidatedDocument(self: *TrackedWriter, doc: public.Document) !DocToken {
        const d = self.data();
        if (d.next == std.math.maxInt(DocToken)) return error.TooManyDocuments;
        if (d.collect_stats) d.writer.stats_collector = &d.pending_stats;
        try d.writer.addValidatedDocument(doc);
        const token = d.next;
        d.next += 1;
        return token;
    }

    pub fn appendEncodedDocument(self: *TrackedWriter, doc: schema.Document) !DocToken {
        const d = self.data();
        if (d.next == std.math.maxInt(DocToken)) return error.TooManyDocuments;
        if (d.collect_stats) d.writer.stats_collector = &d.pending_stats;
        try d.writer.addEncodedDocument(doc);
        const token = d.next;
        d.next += 1;
        return token;
    }

    /// Only undelivered successful appends appear in this receipt. Allocation
    /// failure leaves the receipt cursor unchanged; Writer errors retain its
    /// failure contract. A failed run is destroyed, never rolled back/reused.
    pub fn seal(self: *TrackedWriter, a: A) !*SealedRun {
        const d = self.data();
        if (d.seal_scope == .appended and d.next == d.delivered) return error.EmptyNativeCohort;
        const previous_count = d.opened_segments;
        if (d.collect_stats) d.writer.stats_collector = &d.pending_stats;
        // Flush first; a failed receipt allocation can then be retried without
        // reopening or revalidating the already retained immutable file set.
        try d.writer.flushSegment();
        if (d.sealed == null or previous_count != d.writer.flushedSegmentCount()) {
            var suffix = try d.writer.readerAppendRunSuffix(d.namespace, previous_count);
            defer suffix.deinit();
            const previous = if (d.seal_scope == .snapshot or d.opened_tokens > d.delivered) d.sealed else null;
            const base = if (previous) |prior| combined: {
                var scratch = std.heap.ArenaAllocator.init(a);
                defer scratch.deinit();
                const old_ids = try scratch.allocator().alloc(native.LayoutId, prior.layouts().len);
                for (old_ids, prior.layouts()) |*id, layout| id.* = layout.id;
                const new_ids = try scratch.allocator().alloc(native.LayoutId, suffix.native_base.layouts().len);
                for (new_ids, suffix.native_base.layouts()) |*id, layout| id.* = layout.id;
                break :combined try native.composeNative(d.allocator, &.{ .{ .base = prior, .layouts = old_ids }, .{ .base = suffix.native_base, .layouts = new_ids } });
            } else try suffix.captureBase();
            if (d.sealed) |prior| prior.release();
            d.sealed = base;
            d.opened_segments = d.writer.flushedSegmentCount();
            d.opened_tokens = d.next;
        }
        const sealed = d.sealed.?;
        const count = std.math.cast(usize, d.next - d.delivered) orelse return error.TooManyDocuments;
        const addresses = try a.alloc(TrackedAddress, count);
        errdefer a.free(addresses);
        var begin: u64 = if (d.seal_scope == .appended) d.delivered else 0;
        var used: usize = 0;
        for (sealed.layouts()) |layout| {
            const end = std.math.add(u64, begin, layout.docs) catch return error.TooManyDocuments;
            var token = @max(begin, d.delivered);
            while (token < @min(end, d.next)) : (token += 1) {
                if (used == addresses.len) return error.InvalidTrackedState;
                addresses[used] = .{ .token = token, .layout = layout.id, .doc = @intCast(token - begin) };
                used += 1;
            }
            begin = end;
        }
        if (begin != d.next or used != count) return error.InvalidTrackedState;
        const result = try a.create(SealedRun.Data);
        errdefer a.destroy(result);
        const owned_stats: []SegmentStats = if (d.pending_stats.items.len != 0) try a.dupe(SegmentStats, d.pending_stats.items) else &.{};
        errdefer if (owned_stats.len != 0) a.free(owned_stats);
        const retained = try sealed.retain();
        d.pending_stats.clearRetainingCapacity();
        result.* = .{ .allocator = a, .base = retained, .addresses = addresses, .stats = owned_stats };
        d.delivered = d.next;
        return @ptrCast(result);
    }

    pub fn destroy(self: *TrackedWriter) void {
        const d = self.data();
        const a = d.allocator;
        d.writer.stats_collector = null;
        for (d.pending_stats.items) |*s| s.deinit();
        d.pending_stats.deinit(a);
        if (d.sealed) |base| base.release();
        d.writer.deinit();
        a.destroy(d);
    }
};

test "tracked appended seals emit SegmentStats, retain independent readers, and preserve undelivered input after allocation failure" {
    const a = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const n = try temp.dir.realPath(std.testing.io, &path_buffer);
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "text", .type = .text, .analyzer = "whitespace" });
    const doc: public.Document = .{ .fields = &.{.{ .field = 0, .value = .{ .string = "word alpha" } }} };
    const writer = try TrackedWriter.createWithOptions(a, std.testing.io, path_buffer[0..n], &definition, .{ .flush_bytes = 1 << 20, .seal_scope = .appended, .output_persistence = .rebuildable, .collect_stats = true });
    var alive = true;
    defer if (alive) writer.destroy();
    _ = try writer.appendValidatedDocument(doc);
    const first = try writer.seal(a);
    defer first.release();
    try std.testing.expectEqual(@as(usize, 1), first.stats().len);
    try std.testing.expectEqual(@as(u32, 1), first.stats()[0].documents);
    try std.testing.expectEqual(@as(usize, 2), first.stats()[0].termCount());
    try std.testing.expectEqualStrings("alpha", first.stats()[0].keyAt(0)[2..]);
    try std.testing.expectEqualStrings("word", first.stats()[0].keyAt(1)[2..]);
    try std.testing.expectError(error.EmptyNativeCohort, writer.seal(a));
    _ = try writer.appendValidatedDocument(doc);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, writer.seal(failing.allocator()));
    _ = try writer.appendValidatedDocument(doc);
    const second = try writer.seal(a);
    defer second.release();
    try std.testing.expectEqual(@as(usize, 2), second.addresses().len);
    try std.testing.expectEqual(@as(u64, 1), second.addresses()[0].token);
    try std.testing.expectEqual(@as(u64, 2), second.addresses()[1].token);
    writer.destroy();
    alive = false;
    var old_reader = try first.base().reader();
    defer old_reader.deinit();
    var new_reader = try second.base().reader();
    defer new_reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectEqual(@as(u64, 1), try old_reader.count(arena.allocator(), .{ .root = .match_all }));
    try std.testing.expectEqual(@as(u64, 2), try new_reader.count(arena.allocator(), .{ .root = .match_all }));
}

test "tracked admitted output counts actual segment bytes and returns mappings after last sealed reader" {
    const directory = @import("../catalog/directory.zig");
    const Meter = struct {
        disk: u64 = 0,
        mapping: u64 = 0,
        mapping_acquires: u64 = 0,
        deny_mapping: bool,
        deny_ledger: bool = false,
        fn fault(pointer: *anyopaque, phase: directory.Directory.Phase) !void {
            const self: *@This() = @ptrCast(@alignCast(pointer));
            if (self.deny_ledger and self.mapping != 0 and phase == .segment_created) return error.InjectedLedgerFailure;
        }
        fn acquire(pointer: *anyopaque, kind: directory.Admission.Kind, bytes: u64) !void {
            const self: *@This() = @ptrCast(@alignCast(pointer));
            switch (kind) {
                .disk => self.disk += bytes,
                .mapping => {
                    if (self.deny_mapping) return error.MappingDenied;
                    self.mapping += bytes;
                    self.mapping_acquires += 1;
                },
            }
        }
        fn release(pointer: *anyopaque, bytes: u64) void {
            const self: *@This() = @ptrCast(@alignCast(pointer));
            std.debug.assert(bytes <= self.mapping);
            self.mapping -= bytes;
        }
    };
    const a = std.testing.allocator;
    for ([_]enum { normal, mapping, ledger }{ .normal, .mapping, .ledger }) |mode| {
        var fixture = try @import("../../testing/index.zig").Index.init();
        defer fixture.deinit();
        var definition = schema.Schema.init(a);
        defer definition.deinit();
        _ = try definition.addField(.{ .name = "body", .type = .text });
        _ = try definition.addField(.{ .name = "price", .type = .u64 });
        var meter = Meter{ .deny_mapping = mode == .mapping, .deny_ledger = mode == .ledger };
        const writer = try TrackedWriter.createAdmitted(a, std.testing.io, fixture.path(), &definition, 1 << 20, .{ .context = &meter, .acquire = Meter.acquire, .release_mapping = Meter.release });
        writer.data().writer.dir.fault = .{ .ctx = &meter, .check = Meter.fault };
        var alive = true;
        defer if (alive) writer.destroy();
        _ = try writer.appendEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "actual immutable segment" }, .{ .field_id = 1, .value = "29" } } });
        if (mode != .normal) {
            const failure = if (mode == .mapping) error.MappingDenied else error.InjectedLedgerFailure;
            try std.testing.expectError(failure, writer.seal(a));
            writer.destroy();
            alive = false;
            try std.testing.expectEqual(@as(u64, 0), meter.mapping);
            continue;
        }
        const sealed = try writer.seal(a);
        var held: ?*SealedRun = sealed;
        defer if (held) |value| value.release();
        try std.testing.expect(meter.disk > 0);
        try std.testing.expect(meter.mapping > 0 and meter.mapping <= meter.disk);
        var dir = try directory.Directory.open(a, std.testing.io, fixture.path());
        defer dir.close();
        var native_reader = try sealed.base().reader();
        var captured = @import("../catalog/manifest.zig").Manifest{ .gpa = a, .schema = try native_reader.schema.clone(a) };
        var captured_owned = true;
        defer if (captured_owned) captured.deinit();
        for (native_reader.segments) |segment| try captured.segments.append(a, try segment.meta.clone(a));
        var raw_meter = Meter{ .deny_mapping = false };
        dir.resources = .{ .context = &raw_meter, .acquire = Meter.acquire, .release_mapping = Meter.release };
        captured_owned = false;
        var independently_opened = try @import("../read/reader.zig").IndexReader.openOwnedSnapshot(std.testing.io, &dir, captured);
        independently_opened.deinit();
        try std.testing.expectEqual(meter.mapping_acquires, raw_meter.mapping_acquires);
        try std.testing.expectEqual(@as(u64, 0), raw_meter.mapping);
        dir.resources = null;
        for (native_reader.segments) |segment| try @import("../catalog/integrity.zig").check(a, &dir, segment.meta, &native_reader.schema);
        native_reader.deinit();

        var segments = try dir.dir.openDir(std.testing.io, "segments", .{ .iterate = true });
        defer segments.close(std.testing.io);
        var iterator = segments.iterate();
        var bytes: u64 = 0;
        while (try iterator.next(std.testing.io)) |entry| bytes += (try segments.statFile(std.testing.io, entry.name, .{})).size;
        try std.testing.expectEqual(bytes, meter.disk);
        writer.destroy();
        alive = false;
        try std.testing.expect(meter.mapping > 0);
        sealed.release();
        held = null;
        try std.testing.expectEqual(@as(u64, 0), meter.mapping);
    }
}

test "tracked sealing spans automatic flushes returns only new tokens and keeps old layouts" {
    const Fixture = @import("../../testing/index.zig").Index;
    const a = std.testing.allocator;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    const writer = try TrackedWriter.createWithOptions(a, std.testing.io, fixture.path(), &definition, .{ .flush_bytes = 0, .output_persistence = .rebuildable, .collect_stats = true });
    var writer_live = true;
    defer if (writer_live) writer.destroy();
    const doc: schema.Document = .{ .fields = &.{.{ .field_id = 0, .value = "same" }} };
    try std.testing.expectEqual(@as(u64, 0), try writer.appendEncodedDocument(doc));
    try std.testing.expectEqual(@as(u64, 1), try writer.appendEncodedDocument(doc));
    var denied = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, writer.seal(denied.allocator()));
    const first = try writer.seal(a);
    defer first.release();
    try std.testing.expectEqual(@as(usize, 2), first.addresses().len);
    try std.testing.expectEqual(@as(usize, 2), first.stats().len);
    try std.testing.expect(!std.mem.eql(u8, &first.addresses()[0].layout, &first.addresses()[1].layout));
    const old_id = first.base().layouts()[0].id;
    try std.testing.expectEqual(@as(u64, 2), try writer.appendEncodedDocument(doc));
    const second = try writer.seal(a);
    defer second.release();
    try std.testing.expectEqual(@as(usize, 1), second.addresses().len);
    try std.testing.expectEqual(@as(u64, 2), second.addresses()[0].token);
    try std.testing.expectEqualSlices(u8, &old_id, &second.base().layouts()[0].id);
    const empty = try writer.seal(a);
    defer empty.release();
    try std.testing.expectEqual(@as(usize, 0), empty.addresses().len);
    writer.destroy();
    writer_live = false;
    var reader = try second.base().reader();
    defer reader.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectEqual(@as(u64, 3), try reader.count(arena.allocator(), .{ .root = .match_all }));
}

test "tracked output persistence separates readable segments from stable commit" {
    const Probe = struct {
        var backend: std.Io = undefined;
        var syncs: usize = 0;
        fn sync(user: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
            syncs += 1;
            return backend.vtable.fileSync(user, file);
        }
        fn written(_: *anyopaque, phase: @import("../catalog/directory.zig").Directory.Phase) !void {
            if (phase == .segment_written) return error.InjectedWriteFailure;
        }
    };
    const a = std.testing.allocator;
    Probe.backend = std.testing.io;
    var table = Probe.backend.vtable.*;
    table.fileSync = Probe.sync;
    const io = std.Io{ .userdata = Probe.backend.userdata, .vtable = &table };
    var definition = schema.Schema.init(a);
    defer definition.deinit();
    _ = try definition.addField(.{ .name = "body", .type = .text });
    const doc: schema.Document = .{ .fields = &.{.{ .field_id = 0, .value = "readable output" }} };
    for ([_]@import("../catalog/directory.zig").OutputPersistence{ .stable, .rebuildable }) |persistence| {
        var fixture = try @import("../../testing/index.zig").Index.init();
        defer fixture.deinit();
        const writer = try TrackedWriter.createWithOptions(a, io, fixture.path(), &definition, .{ .flush_bytes = 1 << 20, .output_persistence = persistence });
        var alive = true;
        defer if (alive) writer.destroy();
        Probe.syncs = 0;
        _ = try writer.appendEncodedDocument(doc);
        const sealed = try writer.seal(a);
        defer sealed.release();
        if (persistence == .stable) try std.testing.expect(Probe.syncs > 0) else try std.testing.expectEqual(@as(usize, 0), Probe.syncs);
        var context: u8 = 0;
        writer.data().writer.dir.fault = .{ .ctx = &context, .check = Probe.written };
        _ = try writer.appendEncodedDocument(doc);
        try std.testing.expectError(error.InjectedWriteFailure, writer.seal(a));
        try std.testing.expectError(error.WriterFailed, writer.appendEncodedDocument(doc));
        writer.destroy();
        alive = false;
        try std.testing.expectError(error.IndexAlreadyExists, TrackedWriter.createWithOptions(a, io, fixture.path(), &definition, .{ .flush_bytes = 1 << 20, .output_persistence = persistence }));
        var reader = try sealed.base().reader();
        defer reader.deinit();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        try std.testing.expectEqual(@as(u64, 1), try reader.count(arena.allocator(), .{ .root = .match_all }));
    }
}
