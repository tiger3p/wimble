//! Immutable address-bound value and intrinsic-liveness roots. No file IO,
//! source identity, publication, admission or worker scheduling belongs here.
const NativeBase = @import("../index/read/reader.zig").NativeBase;
const PreparedRow = @import("prepared_row.zig").PreparedRow;
const map = @import("image_tree.zig");
const execution = @import("../runtime/execution.zig");
const reference = @import("../runtime/reference.zig");
const std = @import("std");
const A = std.mem.Allocator;
pub const Address = struct { segment: u32, doc: u32 };
pub const RowUpdate = struct { address: Address, field: u16, row: *const PreparedRow };
pub const LiveUpdate = struct { address: Address, live: bool };
/// Small immutable borrow shared by column/candidate views. The image owner
/// outlives every bound segment and joined query using this descriptor.
pub const SegmentValues = struct {
    image: *const ValueImage,
    segment: u32,
    pub fn row(self: @This(), fid: u16, doc: u32) ?*const PreparedRow {
        return self.image.get(.{ .segment = self.segment, .doc = doc }, fid);
    }
    pub fn has(self: @This(), fid: u16) bool {
        return self.image.hasField(self.segment, fid);
    }
    pub fn count(self: @This(), fid: u16) u32 {
        return self.image.fieldChangeCount(self.segment, fid);
    }
    pub fn iterator(self: @This(), fid: u16) ValueImage.FieldIterator {
        return self.image.fieldIterator(self.segment, fid);
    }
};
const Error = A.Error || execution.Error || error{ TooManyReaders, InvalidDocument, InvalidColumnField, SchemaMismatch, UnsortedUpdates };

fn rowKey(address: Address, field: u16) map.Key {
    return (@as(map.Key, address.segment) << 48) | (@as(map.Key, field) << 32) | address.doc;
}
fn docKey(address: Address) u64 {
    return (@as(u64, address.segment) << 32) | address.doc;
}
fn wordKey(segment: u32, word: u32) map.Key {
    return (@as(map.Key, segment) << 49) | word;
}
// A u32 doc ID needs at most 26 bits for its word index. Bit 48 selects counters.
fn countKey(segment: u32) map.Key {
    return (@as(map.Key, segment) << 49) | (@as(map.Key, 1) << 48);
}
fn vectorCountKey(segment: u32, fid: u16) map.Key {
    return countKey(segment) | (@as(map.Key, fid) + 1);
}
fn fingerprint(tag: []const u8, base: *NativeBase, tree: map.Tree) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(tag);
    h.update(&base.fingerprint());
    h.update(&tree.fingerprint());
    return h.finalResult();
}
fn validateAddress(base: *NativeBase, address: Address) Error!void {
    if (address.doc >= try base.documentCount(address.segment)) return error.InvalidDocument;
}

const ImageData = struct {
    references: std.atomic.Value(usize) = .init(1),
    allocator: A,
    base: *NativeBase,
    tree: map.Tree,
    fingerprint: [32]u8,
    fn create(a: A, base: *NativeBase, tree: map.Tree, tag: []const u8) Error!*ImageData {
        const held = try base.retain();
        errdefer held.release();
        const data = try a.create(ImageData);
        data.* = .{ .allocator = a, .base = held, .tree = tree, .fingerprint = fingerprint(tag, base, tree) };
        return data;
    }
    fn retain(data: *const ImageData) error{TooManyReaders}!*ImageData {
        const owned = @constCast(data);
        try reference.retain(&owned.references);
        return owned;
    }
    fn release(data: *ImageData) void {
        const previous = data.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
        if (previous != 1) return;
        const a = data.allocator;
        data.tree.deinit();
        data.base.release();
        a.destroy(data);
    }
};

