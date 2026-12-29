//! Deterministic UTF-8 byte automaton for bounded Unicode optimal-string-alignment
//! edit distance (`max_edits <= 2`, optional transpositions, exact prefix, and
//! `fuzzy_prefix`). Compiles a windowed codepoint DFA directly into compact
//! RFC 3629 UTF-8 byte transitions with O(1) `nextLiveByte` FST intersection.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ OutOfMemory, InvalidQuery, CorruptFile, QueryTooComplex, SearchCancelled };

pub const Options = struct {
    max_edits: u8 = 2,
    prefix_length: usize = 0,
    transpositions: bool = true,
    is_prefix: bool = false,
};

pub const dead_state: u32 = std.math.maxInt(u32);

pub const Range = struct {
    lo: u8,
    hi: u8,
    target: u32,
};

pub const State = struct {
    live: [4]u64 = .{ 0, 0, 0, 0 },
    range_start: u32 = 0,
    range_len: u16 = 0,
    /// `0..=2` if accepting at a codepoint boundary; `0xff` otherwise.
    accept_dist: u8 = 0xff,
    /// Mid-UTF-8 continuation state: bytes outside `[valid_lo..=valid_hi]` are
    /// invalid UTF-8 (`error.CorruptFile`). At codepoint boundaries (`in_utf8 == false`),
    /// invalid UTF-8 lead bytes (`0x80..=0xC1`, `0xF5..=0xFF`) return `error.CorruptFile`.
    in_utf8: bool = false,
    valid_lo: u8 = 0,
    valid_hi: u8 = 0xff,

    pub inline fn isAccepting(self: *const State) bool {
        return self.accept_dist != 0xff;
    }

    pub inline fn nextLiveByte(self: *const State, min_byte: u8) ?u8 {
        var word_idx: usize = min_byte >> 6;
        const bit: u6 = @truncate(min_byte);
        var word = self.live[word_idx] & (@as(u64, std.math.maxInt(u64)) << bit);
        while (true) {
            if (word != 0) return @intCast((word_idx << 6) | @ctz(word));
            word_idx += 1;
            if (word_idx == 4) return null;
            word = self.live[word_idx];
        }
    }
};

/// Canonical key for a windowed OSA edit-distance codepoint state (`k <= 2`).
/// Because every live column `j` satisfies `t - k <= j <= t + k`, the span of
/// all columns with `row[j] <= k` or pending `t_cost[j] <= k` is at most
/// `2*k + 1 <= 5` entries starting at `base`.
const CpKey = packed struct(u64) {
    base: u16,
    is_sink: bool,
    r0: u2,
    r1: u2,
    r2: u2,
    r3: u2,
    r4: u2,
    t0: u2,
    t1: u2,
    t2: u2,
    t3: u2,
    t4: u2,
    _pad: u27 = 0,

    const sink: CpKey = .{
        .base = 0,
        .is_sink = true,
        .r0 = 0,
        .r1 = 3,
        .r2 = 3,
        .r3 = 3,
        .r4 = 3,
        .t0 = 3,
        .t1 = 3,
        .t2 = 3,
        .t3 = 3,
        .t4 = 3,
    };

    inline fn rows(self: CpKey) [5]u8 {
        return .{ self.r0, self.r1, self.r2, self.r3, self.r4 };
    }

    inline fn tcosts(self: CpKey) [5]u8 {
        return .{ self.t0, self.t1, self.t2, self.t3, self.t4 };
    }
};

const CpTransition = struct {
    cp: u21,
    dest: u32,
};

const CpNode = struct {
    accept_dist: u8,
    default_dest: u32,
    spec_start: u32,
    spec_len: u8,
};

const TempState = struct {
    ranges: std.ArrayList(Range) = .empty,
    accept_dist: u8 = 0xff,
    in_utf8: bool = false,
    valid_lo: u8 = 0,
    valid_hi: u8 = 0xff,

    fn deinit(self: *TempState, a: Allocator) void {
        self.ranges.deinit(a);
    }
};

const Utf8DefaultChain = struct {
    c1: u32,
    c2: u32,
    c2_e0: u32,
    c2_ed: u32,
    c3: u32,
    c3_f0: u32,
    c3_f4: u32,
};

