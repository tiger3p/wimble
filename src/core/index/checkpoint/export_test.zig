const std = @import("std");
const core = @import("../../root.zig");
const Fixture = @import("../../testing/index.zig").Index;
const Directory = @import("../catalog/directory.zig").Directory;
const exporter = @import("export.zig");

test "composed RAM snapshots keep independent image ordinals through compaction" {
    const a = std.testing.allocator;
    var left_files = try Fixture.init();
    defer left_files.deinit();
    var right_files = try Fixture.init();
    defer right_files.deinit();
    var output_files = try Fixture.init();
    defer output_files.deinit();
    const Input = struct {
        fn create(path: []const u8, price: u64) !*core.Snapshot {
            const allocator = std.testing.allocator;
            var schema = core.schema.Schema.init(allocator);
            defer schema.deinit();
            _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .positions = true, .offsets = true });
            _ = try schema.addField(.{ .name = "price", .type = .u64 });
            _ = try schema.addField(.{ .name = "dense", .type = .vector, .dimensions = 2 });
            _ = try schema.addField(.{ .name = "sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot });
            var writer = try core.IndexWriter.create(allocator, std.testing.io, path, &schema);
            defer writer.deinit();
            for (0..2) |_| try writer.addEncodedDocument(.{
                .fields = &.{ .{ .field_id = 0, .value = "shared" }, .{ .field_id = 1, .value = "10" } },
                .vectors = &.{.{ .field_id = 2, .values = &.{ 1, 0 } }},
                .sparse_vectors = &.{.{ .field_id = 3, .indices = &.{2}, .values = &.{1} }},
            });
            var reader = try writer.reader();
            defer reader.deinit();
            const base = try reader.captureBase();
            defer base.release();
            const empty = try core.ValueImage.empty(allocator, base);
            defer empty.release();
            const row = try core.PreparedRow.prepare(allocator, base.schemaBinding(), 1, &.{.{ .field = 1, .value = .{ .u64 = price } }});
            defer row.release();
            const values = try empty.withRows(allocator, &.{.{ .address = .{ .segment = 0, .doc = 1 }, .field = 1, .row = row }});
            defer values.release();
            const original = try core.LiveImage.baseLiveness(allocator, base);
            defer original.release();
            const live = try original.withLiveness(allocator, &.{.{ .address = .{ .segment = 0, .doc = 0 }, .live = false }});
            defer live.release();
            return core.Snapshot.derive(allocator, base, values, live);
        }
        fn failure(allocator: std.mem.Allocator, left: *core.Snapshot, right: *core.Snapshot) !void {
            const composed = try core.Snapshot.compose(allocator, &.{ left, right });
            defer composed.release();
        }
    };
    var left: ?*core.Snapshot = try Input.create(left_files.path(), 99);
    defer if (left) |snapshot| snapshot.release();
    var right: ?*core.Snapshot = try Input.create(right_files.path(), 88);
    defer if (right) |snapshot| snapshot.release();
    try std.testing.expectError(error.DuplicateLayout, core.Snapshot.compose(a, &.{ left.?, left.? }));
    try @import("../../testing/allocations.zig").checkAllFailures(a, Input.failure, .{ left.?, right.? });
    const combined = try core.Snapshot.compose(a, &.{ left.?, right.? });
    defer combined.release();
    left.?.release();
    left = null;
    right.?.release();
    right = null;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const all = core.search.Query{ .root = .match_all };
    try std.testing.expectEqual(@as(u64, 2), try combined.reader().count(scratch.allocator(), all));
    const changed = core.search.Query{ .root = .{ .range = .{ .field = 1, .min = 80, .max = 100 } } };
    try std.testing.expectEqual(@as(u64, 2), try combined.reader().count(scratch.allocator(), changed));
    var target = try Directory.create(a, std.testing.io, output_files.path());
    defer target.close();
    const compacted = try core.compactSnapshot(a, combined, .{ .directory = &target });
    defer compacted.destroy();
    try std.testing.expectEqual(@as(usize, 4), compacted.addresses().len);
    try std.testing.expectEqual(@as(usize, 1), compacted.base().layouts().len);
    var reopened = try compacted.base().reader();
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u64, 2), try reopened.count(scratch.allocator(), changed));
    try std.testing.expectEqual(@as(u64, 1), try reopened.count(scratch.allocator(), .{ .root = .{ .range = .{ .field = 1, .min = 99, .max = 99 } } }));

    // Pure file values, with RAM deletions in both original namespaces. A
    // target that refuses hardlinks proves no unchanged file staging occurs.
    var direct_files = try Fixture.init();
    defer direct_files.deinit();
    const RejectStaging = struct {
        fn link(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.HardLinkOptions) std.Io.Dir.HardLinkError!void {
            return error.AccessDenied;
        }
    };
    var functions = std.testing.io.vtable.*;
    functions.dirHardLink = RejectStaging.link;
    const direct_io = std.Io{ .userdata = std.testing.io.userdata, .vtable = &functions };
    var direct_target = try Directory.create(a, direct_io, direct_files.path());
    defer direct_target.close();
    const native_base = combined.reader().native_base;
    const file_values = try core.ValueImage.empty(a, native_base);
    defer file_values.release();
    const file_live = try core.LiveImage.baseLiveness(a, native_base);
    defer file_live.release();
    const surviving = try file_live.withLiveness(a, &.{ .{ .address = .{ .segment = 0, .doc = 0 }, .live = false }, .{ .address = .{ .segment = 1, .doc = 0 }, .live = false } });
    defer surviving.release();
    const native_snapshot = try core.Snapshot.derive(a, native_base, file_values, surviving);
    defer native_snapshot.release();
    const direct = try core.compactSnapshot(a, native_snapshot, .{ .directory = &direct_target });
    defer direct.destroy();
    try std.testing.expectEqual(@as(u64, 0), direct.usage().staged_column_bytes);
    var direct_reader = try direct.base().reader();
    defer direct_reader.deinit();
    try std.testing.expectEqual(@as(u64, 2), try direct_reader.count(scratch.allocator(), .{ .root = .{ .range = .{ .field = 1, .min = 10, .max = 10 } } }));
    try std.testing.expectEqual(@as(usize, 2), (try direct_reader.knn(scratch.allocator(), 2, &.{ 1, 0 }, 10, null)).len);
    const sparse = try direct_reader.vectorSearch(scratch.allocator(), 3, .{ .sparse = .{ .indices = &.{2}, .values = &.{1} } }, 10, null, .{});
    try std.testing.expectEqual(@as(usize, 2), sparse.hits.len);
    try std.testing.expectEqual(@as(u32, 2), direct_reader.segments[0].offsets_reader.?.docs);
}

