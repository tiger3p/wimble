//! Flat, pre-sorted segment-level lexical statistics emitted for free during
//! `posting_output.write` (zero extra hash table, zero extra term sort).
//! Keys are stored contiguously as `[u16 big-endian fid][term bytes]` in exact
//! lexicographical order so downstream corpus statistics can pack them directly
//! into an immutable sorted run without re-sorting or re-interning.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const FieldStats = struct {
    fid: u16,
    documents: u32 = 0,
    tokens: u64 = 0,
    sum_doc_freq: u64 = 0,
};

pub const TermEntry = struct {
    key_off: u32,
    key_len: u16,
    doc_freq: u32,
    total_freq: u64,
};

pub const SegmentStats = struct {
    allocator: Allocator,
    documents: u32 = 0,
    fields: []FieldStats = &.{},
    keys_blob: []u8 = &.{},
    terms: []TermEntry = &.{},

    pub fn deinit(self: *SegmentStats) void {
        if (self.fields.len != 0) self.allocator.free(self.fields);
        if (self.keys_blob.len != 0) self.allocator.free(self.keys_blob);
        if (self.terms.len != 0) self.allocator.free(self.terms);
        self.* = .{ .allocator = self.allocator };
    }

    pub inline fn keyAt(self: *const SegmentStats, index: usize) []const u8 {
        const e = self.terms[index];
        return self.keys_blob[e.key_off..][0..e.key_len];
    }

    pub inline fn fieldIdAt(self: *const SegmentStats, index: usize) u16 {
        const k = self.keyAt(index);
        return std.mem.readInt(u16, k[0..2], .big);
    }

    pub fn termCount(self: *const SegmentStats) usize {
        return self.terms.len;
    }

    /// Mutable collector populated in exact `(fid ASC, term ASC)` order during
    /// `posting_output.write` and finalized into an immutable `SegmentStats`.
    pub const Builder = struct {
        allocator: Allocator,
        fields: std.ArrayList(FieldStats) = .empty,
        keys_blob: std.ArrayList(u8) = .empty,
        terms: std.ArrayList(TermEntry) = .empty,
        current_field_idx: ?usize = null,

        pub fn init(a: Allocator) Builder {
            return .{ .allocator = a };
        }

        pub fn deinit(self: *Builder) void {
            self.fields.deinit(self.allocator);
            self.keys_blob.deinit(self.allocator);
            self.terms.deinit(self.allocator);
            self.* = .{ .allocator = self.allocator };
        }

        pub fn beginField(self: *Builder, fid: u16, documents: u32, tokens: u64) !void {
            self.current_field_idx = self.fields.items.len;
            try self.fields.append(self.allocator, .{
                .fid = fid,
                .documents = documents,
                .tokens = tokens,
                .sum_doc_freq = 0,
            });
        }

        pub fn recordTerm(self: *Builder, fid: u16, term: []const u8, doc_freq: u32, total_freq: u64) !void {
            const key_len: usize = 2 + term.len;
            if (key_len > std.math.maxInt(u16)) return error.TermTooLong;
            const key_off = std.math.cast(u32, self.keys_blob.items.len) orelse return error.TooManyTerms;
            try self.keys_blob.ensureUnusedCapacity(self.allocator, key_len);
            var fid_be: [2]u8 = undefined;
            std.mem.writeInt(u16, &fid_be, fid, .big);
            self.keys_blob.appendSliceAssumeCapacity(&fid_be);
            self.keys_blob.appendSliceAssumeCapacity(term);
            try self.terms.append(self.allocator, .{
                .key_off = key_off,
                .key_len = @intCast(key_len),
                .doc_freq = doc_freq,
                .total_freq = total_freq,
            });
            if (self.current_field_idx) |idx| {
                self.fields.items[idx].sum_doc_freq += doc_freq;
            }
        }

        pub fn finish(self: *Builder, documents: u32) !SegmentStats {
            const fields = try self.fields.toOwnedSlice(self.allocator);
            errdefer self.allocator.free(fields);
            const keys_blob = try self.keys_blob.toOwnedSlice(self.allocator);
            errdefer self.allocator.free(keys_blob);
            const terms = try self.terms.toOwnedSlice(self.allocator);
            return .{
                .allocator = self.allocator,
                .documents = documents,
                .fields = fields,
                .keys_blob = keys_blob,
                .terms = terms,
            };
        }
    };
};

test "SegmentStats Builder preserves lexicographical key order and exact field sums" {
    const a = std.testing.allocator;
    var b = SegmentStats.Builder.init(a);
    defer b.deinit();
    try b.beginField(0, 2, 5);
    try b.recordTerm(0, "alpha", 2, 3);
    try b.recordTerm(0, "beta", 1, 2);
    try b.beginField(1, 1, 1);
    try b.recordTerm(1, "gamma", 1, 1);
    var stats = try b.finish(2);
    defer stats.deinit();
    try std.testing.expectEqual(@as(u32, 2), stats.documents);
    try std.testing.expectEqual(@as(usize, 2), stats.fields.len);
    try std.testing.expectEqual(@as(u64, 3), stats.fields[0].sum_doc_freq);
    try std.testing.expectEqual(@as(usize, 3), stats.termCount());
    try std.testing.expectEqualStrings("alpha", stats.keyAt(0)[2..]);
    try std.testing.expectEqual(@as(u16, 0), stats.fieldIdAt(0));
    try std.testing.expectEqualStrings("gamma", stats.keyAt(2)[2..]);
    try std.testing.expectEqual(@as(u16, 1), stats.fieldIdAt(2));
}
