//! File-backed value checkpoint. Owns only new output and current native mappings.
const std = @import("std");
const plan_mod = @import("plan.zig");
const columns = @import("columns.zig");
const output = @import("output.zig");
const native = @import("../read/native_base.zig");
const Reader = @import("../read/reader.zig").IndexReader;
const directory = @import("../catalog/directory.zig");
const manifest = @import("../catalog/manifest.zig");
const metadata = @import("../catalog/segment.zig");
const integrity = @import("../catalog/integrity.zig");
const delta = @import("../../values/delta.zig");
const payload = @import("../read/payload_index.zig");
const binary = @import("../../values/binary.zig");
const analyzer = @import("../../analysis/analyzer.zig");
const A = std.mem.Allocator;
pub const File = struct { segment: metadata.SegmentId, ext: []const u8, bytes: u64, crc32: u32 };
pub const Descriptor = struct {
    format_version: u16 = @import("../../storage/io.zig").format_version,
    metadata: []const u8,
    layouts: []const native.DocumentLayout,
    input_fingerprint: [32]u8,
    files: []const File,
    digest: [32]u8,
};
/// Exclusive empty output namespace. The caller retains completed files and
/// must not mutate this directory concurrently with export or recovery.
pub const Target = struct { directory: *directory.Directory };
/// Prepared file inventory of an immutable physical base. Capture retains its
/// source mappings without opening another Reader or writing another namespace.
/// Caller keeps the source namespaces and IO context alive until deinit; an
/// opened handle belongs to the caller and must close before that IO ends.
pub const FileSet = struct {
    storage: std.heap.ArenaAllocator,
    base: *native.NativeBase,
    value: Descriptor,
    sources: []const *const directory.Directory,
    pub fn capture(a: A, input: *const native.NativeBase) !FileSet {
        var view = try input.reader();
        defer view.deinit();
        var mn = manifest.Manifest{ .gpa = a, .schema = try view.schema.clone(a) };
        defer mn.deinit();
        try mn.segments.ensureTotalCapacity(a, view.segments.len);
        for (view.segments) |segment| mn.segments.appendAssumeCapacity(try segment.meta.clone(a));
        var storage = std.heap.ArenaAllocator.init(a);
        errdefer storage.deinit();
        var sources: std.ArrayList(*const directory.Directory) = .empty;
        var description = Description{ .allocator = storage.allocator(), .sources = &sources };
        for (view.segments) |segment| try description.add(segment.sourceDirectory(), segment.meta, &mn.schema);
        const value = try description.finish(&mn, input.layouts(), input.fingerprint());
        const source_slice = try sources.toOwnedSlice(storage.allocator());
        return .{ .storage = storage, .base = try input.retain(), .value = value, .sources = source_slice };
    }
    pub fn descriptor(self: *const FileSet) Descriptor {
        return self.value;
    }
    pub fn openFile(self: *const FileSet, ordinal: usize) !directory.SegmentFile {
        const file = self.value.files[ordinal];
        const source = self.sources[ordinal];
        return source.openSegmentFile(&file.segment, file.ext);
    }
    pub fn linkSource(self: *const FileSet, ordinal: usize, path_buf: []u8) ?struct { io: std.Io, dir: std.Io.Dir, sub_path: []const u8 } {
        const file = self.value.files[ordinal];
        const source = self.sources[ordinal];
        const ls = source.linkSource(&file.segment, file.ext, path_buf) orelse return null;
        return .{ .io = source.io, .dir = ls.dir, .sub_path = ls.sub_path };
    }
    pub fn deinit(self: *FileSet) void {
        self.base.release();
        self.storage.deinit();
        self.* = undefined;
    }
};
pub const Usage = struct { linked_bytes: u64, copied_bytes: u64, column_bytes: u64, column_encoder_peak_bytes: usize = 0, payload_peak_bytes: usize = 0 };
pub fn resultOwnerHeapBytes() usize {
    return @sizeOf(ExportResult.Data);
}
pub const ExportResult = opaque {
    const Data = struct { allocator: A, storage: std.heap.ArenaAllocator, base: *native.NativeBase, descriptor: Descriptor, usage: Usage };
    fn data(self: *const ExportResult) *Data {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    pub fn base(self: *const ExportResult) *const native.NativeBase {
        return self.data().base;
    }
    pub fn descriptor(self: *const ExportResult) Descriptor {
        return self.data().descriptor;
    }
    pub fn usage(self: *const ExportResult) Usage {
        return self.data().usage;
    }
    /// Completed files belong to the output namespace owner, not this handle.
    pub fn destroy(self: *ExportResult) void {
        const d = self.data();
        const a = d.allocator;
        d.base.release();
        d.storage.deinit();
        a.destroy(d);
    }
};

fn isFieldFile(ext: []const u8, ref: delta.Ref, stamp: u64, indexed: bool) bool {
    if (stamp == 0) return false;
    var name: [64]u8 = undefined;
    if (std.mem.eql(u8, ext, ref.ext(&name, stamp) catch return false)) return true;
    return indexed and std.mem.eql(u8, ext, payload.overlayExt(&name, ref.field, stamp) catch return false);
}
fn skipped(ext: []const u8, old: *const metadata.SegmentMeta, fields: []const plan_mod.Field, schema: anytype, deletion_changed: bool) bool {
    var name: [96]u8 = undefined;
    if (deletion_changed and old.del_gen != 0 and std.mem.eql(u8, ext, std.fmt.bufPrint(&name, "del.{d}", .{old.del_gen}) catch return false)) return true;
    for (fields) |field| for (old.column_views) |ref| if (ref.field == field.field) {
        if (isFieldFile(ext, ref, ref.delta, payload.configured(schema.field(field.field)))) return true;
        if (field.ids.len == old.num_docs and isFieldFile(ext, ref, ref.base, payload.configured(schema.field(field.field)))) return true;
    };
    return false;
}
fn descriptorDigest(value: Descriptor) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var word: [8]u8 = undefined;
    h.update("wimble-native-file-set-v8");
    h.update(&value.input_fingerprint);
    std.mem.writeInt(u64, &word, value.metadata.len, .little);
    h.update(&word);
    h.update(value.metadata);
    std.mem.writeInt(u64, &word, value.layouts.len, .little);
    h.update(&word);
    for (value.layouts) |layout| {
        h.update(&layout.id);
        std.mem.writeInt(u64, &word, layout.docs, .little);
        h.update(&word);
    }
    std.mem.writeInt(u64, &word, value.files.len, .little);
    h.update(&word);
    for (value.files) |file| {
        h.update(&file.segment);
        std.mem.writeInt(u64, &word, file.ext.len, .little);
        h.update(&word);
        h.update(file.ext);
        std.mem.writeInt(u64, &word, file.bytes, .little);
        h.update(&word);
        std.mem.writeInt(u64, &word, file.crc32, .little);
        h.update(&word);
    }
    return h.finalResult();
}

