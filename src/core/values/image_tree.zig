//! Narrow persistent row/word map for immutable column and liveness images.
//! Published roots are immutable. A fork edits only uniquely owned nodes.
const PreparedRow = @import("prepared_row.zig").PreparedRow;
const execution = @import("../runtime/execution.zig");
const std = @import("std");
const A = std.mem.Allocator;
pub const Key = u128;
const leaf_capacity = 16;
const branch_capacity = leaf_capacity + 1;
const Error = A.Error || error{TooManyReaders} || execution.Error;

pub const Value = union(enum) {
    row: *PreparedRow,
    word: u64,
    fn retain(self: Value) Error!Value {
        return switch (self) {
            .row => |r| .{ .row = try r.retain() },
            .word => self,
        };
    }
    fn release(self: Value) void {
        if (self == .row) self.row.release();
    }
    fn equal(l: Value, r: Value) bool {
        if (std.meta.activeTag(l) != std.meta.activeTag(r)) return false;
        return switch (l) {
            .word => |w| w == r.word,
            .row => |v| std.mem.eql(u8, &v.fingerprint(), &r.row.fingerprint()),
        };
    }
};
pub const Entry = struct { key: Key, value: Value };
const Node = struct {
    references: std.atomic.Value(usize) = .init(1),
    allocator: A,
    len: u8 = 0,
    items: union(enum) { leaf: [leaf_capacity]Entry, branch: [branch_capacity]*Node },
    digest: [32]u8 = @splat(0),
    upper: Key = 0,
    entries: u64 = 0,

    fn create(a: A, branch: bool) A.Error!*Node {
        const n = try a.create(Node);
        n.* = .{ .allocator = a, .items = if (branch) .{ .branch = undefined } else .{ .leaf = undefined } };
        return n;
    }
    fn retain(n: *Node) Error!*Node {
        try @import("../runtime/reference.zig").retain(&n.references);
        return n;
    }
    fn release(n: *Node) void {
        const before = n.references.fetchSub(1, .acq_rel);
        std.debug.assert(before != 0);
        if (before != 1) return;
        switch (n.items) {
            .leaf => |entries| for (entries[0..n.len]) |e| e.value.release(),
            .branch => |children| for (children[0..n.len]) |child| child.release(),
        }
        n.allocator.destroy(n);
    }
    fn high(n: *const Node) Key {
        std.debug.assert(n.len != 0);
        return n.upper;
    }
    fn childIndex(n: *const Node, key: Key) usize {
        var low: usize = 0;
        var end: usize = n.len;
        while (low < end) {
            const mid = low + (end - low) / 2;
            if (n.items.branch[mid].high() < key) low = mid + 1 else end = mid;
        }
        return @min(low, n.len - 1);
    }
    fn leafIndex(n: *const Node, key: Key) usize {
        var low: usize = 0;
        var end: usize = n.len;
        while (low < end) {
            const mid = low + (end - low) / 2;
            if (n.items.leaf[mid].key < key) low = mid + 1 else end = mid;
        }
        return low;
    }
    fn hash(n: *Node) void {
        n.upper = switch (n.items) {
            .leaf => |v| v[n.len - 1].key,
            .branch => |v| v[n.len - 1].upper,
        };
        n.entries = switch (n.items) {
            .leaf => n.len,
            .branch => |children| sum: {
                var total: u64 = 0;
                for (children[0..n.len]) |child| total += child.entries;
                break :sum total;
            },
        };
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update(if (n.items == .leaf) "leaf" else "branch");
        h.update(&.{n.len});
        switch (n.items) {
            .leaf => |entries| for (entries[0..n.len]) |e| {
                var key: [16]u8 = undefined;
                std.mem.writeInt(Key, &key, e.key, .big);
                h.update(&key);
                switch (e.value) {
                    .row => |row| {
                        h.update("row");
                        h.update(&row.fingerprint());
                    },
                    .word => |word| {
                        var b: [8]u8 = undefined;
                        std.mem.writeInt(u64, &b, word, .little);
                        h.update("word");
                        h.update(&b);
                    },
                }
            },
            .branch => |children| for (children[0..n.len]) |child| h.update(&child.digest),
        }
        n.digest = h.finalResult();
    }
    fn editable(slot: **Node, a: A) Error!*Node {
        const previous = slot.*;
        if (previous.references.load(.acquire) == 1) return previous;
        const copy = try create(a, previous.items == .branch);
        errdefer copy.release();
        switch (previous.items) {
            .leaf => |entries| for (entries[0..previous.len]) |e| {
                copy.items.leaf[copy.len] = .{ .key = e.key, .value = try e.value.retain() };
                copy.len += 1;
            },
            .branch => |children| for (children[0..previous.len]) |child| {
                copy.items.branch[copy.len] = try child.retain();
                copy.len += 1;
            },
        }
        copy.digest = previous.digest;
        copy.upper = previous.upper;
        copy.entries = previous.entries;
        slot.* = copy;
        previous.release();
        return copy;
    }
    fn insertLeaf(n: *Node, at: usize, entry: Entry) void {
        std.debug.assert(n.len < leaf_capacity);
        std.mem.copyBackwards(Entry, n.items.leaf[at + 1 .. n.len + 1], n.items.leaf[at..n.len]);
        n.items.leaf[at] = entry;
        n.len += 1;
    }
    fn insertChild(n: *Node, at: usize, child: *Node) void {
        std.debug.assert(n.len < branch_capacity);
        std.mem.copyBackwards(*Node, n.items.branch[at + 1 .. n.len + 1], n.items.branch[at..n.len]);
        n.items.branch[at] = child;
        n.len += 1;
    }
    /// May change this unpublished builder on failure; the builder must abort.
    fn put(slot: **Node, a: A, key: Key, value: Value) Error!?*Node {
        try execution.charge(1);
        const n = try editable(slot, a);
        if (n.items == .leaf) {
            const at = n.leafIndex(key);
            const held = try value.retain();
            errdefer held.release();
            if (at < n.len and n.items.leaf[at].key == key) {
                n.items.leaf[at].value.release();
                n.items.leaf[at].value = held;
            } else if (n.len < leaf_capacity) {
                n.insertLeaf(at, .{ .key = key, .value = held });
            } else {
                const right = try create(a, false);
                const split = leaf_capacity / 2;
                @memcpy(right.items.leaf[0 .. leaf_capacity - split], n.items.leaf[split..leaf_capacity]);
                n.len = split;
                right.len = leaf_capacity - split;
                if (at <= split) n.insertLeaf(at, .{ .key = key, .value = held }) else right.insertLeaf(at - split, .{ .key = key, .value = held });
                n.hash();
                right.hash();
                return right;
            }
            n.hash();
            return null;
        }
        const at = n.childIndex(key);
        if (try put(&n.items.branch[at], a, key, value)) |right| {
            errdefer right.release();
            if (n.len < branch_capacity) {
                n.insertChild(at + 1, right);
            } else {
                const sibling = try create(a, true);
                const split = branch_capacity / 2;
                @memcpy(sibling.items.branch[0 .. branch_capacity - split], n.items.branch[split..branch_capacity]);
                n.len = split;
                sibling.len = branch_capacity - split;
                if (at + 1 <= split) n.insertChild(at + 1, right) else sibling.insertChild(at + 1 - split, right);
                n.hash();
                sibling.hash();
                return sibling;
            }
        }
        n.hash();
        return null;
    }
};