pub const ValueImage = opaque {
    fn data(self: *const ValueImage) *const ImageData {
        return @ptrCast(@alignCast(self));
    }
    pub fn empty(a: A, base: *NativeBase) Error!*ValueImage {
        return @ptrCast(try ImageData.create(a, base, .{}, "wimble-values-v1"));
    }
    pub fn retain(self: *const ValueImage) error{TooManyReaders}!*ValueImage {
        return @ptrCast(try self.data().retain());
    }
    pub fn release(self: *ValueImage) void {
        @constCast(self.data()).release();
    }
    pub fn fingerprint(self: *const ValueImage) [32]u8 {
        return self.data().fingerprint;
    }
    pub fn baseFingerprint(self: *const ValueImage) [32]u8 {
        return self.data().base.fingerprint();
    }

    /// Sorted unique (segment, field, doc) updates. Both input owners survive
    /// success and failure. The result shares nodes/rows, never a parent image.
    pub fn withRows(self: *const ValueImage, a: A, updates: []const RowUpdate) Error!*ValueImage {
        const old = self.data();
        const schema = old.base.schemaBinding().fingerprint();
        var previous: ?map.Key = null;
        for (updates) |update| {
            try execution.charge(1);
            try validateAddress(old.base, update.address);
            if (update.field != update.row.field()) return error.InvalidColumnField;
            if (!std.mem.eql(u8, &schema, &update.row.schemaFingerprint())) return error.SchemaMismatch;
            const key = rowKey(update.address, update.field);
            if (previous) |p| if (key <= p) return error.UnsortedUpdates;
            previous = key;
        }
        var tree = try old.tree.fork();
        errdefer tree.deinit();
        for (updates) |update| try tree.put(a, rowKey(update.address, update.field), .{ .row = @constCast(update.row) });
        return @ptrCast(try ImageData.create(a, old.base, tree, "wimble-values-v1"));
    }
    /// null inherits the base; an owned empty row explicitly clears the field.
    pub fn get(self: *const ValueImage, address: Address, field: u16) ?*const PreparedRow {
        return if (self.data().tree.get(rowKey(address, field))) |v| v.row else null;
    }
    pub fn hasField(self: *const ValueImage, segment: u32, field: u16) bool {
        const prefix = rowKey(.{ .segment = segment, .doc = 0 }, field);
        const first = self.data().tree.lowerBound(prefix) orelse return false;
        return first.key >> 32 == prefix >> 32;
    }
    pub fn fieldChangeCount(self: *const ValueImage, segment: u32, field: u16) u32 {
        const begin = rowKey(.{ .segment = segment, .doc = 0 }, field);
        const end = begin + (@as(map.Key, 1) << 32);
        return @intCast(self.data().tree.rank(end) - self.data().tree.rank(begin));
    }
    pub const FieldIterator = struct {
        iterator: map.Tree.Iterator,
        prefix: map.Key,
        stopped: bool = false,
        pub const Entry = struct { doc: u32, row: *const PreparedRow };
        pub fn next(self: *FieldIterator) ?Entry {
            if (self.stopped) return null;
            const e = self.iterator.next() orelse return null;
            if (e.key >> 32 != self.prefix) {
                self.stopped = true;
                return null;
            }
            return .{ .doc = @truncate(e.key), .row = e.value.row };
        }
    };
    pub fn fieldIterator(self: *const ValueImage, segment: u32, field: u16) FieldIterator {
        const key = rowKey(.{ .segment = segment, .doc = 0 }, field);
        return .{ .iterator = self.data().tree.iterator(key), .prefix = key >> 32 };
    }
};