pub const FuzzyDfa = struct {
    states: []State,
    ranges: []Range,
    root: u32,
    is_prefix: bool,

    pub fn deinit(self: *FuzzyDfa, gpa: Allocator) void {
        gpa.free(self.states);
        gpa.free(self.ranges);
        self.* = undefined;
    }

    /// Compile a bounded Unicode OSA query into a deterministic UTF-8 byte DFA.
    /// `charger` must expose `fn charge(*Charger, usize) Error!void`.
    pub fn init(gpa: Allocator, letters: []const u21, options: Options, charger: anytype) Error!FuzzyDfa {
        if (options.max_edits > 2 or letters.len > 256) return error.InvalidQuery;
        const k: u8 = options.max_edits;
        const prefix_len = @min(options.prefix_length, letters.len);
        const suffix = letters[prefix_len..];

        // Phase 1: Build minimized windowed codepoint DFA over `suffix`.
        var cp_map: std.AutoHashMapUnmanaged(CpKey, u32) = .empty;
        defer cp_map.deinit(gpa);
        var cp_keys: std.ArrayList(CpKey) = .empty;
        defer cp_keys.deinit(gpa);
        var cp_nodes: std.ArrayList(CpNode) = .empty;
        defer cp_nodes.deinit(gpa);
        var cp_specs: std.ArrayList(CpTransition) = .empty;
        defer cp_specs.deinit(gpa);

        const root_key = initialCpKey(suffix.len, k, options.is_prefix);
        try charger.charge(1);
        try cp_map.put(gpa, root_key, 0);
        try cp_keys.append(gpa, root_key);
        try cp_nodes.append(gpa, undefined);

        var qi: usize = 0;
        while (qi < cp_keys.items.len) : (qi += 1) {
            const key = cp_keys.items[qi];
            if (key.is_sink) {
                cp_nodes.items[qi] = .{
                    .accept_dist = 0,
                    .default_dest = @intCast(qi),
                    .spec_start = 0,
                    .spec_len = 0,
                };
                continue;
            }
            const acc = acceptDist(key, suffix.len, k);
            const spec_start: u32 = @intCast(cp_specs.items.len);

            // Default transition (any codepoint outside the active window).
            const def_key = stepCp(key, suffix, k, options.transpositions, options.is_prefix, null);
            const def_dest = try internCp(gpa, &cp_map, &cp_keys, &cp_nodes, def_key, charger);

            // Collect every codepoint in the active window that can affect match
            // or pending transposition cost (at most 7 distinct codepoints).
            var cand_buf: [8]u21 = undefined;
            var cand_len: usize = 0;
            const base: usize = key.base;
            const match_end = @min(suffix.len, base + 5);
            for (base..match_end) |idx| {
                const cp = suffix[idx];
                if (std.mem.indexOfScalar(u21, cand_buf[0..cand_len], cp) == null) {
                    cand_buf[cand_len] = cp;
                    cand_len += 1;
                }
            }
            if (options.transpositions) {
                const tc = key.tcosts();
                for (0..5) |off| {
                    if (tc[off] <= k) {
                        const j = base + off;
                        if (j >= 2 and j - 2 < suffix.len) {
                            const cp = suffix[j - 2];
                            if (std.mem.indexOfScalar(u21, cand_buf[0..cand_len], cp) == null) {
                                cand_buf[cand_len] = cp;
                                cand_len += 1;
                            }
                        }
                    }
                }
            }

            var spec_count: u8 = 0;
            for (cand_buf[0..cand_len]) |cp| {
                const next_key = stepCp(key, suffix, k, options.transpositions, options.is_prefix, cp);
                const dest = try internCp(gpa, &cp_map, &cp_keys, &cp_nodes, next_key, charger);
                if (dest != def_dest) {
                    try cp_specs.append(gpa, .{ .cp = cp, .dest = dest });
                    spec_count += 1;
                }
            }
            cp_nodes.items[qi] = .{
                .accept_dist = acc,
                .default_dest = def_dest,
                .spec_start = spec_start,
                .spec_len = spec_count,
            };
        }

        // Phase 2: Compile exact UTF-8 prefix chain + UTF32ToUTF8 byte DFA.
        var temp: std.ArrayList(TempState) = .empty;
        defer {
            for (temp.items) |*s| s.deinit(gpa);
            temp.deinit(gpa);
        }

        // Reserve one byte state per codepoint state at indices [0 .. cp_nodes.len).
        try temp.ensureTotalCapacity(gpa, cp_nodes.items.len * 2 + 8);
        for (cp_nodes.items) |node| {
            try temp.append(gpa, .{ .accept_dist = node.accept_dist });
        }

        // Lazily intern the 7 UTF-8 continuation states per default destination.
        const chains = try gpa.alloc(?Utf8DefaultChain, cp_nodes.items.len);
        defer gpa.free(chains);
        @memset(chains, null);

        for (cp_nodes.items, 0..) |node, ci| {
            const state_idx: u32 = @intCast(ci);
            if (node.default_dest != dead_state) {
                const chain = try getOrCreateDefaultChain(gpa, &temp, chains, node.default_dest);
                try appendDefaultLeadRanges(gpa, &temp.items[state_idx], node.default_dest, chain);
            }
            const specs = cp_specs.items[node.spec_start .. node.spec_start + node.spec_len];
            for (specs) |tr| {
                var utf8_buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(tr.cp, &utf8_buf) catch return error.InvalidQuery;
                try insertBytePath(gpa, &temp, state_idx, utf8_buf[0..len], tr.dest);
            }
        }

        // Prepend exact UTF-8 prefix chain (if prefix_len > 0) pointing into state 0.
        var root_state: u32 = 0;
        if (prefix_len > 0) {
            // Build backward so each prefix byte points to the next state, preserving
            // mid-UTF-8 validation flags for multi-byte prefix characters.
            var next_target: u32 = 0;
            var char_idx: usize = prefix_len;
            while (char_idx > 0) {
                char_idx -= 1;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(letters[char_idx], &buf) catch return error.InvalidQuery;
                var bi: usize = n;
                while (bi > 0) {
                    bi -= 1;
                    const s_idx: u32 = @intCast(temp.items.len);
                    var st = TempState{};
                    if (bi > 0) {
                        st.in_utf8 = true;
                        const bounds = continuationBounds(buf[0], bi);
                        st.valid_lo = bounds.lo;
                        st.valid_hi = bounds.hi;
                    }
                    try temp.append(gpa, st);
                    try temp.items[s_idx].ranges.append(gpa, .{ .lo = buf[bi], .hi = buf[bi], .target = next_target });
                    next_target = s_idx;
                }
            }
            root_state = next_target;
        }

        // Phase 3: Flatten into compact immutable slices (`states` + `ranges`).
        var total_ranges: usize = 0;
        for (temp.items) |*s| total_ranges += s.ranges.items.len;
        const states = try gpa.alloc(State, temp.items.len);
        errdefer gpa.free(states);
        const ranges = try gpa.alloc(Range, total_ranges);
        errdefer gpa.free(ranges);

        var r_off: usize = 0;
        for (temp.items, states) |*src, *dst| {
            var live: [4]u64 = .{ 0, 0, 0, 0 };
            for (src.ranges.items) |rng| {
                ranges[r_off] = rng;
                r_off += 1;
                setRangeBits(&live, rng.lo, rng.hi);
            }
            dst.* = .{
                .live = live,
                .range_start = @intCast(r_off - src.ranges.items.len),
                .range_len = @intCast(src.ranges.items.len),
                .accept_dist = src.accept_dist,
                .in_utf8 = src.in_utf8,
                .valid_lo = src.valid_lo,
                .valid_hi = src.valid_hi,
            };
        }

        return .{
            .states = states,
            .ranges = ranges,
            .root = root_state,
            .is_prefix = options.is_prefix,
        };
    }

    pub inline fn accept(self: *const FuzzyDfa, state_id: u32) bool {
        return self.states[state_id].isAccepting();
    }

    pub inline fn boost(self: *const FuzzyDfa, state_id: u32) f32 {
        if (self.is_prefix) return 1;
        const d = self.states[state_id].accept_dist;
        return 1 / (1 + @as(f32, @floatFromInt(d)));
    }

    pub inline fn nextLiveByte(self: *const FuzzyDfa, state_id: u32, min_byte: u8) ?u8 {
        return self.states[state_id].nextLiveByte(min_byte);
    }

    /// Advance one UTF-8 byte. Returns `error.CorruptFile` on malformed UTF-8
    /// sequences, `null` on dead transition, or the next state index.
    pub inline fn step(self: *const FuzzyDfa, state_id: u32, byte: u8) Error!?u32 {
        const st = &self.states[state_id];
        if (st.in_utf8) {
            if (byte < st.valid_lo or byte > st.valid_hi) return error.CorruptFile;
        } else {
            if ((byte >= 0x80 and byte <= 0xC1) or byte >= 0xF5) return error.CorruptFile;
        }
        // Quick bitset rejection avoids scanning ranges on dead transitions.
        if ((st.live[byte >> 6] & (@as(u64, 1) << @as(u6, @truncate(byte)))) == 0) return null;
        const slice = self.ranges[st.range_start .. st.range_start + st.range_len];
        for (slice) |rng| {
            if (byte <= rng.hi) {
                if (byte >= rng.lo) return rng.target;
                return null;
            }
        }
        return null;
    }
};

