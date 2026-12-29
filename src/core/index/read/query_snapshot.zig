//! Owns one immutable RAM query view, separately from the physical base owner.
const std = @import("std");
const Allocator = std.mem.Allocator;
const IndexReader = @import("reader.zig").IndexReader;
const native = @import("native_base.zig");
const NativeBase = native.NativeBase;
const SegmentReader = @import("segment_reader.zig").SegmentReader;
const image_mod = @import("../../values/image.zig");
/// Owns an immutable query view. Callers borrow reader() while retaining this
/// handle; they cannot refresh or deinitialize the borrowed reader.
pub const Snapshot = opaque {
    const Data = struct {
        references: std.atomic.Value(usize) = .init(1),
        allocator: Allocator,
        view: IndexReader,
    };
    fn data(self: *const Snapshot) *Data {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    /// Inputs remain caller-owned on success and failure. No file creation,
    /// writer access, parent reader retention or publication occurs here.
    pub fn derive(allocator: Allocator, base: *NativeBase, values: *const image_mod.ValueImage, live: *const image_mod.LiveImage) !*Snapshot {
        const physical_hash = base.fingerprint();
        if (!std.mem.eql(u8, &physical_hash, &values.baseFingerprint()) or
            !std.mem.eql(u8, &physical_hash, &live.baseFingerprint())) return error.BaseMismatch;
        var view = try base.reader();
        errdefer view.deinit();
        const segments = try allocator.alloc(SegmentReader, view.segments.len);
        var initialized: usize = 0;
        errdefer {
            for (segments[0..initialized]) |*segment| segment.deinit(allocator);
            allocator.free(segments);
        }
        for (view.segments, 0..) |*segment, ordinal| {
            segments[ordinal] = try segment.withImages(@intCast(ordinal), values, live);
            initialized += 1;
        }
        const owned = try allocator.create(Data);
        view.segments = segments;
        view.view_allocator = allocator;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("wimble-snapshot-v1");
        hash.update(&physical_hash);
        hash.update(&values.fingerprint());
        hash.update(&live.fingerprint());
        view.snapshot_hash = hash.finalResult();
        owned.* = .{ .allocator = allocator, .view = view };
        return @ptrCast(owned);
    }
    /// Compose disjoint immutable layouts and their effective RAM views.
    /// Inputs remain caller-owned. Each segment retains its original value/live
    /// binding; its image ordinal is independent of its new traversal position.
    /// No parent Snapshot, Writer or publication authority is retained.
    pub fn compose(allocator: Allocator, inputs: []const *const Snapshot) !*Snapshot {
        if (inputs.len == 0) return error.EmptyNativeBase;
        var count: usize = 0;
        for (inputs) |input| count = try std.math.add(usize, count, input.reader().segments.len);
        const parts = try allocator.alloc(native.BasePart, inputs.len);
        defer allocator.free(parts);
        const ids = try allocator.alloc(native.LayoutId, count);
        defer allocator.free(ids);
        var offset: usize = 0;
        for (inputs, parts) |input, *part| {
            const reader_view = input.reader();
            const layouts = reader_view.native_base.layouts();
            for (layouts, ids[offset..][0..layouts.len]) |layout, *id| id.* = layout.id;
            part.* = .{ .base = reader_view.native_base, .layouts = ids[offset..][0..layouts.len] };
            offset += layouts.len;
        }
        const base = try native.composeNative(allocator, parts);
        defer base.release();
        var view = try base.reader();
        errdefer view.deinit();
        const segments = try allocator.alloc(SegmentReader, count);
        var initialized: usize = 0;
        errdefer {
            for (segments[0..initialized]) |*segment| segment.deinit(allocator);
            allocator.free(segments);
        }
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("wimble-composed-snapshot-v1");
        hash.update(&base.fingerprint());
        for (inputs) |input| {
            hash.update(&input.reader().snapshot_hash);
            for (input.reader().segments) |*segment| {
                segments[initialized] = try segment.share();
                initialized += 1;
            }
        }
        const owned = try allocator.create(Data);
        view.segments = segments;
        view.view_allocator = allocator;
        view.snapshot_hash = hash.finalResult();
        owned.* = .{ .allocator = allocator, .view = view };
        return @ptrCast(owned);
    }
    pub fn reader(self: *const Snapshot) *const IndexReader {
        return &self.data().view;
    }
    pub fn retain(self: *const Snapshot) error{TooManyReaders}!*Snapshot {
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
    pub fn release(self: *Snapshot) void {
        const owned = self.data();
        const previous = owned.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
        if (previous != 1) return;
        const allocator = owned.allocator;
        owned.view.deinit();
        allocator.destroy(owned);
    }
};
