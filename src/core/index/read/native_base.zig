//! Owns the physical snapshot resources and creates borrowed-field Reader views.
const std = @import("std");
const Allocator = std.mem.Allocator;
const IndexReader = @import("reader.zig").IndexReader;
const Directory = @import("../catalog/directory.zig").Directory;
const NativeSchema = @import("../catalog/native_schema.zig").NativeSchema;
const SegmentReader = @import("segment_reader.zig").SegmentReader;
const NormTable = @import("../../query/score/norm_table.zig").NormTable;
pub const LayoutId = [32]u8;
pub const DocumentLayout = struct { id: LayoutId, docs: u32 };
pub const LayoutBinding = union(enum) { fresh, run: [32]u8, restored: []const DocumentLayout };
pub const BasePart = struct { base: *const NativeBase, layouts: []const LayoutId };
/// Owns one immutable file snapshot, independently of any reader view.
/// Retain/release are thread-safe; callers keep allocator/IO contexts alive
/// until the final release. Segment caches retain their existing locks.
pub const NativeBase = opaque {
    const Data = struct {
        references: std.atomic.Value(usize) = .init(1),
        gpa: Allocator,
        io: std.Io,
        dir: Directory,
        schema_owner: *NativeSchema,
        segments: []SegmentReader,
        snapshot_hash: [32]u8,
        layouts: []DocumentLayout,
        refreshable: bool,
        default_norm_tables: []?*const NormTable,
    };

    fn data(self: *const NativeBase) *Data {
        return @ptrCast(@alignCast(@constCast(self)));
    }

    pub fn retain(self: *const NativeBase) error{TooManyReaders}!*NativeBase {
        const owned = self.data();
        var previous = owned.references.load(.monotonic);
        while (true) {
            std.debug.assert(previous != 0);
            if (previous == std.math.maxInt(usize)) return error.TooManyReaders;
            if (owned.references.cmpxchgWeak(previous, previous + 1, .monotonic, .monotonic)) |observed| {
                previous = observed;
            } else return @ptrCast(owned);
        }
    }

    pub fn release(self: *NativeBase) void {
        const owned = self.data();
        const previous = owned.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
        if (previous != 1) return;
        const gpa = owned.gpa;
        for (owned.default_norm_tables) |table| if (table) |value| gpa.destroy(value);
        gpa.free(owned.default_norm_tables);
        for (owned.segments) |*segment| segment.deinit(gpa);
        gpa.free(owned.segments);
        gpa.free(owned.layouts);
        owned.schema_owner.release();
        owned.dir.close();
        gpa.destroy(owned);
    }

    /// Borrow the immutable schema binding while this base is retained.
    pub fn schemaBinding(self: *const NativeBase) *NativeSchema {
        return self.data().schema_owner;
    }

    pub fn fingerprint(self: *const NativeBase) [32]u8 {
        return self.data().snapshot_hash;
    }

    pub fn layouts(self: *const NativeBase) []const DocumentLayout {
        return self.data().layouts;
    }

    pub fn documentCount(self: *const NativeBase, ordinal: u32) error{InvalidDocument}!u32 {
        const segments = self.data().segments;
        if (ordinal >= segments.len) return error.InvalidDocument;
        return segments[ordinal].meta.num_docs;
    }

    pub fn fileDeleted(self: *const NativeBase, ordinal: u32, doc: u32) bool {
        const segments = self.data().segments;
        if (ordinal >= segments.len or doc >= segments[ordinal].meta.num_docs) return true;
        return segments[ordinal].isDeleted(doc);
    }

    pub fn vectorPresent(self: *const NativeBase, ordinal: u32, field_id: u16, doc: u32) bool {
        const segments = self.data().segments;
        return ordinal < segments.len and doc < segments[ordinal].meta.num_docs and @import("../../values/presence.zig").contains(segments[ordinal].vectorPresence(field_id), doc);
    }

    /// A new owning reader view; no file open, schema clone or segment copy.
    pub fn reader(self: *const NativeBase) error{TooManyReaders}!IndexReader {
        return intoView(try self.retain());
    }
    pub fn containerHeapBytes(schema: *const @import("../../model/schema.zig").Schema, segments: usize) !usize {
        const arrays = try std.math.mul(usize, segments, @sizeOf(SegmentReader) + @sizeOf(DocumentLayout));
        const pointers = try std.math.mul(usize, schema.numFields(), @sizeOf(?*const NormTable));
        const tables = try std.math.mul(usize, schema.numNormFields(), @sizeOf(NormTable));
        return std.math.add(usize, @sizeOf(Data) + Directory.sharedHeapBytes(), try std.math.add(usize, arrays, try std.math.add(usize, pointers, tables)));
    }
};