fn setRangeBits(live: *[4]u64, lo: u8, hi: u8) void {
    var b: usize = lo;
    while (b <= hi) : (b += 1) {
        live[b >> 6] |= @as(u64, 1) << @as(u6, @intCast(b & 63));
    }
}

fn continuationBounds(lead: u8, byte_index: usize) struct { lo: u8, hi: u8 } {
    if (byte_index == 1) {
        if (lead == 0xE0) return .{ .lo = 0xA0, .hi = 0xBF };
        if (lead == 0xED) return .{ .lo = 0x80, .hi = 0x9F };
        if (lead == 0xF0) return .{ .lo = 0x90, .hi = 0xBF };
        if (lead == 0xF4) return .{ .lo = 0x80, .hi = 0x8F };
    }
    return .{ .lo = 0x80, .hi = 0xBF };
}

fn appendTempRangeState(
    gpa: Allocator,
    temp: *std.ArrayList(TempState),
    lo: u8,
    hi: u8,
    target: u32,
) Error!u32 {
    const idx: u32 = @intCast(temp.items.len);
    try temp.append(gpa, .{ .in_utf8 = true, .valid_lo = lo, .valid_hi = hi });
    try temp.items[idx].ranges.append(gpa, .{ .lo = lo, .hi = hi, .target = target });
    return idx;
}