const Description = struct {
    allocator: A,
    files: std.ArrayList(File) = .empty,
    sources: ?*std.ArrayList(*const directory.Directory) = null,
    fn add(self: *Description, source: *const directory.Directory, meta: *const metadata.SegmentMeta, schema: anytype) !void {
        for (try integrity.readReceipts(self.allocator, source, meta, schema)) |file| {
            try self.files.append(self.allocator, .{ .segment = meta.id, .ext = file.ext, .bytes = file.size, .crc32 = file.crc32 });
            if (self.sources) |sources| try sources.append(self.allocator, source);
        }
        var name: [96]u8 = undefined;
        const ext = try meta.ledgerExt(&name);
        const crc = try source.segmentFileCrc32(meta.idSlice(), ext);
        try self.files.append(self.allocator, .{ .segment = meta.id, .ext = try self.allocator.dupe(u8, ext), .bytes = crc.bytes, .crc32 = crc.crc32 });
        if (self.sources) |sources| try sources.append(self.allocator, source);
    }
    fn finish(self: *Description, mn: *const manifest.Manifest, layouts: []const native.DocumentLayout, fingerprint: [32]u8) !Descriptor {
        var value = Descriptor{ .metadata = try manifest.encode(self.allocator, mn), .layouts = try self.allocator.dupe(native.DocumentLayout, layouts), .input_fingerprint = fingerprint, .files = try self.files.toOwnedSlice(self.allocator), .digest = undefined };
        value.digest = descriptorDigest(value);
        return value;
    }
};