pub const Tree = struct {
    root: ?*Node = null,
    pub fn fork(self: Tree) Error!Tree {
        return .{ .root = if (self.root) |r| try r.retain() else null };
    }
    pub fn deinit(self: *Tree) void {
        if (self.root) |r| r.release();
        self.* = .{};
    }
    pub fn get(self: Tree, key: Key) ?Value {
        var n: *const Node = self.root orelse return null;
        while (n.items == .branch) n = n.items.branch[n.childIndex(key)];
        const at = n.leafIndex(key);
        return if (at < n.len and n.items.leaf[at].key == key) n.items.leaf[at].value else null;
    }
    pub fn lowerBound(self: Tree, key: Key) ?Entry {
        var n: *const Node = self.root orelse return null;
        if (n.high() < key) return null;
        while (n.items == .branch) n = n.items.branch[n.childIndex(key)];
        const at = n.leafIndex(key);
        return if (at < n.len) n.items.leaf[at] else null;
    }
    pub fn rank(self: Tree, key: Key) u64 {
        var n: *const Node = self.root orelse return 0;
        if (key > n.upper) return n.entries;
        var total: u64 = 0;
        while (n.items == .branch) {
            const index = n.childIndex(key);
            for (n.items.branch[0..index]) |child| total += child.entries;
            n = n.items.branch[index];
        }
        return total + n.leafIndex(key);
    }
    /// Use only an unpublished fork. On error deinit it; never resume its edits.
    pub fn put(self: *Tree, a: A, key: Key, value: Value) Error!void {
        if (self.get(key)) |old| if (Value.equal(old, value)) return;
        if (self.root == null) self.root = try Node.create(a, false);
        if (try Node.put(&self.root.?, a, key, value)) |right| {
            errdefer right.release();
            const root = try Node.create(a, true);
            root.items.branch[0] = self.root.?;
            root.items.branch[1] = right;
            root.len = 2;
            root.hash();
            self.root = root;
        }
    }
    pub fn fingerprint(self: Tree) [32]u8 {
        return if (self.root) |r| r.digest else @splat(0);
    }
    pub const Iterator = struct {
        const Frame = struct { node: *const Node, index: usize };
        stack: [@bitSizeOf(Key)]Frame = undefined,
        depth: usize = 0,
        leaf: ?*const Node = null,
        index: usize = 0,
        fn descend(self: *Iterator, start: *const Node, key: ?Key) void {
            var n = start;
            while (n.items == .branch) {
                const index = if (key) |k| n.childIndex(k) else 0;
                std.debug.assert(self.depth < self.stack.len);
                self.stack[self.depth] = .{ .node = n, .index = index };
                self.depth += 1;
                n = n.items.branch[index];
            }
            self.leaf = n;
            self.index = if (key) |k| n.leafIndex(k) else 0;
        }
        pub fn next(self: *Iterator) ?Entry {
            while (self.leaf) |leaf| {
                if (self.index < leaf.len) {
                    const entry = leaf.items.leaf[self.index];
                    self.index += 1;
                    return entry;
                }
                self.leaf = null;
                while (self.depth != 0) {
                    const frame = &self.stack[self.depth - 1];
                    frame.index += 1;
                    if (frame.index < frame.node.len) {
                        self.descend(frame.node.items.branch[frame.index], null);
                        break;
                    }
                    self.depth -= 1;
                }
            }
            return null;
        }
    };
    pub fn iterator(self: Tree, from: Key) Iterator {
        var it: Iterator = .{};
        if (self.root) |r| it.descend(r, from);
        return it;
    }
};

