//! Shared immutable schema/provider ownership for physical segment leases.
const snapshot_mod = @import("snapshot.zig");
const Schema = @import("../../model/schema.zig").Schema;
const std = @import("std");

pub const NativeSchema = opaque {
    pub fn ownerHeapBytes() usize {
        return @sizeOf(Data);
    }
    const Data = struct {
        references: std.atomic.Value(usize) = .init(1),
        schema: Schema,
        fingerprint: [32]u8,
    };

    fn data(self: *NativeSchema) *Data {
        return @ptrCast(@alignCast(self));
    }

    /// Consume only on success, using the schema's owning allocator.
    pub fn take(schema: *Schema) !*NativeSchema {
        const owned = try schema.gpa.create(Data);
        owned.* = .{ .schema = schema.*, .fingerprint = snapshot_mod.snapshot(schema, &.{}) };
        schema.* = Schema.init(owned.schema.gpa);
        return @ptrCast(owned);
    }

    pub fn copy(gpa: std.mem.Allocator, schema: *const Schema) !*NativeSchema {
        var cloned = try schema.clone(gpa);
        defer cloned.deinit();
        return take(&cloned);
    }

    pub fn fingerprint(self: *NativeSchema) [32]u8 {
        return self.data().fingerprint;
    }

    pub fn borrow(self: *NativeSchema) *const Schema {
        return &self.data().schema;
    }

    pub fn retain(self: *NativeSchema) error{TooManyReaders}!*NativeSchema {
        const owned = self.data();
        var previous = owned.references.load(.monotonic);
        while (true) {
            std.debug.assert(previous != 0);
            if (previous == std.math.maxInt(usize)) return error.TooManyReaders;
            if (owned.references.cmpxchgWeak(previous, previous + 1, .monotonic, .monotonic)) |observed| {
                previous = observed;
            } else return self;
        }
    }

    pub fn release(self: *NativeSchema) void {
        const owned = self.data();
        const previous = owned.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
        if (previous != 1) return;
        const gpa = owned.schema.gpa;
        owned.schema.deinit();
        gpa.destroy(owned);
    }
};
