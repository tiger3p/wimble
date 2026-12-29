//! Make allocation-failure sweeps independent of the backing allocator's
//! ability to grow the most recent allocation in place. Normal tests still
//! use std.testing.allocator, including its resize/remap and safety checks.
const std = @import("std");

pub fn checkAllFailures(backing: std.mem.Allocator, comptime test_fn: anytype, extra_args: anytype) !void {
    var fixed = std.testing.FailingAllocator.init(backing, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(fixed.allocator(), test_fn, extra_args);
}
