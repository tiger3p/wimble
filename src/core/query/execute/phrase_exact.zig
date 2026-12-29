//! Exact phrase positions. Scorer owns the cursors and reusable start buffer.
//! Selection is allocation-free; only position consumption can refresh Scope.

const execution_mod = @import("../../runtime/execution.zig");
const std = @import("std");

/// First input holds token positions; later inputs already hold phrase starts.
pub const LeftCoordinates = enum { anchor_positions, phrase_starts };
pub const Output = enum { match_count, phrase_starts };

/// Borrowed for one intersection. No cursor moves while either list is read.
/// Capture also requires materialized starts, even for a final count request.
pub const PositionLists = struct {
    left: []const u32,
    left_gap: u32,
    right: []const u32,
    right_gap: u32,
    last_query_gap: u32,
    output: Output,
};

const InitialTerms = struct { anchor: usize, second: usize };

pub fn verify(owner: anytype, caller_scope: *?*execution_mod.Scope, comptime capture: bool) !bool {
    // This positional consumer publishes an allocation-refreshed borrow before
    // its caller resumes document movement, including the error return path.
    var position_scope = caller_scope.*;
    defer caller_scope.* = position_scope;
    const scope = &position_scope;
    try execution_mod.chargeScope(position_scope, owner.terms.len);

    const pair = selectInitialTerms(owner.terms);
    const anchor_gap = owner.positionGap(pair.anchor);
    const last_query_gap = owner.positionGap(owner.terms.len - 1);
    var left = if (capture)
        try owner.terms[pair.anchor].postings.positions()
    else
        try owner.terms[pair.anchor].postings.positionsInScope(scope);
    owner.exact_starts.clearRetainingCapacity();

    var first_intersection = true;
    var next_term: ?u8 = @intCast(pair.second);
    while (next_term) |term_index| {
        if (left.len == 0) return false;
        const term = &owner.terms[term_index];
        next_term = nextPlannedTerm(owner, term_index, first_intersection, pair);
        const final_intersection = next_term == null;
        const right = if (capture) try term.postings.positions() else try term.postings.positionsInScope(scope);
        const lists = PositionLists{
            .left = left,
            .left_gap = if (first_intersection) anchor_gap else 0,
            .right = right,
            .right_gap = owner.positionGap(term_index),
            .last_query_gap = last_query_gap,
            .output = if (final_intersection) .match_count else .phrase_starts,
        };
        // Borrow the anchor for the first pass. Only surviving starts are
        // appended; later intersections compact that same owned start buffer.
        const matches = if (first_intersection)
            try intersect(owner, scope, lists, .anchor_positions, capture)
        else
            try intersect(owner, scope, lists, .phrase_starts, capture);
        if (final_intersection and !capture) {
            owner.cur_freq = if (owner.needs_frequency) @floatFromInt(matches) else if (matches != 0) 1 else 0;
            return matches != 0;
        }
        owner.exact_starts.items.len = matches;
        left = owner.exact_starts.items;
        first_intersection = false;
    }
    if (owner.exact_starts.items.len == 0) return false;
    owner.cur_freq = if (owner.needs_frequency) @floatFromInt(owner.exact_starts.items.len) else 1;
    if (capture) try captureMatches(owner, last_query_gap);
    return true;
}

/// Selection borrows decoded costs only until this function returns. Keep the
/// winning TF/DF in local scalars; no allocation, callback or cursor movement
/// may enter this region. Direct integer initialization avoids bytewise swaps.
inline fn selectInitialTerms(terms: anytype) InitialTerms {
    const first_frequency = terms[0].postings.freq();
    const first_df = terms[0].postings.docFreq();
    const next_frequency = terms[1].postings.freq();
    const next_df = terms[1].postings.docFreq();
    const second_first = positionCheaper(next_frequency, next_df, 1, first_frequency, first_df, 0);
    var anchor: usize = if (second_first) 1 else 0;
    var second: usize = if (second_first) 0 else 1;
    var anchor_frequency = if (second_first) next_frequency else first_frequency;
    var anchor_df = if (second_first) next_df else first_df;
    var second_frequency = if (second_first) first_frequency else next_frequency;
    var second_df = if (second_first) first_df else next_df;
    for (terms[2..], 2..) |*term, index| {
        const frequency = term.postings.freq();
        const df = term.postings.docFreq();
        if (positionCheaper(frequency, df, index, anchor_frequency, anchor_df, anchor)) {
            second = anchor;
            second_frequency = anchor_frequency;
            second_df = anchor_df;
            anchor = index;
            anchor_frequency = frequency;
            anchor_df = df;
        } else if (positionCheaper(frequency, df, index, second_frequency, second_df, second)) {
            second = index;
            second_frequency = frequency;
            second_df = df;
        }
    }
    return .{ .anchor = anchor, .second = second };
}