test "immutable image tree preserves forks splits ordering and replacement" {
    const a = std.testing.allocator;
    var base: Tree = .{};
    defer base.deinit();
    for (0..512) |i| {
        const key = (i * 29) % 512;
        try base.put(a, key, .{ .word = @intCast(key + 10) });
    }
    const before = base.fingerprint();
    var changed = try base.fork();
    defer changed.deinit();
    for (0..64) |key| try changed.put(a, key, .{ .word = @intCast(key + 1000) });
    for (512..640) |key| try changed.put(a, key, .{ .word = @intCast(key + 1000) });
    try std.testing.expectEqualSlices(u8, &before, &base.fingerprint());
    for (0..512) |key| try std.testing.expectEqual(@as(u64, @intCast(key + 10)), base.get(key).?.word);
    var it = changed.iterator(20);
    var expected: usize = 20;
    while (it.next()) |entry| : (expected += 1) {
        try std.testing.expectEqual(@as(Key, expected), entry.key);
        try std.testing.expectEqual(@as(u64, @intCast(expected + (if (expected < 64 or expected >= 512) @as(usize, 1000) else 10))), entry.value.word);
    }
    try std.testing.expectEqual(@as(usize, 640), expected);
    try std.testing.expectEqual(@as(u64, 0), changed.rank(0));
    try std.testing.expectEqual(@as(u64, 64), changed.rank(64));
    try std.testing.expectEqual(@as(u64, 639), changed.rank(639));
    try std.testing.expectEqual(@as(u64, 640), changed.rank(900));
    base.deinit();
    try std.testing.expectEqual(@as(u64, 1639), changed.get(639).?.word);
}

test "immutable image tree failed path copies retain original rows" {
    const a = std.testing.allocator;
    const Schema = @import("../model/schema.zig").Schema;
    const NativeSchema = @import("../index/catalog/native_schema.zig").NativeSchema;
    var schema = Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "n", .type = .u64 });
    const binding = try NativeSchema.copy(a, &schema);
    defer binding.release();
    const row = try PreparedRow.prepare(a, binding, 0, &.{.{ .field = 0, .value = .{ .u64 = 42 } }});
    var base: Tree = .{};
    defer base.deinit();
    {
        defer row.release();
        for (0..512) |key| try base.put(a, key, .{ .row = row });
    }
    const Case = struct {
        fn run(gpa: A, original: *const Tree) !void {
            var changed = try original.fork();
            defer changed.deinit();
            for (496..560) |key| try changed.put(gpa, key, .{ .word = @intCast(key) });
            try std.testing.expectEqual(@as(u64, 42), try original.get(500).?.row.row().number(0));
            try std.testing.expectEqual(@as(u64, 500), changed.get(500).?.word);
        }
    };
    try @import("../testing/allocations.zig").checkAllFailures(a, Case.run, .{&base});
    try std.testing.expectEqual(@as(u64, 42), try base.get(511).?.row.row().number(0));
}
