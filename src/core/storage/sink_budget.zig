//! Counting sink sharing sequential/patch semantics with native codecs.
const std = @import("std");
const io = @import("io.zig");

pub const Usage = struct { extent: u64 = 0, patch_bytes: u64 = 0, patch_calls: usize = 0 };
pub const Counting = struct {
    usage: Usage = .{},
    pub fn sink(self: *Counting) io.Sink {
        return .{ .ctx = self, .writeFn = write, .patchFn = patch, .pos = self.usage.extent };
    }
    fn write(ctx: *anyopaque, bytes: []const u8) !void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.usage.extent = try std.math.add(u64, self.usage.extent, bytes.len);
    }
    fn patch(ctx: *anyopaque, offset: u64, bytes: []const u8) !void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (offset > self.usage.extent or bytes.len > self.usage.extent - offset) return error.InvalidPatch;
        const total = try std.math.add(u64, self.usage.patch_bytes, bytes.len);
        const calls = try std.math.add(usize, self.usage.patch_calls, 1);
        self.usage.patch_bytes = total;
        self.usage.patch_calls = calls;
    }
};

test "counting sink tracks extent and patch bounds" {
    var counter: Counting = .{};
    var sink = counter.sink();
    try sink.bytes("abcd");
    try sink.patch(1, "xy");
    try std.testing.expectEqual(@as(u64, 4), counter.usage.extent);
    try std.testing.expectEqual(@as(u64, 2), counter.usage.patch_bytes);
    try std.testing.expectEqual(@as(usize, 1), counter.usage.patch_calls);
    try std.testing.expectError(error.WriteFailed, sink.patch(4, "z"));
    try std.testing.expectEqual(@as(u64, 2), counter.usage.patch_bytes);
}