pub const LiveImage = opaque {
    fn data(self: *const LiveImage) *const ImageData {
        return @ptrCast(@alignCast(self));
    }
    pub fn baseLiveness(a: A, base: *NativeBase) Error!*LiveImage {
        return @ptrCast(try ImageData.create(a, base, .{}, "wimble-live-v1"));
    }
    pub fn retain(self: *const LiveImage) error{TooManyReaders}!*LiveImage {
        return @ptrCast(try self.data().retain());
    }
    pub fn release(self: *LiveImage) void {
        @constCast(self.data()).release();
    }
    pub fn fingerprint(self: *const LiveImage) [32]u8 {
        return self.data().fingerprint;
    }
    pub fn baseFingerprint(self: *const LiveImage) [32]u8 {
        return self.data().base.fingerprint();
    }
    pub fn word(self: *const LiveImage, segment: u32, index: u32) u64 {
        return if (self.data().tree.get(wordKey(segment, index))) |v| v.word else 0;
    }
    pub fn extraDeletedCount(self: *const LiveImage, segment: u32) u32 {
        return if (self.data().tree.get(countKey(segment))) |v| @intCast(v.word) else 0;
    }
    pub fn extraVectorDeletedCount(self: *const LiveImage, segment: u32, fid: u16) u32 {
        return if (self.data().tree.get(vectorCountKey(segment, fid))) |v| @intCast(v.word) else 0;
    }
    fn adjustCount(tree: *map.Tree, a: A, key: map.Key, deleted: bool) Error!void {
        const before = if (tree.get(key)) |v| v.word else 0;
        try tree.put(a, key, .{ .word = if (deleted) before + 1 else before - 1 });
    }
    pub fn isDeleted(self: *const LiveImage, address: Address) bool {
        return self.data().base.fileDeleted(address.segment, address.doc) or
            self.word(address.segment, address.doc / 64) & (@as(u64, 1) << @as(u6, @truncate(address.doc))) != 0;
    }
    /// Intrinsic live=true cannot resurrect a file-deleted document.
    pub fn withLiveness(self: *const LiveImage, a: A, updates: []const LiveUpdate) Error!*LiveImage {
        const old = self.data();
        var previous: ?u64 = null;
        for (updates) |update| {
            try execution.charge(1);
            try validateAddress(old.base, update.address);
            const key = docKey(update.address);
            if (previous) |p| if (key <= p) return error.UnsortedUpdates;
            previous = key;
        }
        var tree = try old.tree.fork();
        errdefer tree.deinit();
        for (updates) |update| {
            if (old.base.fileDeleted(update.address.segment, update.address.doc)) continue;
            const key = wordKey(update.address.segment, update.address.doc / 64);
            const before = if (tree.get(key)) |v| v.word else 0;
            const mask = @as(u64, 1) << @as(u6, @truncate(update.address.doc));
            const after = if (update.live) before & ~mask else before | mask;
            if (before == after) continue;
            try tree.put(a, key, .{ .word = after });
            try adjustCount(&tree, a, countKey(update.address.segment), !update.live);
            for (old.base.schemaBinding().borrow().fields.items, 0..) |def, fid| {
                if (def.type != .vector or !old.base.vectorPresent(update.address.segment, @intCast(fid), update.address.doc)) continue;
                try execution.charge(1);
                try adjustCount(&tree, a, vectorCountKey(update.address.segment, @intCast(fid)), !update.live);
            }
        }
        return @ptrCast(try ImageData.create(a, old.base, tree, "wimble-live-v1"));
    }
};

const TestBase = struct {
    fn create(a: A, path: []const u8) !*NativeBase {
        const engine = @import("../root.zig");
        var schema = @import("../model/schema.zig").Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "n", .type = .u64 });
        _ = try schema.addField(.{ .name = "s", .type = .string, .fast = true, .indexed = false });
        _ = try schema.addField(.{ .name = "b", .type = .binary, .indexed = false });
        var writer = try engine.IndexWriter.create(a, std.testing.io, path, &schema);
        defer writer.deinit();
        for (0..130) |i| {
            var number: [20]u8 = undefined;
            try writer.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = try std.fmt.bufPrint(&number, "{d}", .{i}) }, .{ .field_id = 1, .value = "old" } } });
        }
        _ = try writer.deleteQuery(.{ .root = .{ .range = .{ .field = 0, .min = 0, .max = 0 } } });
        var reader = try writer.reader();
        defer reader.deinit();
        return reader.captureBase();
    }
};

