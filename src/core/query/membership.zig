//! Snapshot-bound immutable document membership. No relation graph or routing.
const std = @import("std");
const execution = @import("../runtime/execution.zig");
const presence = @import("../values/presence.zig");
const A = std.mem.Allocator;
const Error = A.Error || execution.Error || error{ InvalidMembership, TooManyReaders };
const Segment = struct { docs: u32, selected: u32, offset: usize, length: usize, kind: u8 };
pub const Input = struct {
    docs: u32,
    values: union(enum) { dense: []const u8, ids: []const u32 },
};

/// One allocation owns both descriptors and bytes. Mutable until adoption.
/// create copies borrowed inputs; adopt consumes this owner only on success.
pub const OwnedDomain = struct {
    allocator: A,
    backing: []align(@alignOf(Segment)) u8,
    segment_count: usize,

    pub fn create(a: A, inputs: []const Input) !OwnedDomain {
        var size = std.math.mul(usize, inputs.len, @sizeOf(Segment)) catch return error.InvalidMembership;
        for (inputs) |input| size = std.math.add(usize, size, switch (input.values) {
            .dense => |bytes| bytes.len,
            .ids => |ids| std.math.mul(usize, ids.len, 4) catch return error.InvalidMembership,
        }) catch return error.InvalidMembership;
        const backing = try a.alignedAlloc(u8, .of(Segment), size);
        errdefer a.free(backing);
        var result = OwnedDomain{ .allocator = a, .backing = backing, .segment_count = inputs.len };
        var at = inputs.len * @sizeOf(Segment);
        for (inputs, result.segments()) |input, *segment| {
            try execution.charge(1);
            const length = switch (input.values) {
                .dense => |bytes| bytes.len,
                .ids => |ids| ids.len * 4,
            };
            var count: usize = 0;
            switch (input.values) {
                .dense => |bytes| {
                    try execution.charge(bytes.len);
                    @memcpy(backing[at..][0..length], bytes);
                    for (bytes) |byte| count += @popCount(byte);
                },
                .ids => |ids| {
                    for (ids, 0..) |doc, i| {
                        try execution.charge(1);
                        std.mem.writeInt(u32, backing[at + i * 4 ..][0..4], doc, .little);
                    }
                    count = ids.len;
                },
            }
            if (count > std.math.maxInt(u32)) return error.InvalidMembership;
            segment.* = .{ .docs = input.docs, .selected = @intCast(count), .offset = at, .length = length, .kind = if (input.values == .dense) 0 else 1 };
            at += length;
        }
        return result;
    }
    fn segments(self: *const OwnedDomain) []Segment {
        return @as([*]Segment, @ptrCast(self.backing.ptr))[0..self.segment_count];
    }
    pub fn deinit(self: *OwnedDomain) void {
        self.allocator.free(self.backing);
        self.* = undefined;
    }
};

pub const SegmentView = struct {
    docs: u32,
    selected: u32,
    bytes: []const u8,
    dense: bool,
    pub fn contains(self: SegmentView, doc: u32) bool {
        if (doc >= self.docs) return false;
        if (self.dense) return self.bytes[doc / 8] & (@as(u8, 1) << @as(u3, @truncate(doc))) != 0;
        var low: usize = 0;
        var high = self.bytes.len / 4;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (std.mem.readInt(u32, self.bytes[mid * 4 ..][0..4], .little) < doc) low = mid + 1 else high = mid;
        }
        return low < self.bytes.len / 4 and std.mem.readInt(u32, self.bytes[low * 4 ..][0..4], .little) == doc;
    }
    pub fn nextDense(self: SegmentView, target: u32) execution.Error!?u32 {
        std.debug.assert(self.dense);
        if (target >= self.docs) return null;
        var first = target - target % 64;
        var bits = presence.word(u64, self.bytes, first) & (@as(u64, std.math.maxInt(u64)) << @as(u6, @truncate(target)));
        while (true) {
            try execution.charge(1);
            if (bits != 0) return first + @as(u32, @intCast(@ctz(bits)));
            if (self.docs - first <= 64) return null;
            first += 64;
            bits = presence.word(u64, self.bytes, first);
        }
    }
};