pub fn exportValues(a: A, plan: *const plan_mod.ExportPlan, target: Target) !*ExportResult {
    const reader = plan.snapshot().reader();
    var storage = std.heap.ArenaAllocator.init(a);
    defer storage.deinit();
    const scratch = storage.allocator();
    var stage = try output.Stage.init(a, target.directory);
    defer stage.deinit();
    var mn = try plan.outputView().clone(a);
    var consumed = false;
    defer if (!consumed) mn.deinit();
    var column_bytes: u64 = 0;
    var encoder_peak: usize = 0;
    var payload_peak: usize = 0;
    var field_start: usize = 0;
    for (reader.segments, 0..) |*source, ordinal| {
        const meta = &mn.segments.items[ordinal];
        const begin = field_start;
        while (field_start < plan.fields().len and plan.fields()[field_start].segment == ordinal) field_start += 1;
        const fields = plan.fields()[begin..field_start];
        const deletion_changed = source.meta.del_gen != meta.del_gen;
        const source_dir = source.sourceDirectory();
        const extensions = try integrity.fileExtensions(scratch, source.meta, &reader.schema);
        for (extensions) |ext| if (!skipped(ext, source.meta, fields, &reader.schema, deletion_changed)) {
            try stage.link(source_dir, source.meta.id, meta.id, ext);
        };
        for (fields) |field| {
            if (field.ids.len == 0) continue;
            const ref = field.reference;
            const stamp = field.stamp;
            var name: [64]u8 = undefined;
            const ext = try ref.ext(&name, stamp);
            const remembered = try stage.prepare(meta.id, ext);
            stage.remember(remembered);
            const sink = try directory.FileSink.create(a, target.directory.io, target.directory, meta.idSlice(), ext);
            var finished = false;
            defer if (!finished) sink.abort();
            var encoder_heap = @import("../../runtime/memory.zig").Budget{ .backing = a, .max_bytes = field.encoder_heap_bound, .refund = true };
            const size = columns.emit(encoder_heap.allocator(), sink.sink(), source, field.field, reader.schema.field(field.field), field.ids) catch |err| {
                if (encoder_heap.limited) return error.ExportPlanMismatch;
                return sink.resolveError(err);
            };
            encoder_peak = @max(encoder_peak, encoder_heap.peak_bytes);
            if (size != field.encoded_bytes) return error.ExportPlanMismatch;
            try sink.finish();
            finished = true;
            column_bytes += size;
            const definition = reader.schema.field(field.field);
            if (payload.configured(definition)) {
                const aux = try stage.prepare(meta.id, try payload.overlayExt(&name, field.field, stamp));
                stage.remember(aux);
                var payload_heap = @import("../../runtime/memory.zig").Budget{ .backing = a, .max_bytes = field.payload_heap_bound, .refund = true };
                payload.buildColumnImage(payload_heap.allocator(), target.directory, meta.idSlice(), ref, stamp, definition) catch |err| return if (payload_heap.limited) error.ExportPlanMismatch else err;
                payload_peak = @max(payload_peak, payload_heap.peak_bytes);
            }
        }
        if (deletion_changed) {
            var image: std.ArrayList(u8) = .empty;
            defer image.deinit(a);
            try source.del.?.serialize(&image, a);
            var name: [64]u8 = undefined;
            try stage.write(meta.id, try std.fmt.bufPrint(&name, "del.{d}", .{meta.del_gen}), image.items);
        }
        // Reuse immutable checksums, including across the new physical filename.
        var old_ledger: [96]u8 = undefined;
        const old_ext = try source.meta.ledgerExt(&old_ledger);
        stage.link(source_dir, source.meta.id, meta.id, old_ext) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        var previous_meta = source.meta.*;
        previous_meta.id = meta.id;
        var ledger_name: [96]u8 = undefined;
        const ledger_ext = try meta.ledgerExt(&ledger_name);
        const have_ledger = try target.directory.segmentFileExists(meta.idSlice(), ledger_ext);
        const remembered = if (!have_ledger) try stage.prepare(meta.id, ledger_ext) else null;
        if (remembered) |file| stage.remember(file);
        try integrity.writeDerived(a, target.directory, meta, &previous_meta, &reader.schema);
        if (!std.mem.eql(u8, old_ext, ledger_ext) and try target.directory.segmentFileExists(meta.idSlice(), old_ext)) stage.remove(meta.id, old_ext);
    }
    consumed = true;
    const result = try finishFileSet(a, target, mn, reader.native_base.layouts(), reader.snapshot_hash, .{ .linked_bytes = stage.linked_bytes, .copied_bytes = stage.copied_bytes, .column_bytes = column_bytes, .column_encoder_peak_bytes = encoder_peak, .payload_peak_bytes = payload_peak });
    stage.kept = true;
    return result;
}

