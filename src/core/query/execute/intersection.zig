//! Shared monotonic document alignment, independent of scoring and positions.
const std = @import("std");
const postings_mod = @import("../../storage/postings.zig");
const block_search = @import("../../storage/block_search.zig");
const execution = @import("../../runtime/execution.zig");

/// Filter slots in one independently owned, still-borrowed lead block.
/// A follower keeps its first unread position across calls. Only a candidate
/// beyond its loaded block can cause a physical jump; no gap between candidate
/// blocks is linearly decoded. False means this follower reached global EOF,
/// but survivors found before EOF remain in live for the caller to finish.
pub fn retainBlockCandidates(it: *postings_mod.PostingsIterator, candidates: []const u32, live: *u128) !bool {
    errdefer it.failed = true;
    var pending = live.*;
    var survivors: u128 = 0;
    while (pending != 0) {
        const first_slot: usize = @ctz(pending);
        const target = candidates[first_slot];
        if (it.block_loaded < 0) {
            const alive = try it.advance(target);
            if (!alive) {
                live.* = survivors;
                return false;
            }
        }
        var position = try it.borrowPosition();
        if (position.docs.len == 0) {
            live.* = survivors;
            return false;
        }
        if (target > position.docs[position.docs.len - 1]) {
            const alive = try it.advance(target);
            if (!alive) {
                live.* = survivors;
                return false;
            }
            position = try it.borrowPosition();
        }
        try execution.charge(1);
        const first = position.at;
        // Like membershipWindow, account the actual consumed posting prefix
        // after this bounded pass and before publishing it. Comparisons inside
        // a decoded block are not a new work-budget unit (nor in lowerBound).
        if (position.docs.len == 128) {
            retainCurrentBlock(position.docs[0..128], &position.at, candidates, &pending, &survivors, MembershipMatches{});
        } else {
            retainCurrentBlock(position.docs, &position.at, candidates, &pending, &survivors, MembershipMatches{});
        }
        // first <= at <= docs.len <= 128: this local borrow only increments at.
        try execution.charge(position.at -% first);
        // No read through the borrow follows this owner-controlled commit. A later
        // call borrows the retained position, rather than repeating lowerBound.
        try position.commit();
    }
    live.* = survivors;
    return true;
}

// The full physical size is selected once for this borrow, rather than checked
// for each candidate. Both instantiations share candidate and survivor ownership.
const MembershipMatches = struct {
    pub inline fn matched(_: @This(), _: usize, _: usize) void {}
};

/// The owner retains a validated, strictly increasing physical block and its
/// first-unread position. This bounded operation neither moves the iterator nor
/// charges work. A match callback sees its frequency slot before it is consumed.
/// The owner alone accounts the consumed prefix before publishing or refilling.
pub inline fn retainCurrentBlock(docs: anytype, at: *usize, candidates: []const u32, pending: *u128, survivors: *u128, matches: anytype) void {
    const last = docs[docs.len - 1];
    // A mask word is not a posting-block boundary. Both halves use this same
    // borrow and position; only the caller owns prefix accounting and commit.
    inline for ([_]usize{ 0, 64 }) |offset| {
        var word: u64 = @truncate(pending.* >> offset);
        var kept: u64 = @truncate(survivors.* >> offset);
        retainCurrentWord(offset, docs, last, at, candidates, &word, &kept, matches);
        const mask = @as(u128, std.math.maxInt(u64)) << offset;
        pending.* = (pending.* & ~mask) | (@as(u128, word) << offset);
        survivors.* = (survivors.* & ~mask) | (@as(u128, kept) << offset);
        // Remaining low slots precede every high slot and already exceed last.
        if (word != 0) return;
    }
}

inline fn retainCurrentWord(comptime offset: usize, docs: anytype, last: u32, at: *usize, candidates: []const u32, pending: *u64, survivors: *u64, matches: anytype) void {
    const full = @TypeOf(docs) == *const [128]u32;
    while (pending.* != 0) {
        const local_slot: usize = @ctz(pending.*);
        const slot = offset + local_slot;
        const wanted = candidates[slot];
        if (wanted > last) break;
        // The sorted borrow and wanted <= last guarantee a stopping row.
        var found = docs[at.*];
        if (full) {
            if (found < wanted) {
                // A smaller valid row is not the last: the next slot exists.
                at.* +%= 1;
                found = docs[at.*];
                if (found < wanted) {
                    at.* = block_search.lowerBoundFull(docs, wanted);
                    found = docs[at.*];
                }
            }
        } else {
            while (found < wanted) {
                at.* += 1;
                found = docs[at.*];
            }
        }
        const bit = @as(u64, 1) << @as(u6, @intCast(local_slot));
        pending.* &= ~bit;
        if (found == wanted) {
            survivors.* |= bit;
            matches.matched(slot, at.*);
            // The successful row load proves at < docs.len <= 128.
            at.* +%= 1;
        }
    }
}

pub fn alignDocuments(owner: anytype) !bool {
    const Owner = @typeInfo(@TypeOf(owner)).pointer.child;
    var candidate = owner.document(0);
    retry: while (candidate != std.math.maxInt(u32)) {
        if (@hasDecl(Owner, "eligible")) {
            if (!owner.eligible(candidate)) {
                if (!try owner.nextLead()) return false;
                candidate = owner.document(0);
                continue;
            }
        }
        var index: usize = 1;
        while (index < owner.count()) : (index += 1) {
            if (@hasDecl(Owner, "probe")) {
                if (try owner.probe(index, candidate)) |matched| {
                    if (matched) continue;
                    if (!try owner.nextLead()) return false;
                    candidate = owner.document(0);
                    continue :retry;
                }
            }
            if (!try owner.seek(index, candidate)) return false;
            const found = owner.document(index);
            if (found != candidate) {
                if (!try owner.seek(0, found)) return false;
                candidate = owner.document(0);
                continue :retry;
            }
        }
        return true;
    }
    return false;
}