pub const Resources = struct {
    gpa: Allocator,
    io: std.Io,
    dir: Directory,
    schema_owner: *NativeSchema,
    segments: []SegmentReader,
    snapshot_hash: [32]u8,
    binding: LayoutBinding = .fresh,
    refreshable: bool = true,
    default_norm_tables: []?*const NormTable,
};
/// Takes all resources only on success. Caller retains cleanup on allocation failure.
pub fn adopt(resources: Resources) !IndexReader {
    const owned = try resources.gpa.create(NativeBase.Data);
    errdefer resources.gpa.destroy(owned);
    const layouts = try resources.gpa.alloc(DocumentLayout, resources.segments.len);
    errdefer resources.gpa.free(layouts);
    if (resources.binding == .restored) {
        const source = resources.binding.restored;
        if (source.len != layouts.len) return error.InvalidLayout;
        for (source, resources.segments) |layout, segment| if (layout.docs != segment.meta.num_docs) return error.InvalidLayout;
        @memcpy(layouts, source);
    } else {
        var namespace: [32]u8 = undefined;
        if (resources.binding == .run) namespace = resources.binding.run else std.Io.random(resources.io, &namespace);
        for (layouts, resources.segments) |*layout, segment| {
            var hash = std.crypto.hash.sha2.Sha256.init(.{});
            hash.update(&namespace);
            hash.update(&segment.meta.id);
            layout.* = .{ .id = hash.finalResult(), .docs = segment.meta.num_docs };
        }
    }
    // All fallible preparation precedes adopting a raw directory handle. An
    // already shared input transfers one existing reference without retaining
    // any parent base or its unselected layouts.
    var dir = resources.dir;
    try dir.ensureShared(resources.gpa);
    owned.* = .{
        .gpa = resources.gpa,
        .io = resources.io,
        .dir = dir,
        .schema_owner = resources.schema_owner,
        .segments = resources.segments,
        .snapshot_hash = resources.snapshot_hash,
        .layouts = layouts,
        .refreshable = resources.refreshable,
        .default_norm_tables = resources.default_norm_tables,
    };
    return intoView(@ptrCast(owned));
}

/// Consume one already-owned base reference into a reader view.
fn intoView(base: *NativeBase) IndexReader {
    const physical = base.data();
    return .{
        .native_base = base,
        .refreshable = physical.refreshable,
        .gpa = physical.gpa,
        .io = physical.io,
        .dir = physical.dir,
        .schema = physical.schema_owner.borrow().*,
        .segments = physical.segments,
        .snapshot_hash = physical.snapshot_hash,
        .default_norm_tables = physical.default_norm_tables,
    };
}

/// Owns selected physical segment leases without retaining any parent base/image.
/// Input parts remain caller-owned on success and failure.
pub fn composeNative(gpa: Allocator, parts: []const BasePart) !*NativeBase {
    if (parts.len == 0) return error.EmptyNativeBase;
    const first = parts[0].base.data();
    var segments: std.ArrayList(SegmentReader) = .empty;
    defer segments.deinit(gpa);
    errdefer for (segments.items) |*segment| segment.deinit(gpa);
    var layouts: std.ArrayList(DocumentLayout) = .empty;
    defer layouts.deinit(gpa);
    var selected: std.AutoHashMapUnmanaged(LayoutId, void) = .empty;
    defer selected.deinit(gpa);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("wimble-native-compose-v1");
    hash.update(&first.schema_owner.fingerprint());
    for (parts) |part| {
        const source = part.base.data();
        if (!std.mem.eql(u8, &source.schema_owner.fingerprint(), &first.schema_owner.fingerprint())) return error.SchemaMismatch;
        var ordinals: std.AutoHashMapUnmanaged(LayoutId, usize) = .empty;
        defer ordinals.deinit(gpa);
        try ordinals.ensureTotalCapacity(gpa, @intCast(source.layouts.len));
        for (source.layouts, 0..) |layout, ordinal| try ordinals.put(gpa, layout.id, ordinal);
        for (part.layouts) |layout_id| {
            const ordinal = ordinals.get(layout_id) orelse return error.InvalidLayout;
            const slot = try selected.getOrPut(gpa, layout_id);
            if (slot.found_existing) return error.DuplicateLayout;
            try segments.ensureUnusedCapacity(gpa, 1);
            try layouts.ensureUnusedCapacity(gpa, 1);
            segments.appendAssumeCapacity(try source.segments[ordinal].share());
            layouts.appendAssumeCapacity(source.layouts[ordinal]);
            hash.update(&layout_id);
            hash.update(&source.snapshot_hash);
        }
    }
    var dir = try first.dir.share(gpa);
    dir.fault = null;
    errdefer dir.close();
    const schema_owner = try first.schema_owner.retain();
    errdefer schema_owner.release();
    const tables = try buildNormTables(gpa, schema_owner.borrow(), segments.items);
    errdefer {
        for (tables) |table| if (table) |value| gpa.destroy(value);
        gpa.free(tables);
    }
    const owned_segments = try gpa.dupe(SegmentReader, segments.items);
    errdefer gpa.free(owned_segments);
    const view = try adopt(.{
        .gpa = gpa,
        .io = first.io,
        .dir = dir,
        .schema_owner = schema_owner,
        .segments = owned_segments,
        .binding = .{ .restored = layouts.items },
        .snapshot_hash = hash.finalResult(),
        .default_norm_tables = tables,
        .refreshable = false,
    });
    return view.native_base;
}

/// Default lexical normalization for exactly the selected physical segments.
pub fn buildNormTables(gpa: Allocator, schema: *const @import("../../model/schema.zig").Schema, segments: []const SegmentReader) ![]?*const NormTable {
    const norm_tables = try gpa.alloc(?*const NormTable, schema.numFields());
    @memset(norm_tables, null);
    errdefer {
        for (norm_tables) |table| if (table) |value| gpa.destroy(value);
        gpa.free(norm_tables);
    }
    for (norm_tables, 0..) |*table, fid| {
        if (!schema.hasNorms(@intCast(fid))) continue;
        var documents: u64 = 0;
        var tokens: u64 = 0;
        for (segments) |segment| {
            const meta = segment.meta;
            if (meta.doc_counts[fid] > meta.num_docs) return error.CorruptFile;
            documents = std.math.add(u64, documents, meta.doc_counts[fid]) catch return error.CorruptFile;
            tokens = std.math.add(u64, tokens, meta.total_tokens[fid]) catch return error.CorruptFile;
        }
        const average = if (documents == 0) 1 else @as(f32, @floatFromInt(tokens)) / @as(f32, @floatFromInt(documents));
        const value = try gpa.create(NormTable);
        value.init(1.2, 0.75, average);
        table.* = value;
    }
    return norm_tables;
}