pub const PreparedMembership = opaque {
    const Data = struct {
        references: std.atomic.Value(usize) = .init(1),
        allocator: A,
        domain: OwnedDomain,
        snapshot: [32]u8,
        fingerprint: [32]u8,
    };
    fn data(self: *const PreparedMembership) *Data {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    /// Validate once against the live reader. Failure leaves input untouched.
    pub fn adopt(a: A, reader: anytype, input: *?OwnedDomain) Error!*PreparedMembership {
        const domain = if (input.*) |*value| value else return error.InvalidMembership;
        const header = std.math.mul(usize, domain.segment_count, @sizeOf(Segment)) catch return error.InvalidMembership;
        if (domain.segment_count != reader.segments.len or header > domain.backing.len) return error.InvalidMembership;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("wimble-membership-v1");
        hash.update(&reader.snapshot_hash);
        for (domain.segments(), reader.segments) |entry, physical| {
            try execution.charge(1);
            if (entry.docs != physical.meta.num_docs or entry.offset < header or entry.offset > domain.backing.len or entry.length > domain.backing.len - entry.offset or entry.kind > 1) return error.InvalidMembership;
            const bytes = domain.backing[entry.offset..][0..entry.length];
            var number: [4]u8 = undefined;
            std.mem.writeInt(u32, &number, entry.docs, .little);
            hash.update(&number);
            std.mem.writeInt(u32, &number, entry.selected, .little);
            hash.update(&number);
            // Validate and hash once; representation does not affect identity.
            if (entry.kind == 0) {
                if (bytes.len != presence.maskBytes(entry.docs)) return error.InvalidMembership;
                if (entry.docs % 8 != 0 and bytes.len != 0 and bytes[bytes.len - 1] >> @as(u3, @truncate(entry.docs)) != 0) return error.InvalidMembership;
                var count: u64 = 0;
                var batch_bytes: [64 * 4]u8 = undefined;
                var batch_len: usize = 0;
                var byte_off: usize = 0;
                while (byte_off + 8 <= bytes.len) : (byte_off += 8) {
                    try execution.charge(1);
                    var word = std.mem.readInt(u64, bytes[byte_off..][0..8], .little);
                    if (word == 0) continue;
                    const base_doc: u32 = @intCast(byte_off * 8);
                    while (word != 0) {
                        const bit: u32 = @ctz(word);
                        word &= word - 1;
                        std.mem.writeInt(u32, batch_bytes[batch_len * 4 ..][0..4], base_doc + bit, .little);
                        batch_len += 1;
                        count += 1;
                        if (batch_len == 64) {
                            hash.update(&batch_bytes);
                            batch_len = 0;
                        }
                    }
                }
                while (byte_off < bytes.len) : (byte_off += 1) {
                    try execution.charge(1);
                    var remaining = bytes[byte_off];
                    const base_doc: u32 = @intCast(byte_off * 8);
                    while (remaining != 0) {
                        const bit: u32 = @ctz(remaining);
                        remaining &= remaining - 1;
                        std.mem.writeInt(u32, batch_bytes[batch_len * 4 ..][0..4], base_doc + bit, .little);
                        batch_len += 1;
                        count += 1;
                        if (batch_len == 64) {
                            hash.update(&batch_bytes);
                            batch_len = 0;
                        }
                    }
                }
                if (batch_len != 0) hash.update(batch_bytes[0 .. batch_len * 4]);
                if (count != entry.selected) return error.InvalidMembership;
            } else {
                if (bytes.len % 4 != 0 or bytes.len / 4 != entry.selected) return error.InvalidMembership;
                var previous: ?u32 = null;
                for (0..bytes.len / 4) |i| {
                    try execution.charge(1);
                    const doc = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
                    if (doc >= entry.docs or (previous != null and doc <= previous.?)) return error.InvalidMembership;
                    previous = doc;
                }
                hash.update(bytes);
            }
        }
        const owned = try a.create(Data);
        owned.* = .{ .allocator = a, .domain = domain.*, .snapshot = reader.snapshot_hash, .fingerprint = hash.finalResult() };
        input.* = null;
        return @ptrCast(owned);
    }
    pub fn snapshot(self: *const PreparedMembership) [32]u8 {
        return self.data().snapshot;
    }
    pub fn fingerprint(self: *const PreparedMembership) [32]u8 {
        return self.data().fingerprint;
    }
    pub fn segment(self: *const PreparedMembership, ordinal: usize) SegmentView {
        const domain = &self.data().domain;
        const entry = domain.segments()[ordinal];
        return .{ .docs = entry.docs, .selected = entry.selected, .bytes = domain.backing[entry.offset..][0..entry.length], .dense = entry.kind == 0 };
    }
    pub fn retain(self: *const PreparedMembership) error{TooManyReaders}!*PreparedMembership {
        const owned = self.data();
        var before = owned.references.load(.monotonic);
        while (true) {
            std.debug.assert(before != 0);
            if (before == std.math.maxInt(usize)) return error.TooManyReaders;
            if (owned.references.cmpxchgWeak(before, before + 1, .monotonic, .monotonic)) |actual| before = actual else return @ptrCast(owned);
        }
    }
    pub fn release(self: *PreparedMembership) void {
        const owned = self.data();
        const before = owned.references.fetchSub(1, .acq_rel);
        std.debug.assert(before != 0);
        if (before != 1) return;
        const a = owned.allocator;
        owned.domain.deinit();
        a.destroy(owned);
    }
};

const TestReader = struct {
    const TestSegment = struct { meta: struct { num_docs: u32 } };
    snapshot_hash: [32]u8 = @splat(17),
    segments: []const TestSegment,
};

test "membership adoption rejects invalid raw domains without taking ownership" {
    const a = std.testing.allocator;
    const reader = TestReader{ .segments = &.{.{ .meta = .{ .num_docs = 65 } }} };
    var tail: [9]u8 = @splat(0);
    tail[8] = 2;
    const cases = [_]Input{
        .{ .docs = 65, .values = .{ .ids = &.{ 1, 1 } } },
        .{ .docs = 65, .values = .{ .ids = &.{65} } },
        .{ .docs = 64, .values = .{ .ids = &.{1} } },
        .{ .docs = 65, .values = .{ .dense = &tail } },
    };
    for (cases) |input| {
        var domain: ?OwnedDomain = try OwnedDomain.create(a, &.{input});
        defer if (domain) |*owned| owned.deinit();
        const bytes = try a.dupe(u8, domain.?.backing);
        defer a.free(bytes);
        try std.testing.expectError(error.InvalidMembership, PreparedMembership.adopt(a, &reader, &domain));
        try std.testing.expect(domain != null);
        try std.testing.expectEqualSlices(u8, bytes, domain.?.backing);
    }
    var valid: ?OwnedDomain = try OwnedDomain.create(a, &.{.{ .docs = 65, .values = .{ .ids = &.{ 1, 64 } } }});
    defer if (valid) |*owned| owned.deinit();
    var cancelled = std.atomic.Value(bool).init(true);
    var scope = execution.Scope{ .cancelled = &cancelled, .max_work = 100 };
    scope.enter();
    defer scope.leave();
    try std.testing.expectError(error.SearchCancelled, PreparedMembership.adopt(a, &reader, &valid));
    try std.testing.expect(valid != null);
}

test "membership adoption allocation failure preserves input and representation independent identity" {
    const a = std.testing.allocator;
    const reader = TestReader{ .segments = &.{.{ .meta = .{ .num_docs = 9 } }} };
    var sparse: ?OwnedDomain = try OwnedDomain.create(a, &.{.{ .docs = 9, .values = .{ .ids = &.{ 0, 8 } } }});
    defer if (sparse) |*owned| owned.deinit();
    var dense: ?OwnedDomain = try OwnedDomain.create(a, &.{.{ .docs = 9, .values = .{ .dense = &.{ 1, 1 } } }});
    defer if (dense) |*owned| owned.deinit();
    const first = try PreparedMembership.adopt(a, &reader, &sparse);
    defer first.release();
    const second = try PreparedMembership.adopt(a, &reader, &dense);
    defer second.release();
    try std.testing.expectEqualSlices(u8, &first.fingerprint(), &second.fingerprint());
    const Case = struct {
        fn run(allocator: A, current: *const TestReader) !void {
            var input: ?OwnedDomain = try OwnedDomain.create(std.testing.allocator, &.{.{ .docs = 9, .values = .{ .ids = &.{ 0, 8 } } }});
            defer if (input) |*owned| owned.deinit();
            const owned = PreparedMembership.adopt(allocator, current, &input) catch |err| {
                try std.testing.expect(input != null);
                return err;
            };
            defer owned.release();
            try std.testing.expect(input == null);
        }
    };
    try @import("../testing/allocations.zig").checkAllFailures(a, Case.run, .{&reader});
}
