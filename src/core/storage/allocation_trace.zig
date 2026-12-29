//! Deterministic codec planning with allocator growth forced to allocate/copy.
//! Counts cumulative requests, not a sampled peak or allocator backing/RSS.
const std = @import("std");
pub const Trace = struct {
    backing: std.mem.Allocator,
    requested_bytes: usize = 0,
    allocation_calls: usize = 0,
    alignment_padding_bytes: usize = 0,
    overflowed: bool = false,
    pub fn allocator(self: *Trace) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *Trace = @ptrCast(@alignCast(ctx));
        const next = std.math.add(usize, self.requested_bytes, len) catch {
            self.overflowed = true;
            return null;
        };
        const calls = std.math.add(usize, self.allocation_calls, 1) catch {
            self.overflowed = true;
            return null;
        };
        const ptr = self.backing.rawAlloc(len, alignment, address) orelse return null;
        const padding = std.math.add(usize, self.alignment_padding_bytes, alignment.toByteUnits() - 1) catch {
            self.backing.rawFree(ptr[0..len], alignment, address);
            self.overflowed = true;
            return null;
        };
        self.requested_bytes = next;
        self.allocation_calls = calls;
        self.alignment_padding_bytes = padding;
        return ptr;
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self: *Trace = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(bytes, alignment, address);
    }
    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
};
