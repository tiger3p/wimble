//! Value selection and fallible sorting, independent of projection and reader state.
const std = @import("std");
/// Position policy shared by sorted numeric multisets and byte rows.
/// Sorting/deduplication and byte ownership remain the caller's responsibility.
pub const Selector = enum {
    min,
    max,
    middle_min,
    middle_max,
    pub fn index(self: Selector, count: usize) ?usize {
        if (count == 0) return null;
        return switch (self) {
            .min => 0,
            .max => count - 1,
            .middle_min => (count - 1) / 2,
            .middle_max => count / 2,
        };
    }
};

/// One selector state for numeric multisets and borrowed string sets.
/// Callers own value conversion and its work charges; `finish` charges deduplication.
/// Use one selector mode for all add/finish calls. String results borrow the
/// input bytes, not the temporary slice list, and outlive deinit only while those
/// input bytes remain valid. Numeric results are copied values.
pub fn ValueSelector(comptime T: type) type {
    if (T != u64 and T != []const u8) @compileError("ValueSelector supports encoded u64 values or borrowed byte strings");
    return struct {
        const Self = @This();
        const Kind = Selector;
        selected: ?T = null,
        values: std.ArrayList(T) = .empty,
        pub fn deinit(self: *Self, a: std.mem.Allocator) void {
            self.values.deinit(a);
        }
        pub fn add(self: *Self, a: std.mem.Allocator, kind: Kind, value: T) !void {
            switch (kind) {
                .min, .max => {
                    if (T == u64) {
                        self.selected = if (kind == .min) @min(self.selected orelse value, value) else @max(self.selected orelse value, value);
                    } else if (self.selected == null or std.mem.order(u8, value, self.selected.?) == (if (kind == .min) std.math.Order.lt else .gt)) {
                        self.selected = value;
                    }
                },
                .middle_min, .middle_max => try self.values.append(a, value),
            }
        }
        pub fn finish(self: *Self, kind: Kind, budget: anytype) !?T {
            if (kind == .min or kind == .max) return self.selected;
            if (self.values.items.len == 0) return null;
            try sort(T, self.values.items, budget);
            var count = self.values.items.len;
            if (T != u64) {
                count = 0;
                for (self.values.items) |value| {
                    try budget.charge(1 + value.len);
                    if (count != 0 and std.mem.eql(u8, self.values.items[count - 1], value)) continue;
                    self.values.items[count] = value;
                    count += 1;
                }
            }
            return self.values.items[kind.index(count).?];
        }
    };
}

/// Fallible heap sort: cancellation/work checks occur inside comparisons.
pub fn sort(comptime T: type, values: []T, budget: anytype) !void {
    return sortBy(T, values, budget, struct {
        fn compare(context: @TypeOf(budget), x: T, y: T) !bool {
            if (T == u64) {
                try context.charge(1);
                return x < y;
            }
            try context.charge(1 + @min(x.len, y.len));
            return std.mem.lessThan(u8, x, y);
        }
    }.compare);
}

/// Comparators charge their owning budget and may fail between any two comparisons.
/// On failure values remain a permutation, but their ordering is unspecified.
pub fn sortBy(comptime T: type, values: []T, context: anytype, comptime less: anytype) !void {
    if (values.len < 2) return;
    var at = values.len / 2;
    while (at > 0) {
        at -= 1;
        try sift(T, values, at, values.len, context, less);
    }
    var end = values.len;
    while (end > 1) {
        end -= 1;
        std.mem.swap(T, &values[0], &values[end]);
        try sift(T, values, 0, end, context, less);
    }
}
fn sift(comptime T: type, values: []T, start: usize, end: usize, context: anytype, comptime less: anytype) !void {
    var root = start;
    while (root < end / 2) {
        var child = root * 2 + 1;
        if (child + 1 < end and try less(context, values[child], values[child + 1])) child += 1;
        if (!try less(context, values[root], values[child])) return;
        std.mem.swap(T, &values[root], &values[child]);
        root = child;
    }
}