test "value checkpoint reopens current rows and liveness with stable layouts" {
    const a = std.testing.allocator;
    var input = try Fixture.init();
    defer input.deinit();
    var target = try Fixture.init();
    defer target.deinit();
    var schema = core.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace" });
    _ = try schema.addField(.{ .name = "price", .type = .u64 });
    var writer = try core.IndexWriter.create(a, std.testing.io, input.path(), &schema);
    defer writer.deinit();
    for (0..3) |_| try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "shared" }, .{ .field_id = 1, .value = "10" } } });
    var original = try writer.reader();
    defer original.deinit();
    const base = try original.captureBase();
    defer base.release();
    const empty = try core.ValueImage.empty(a, base);
    defer empty.release();
    const row = try core.PreparedRow.prepare(a, base.schemaBinding(), 1, &.{.{ .field = 1, .value = .{ .u64 = 99 } }});
    defer row.release();
    const changed = try empty.withRows(a, &.{.{ .address = .{ .segment = 0, .doc = 0 }, .field = 1, .row = row }});
    defer changed.release();
    const live = try core.LiveImage.baseLiveness(a, base);
    defer live.release();
    const deleted = try live.withLiveness(a, &.{.{ .address = .{ .segment = 0, .doc = 2 }, .live = false }});
    defer deleted.release();
    const snapshot = try core.Snapshot.derive(a, base, changed, deleted);
    defer snapshot.release();
    const plan = try core.ValueExportPlan.create(a, snapshot, &.{.{ .layout = base.layouts()[0].id, .field = 1 }});
    defer plan.destroy();
    var directory = try Directory.create(a, std.testing.io, target.path());
    defer directory.close();
    const result = try core.exportValues(a, plan, .{ .directory = &directory });
    defer result.destroy();
    const reopened = try core.openExportedBase(a, .{ .directory = &directory }, result.descriptor(), &.{});
    defer reopened.release();
    var files = try core.NativeFileSet.capture(a, reopened);
    defer files.deinit();
    const inventory = files.descriptor();
    try std.testing.expectEqualSlices(core.DocumentLayout, reopened.layouts(), inventory.layouts);
    for (inventory.files, 0..) |file, ordinal| {
        var opened = try files.openFile(ordinal);
        defer opened.close();
        try std.testing.expectEqual(file.bytes, try opened.length());
    }
    const inventoried = try core.openExportedBase(a, .{ .directory = &directory }, inventory, &.{});
    defer inventoried.release();
    var inventory_reader = try inventoried.reader();
    defer inventory_reader.deinit();
    try std.testing.expectEqual(@as(u64, 99), try (try inventory_reader.segments[0].numericRow(1, 0)).at(0));
    try std.testing.expectEqualSlices(u8, &base.layouts()[0].id, &reopened.layouts()[0].id);
    var reader = try reopened.reader();
    defer reader.deinit();
    try std.testing.expectError(error.ImmutableNativeBase, reader.refresh());
    try std.testing.expectEqualSlices(u8, &snapshot.reader().snapshot_hash, &result.descriptor().input_fingerprint);
    try std.testing.expectEqual(@as(u64, 99), try (try reader.segments[0].numericRow(1, 0)).at(0));
    try std.testing.expectEqual(@as(u64, 10), try (try reader.segments[0].numericRow(1, 1)).at(0));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectEqual(@as(u64, 2), try reader.count(arena.allocator(), .{ .root = .{ .term = .{ .field = 0, .term = "shared" } } }));
    try std.testing.expect(result.usage().linked_bytes > 0);
    try std.testing.expectEqual(@as(u64, 0), result.usage().copied_bytes);
    try std.testing.expectEqual(plan.usage().column_bytes, result.usage().column_bytes);
    var actual_column_bytes: u64 = 0;
    for (result.descriptor().files) |file| if (std.mem.startsWith(u8, file.ext, "cv.")) {
        actual_column_bytes += file.bytes;
    };
    try std.testing.expectEqual(plan.usage().column_bytes, actual_column_bytes);
    try std.testing.expectEqual(@as(u64, 70), actual_column_bytes); // 24U + 46, U=1.
    try std.testing.expect(result.usage().column_encoder_peak_bytes <= plan.usage().column_encoder_heap_bound);
    var output_bytes: u64 = 0;
    for (result.descriptor().files) |file| output_bytes += file.bytes;
    try std.testing.expect(output_bytes <= plan.usage().output_bytes_bound);
    try std.testing.expect(plan.usage().native_bytes + output_bytes <= plan.usage().simultaneous_mapping_bytes_bound);
    _ = exporter;
}

