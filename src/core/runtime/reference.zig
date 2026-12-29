//! Checked acquisition of a live immutable owner reference. Final release belongs to the owner.
const std = @import("std");
pub fn retain(count: *std.atomic.Value(usize)) error{TooManyReaders}!void {
    var old = count.load(.monotonic);
    while (true) {
        std.debug.assert(old != 0);
        if (old == std.math.maxInt(usize)) return error.TooManyReaders;
        if (count.cmpxchgWeak(old, old + 1, .monotonic, .monotonic)) |actual| old = actual else return;
    }
}
