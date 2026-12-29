//! Owned exhaustive source candidates; no relation discovery or scoring replay.
const std = @import("std");
const values = @import("../../values/local.zig");
const execution = @import("../../runtime/execution.zig");
const A = std.mem.Allocator;
pub const Address = values.Address;
pub const OwnedRows = struct {
    allocator: A,
    addresses: []Address,
    scores: ?[]f32,
    pub fn create(a: A, addresses: []const Address, scores: ?[]const f32) !OwnedRows {
        const copy = try a.dupe(Address, addresses);
        errdefer a.free(copy);
        return .{ .allocator = a, .addresses = copy, .scores = if (scores) |s| try a.dupe(f32, s) else null };
    }
    pub fn deinit(self: *OwnedRows) void {
        self.allocator.free(self.addresses);
        if (self.scores) |s| self.allocator.free(s);
        self.* = undefined;
    }
};
pub const CandidateRows = opaque {
    const Data = struct { allocator: A, references: std.atomic.Value(usize) = .init(1), snapshot: [32]u8, query: [32]u8, score_context: [32]u8, rows: OwnedRows };
    fn data(self: *const CandidateRows) *Data {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    pub fn adopt(a: A, reader: anytype, query_id: [32]u8, score_context: [32]u8, input: *?OwnedRows) !*CandidateRows {
        const raw = if (input.*) |*r| r else return error.InvalidCandidates;
        if (raw.scores) |s| if (s.len != raw.addresses.len) return error.InvalidCandidates;
        for (raw.addresses, 0..) |address, i| {
            try execution.charge(1);
            if (address.segment >= reader.segments.len or address.doc >= reader.segments[address.segment].meta.num_docs or (i != 0 and values.addressOrder(raw.addresses[i - 1], address) != .lt)) return error.InvalidCandidates;
            if (raw.scores) |s| if (!std.math.isFinite(s[i])) return error.InvalidScore;
        }
        const owned = try a.create(Data);
        owned.* = .{ .allocator = a, .snapshot = reader.snapshot_hash, .query = query_id, .score_context = score_context, .rows = raw.* };
        input.* = null;
        return @ptrCast(owned);
    }
    pub fn snapshot(self: *const CandidateRows) [32]u8 {
        return self.data().snapshot;
    }
    pub fn query(self: *const CandidateRows) [32]u8 {
        return self.data().query;
    }
    pub fn scoreContext(self: *const CandidateRows) [32]u8 {
        return self.data().score_context;
    }
    pub fn addresses(self: *const CandidateRows) []const Address {
        return self.data().rows.addresses;
    }
    pub fn scores(self: *const CandidateRows) ?[]const f32 {
        return self.data().rows.scores;
    }
    pub fn retain(self: *const CandidateRows) !*CandidateRows {
        try @import("../../runtime/reference.zig").retain(&self.data().references);
        return @constCast(self);
    }
    pub fn release(self: *CandidateRows) void {
        const d = self.data();
        if (d.references.fetchSub(1, .acq_rel) != 1) return;
        const a = d.allocator;
        d.rows.deinit();
        a.destroy(d);
    }
};