fn detachedExport(a: std.mem.Allocator, out: std.mem.Allocator, input: []const u8, target: *Directory) !*core.ValueExportResult {
    var schema = core.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "price", .type = .u64, .multi_valued = true });
    _ = try schema.addField(.{ .name = "tag", .type = .string, .indexed = false, .fast = true, .multi_valued = true });
    var writer = try core.IndexWriter.create(a, std.testing.io, input, &schema);
    defer writer.deinit();
    for (0..2) |_| try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "1" }, .{ .field_id = 1, .value = "old" } } });
    var reader = try writer.reader();
    defer reader.deinit();
    const base = try reader.captureBase();
    defer base.release();
    const empty = try core.ValueImage.empty(a, base);
    defer empty.release();
    const numbers = try core.PreparedRow.prepare(a, base.schemaBinding(), 0, &.{ .{ .field = 0, .value = .{ .u64 = 11 } }, .{ .field = 0, .value = .{ .u64 = 7 } } });
    defer numbers.release();
    const clear = try core.PreparedRow.prepare(a, base.schemaBinding(), 0, &.{});
    defer clear.release();
    const tags = try core.PreparedRow.prepare(a, base.schemaBinding(), 1, &.{ .{ .field = 1, .value = .{ .string = "new" } }, .{ .field = 1, .value = .{ .string = "tag" } } });
    defer tags.release();
    const values = try empty.withRows(a, &.{ .{ .address = .{ .segment = 0, .doc = 0 }, .field = 0, .row = numbers }, .{ .address = .{ .segment = 0, .doc = 1 }, .field = 0, .row = clear }, .{ .address = .{ .segment = 0, .doc = 0 }, .field = 1, .row = tags } });
    defer values.release();
    const live = try core.LiveImage.baseLiveness(a, base);
    defer live.release();
    const snapshot = try core.Snapshot.derive(a, base, values, live);
    defer snapshot.release();
    const plan = try core.ValueExportPlan.create(a, snapshot, &.{ .{ .layout = base.layouts()[0].id, .field = 1 }, .{ .layout = base.layouts()[0].id, .field = 0 } });
    defer plan.destroy();
    const result = try core.exportValues(out, plan, .{ .directory = target });
    errdefer result.destroy();
    try std.testing.expectEqual(@as(u64, 1), try (try reader.segments[0].numericRow(0, 0)).at(0));
    return result;
}