/// Consumes manifest on success and failure. File ownership stays with caller.
pub fn finishFileSet(a: A, target: Target, owned_manifest: manifest.Manifest, input_layouts: []const native.DocumentLayout, input_fingerprint: [32]u8, usage: Usage) !*ExportResult {
    var mn = owned_manifest;
    var consumed = false;
    defer if (!consumed) mn.deinit();
    var storage = std.heap.ArenaAllocator.init(a);
    errdefer storage.deinit();
    const scratch = storage.allocator();
    var description = Description{ .allocator = scratch };
    for (mn.segments.items) |*meta| try description.add(target.directory, meta, &mn.schema);
    if (target.directory.output_persistence == .stable) try target.directory.syncImmutableNames();
    const descriptor = try description.finish(&mn, input_layouts, input_fingerprint);
    const result = try a.create(ExportResult.Data);
    errdefer a.destroy(result);
    consumed = true;
    var view = try Reader.openOwnedSnapshotBound(target.directory.io, target.directory, mn, .{ .restored = descriptor.layouts });
    errdefer view.deinit();
    result.* = .{ .allocator = a, .storage = storage, .base = view.native_base, .descriptor = descriptor, .usage = usage };
    return @ptrCast(result);
}

/// Recovery is an untrusted file boundary: verify the complete descriptor and
/// file receipts before constructing the ordinary physical Reader.
pub fn openExportedBase(a: A, target: Target, descriptor: Descriptor, providers: []const analyzer.Provider) !*native.NativeBase {
    if (descriptor.format_version != @import("../../storage/io.zig").format_version or !std.mem.eql(u8, &descriptor.digest, &descriptorDigest(descriptor))) return error.CorruptFile;
    var mn = try manifest.decode(a, descriptor.metadata, providers);
    var consumed = false;
    defer if (!consumed) mn.deinit();
    if (descriptor.layouts.len != mn.segments.items.len) return error.InvalidLayout;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var seen: std.AutoHashMapUnmanaged(native.LayoutId, void) = .empty;
    var index: usize = 0;
    for (mn.segments.items, descriptor.layouts) |*meta, layout| {
        if (layout.docs != meta.num_docs or (try seen.getOrPut(scratch.allocator(), layout.id)).found_existing) return error.InvalidLayout;
        const extensions = try integrity.fileExtensions(scratch.allocator(), meta, &mn.schema);
        var name: [96]u8 = undefined;
        const ledger = try meta.ledgerExt(&name);
        var all: std.ArrayList([]const u8) = .empty;
        try all.appendSlice(scratch.allocator(), extensions);
        try all.append(scratch.allocator(), ledger);
        for (all.items) |ext| {
            if (index >= descriptor.files.len) return error.CorruptFile;
            const file = descriptor.files[index];
            index += 1;
            if (!std.mem.eql(u8, &file.segment, &meta.id) or !std.mem.eql(u8, file.ext, ext)) return error.CorruptFile;
            const crc = try target.directory.segmentFileCrc32(meta.idSlice(), ext);
            if (file.bytes != crc.bytes or file.crc32 != crc.crc32) return error.CorruptFile;
        }
    }
    if (index != descriptor.files.len) return error.CorruptFile;
    consumed = true;
    const view = try Reader.openOwnedSnapshotBound(target.directory.io, target.directory, mn, .{ .restored = descriptor.layouts });
    return view.native_base;
}