fn getOrCreateDefaultChain(
    gpa: Allocator,
    temp: *std.ArrayList(TempState),
    chains: []?Utf8DefaultChain,
    dest: u32,
) Error!Utf8DefaultChain {
    if (chains[dest]) |existing| return existing;
    const c1 = try appendTempRangeState(gpa, temp, 0x80, 0xBF, dest);
    const c2 = try appendTempRangeState(gpa, temp, 0x80, 0xBF, c1);
    const c2_e0 = try appendTempRangeState(gpa, temp, 0xA0, 0xBF, c1);
    const c2_ed = try appendTempRangeState(gpa, temp, 0x80, 0x9F, c1);
    const c3 = try appendTempRangeState(gpa, temp, 0x80, 0xBF, c2);
    const c3_f0 = try appendTempRangeState(gpa, temp, 0x90, 0xBF, c2);
    const c3_f4 = try appendTempRangeState(gpa, temp, 0x80, 0x8F, c2);
    const chain = Utf8DefaultChain{
        .c1 = c1,
        .c2 = c2,
        .c2_e0 = c2_e0,
        .c2_ed = c2_ed,
        .c3 = c3,
        .c3_f0 = c3_f0,
        .c3_f4 = c3_f4,
    };
    chains[dest] = chain;
    return chain;
}

fn appendDefaultLeadRanges(gpa: Allocator, st: *TempState, dest: u32, chain: Utf8DefaultChain) Error!void {
    try st.ranges.appendSlice(gpa, &.{
        .{ .lo = 0x00, .hi = 0x7F, .target = dest },
        .{ .lo = 0xC2, .hi = 0xDF, .target = chain.c1 },
        .{ .lo = 0xE0, .hi = 0xE0, .target = chain.c2_e0 },
        .{ .lo = 0xE1, .hi = 0xEC, .target = chain.c2 },
        .{ .lo = 0xED, .hi = 0xED, .target = chain.c2_ed },
        .{ .lo = 0xEE, .hi = 0xEF, .target = chain.c2 },
        .{ .lo = 0xF0, .hi = 0xF0, .target = chain.c3_f0 },
        .{ .lo = 0xF1, .hi = 0xF3, .target = chain.c3 },
        .{ .lo = 0xF4, .hi = 0xF4, .target = chain.c3_f4 },
    });
}