fn positionCheaper(left_frequency: u32, left_df: u32, left: usize, right_frequency: u32, right_df: u32, right: usize) bool {
    if (left_frequency != right_frequency) return left_frequency < right_frequency;
    // Cost ties retain original query order, including a reversed first pair.
    return if (left_df != right_df) left_df < right_df else left < right;
}

/// Walk the immutable DF chain, excluding the pair already consumed. Resolve
/// the actual last input before selecting count-only versus stored output.
fn nextPlannedTerm(owner: anytype, current: usize, first: bool, pair: InitialTerms) ?u8 {
    var next_term: ?u8 = if (first) @intCast(owner.lead) else owner.terms[current].position_next;
    while (next_term) |index| {
        if (index != pair.anchor and index != pair.second) break;
        next_term = owner.terms[index].position_next;
    }
    return next_term;
}

/// Scope remains live at each comparison. A first-pass append can invoke an
/// allocator callback, so its new borrow is obtained before the next comparison.
/// Later passes compact in place and never move the posting inputs.
pub fn intersect(owner: anytype, scope: *?*execution_mod.Scope, lists: PositionLists, comptime coordinates: LeftCoordinates, comptime capture: bool) !usize {
    if (capture) scope.* = execution_mod.borrowCurrent();
    const materialize_starts = capture or lists.output == .phrase_starts;
    var left_index: usize = 0;
    var right_index: usize = 0;
    var matches: usize = 0;
    if (!materialize_starts) {
        // Fast count-only / boolean-check path (all 2-term exact phrases & final term
        // of multi-term exact phrases): zero allocations inside loop, so batch-charge
        // exact comparison steps every 64 iterations and on exit (bit-exact work count!).
        const left = lists.left;
        const right = lists.right;
        const left_gap = lists.left_gap;
        const right_gap = lists.right_gap;
        const max_start = std.math.maxInt(u32) - lists.last_query_gap;
        const need_freq = owner.needs_frequency;
        var pending_work: usize = 0;
        while (left_index < left.len and right_index < right.len) {
            pending_work += 1;
            if (pending_work >= 64) {
                try execution_mod.chargeScope(scope.*, pending_work);
                pending_work = 0;
            }
            const start = if (coordinates == .anchor_positions) adjusted: {
                const lv = left[left_index];
                if (lv < left_gap) {
                    left_index += 1;
                    continue;
                }
                const value = lv - left_gap;
                if (value > max_start) break;
                break :adjusted value;
            } else left[left_index];
            const target = start + right_gap;
            const rv = right[right_index];
            if (target < rv) {
                left_index += 1;
            } else if (target > rv) {
                right_index += 1;
            } else {
                if (!need_freq) {
                    try execution_mod.chargeScope(scope.*, pending_work);
                    return 1;
                }
                matches += 1;
                left_index += 1;
                right_index += 1;
            }
        }
        if (pending_work != 0) try execution_mod.chargeScope(scope.*, pending_work);
        return matches;
    }
    while (left_index < lists.left.len and right_index < lists.right.len) {
        try execution_mod.chargeScope(scope.*, 1);
        if (capture) try owner.capture.?.charge(1);
        const start = if (coordinates == .anchor_positions) adjusted: {
            if (lists.left[left_index] < lists.left_gap) {
                left_index += 1;
                continue;
            }
            const value = lists.left[left_index] - lists.left_gap;
            if (value > std.math.maxInt(u32) - lists.last_query_gap) break;
            break :adjusted value;
        } else lists.left[left_index];
        const target = start + lists.right_gap;
        if (target < lists.right[right_index]) {
            left_index += 1;
        } else if (target > lists.right[right_index]) {
            right_index += 1;
        } else {
            if (coordinates == .anchor_positions) {
                const grows = owner.exact_starts.items.len == owner.exact_starts.capacity;
                try owner.exact_starts.append(owner.arena, start);
                if (grows) scope.* = execution_mod.borrowCurrent();
            } else owner.exact_starts.items[matches] = start;
            matches += 1;
            left_index += 1;
            right_index += 1;
        }
    }
    return matches;
}

fn captureMatches(owner: anytype, last_query_gap: u32) !void {
    const context = owner.capture.?;
    for (owner.exact_starts.items) |start| {
        if (!context.individual_token_ranges) try context.positions(owner.capture_tokens, start, start + last_query_gap);
        for (owner.terms, 0..) |term, i| try context.scorePosition(owner.capture_tokens, term.text, start + owner.positionGap(i));
    }
}