test "RAM images bind schema address and preserve old values and liveness" {
    const a = std.testing.allocator;
    var fixture = try @import("../testing/index.zig").Index.init();
    defer fixture.deinit();
    const base = try TestBase.create(a, fixture.path());
    defer base.release();
    const empty = try ValueImage.empty(a, base);
    defer empty.release();
    const row = try PreparedRow.prepare(a, base.schemaBinding(), 0, &.{.{ .field = 0, .value = .{ .u64 = 99 } }});
    defer row.release();
    const clear = try PreparedRow.prepare(a, base.schemaBinding(), 0, &.{});
    defer clear.release();
    const changed = try empty.withRows(a, &.{.{ .address = .{ .segment = 0, .doc = 2 }, .field = 0, .row = row }});
    defer changed.release();
    const cleared = try changed.withRows(a, &.{.{ .address = .{ .segment = 0, .doc = 2 }, .field = 0, .row = clear }});
    defer cleared.release();
    try std.testing.expect(empty.get(.{ .segment = 0, .doc = 2 }, 0) == null);
    try std.testing.expectEqual(@as(u64, 99), try changed.get(.{ .segment = 0, .doc = 2 }, 0).?.row().number(0));
    try std.testing.expectEqual(@as(usize, 0), cleared.get(.{ .segment = 0, .doc = 2 }, 0).?.row().len());
    try std.testing.expect(changed.hasField(0, 0));
    try std.testing.expect(!changed.hasField(0, 1));
    try std.testing.expectEqual(@as(u32, 1), changed.fieldChangeCount(0, 0));
    try std.testing.expectEqual(@as(u32, 0), changed.fieldChangeCount(0, 1));
    var it = changed.fieldIterator(0, 0);
    try std.testing.expectEqual(@as(u32, 2), it.next().?.doc);
    try std.testing.expect(it.next() == null);
    try std.testing.expectError(error.InvalidDocument, empty.withRows(a, &.{.{ .address = .{ .segment = 0, .doc = 130 }, .field = 0, .row = row }}));
    try std.testing.expectError(error.UnsortedUpdates, empty.withRows(a, &.{ .{ .address = .{ .segment = 0, .doc = 2 }, .field = 0, .row = row }, .{ .address = .{ .segment = 0, .doc = 2 }, .field = 0, .row = row } }));
    var other_schema = @import("../model/schema.zig").Schema.init(a);
    defer other_schema.deinit();
    _ = try other_schema.addField(.{ .name = "different", .type = .u64 });
    const other_binding = try @import("../index/catalog/native_schema.zig").NativeSchema.copy(a, &other_schema);
    defer other_binding.release();
    const other_row = try PreparedRow.prepare(a, other_binding, 0, &.{.{ .field = 0, .value = .{ .u64 = 1 } }});
    defer other_row.release();
    try std.testing.expectError(error.SchemaMismatch, empty.withRows(a, &.{.{ .address = .{ .segment = 0, .doc = 1 }, .field = 0, .row = other_row }}));
    const live = try LiveImage.baseLiveness(a, base);
    defer live.release();
    const deleted = try live.withLiveness(a, &.{ .{ .address = .{ .segment = 0, .doc = 0 }, .live = true }, .{ .address = .{ .segment = 0, .doc = 63 }, .live = false }, .{ .address = .{ .segment = 0, .doc = 64 }, .live = false }, .{ .address = .{ .segment = 0, .doc = 129 }, .live = false } });
    defer deleted.release();
    const restored = try deleted.withLiveness(a, &.{.{ .address = .{ .segment = 0, .doc = 64 }, .live = true }});
    defer restored.release();
    try std.testing.expect(live.isDeleted(.{ .segment = 0, .doc = 0 }));
    try std.testing.expect(deleted.isDeleted(.{ .segment = 0, .doc = 0 }));
    try std.testing.expect(!live.isDeleted(.{ .segment = 0, .doc = 64 }));
    try std.testing.expect(deleted.isDeleted(.{ .segment = 0, .doc = 64 }));
    try std.testing.expect(!restored.isDeleted(.{ .segment = 0, .doc = 64 }));
    try std.testing.expectEqual(@as(u32, 3), deleted.extraDeletedCount(0));
    try std.testing.expectEqual(@as(u32, 2), restored.extraDeletedCount(0));
    try std.testing.expectEqual(@as(u64, 1) << 63, restored.word(0, 0));
    try std.testing.expectEqual(@as(u64, 2), restored.word(0, 2));
}