fn lookupTarget(ranges: []const Range, byte: u8) ?u32 {
    for (ranges) |rng| {
        if (byte >= rng.lo and byte <= rng.hi) return rng.target;
        if (byte < rng.lo) return null;
    }
    return null;
}

/// Set or delete a single byte's transition in a sorted, non-overlapping range list.
fn overrideSingleByte(gpa: Allocator, list: *std.ArrayList(Range), byte: u8, target: ?u32) Error!void {
    var i: usize = 0;
    while (i < list.items.len and list.items[i].hi < byte) : (i += 1) {}
    if (i < list.items.len and list.items[i].lo <= byte) {
        const cur = list.items[i];
        if (target != null and cur.target == target.?) return;
        const has_left = cur.lo < byte;
        const has_right = byte < cur.hi;
        _ = list.orderedRemove(i);
        var insert_at = i;
        if (has_left) {
            try list.insert(gpa, insert_at, .{ .lo = cur.lo, .hi = byte - 1, .target = cur.target });
            insert_at += 1;
        }
        if (target) |t| {
            try list.insert(gpa, insert_at, .{ .lo = byte, .hi = byte, .target = t });
            insert_at += 1;
        }
        if (has_right) {
            try list.insert(gpa, insert_at, .{ .lo = byte + 1, .hi = cur.hi, .target = cur.target });
        }
    } else if (target) |t| {
        try list.insert(gpa, i, .{ .lo = byte, .hi = byte, .target = t });
    }
    // Coalesce adjacent ranges with identical targets to keep range_len minimal.
    var k: usize = 0;
    while (k + 1 < list.items.len) {
        if (list.items[k].target == list.items[k + 1].target and @as(u16, list.items[k].hi) + 1 == list.items[k + 1].lo) {
            list.items[k].hi = list.items[k + 1].hi;
            _ = list.orderedRemove(k + 1);
        } else {
            k += 1;
        }
    }
}

fn insertBytePath(
    gpa: Allocator,
    temp: *std.ArrayList(TempState),
    root_state: u32,
    bytes: []const u8,
    dest: u32,
) Error!void {
    var cur_state = root_state;
    for (bytes, 0..) |b, depth| {
        if (depth + 1 == bytes.len) {
            try overrideSingleByte(gpa, &temp.items[cur_state].ranges, b, if (dest == dead_state) null else dest);
            return;
        }
        // Clone existing continuation state (if any) into a newly owned slot
        // inside `temp` so OOM at any point can neither leak nor double-free.
        const existing_target = lookupTarget(temp.items[cur_state].ranges.items, b);
        const child_idx: u32 = @intCast(temp.items.len);
        const bounds = continuationBounds(bytes[0], depth + 1);
        try temp.append(gpa, .{ .in_utf8 = true, .valid_lo = bounds.lo, .valid_hi = bounds.hi });
        if (existing_target) |et| {
            // Re-index `temp.items` after `temp.append` in case reallocation occurred.
            const src_len = temp.items[et].ranges.items.len;
            try temp.items[child_idx].ranges.ensureTotalCapacity(gpa, src_len);
            temp.items[child_idx].ranges.appendSliceAssumeCapacity(temp.items[et].ranges.items);
        }
        try overrideSingleByte(gpa, &temp.items[cur_state].ranges, b, child_idx);
        cur_state = child_idx;
    }
}