test "value checkpoint detaches input heap and survives descriptor roundtrip" {
    const a = std.testing.allocator;
    var input = try Fixture.init();
    defer input.deinit();
    var output = try Fixture.init();
    defer output.deinit();
    var target = try Directory.create(a, std.testing.io, output.path());
    defer target.close();
    var heap: std.heap.DebugAllocator(.{}) = .init;
    const result = try detachedExport(heap.allocator(), a, input.path(), &target);
    defer result.destroy();
    // Every input heap allocation, including RAM rows and physical source
    // owners, is gone while the new mapping is still usable.
    try std.testing.expectEqual(std.heap.Check.ok, heap.deinit());
    var reader = try result.base().reader();
    defer reader.deinit();
    const numbers = try reader.segments[0].numericRow(0, 0);
    try std.testing.expectEqual(@as(usize, 2), numbers.len());
    try std.testing.expectEqual(@as(u64, 7), try numbers.at(0));
    try std.testing.expectEqual(@as(u64, 11), try numbers.at(1));
    try std.testing.expectEqual(@as(usize, 0), (try reader.segments[0].numericRow(0, 1)).len());
    const tags = try reader.segments[0].stringRow(1, 0);
    try std.testing.expectEqualStrings("new", try tags.at(a, 0));
    try std.testing.expectEqualStrings("tag", try tags.at(a, 1));
    const json = try std.json.Stringify.valueAlloc(a, result.descriptor(), .{});
    defer a.free(json);
    const decoded = try std.json.parseFromSlice(exporter.Descriptor, a, json, .{});
    defer decoded.deinit();
    const reopened = try core.openExportedBase(a, .{ .directory = &target }, decoded.value, &.{});
    defer reopened.release();
    try std.testing.expectEqualSlices(u8, &result.base().layouts()[0].id, &reopened.layouts()[0].id);
}

test "value checkpoint failure reclaims only its unpublished output" {
    const a = std.testing.allocator;
    var input = try Fixture.init();
    defer input.deinit();
    var output = try Fixture.init();
    defer output.deinit();
    var target = try Directory.create(a, std.testing.io, output.path());
    defer target.close();
    const Fault = struct {
        fn check(_: *anyopaque, phase: Directory.Phase) !void {
            if (phase == .segment_written) return error.InjectedOutputFailure;
        }
    };
    var context: u8 = 0;
    target.fault = .{ .ctx = &context, .check = Fault.check };
    try std.testing.expectError(error.InjectedOutputFailure, detachedExport(a, a, input.path(), &target));
    target.fault = null;
    const files = try target.listSegmentFiles(a);
    defer a.free(files);
    defer for (files) |file| a.free(file);
    try std.testing.expectEqual(@as(usize, 0), files.len);
    var retry_input = try Fixture.init();
    defer retry_input.deinit();
    const result = try detachedExport(a, a, retry_input.path(), &target);
    defer result.destroy();
    // An adopted namespace cannot accidentally be reused as empty scratch.
    var rejected_input = try Fixture.init();
    defer rejected_input.deinit();
    try std.testing.expectError(error.OutputNotEmpty, detachedExport(a, a, rejected_input.path(), &target));
}