test "RAM image replacement releases obsolete row without retaining parent image" {
    const a = std.testing.allocator;
    var fixture = try @import("../testing/index.zig").Index.init();
    defer fixture.deinit();
    const base = try TestBase.create(a, fixture.path());
    defer base.release();
    const empty = try ValueImage.empty(a, base);
    defer empty.release();
    var tracked = std.testing.FailingAllocator.init(a, .{});
    const heap = tracked.allocator();
    const large: [64 * 1024]u8 = @splat(17);
    const old = built: {
        const row = try PreparedRow.prepare(heap, base.schemaBinding(), 2, &.{.{ .field = 2, .value = .{ .binary = &large } }});
        defer row.release();
        break :built try empty.withRows(heap, &.{.{ .address = .{ .segment = 0, .doc = 1 }, .field = 2, .row = row }});
    };
    var old_owned = true;
    defer if (old_owned) old.release();
    const next = built: {
        const row = try PreparedRow.prepare(heap, base.schemaBinding(), 2, &.{.{ .field = 2, .value = .{ .binary = "new" } }});
        defer row.release();
        break :built try old.withRows(heap, &.{.{ .address = .{ .segment = 0, .doc = 1 }, .field = 2, .row = row }});
    };
    defer next.release();
    const before = tracked.freed_bytes;
    old.release();
    old_owned = false;
    try std.testing.expect(tracked.freed_bytes - before >= large.len);
    try std.testing.expectEqualStrings("new", try next.get(.{ .segment = 0, .doc = 1 }, 2).?.row().value(a, 0));
}

test "RAM image allocation failure keeps original roots and caller rows" {
    const a = std.testing.allocator;
    var fixture = try @import("../testing/index.zig").Index.init();
    defer fixture.deinit();
    const base = try TestBase.create(a, fixture.path());
    defer base.release();
    const original = try ValueImage.empty(a, base);
    defer original.release();
    const live = try LiveImage.baseLiveness(a, base);
    defer live.release();
    const row = try PreparedRow.prepare(a, base.schemaBinding(), 0, &.{.{ .field = 0, .value = .{ .u64 = 42 } }});
    defer row.release();
    const Case = struct {
        fn run(gpa: A, source: *ValueImage, liveness: *LiveImage, value: *PreparedRow) !void {
            const changed = try source.withRows(gpa, &.{.{ .address = .{ .segment = 0, .doc = 1 }, .field = 0, .row = value }});
            defer changed.release();
            const deleted = try liveness.withLiveness(gpa, &.{.{ .address = .{ .segment = 0, .doc = 1 }, .live = false }});
            defer deleted.release();
            try std.testing.expectEqual(@as(u64, 42), try changed.get(.{ .segment = 0, .doc = 1 }, 0).?.row().number(0));
        }
    };
    try @import("../testing/allocations.zig").checkAllFailures(a, Case.run, .{ original, live, row });
    try std.testing.expect(original.get(.{ .segment = 0, .doc = 1 }, 0) == null);
    try std.testing.expect(!live.isDeleted(.{ .segment = 0, .doc = 1 }));
    try std.testing.expectEqual(@as(u64, 42), try row.row().number(0));
}