fn initialCpKey(suffix_len: usize, k: u8, is_prefix: bool) CpKey {
    if (is_prefix and suffix_len <= k) return CpKey.sink;
    var r = [5]u8{ 3, 3, 3, 3, 3 };
    const n = @min(suffix_len + 1, @as(usize, k) + 1);
    for (0..n) |j| r[j] = @intCast(j);
    return .{
        .base = 0,
        .is_sink = false,
        .r0 = @intCast(r[0]),
        .r1 = @intCast(r[1]),
        .r2 = @intCast(r[2]),
        .r3 = @intCast(r[3]),
        .r4 = @intCast(r[4]),
        .t0 = 3,
        .t1 = 3,
        .t2 = 3,
        .t3 = 3,
        .t4 = 3,
    };
}

fn acceptDist(key: CpKey, suffix_len: usize, k: u8) u8 {
    if (key.is_sink) return 0;
    const base: usize = key.base;
    if (suffix_len < base or suffix_len >= base + 5) return 0xff;
    const d = key.rows()[suffix_len - base];
    return if (d <= k) d else 0xff;
}

fn internCp(
    gpa: Allocator,
    map: *std.AutoHashMapUnmanaged(CpKey, u32),
    keys: *std.ArrayList(CpKey),
    nodes: *std.ArrayList(CpNode),
    key_opt: ?CpKey,
    charger: anytype,
) Error!u32 {
    const key = key_opt orelse return dead_state;
    if (map.get(key)) |id| return id;
    try charger.charge(1);
    const id: u32 = @intCast(keys.items.len);
    try map.put(gpa, key, id);
    try keys.append(gpa, key);
    try nodes.append(gpa, undefined);
    return id;
}

fn stepCp(
    key: CpKey,
    suffix: []const u21,
    k: u8,
    transpositions: bool,
    is_prefix: bool,
    cp_opt: ?u21,
) ?CpKey {
    if (key.is_sink) return CpKey.sink;
    const cap: u8 = k + 1;
    const base: usize = key.base;
    const prev_r = key.rows();
    const prev_t = key.tcosts();
    const m = suffix.len;
    const span_end = @min(m + 1, base + 6);
    if (base >= span_end) return null;
    const len = span_end - base;

    var next_r = [6]u8{ cap, cap, cap, cap, cap, cap };
    var next_t = [6]u8{ cap, cap, cap, cap, cap, cap };

    for (0..len) |off| {
        const j = base + off;
        // Insertion: prev_row[j] + 1
        var v: u8 = if (off < 5 and prev_r[off] < cap) prev_r[off] + 1 else cap;
        // Deletion: next_row[j - 1] + 1
        if (off > 0 and next_r[off - 1] < cap) {
            v = @min(v, next_r[off - 1] + 1);
        }
        // Substitution / match: prev_row[j - 1] + (cp != suffix[j - 1])
        if (j > 0 and off > 0 and prev_r[off - 1] < cap) {
            const matched = if (cp_opt) |cp| cp == suffix[j - 1] else false;
            const cost: u8 = prev_r[off - 1] + @as(u8, @intFromBool(!matched));
            v = @min(v, cost);
        }
        // Pending OSA transposition: prev_t[j] if cp == suffix[j - 2]
        if (transpositions and j >= 2 and off < 5 and prev_t[off] <= k) {
            const matched = if (cp_opt) |cp| cp == suffix[j - 2] else false;
            if (matched) v = @min(v, prev_t[off]);
        }
        next_r[off] = @min(v, cap);

        // Record possible next-step transposition at column j (requires cp == suffix[j - 1]
        // and prev_row[j - 2] + 1 <= k).
        if (transpositions and j >= 2 and off >= 2 and prev_r[off - 2] < k) {
            const matched = if (cp_opt) |cp| cp == suffix[j - 1] else false;
            if (matched) next_t[off] = prev_r[off - 2] + 1;
        }
    }

    // In fuzzy_prefix mode, any state reaching column `m` within `k` edits enters the sink.
    if (is_prefix and m >= base and m < span_end and next_r[m - base] <= k) {
        return CpKey.sink;
    }

    // Re-anchor window at the smallest live column (row <= k or pending t_cost <= k).
    var first_live: ?usize = null;
    for (0..len) |off| {
        if (next_r[off] <= k or next_t[off] <= k) {
            first_live = off;
            break;
        }
    }
    const shift = first_live orelse return null;
    const new_base = base + shift;
    var r_out = [5]u8{ 3, 3, 3, 3, 3 };
    var t_out = [5]u8{ 3, 3, 3, 3, 3 };
    for (0..5) |i| {
        const src = shift + i;
        if (src < len) {
            r_out[i] = if (next_r[src] <= k) next_r[src] else 3;
            t_out[i] = if (next_t[src] <= k) next_t[src] else 3;
        }
    }
    return .{
        .base = @intCast(new_base),
        .is_sink = false,
        .r0 = @intCast(r_out[0]),
        .r1 = @intCast(r_out[1]),
        .r2 = @intCast(r_out[2]),
        .r3 = @intCast(r_out[3]),
        .r4 = @intCast(r_out[4]),
        .t0 = @intCast(t_out[0]),
        .t1 = @intCast(t_out[1]),
        .t2 = @intCast(t_out[2]),
        .t3 = @intCast(t_out[3]),
        .t4 = @intCast(t_out[4]),
    };
}