test "native compaction issues actual relocation and composes with a later run" {
    const a = std.testing.allocator;
    var input = try Fixture.init();
    defer input.deinit();
    var output = try Fixture.init();
    defer output.deinit();
    var later = try Fixture.init();
    defer later.deinit();
    var schema = core.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text, .analyzer = "whitespace", .positions = true });
    _ = try schema.addField(.{ .name = "price", .type = .u64 });
    const writer = try core.TrackedWriter.create(a, std.testing.io, input.path(), &schema, 0);
    defer writer.destroy();
    const doc_alpha: core.schema.Document = .{ .fields = &.{ .{ .field_id = 0, .value = "shared alpha" }, .{ .field_id = 1, .value = "10" } } };
    for (0..3) |_| _ = try writer.appendEncodedDocument(doc_alpha);
    const sealed = try writer.seal(a);
    defer sealed.release();
    const base = try sealed.base().retain();
    defer base.release();
    const empty = try core.ValueImage.empty(a, base);
    defer empty.release();
    const row = try core.PreparedRow.prepare(a, base.schemaBinding(), 1, &.{.{ .field = 1, .value = .{ .u64 = 99 } }});
    defer row.release();
    const values = try empty.withRows(a, &.{.{ .address = .{ .segment = 2, .doc = 0 }, .field = 1, .row = row }});
    defer values.release();
    const live = try core.LiveImage.baseLiveness(a, base);
    defer live.release();
    const deleted = try live.withLiveness(a, &.{.{ .address = .{ .segment = 1, .doc = 0 }, .live = false }});
    defer deleted.release();
    const snapshot = try core.Snapshot.derive(a, base, values, deleted);
    defer snapshot.release();
    // Native input after the fixed cut is an independent run.
    const suffix_writer = try core.TrackedWriter.create(a, std.testing.io, later.path(), &schema, 0);
    defer suffix_writer.destroy();
    _ = try suffix_writer.appendEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = "shared beta" }, .{ .field_id = 1, .value = "20" } } });
    const suffix = try suffix_writer.seal(a);
    defer suffix.release();
    var target = try Directory.create(a, std.testing.io, output.path());
    defer target.close();
    const compacted = try core.compactSnapshot(a, snapshot, .{ .directory = &target });
    defer compacted.destroy();
    try std.testing.expectEqual(@as(usize, 3), compacted.addresses().len);
    var dead: usize = 0;
    for (compacted.addresses()) |address| {
        if (std.mem.eql(u8, &address.before.layout, &base.layouts()[1].id)) {
            try std.testing.expect(address.after == null);
            dead += 1;
        } else try std.testing.expect(address.after != null);
    }
    try std.testing.expectEqual(@as(usize, 1), dead);
    const moved = compacted.base().layouts()[0].id;
    const new = suffix.base().layouts()[0].id;
    const composed = try core.composeNative(a, &.{ .{ .base = compacted.base(), .layouts = &.{moved} }, .{ .base = suffix.base(), .layouts = &.{new} } });
    defer composed.release();
    var reader = try composed.reader();
    defer reader.deinit();
    try std.testing.expectEqual(@as(u64, 99), try (try reader.segments[0].numericRow(1, 1)).at(0));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const query: core.search.Query = .{ .root = .{ .term = .{ .field = 0, .term = "shared" } } };
    try std.testing.expectEqual(@as(u64, 3), try reader.count(arena.allocator(), query));
    try std.testing.expectEqual(@as(u64, 2), try snapshot.reader().count(arena.allocator(), query));
    const corpus = try core.PreparedCorpus.create(a, base.schemaBinding(), .{ .binding = @splat(7), .live_documents = 2, .fields = &.{ .{ .documents = 2, .tokens = 4, .sum_doc_freq = 4 }, .{ .documents = 0, .tokens = 0, .sum_doc_freq = 0 } }, .terms = &.{ .{ .field = 0, .text = "alpha", .df = 2, .ttf = 2 }, .{ .field = 0, .text = "shared", .df = 2, .ttf = 2 } } });
    defer corpus.destroy();
    var compact_reader = try compacted.base().reader();
    defer compact_reader.deinit();
    var before = try snapshot.reader().prepareWithCorpus(a, query, corpus);
    defer before.deinit();
    var after = try compact_reader.prepareWithCorpus(a, query, corpus);
    defer after.deinit();
    const expected = try snapshot.reader().searchPrepared(arena.allocator(), &before, 2);
    const actual = try compact_reader.searchPrepared(arena.allocator(), &after, 2);
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |left, right| try std.testing.expectEqual(left.score, right.score);
    const recovered = try core.openExportedBase(a, .{ .directory = &target }, compacted.descriptor(), &.{});
    defer recovered.release();
    try std.testing.expectEqualSlices(u8, &moved, &recovered.layouts()[0].id);
}
