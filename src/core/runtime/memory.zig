//! Conservative requested-byte limit over a caller-owned query arena.
//! Includes iterator buffers, runtime nodes, result growth and retained old buffers.
const std = @import("std");
/// Request-wide reservation ledger owned by a single request thread.
/// Multiple Budget adapters (e.g. retained output arena + refundable scratch)
/// share one combined byte cap through this ledger.
pub const Ledger = struct {
    max_bytes: usize,
    used: usize = 0,
    limited: bool = false,

    /// Create one allocator adapter. The ledger remains the sole owner of
    /// the combined limit/usage state and must outlive every adapter.
    pub fn budget(self: *Ledger, backing: std.mem.Allocator, refund: bool) Budget {
        return .{ .backing = backing, .max_bytes = self.max_bytes, .refund = refund, .ledger = self };
    }

    pub fn hitLimit(self: *const Ledger) bool {
        return self.limited;
    }

    pub inline fn mapOom(self: *const Ledger, err: anytype) @TypeOf(err) {
        return if (err == error.OutOfMemory and self.limited) error.QueryTooComplex else err;
    }

    pub fn reserve(self: *Ledger, bytes: usize) bool {
        if (bytes > self.max_bytes -| self.used) {
            self.limited = true;
            return false;
        }
        self.used += bytes;
        return true;
    }

    pub fn release(self: *Ledger, bytes: usize) void {
        std.debug.assert(self.used >= bytes);
        self.used -= bytes;
    }
};

pub const Budget = struct {
    backing: std.mem.Allocator,
    max_bytes: usize,
    requested: usize = 0,
    limited: bool = false,
    /// Maximum combined requested/external bytes observed after successful allocation.
    peak_bytes: usize = 0,
    /// Only for a backing allocator that actually releases individual blocks.
    refund: bool = false,
    external: ?*const usize = null,
    ledger: ?*Ledger = null,
    pub fn allocator(self: *Budget) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub inline fn mapOom(self: *const Budget, err: anytype) @TypeOf(err) {
        return if (err == error.OutOfMemory and self.limited) error.QueryTooComplex else err;
    }
    fn allow(self: *Budget, bytes: usize) bool {
        if (self.ledger) |ledger| {
            if (!ledger.reserve(bytes)) {
                self.limited = true;
                return false;
            }
            return true;
        }
        const occupied = self.requested +| (if (self.external) |other| other.* else 0);
        if (bytes > self.max_bytes - @min(occupied, self.max_bytes)) {
            self.limited = true;
            return false;
        }
        return true;
    }
    fn release(self: *Budget, bytes: usize) void {
        if (self.ledger) |ledger| ledger.release(bytes);
    }
    fn peak(self: *Budget) void {
        self.peak_bytes = @max(self.peak_bytes, self.requested +| (if (self.external) |other| other.* else 0));
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (!self.allow(len)) return null;
        const result = self.backing.rawAlloc(len, alignment, ret_addr) orelse {
            self.release(len);
            return null;
        };
        self.requested += len;
        self.peak();
        return result;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        const growth = new_len -| memory.len;
        if (!self.allow(growth)) return false;
        if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) {
            self.release(growth);
            return false;
        }
        self.requested += growth;
        if (self.refund) {
            const released = memory.len -| new_len;
            self.requested -= released;
            self.release(released);
        }
        self.peak();
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        const growth = new_len -| memory.len;
        if (!self.allow(growth)) return null;
        const result = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse {
            self.release(growth);
            return null;
        };
        self.requested += growth;
        if (self.refund) {
            const released = memory.len -| new_len;
            self.requested -= released;
            self.release(released);
        }
        self.peak();
        return result;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
        if (self.refund) {
            self.requested -= memory.len;
            self.release(memory.len);
        }
    }
    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
};

test "query memory ledger refunds failed backing allocations and released blocks" {
    const a = std.testing.allocator;
    var ledger = Ledger{ .max_bytes = 100 };
    var left = ledger.budget(a, true);
    var right = ledger.budget(a, true);
    const one = try left.allocator().alloc(u8, 60);
    const two = try right.allocator().alloc(u8, 40);
    try std.testing.expectError(error.OutOfMemory, right.allocator().alloc(u8, 1));
    try std.testing.expectEqual(@as(usize, 100), ledger.used);
    left.allocator().free(one);
    const three = try right.allocator().alloc(u8, 60);
    right.allocator().free(three);
    right.allocator().free(two);
    try std.testing.expectEqual(@as(usize, 0), ledger.used);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var failed = ledger.budget(failing.allocator(), true);
    try std.testing.expectError(error.OutOfMemory, failed.allocator().alloc(u8, 30));
    try std.testing.expectEqual(@as(usize, 0), ledger.used);
}

test "ledger owns combined retained and refundable adapter state" {
    const a = std.testing.allocator;
    var retained_storage = std.heap.ArenaAllocator.init(a);
    defer retained_storage.deinit();
    var ledger = Ledger{ .max_bytes = 100 };
    var retained = ledger.budget(retained_storage.allocator(), false);
    var transient = ledger.budget(a, true);
    _ = try retained.allocator().alloc(u8, 40);
    const scratch = try transient.allocator().alloc(u8, 50);
    try std.testing.expectEqual(@as(usize, 90), ledger.used);
    transient.allocator().free(scratch);
    try std.testing.expectEqual(@as(usize, 40), ledger.used);
    try std.testing.expectError(error.OutOfMemory, transient.allocator().alloc(u8, 61));
    try std.testing.expect(ledger.hitLimit());
    try std.testing.expect(transient.limited);
}