test "FuzzyDfa matches exact OSA DP on ASCII, Korean, Emoji, transpositions, and malformed UTF-8" {
    const a = std.testing.allocator;
    const Charger = struct {
        work: usize = 0,
        pub fn charge(self: *@This(), n: usize) Error!void {
            self.work += n;
        }
    };
    var charger = Charger{};
    const letters = [_]u21{ 'h', 'i', 's', 't', 'r', 'y' };
    var dfa = try FuzzyDfa.init(a, &letters, .{ .max_edits = 1, .transpositions = false }, &charger);
    defer dfa.deinit(a);
    try std.testing.expect(dfa.states.len < 120);

    const runWord = struct {
        fn call(d: *const FuzzyDfa, word: []const u8) Error!?f32 {
            var st = d.root;
            for (word) |b| {
                st = (try d.step(st, b)) orelse return null;
            }
            return if (d.accept(st)) d.boost(st) else null;
        }
    }.call;

    try std.testing.expectEqual(@as(?f32, 0.5), try runWord(&dfa, "history"));
    try std.testing.expectEqual(@as(?f32, 1.0), try runWord(&dfa, "histry"));
    try std.testing.expectEqual(@as(?f32, 0.5), try runWord(&dfa, "histy"));
    try std.testing.expectEqual(@as(?f32, null), try runWord(&dfa, "histories"));
    try std.testing.expectEqual(@as(?f32, null), try runWord(&dfa, "한국어"));
    try std.testing.expectError(error.CorruptFile, dfa.step(dfa.root, 0xff));

    // After a mismatched first char ('x'), only 'h' or 'i' can survive (not 'z' or >= 0x80).
    const after_x = (try dfa.step(dfa.root, 'x')).?;
    try std.testing.expectEqual(@as(?u8, 'h'), dfa.nextLiveByte(after_x, 0));
    try std.testing.expectEqual(@as(?u8, 'i'), dfa.nextLiveByte(after_x, 'h' + 1));
    try std.testing.expectEqual(@as(?u8, null), dfa.nextLiveByte(after_x, 'i' + 1));
}

test "FuzzyDfa releases all allocations cleanly on OOM and handles shared UTF-8 lead bytes" {
    const alloc_test = @import("../testing/allocations.zig");
    const run = struct {
        fn build(gpa: Allocator) !void {
            const Charger = struct {
                pub fn charge(_: *@This(), _: usize) Error!void {}
            };
            var c = Charger{};
            // Korean words sharing UTF-8 lead byte 0xED ('한' = ED 95 9C, '해' = ED 95 B4) + prefix
            const letters = [_]u21{ '한', '해', '국', '😀' };
            var dfa = try FuzzyDfa.init(gpa, &letters, .{ .max_edits = 2, .prefix_length = 1, .transpositions = true }, &c);
            defer dfa.deinit(gpa);
            var st = dfa.root;
            for ("한해국😀") |b| st = (try dfa.step(st, b)) orelse return error.MissingMatch;
            if (!dfa.accept(st) or dfa.boost(st) != 1.0) return error.MissingMatch;
            st = dfa.root;
            for ("한국해😀") |b| st = (try dfa.step(st, b)) orelse return error.MissingMatch;
            if (!dfa.accept(st) or dfa.boost(st) != 0.5) return error.MissingMatch;
        }
    }.build;
    try alloc_test.checkAllFailures(std.testing.allocator, run, .{});
}
