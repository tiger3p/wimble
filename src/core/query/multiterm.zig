//! Unicode scalar wildcard and bounded optimal-string-alignment edit distance.
const allocation_test_mod = @import("../testing/allocations.zig");
const regex_mod = @import("../text/regex.zig");
const execution_mod = @import("../runtime/execution.zig");
const formats_mod = @import("../storage/formats.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum { prefix, wildcard, fuzzy, range, regex, fuzzy_prefix };
pub const Rewrite = enum {
    constant_score,
    scoring_boolean,
    top_terms_scoring,
    top_terms_blended,
    top_terms_boost,
    pub fn selectsTopTerms(self: Rewrite) bool {
        return switch (self) {
            .top_terms_scoring, .top_terms_blended, .top_terms_boost => true,
            else => false,
        };
    }
};
pub const Query = struct {
    field: u16,
    /// Exact JSON key path for analyzed string postings; text excludes its prefix.
    /// Required for JSON fields and rejected for other field types.
    json_path: ?[]const []const u8 = null,
    kind: Kind,
    text: []const u8 = "",
    upper: []const u8 = "",
    include_lower: bool = true,
    include_upper: bool = true,
    max_edits: u8 = 2,
    transpositions: bool = true,
    max_expansions: usize = 1024,
    max_work: usize = 10_000_000,
    prefix_length: usize = 0,
    lower_unbounded: bool = false,
    upper_unbounded: bool = false,
    rewrite: Rewrite = .constant_score,
    regex_options: regex_mod.Options = .{},
    pub fn isFuzzy(self: Query) bool {
        return self.kind == .fuzzy or self.kind == .fuzzy_prefix;
    }
};
fn runes(arena: Allocator, text: []const u8) ![]u21 {
    const view = std.unicode.Utf8View.init(text) catch return error.InvalidQuery;
    var result: std.ArrayList(u21) = .empty;
    errdefer result.deinit(arena);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| try result.append(arena, cp);
    return result.toOwnedSlice(arena);
}

/// Incremental Unicode NFA / edit-distance state intersected with FST byte paths.
/// Keeps only states along the current traversal path; rejected prefixes are not entered.
pub const Matcher = struct {
    gpa: Allocator,
    query: Query,
    letters: []u21,
    atoms: []Atom,
    frames: std.ArrayList(Frame) = .empty,
    rows: std.ArrayList(u16) = .empty,
    width: usize,
    work: usize = 0,
    rejected: usize = 0,
    prefix_depth: usize = 0,
    regex: ?regex_mod.Engine = null,
    pub const Error = error{ ExternalAnalyzerFailure, OutOfMemory, InvalidQuery, CorruptFile, QueryTooComplex, SearchCancelled };
    const Atom = union(enum) { literal: u21, any: void, star: void };
    const Frame = struct {
        regex_state: u32 = 0,
        fuzzy_sink: bool = false,
        depth: usize = 0,
        chars: usize = 0,
        bytes: [4]u8 = undefined,
        filled: u3 = 0,
        needed: u3 = 0,
        last: ?u21 = null,
        low: std.math.Order = .eq,
        high: std.math.Order = .eq,
    };

    pub fn init(gpa: Allocator, query: Query) Error!Matcher {
        if (query.max_work == 0 or query.max_expansions == 0 or query.text.len > 65536 or query.upper.len > 65536) return error.QueryTooComplex;
        const letters = if (query.kind == .prefix or query.kind == .range) bytes: {
            if (!std.unicode.utf8ValidateSlice(query.text)) return error.InvalidQuery;
            break :bytes @as([]u21, &.{});
        } else try runes(gpa, query.text);
        errdefer gpa.free(letters);
        if (!std.unicode.utf8ValidateSlice(query.upper)) return error.InvalidQuery;
        if (query.isFuzzy() and (query.max_edits > 2 or letters.len > 256)) return error.InvalidQuery;
        var atoms: std.ArrayList(Atom) = .empty;
        errdefer atoms.deinit(gpa);
        if (query.kind == .wildcard) {
            var i: usize = 0;
            while (i < letters.len) : (i += 1) {
                const cp = letters[i];
                if (cp == '\\') {
                    i += 1;
                    if (i == letters.len) return error.InvalidQuery;
                    try atoms.append(gpa, .{ .literal = letters[i] });
                } else if (cp == '*') {
                    if (atoms.items.len == 0 or atoms.items[atoms.items.len - 1] != .star) try atoms.append(gpa, .star);
                } else if (cp == '?') {
                    try atoms.append(gpa, .any);
                } else try atoms.append(gpa, .{ .literal = cp });
            }
        }
        const owned = try atoms.toOwnedSlice(gpa);
        var self = Matcher{ .gpa = gpa, .query = query, .letters = letters, .atoms = owned, .width = if (query.kind == .wildcard) owned.len + 1 else if (query.isFuzzy()) letters.len - @min(query.prefix_length, letters.len) + 1 else 0 };
        errdefer {
            gpa.free(owned);
            self.rows.deinit(gpa);
            self.frames.deinit(gpa);
            if (self.regex) |*engine| engine.deinit();
        }
        if (query.kind == .regex) {
            self.regex = try regex_mod.Engine.init(gpa, query.text, query.regex_options, query.max_work);
            self.work = self.regex.?.work;
        }
        if (query.kind != .prefix) try self.frames.append(gpa, self.rootFrame());
        if (self.width > 0) {
            try self.charge(self.width);
            try self.rows.appendNTimes(gpa, 0, self.width);
            if (query.kind == .wildcard) {
                self.rows.items[0] = 1;
                self.closure(self.rows.items);
            } else for (self.rows.items, 0..) |*v, j| v.* = @intCast(j);
        }
        return self;
    }

    pub fn deinit(self: *Matcher) void {
        if (self.regex) |*engine| engine.deinit();
        self.gpa.free(self.letters);
        self.gpa.free(self.atoms);
        self.rows.deinit(self.gpa);
        self.frames.deinit(self.gpa);
    }
    /// Reuse the compiled language proof; never interpret raw regex syntax here.
    pub fn literalPrefix(self: *Matcher, buffer: []u8) Error![]const u8 {
        if (self.query.kind == .prefix) return self.query.text;
        if (self.regex) |*engine| {
            const prefix = try engine.literalPrefix(buffer);
            self.work = engine.work;
            return prefix;
        }
        var used: usize = 0;
        if (self.query.isFuzzy() and self.query.prefix_length > 0) {
            const count = @min(self.query.prefix_length, self.letters.len);
            for (self.letters[0..count]) |cp| {
                try self.charge(1);
                const size = std.unicode.utf8CodepointSequenceLength(cp) catch return error.InvalidQuery;
                if (size > buffer.len - used) break;
                used += std.unicode.utf8Encode(cp, buffer[used..]) catch return error.InvalidQuery;
            }
            return buffer[0..used];
        }
        if (self.query.kind == .wildcard) for (self.atoms) |atom| {
            try self.charge(1);
            const cp = switch (atom) {
                .literal => |value| value,
                else => break,
            };
            const size = std.unicode.utf8CodepointSequenceLength(cp) catch return error.InvalidQuery;
            if (size > buffer.len - used) break;
            used += std.unicode.utf8Encode(cp, buffer[used..]) catch return error.InvalidQuery;
        };
        return buffer[0..used];
    }
    pub fn enterLiteralPrefix(self: *Matcher, prefix: []const u8) Error!void {
        if (self.query.kind == .prefix) {
            try self.charge(prefix.len);
            self.prefix_depth = prefix.len;
        } else for (prefix) |byte| {
            if (!try self.push(byte)) return error.InvalidQuery;
        }
    }
    pub fn charge(self: *Matcher, units: usize) Error!void {
        try execution_mod.charge(units);
        if (self.regex) |*engine| {
            try engine.charge(units);
            self.work = engine.work;
            return;
        }
        if (units > self.query.max_work - @min(self.work, self.query.max_work)) return error.QueryTooComplex;
        self.work += units;
    }
    fn closure(self: *const Matcher, row: []u16) void {
        for (self.atoms, 0..) |atom, j| if (atom == .star and row[j] != 0) {
            row[j + 1] = 1;
        };
    }
    fn compareByte(order: std.math.Order, position: usize, bound: []const u8, byte: u8) std.math.Order {
        if (order != .eq) return order;
        return if (position == bound.len) .gt else std.math.order(byte, bound[position]);
    }
    pub fn push(self: *Matcher, byte: u8) Error!bool {
        try self.charge(1);
        // Prefix matching needs only depth. No per-byte automaton frame owns
        // state that must be restored when traversal returns to the parent.
        if (self.query.kind == .prefix) {
            if (self.prefix_depth < self.query.text.len and self.query.text[self.prefix_depth] != byte) {
                self.rejected += 1;
                return false;
            }
            self.prefix_depth += 1;
            return true;
        }
        const parent = self.frames.items[self.frames.items.len - 1];
        var frame = parent;
        frame.depth += 1;
        const live = switch (self.query.kind) {
            .prefix => unreachable,
            .range => blk: {
                if (!self.query.lower_unbounded) frame.low = compareByte(parent.low, parent.depth, self.query.text, byte);
                if (!self.query.upper_unbounded) frame.high = compareByte(parent.high, parent.depth, self.query.upper, byte);
                break :blk frame.low != .lt and frame.high != .gt;
            },
            .wildcard, .fuzzy, .fuzzy_prefix, .regex => blk: {
                const cp: u21 = if (frame.filled == 0 and byte < 0x80) byte else utf8: {
                    if (frame.filled == 0) {
                        frame.needed = std.unicode.utf8ByteSequenceLength(byte) catch return error.CorruptFile;
                    } else if (byte & 0xc0 != 0x80) return error.CorruptFile;
                    frame.bytes[frame.filled] = byte;
                    frame.filled += 1;
                    if (frame.filled < frame.needed) break :blk true;
                    const decoded = std.unicode.utf8Decode(frame.bytes[0..frame.needed]) catch return error.CorruptFile;
                    frame.filled = 0;
                    break :utf8 decoded;
                };
                frame.chars += 1;
                frame.last = cp;
                if (self.regex) |*engine| {
                    frame.regex_state = try engine.advance(parent.regex_state, cp);
                    self.work = engine.work;
                    break :blk frame.regex_state != 0;
                }
                break :blk try self.advanceScalar(parent, &frame, cp);
            },
        };
        if (!live) {
            self.rejected += 1;
            return false;
        }
        try self.frames.append(self.gpa, frame);
        return true;
    }

    fn advanceScalar(self: *Matcher, parent: Frame, frame: *Frame, cp: u21) Error!bool {
        const prefix = if (self.query.isFuzzy()) @min(self.query.prefix_length, self.letters.len) else 0;
        if (frame.chars <= prefix) {
            const equal = self.letters[frame.chars - 1] == cp;
            if (equal and frame.chars == prefix and self.query.kind == .fuzzy_prefix and self.width - 1 <= self.query.max_edits) frame.fuzzy_sink = true;
            return equal;
        }
        // Once any complete scalar prefix matches, all UTF-8-valid suffixes qualify.
        // Keep no additional DP rows for that suffix; frames still validate every byte.
        if (self.query.kind == .fuzzy_prefix and parent.fuzzy_sink) return true;
        const row_index = frame.chars - prefix;
        if (self.query.isFuzzy() and row_index > self.width - 1 + self.query.max_edits) return false;
        try self.charge(self.width * 2);
        const needed = (row_index + 1) * self.width;
        if (needed * @sizeOf(u16) > 32 * 1024 * 1024) return error.QueryTooComplex;
        if (self.rows.items.len < needed) try self.rows.appendNTimes(self.gpa, 0, needed - self.rows.items.len);
        const prev = self.rows.items[(row_index - 1) * self.width .. row_index * self.width];
        const row = self.rows.items[row_index * self.width .. needed];
        if (self.query.kind == .wildcard) {
            @memset(row, 0);
            for (self.atoms, 0..) |atom, j| {
                if (prev[j] == 0) continue;
                switch (atom) {
                    .star => row[j] = 1,
                    .any => row[j + 1] = 1,
                    .literal => |want| if (cp == want) {
                        row[j + 1] = 1;
                    },
                }
            }
            self.closure(row);
            for (row) |v| if (v != 0) return true;
            return false;
        }
        row[0] = @intCast(row_index);
        var minimum = row[0];
        const suffix = self.letters[prefix..];
        for (suffix, 1..) |want, j| {
            var value = @min(@min(row[j - 1] + 1, prev[j] + 1), prev[j - 1] + @as(u16, @intFromBool(cp != want)));
            if (self.query.transpositions and row_index > 1 and j > 1 and cp == suffix[j - 2] and parent.last == want) {
                value = @min(value, self.rows.items[(row_index - 2) * self.width + j - 2] + 1);
            }
            row[j] = value;
            minimum = @min(minimum, value);
        }
        if (self.query.kind == .fuzzy_prefix and row[self.width - 1] <= self.query.max_edits) frame.fuzzy_sink = true;
        if (minimum <= self.query.max_edits) return true;
        // Conservatively preserve a possible next-character transposition.
        if (self.query.transpositions) for (prev) |v| if (v + 1 <= self.query.max_edits) return true;
        return false;
    }

    /// When only one exact next ASCII byte can keep the automaton alive (e.g.
    /// prefix matching, exact fuzzy prefix, or post-edit fuzzy with 0 edits
    /// remaining), return that byte so `FstReader.Iterator.nextFiltered` can
    /// binary-search the sorted arc table directly instead of scanning all
    /// dead sibling arcs (`ZS-437`).
    pub inline fn exactNextByte(self: *const Matcher) ?u8 {
        if (self.query.kind == .prefix) {
            if (self.prefix_depth < self.query.text.len) return self.query.text[self.prefix_depth];
            return null;
        }
        if (self.query.kind != .fuzzy) return null;
        const frame = self.frames.items[self.frames.items.len - 1];
        if (frame.filled != 0) return null;
        const prefix = @min(self.query.prefix_length, self.letters.len);
        if (frame.chars < prefix) {
            const want = self.letters[frame.chars];
            return if (want < 0x80) @intCast(want) else null;
        }
        const row_index = frame.chars - prefix;
        const max_edits: u16 = self.query.max_edits;
        const row = self.rows.items[row_index * self.width .. (row_index + 1) * self.width];
        // If any cell in `row` has `< max_edits`, we still have edits left (any byte can survive).
        // If `transpositions` is on and any cell in `prev` has `< max_edits`, a transposition
        // on the next character could still reduce cost below `max_edits`.
        if (self.query.transpositions and row_index > 0) {
            const prev = self.rows.items[(row_index - 1) * self.width .. row_index * self.width];
            for (prev) |v| if (v < max_edits) return null;
        }
        var unique_byte: ?u8 = null;
        const suffix = self.letters[prefix..];
        for (row, 0..) |v, j| {
            if (v < max_edits) return null;
            if (v == max_edits and j < suffix.len) {
                const want = suffix[j];
                if (want >= 0x80) return null;
                const b: u8 = @intCast(want);
                if (unique_byte) |ub| {
                    if (ub != b) return null;
                } else {
                    unique_byte = b;
                }
            }
        }
        return unique_byte;
    }
    /// Positive distance weight, independent of term length and rewrite policy.
    /// Fuzzy-prefix acceptance keeps a unit weight after entering its suffix sink.
    pub fn boost(self: *const Matcher) f32 {
        if (self.query.kind != .fuzzy) return 1;
        const frame = self.frames.items[self.frames.items.len - 1];
        const prefix = @min(self.query.prefix_length, self.letters.len);
        const distance = self.rows.items[(frame.chars - prefix) * self.width + self.width - 1];
        return 1 / (1 + @as(f32, @floatFromInt(distance)));
    }
    fn rootFrame(self: *const Matcher) Frame {
        return .{ .regex_state = if (self.regex) |engine| engine.root else 0, .fuzzy_sink = self.query.kind == .fuzzy_prefix and @min(self.query.prefix_length, self.letters.len) == 0 and self.letters.len <= self.query.max_edits };
    }
    /// Reuse compiled states and the cumulative work budget across segment FSTs.
    pub fn resetPath(self: *Matcher) void {
        if (self.query.kind == .prefix) {
            self.prefix_depth = 0;
            return;
        }
        self.frames.shrinkRetainingCapacity(1);
        self.frames.items[0] = self.rootFrame();
    }
    pub fn pop(self: *Matcher) void {
        if (self.query.kind == .prefix) {
            self.prefix_depth -= 1;
            return;
        }
        _ = self.frames.pop();
    }
    pub fn accept(self: *Matcher) bool {
        if (self.query.kind == .prefix) return self.prefix_depth >= self.query.text.len;
        const frame = self.frames.items[self.frames.items.len - 1];
        return switch (self.query.kind) {
            .prefix => unreachable,
            .range => blk: {
                const low = if (frame.low == .eq and frame.depth < self.query.text.len) std.math.Order.lt else frame.low;
                const high = if (frame.high == .eq and frame.depth < self.query.upper.len) std.math.Order.lt else frame.high;
                break :blk (self.query.lower_unbounded or low == .gt or (low == .eq and self.query.include_lower)) and
                    (self.query.upper_unbounded or high == .lt or (high == .eq and self.query.include_upper));
            },
            .regex => frame.filled == 0 and self.regex.?.accept(frame.regex_state),
            .wildcard => frame.filled == 0 and self.rows.items[frame.chars * self.width + self.width - 1] != 0,
            .fuzzy, .fuzzy_prefix => blk: {
                const prefix = @min(self.query.prefix_length, self.letters.len);
                if (frame.filled != 0 or frame.chars < prefix) break :blk false;
                if (self.query.kind == .fuzzy_prefix and frame.fuzzy_sink) break :blk true;
                const distance = self.rows.items[(frame.chars - prefix) * self.width + self.width - 1];
                break :blk distance <= self.query.max_edits;
            },
        };
    }
};

fn matches(arena: Allocator, q: Query, text: []const u8) !bool {
    switch (q.kind) {
        .regex => {
            var engine = try regex_mod.Engine.init(arena, q.text, q.regex_options, q.max_work);
            defer engine.deinit();
            var state = engine.root;
            const view = std.unicode.Utf8View.init(text) catch return error.InvalidQuery;
            var it = view.iterator();
            while (it.nextCodepoint()) |cp| state = try engine.advance(state, cp);
            return engine.accept(state);
        },
        .prefix => return std.mem.startsWith(u8, text, q.text),
        .range => {
            const low = std.mem.order(u8, text, q.text);
            const high = std.mem.order(u8, text, q.upper);
            return (q.lower_unbounded or low == .gt or (low == .eq and q.include_lower)) and (q.upper_unbounded or high == .lt or (high == .eq and q.include_upper));
        },
        .wildcard => {
            const pat = try runes(arena, q.text);
            const chars = try runes(arena, text);
            var prev = try arena.alloc(bool, chars.len + 1);
            var next = try arena.alloc(bool, chars.len + 1);
            @memset(prev, false);
            prev[0] = true;
            var i: usize = 0;
            while (i < pat.len) : (i += 1) {
                @memset(next, false);
                var cp = pat[i];
                var escaped = false;
                if (cp == '\\') {
                    i += 1;
                    if (i == pat.len) return error.InvalidQuery;
                    cp = pat[i];
                    escaped = true;
                }
                if (cp == '*' and !escaped) {
                    next[0] = prev[0];
                    for (chars, 0..) |_, j| next[j + 1] = prev[j + 1] or next[j];
                } else {
                    for (chars, 0..) |c, j| next[j + 1] = prev[j] and (cp == c or (cp == '?' and !escaped));
                }
                std.mem.swap([]bool, &prev, &next);
            }
            return prev[chars.len];
        },
        .fuzzy, .fuzzy_prefix => {
            if (q.max_edits > 2) return error.InvalidQuery;
            const full_a = try runes(arena, q.text);
            if (full_a.len > 256) return error.QueryTooComplex;
            const full_b = try runes(arena, text);
            const prefix = @min(q.prefix_length, full_a.len);
            if (full_b.len < prefix or !std.mem.eql(u21, full_a[0..prefix], full_b[0..prefix])) return false;
            const a = full_a[prefix..];
            // An accepting prefix cannot need more than query length + max_edits.
            const suffix_b = full_b[prefix..];
            const b = if (q.kind == .fuzzy_prefix) suffix_b[0..@min(suffix_b.len, a.len + q.max_edits)] else suffix_b;
            if (q.kind == .fuzzy and @max(a.len, b.len) - @min(a.len, b.len) > q.max_edits) return false;
            const width = b.len + 1;
            const table = try arena.alloc(u16, (a.len + 1) * width);
            for (0..a.len + 1) |i| table[i * width] = @intCast(i);
            for (0..b.len + 1) |j| table[j] = @intCast(j);
            for (a, 1..) |ac, i| for (b, 1..) |bc, j| {
                var value = @min(@min(table[(i - 1) * width + j] + 1, table[i * width + j - 1] + 1), table[(i - 1) * width + j - 1] + @as(u16, @intFromBool(ac != bc)));
                if (q.transpositions and i > 1 and j > 1 and ac == b[j - 2] and a[i - 2] == bc) value = @min(value, table[(i - 2) * width + j - 2] + 1);
                table[i * width + j] = value;
            };
            if (q.kind == .fuzzy_prefix) {
                for (0..b.len + 1) |j| if (table[a.len * width + j] <= q.max_edits) return true;
                return false;
            }
            const distance = table[a.len * width + b.len];
            return distance <= q.max_edits;
        },
    }
}

test "Unicode wildcard, escaping and transposition semantics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(try matches(a, .{ .field = 0, .kind = .wildcard, .text = "한?어" }, "한국어"));
    try std.testing.expect(!try matches(a, .{ .field = 0, .kind = .wildcard, .text = "한?어" }, "한국국어"));
    try std.testing.expect(try matches(a, .{ .field = 0, .kind = .wildcard, .text = "a\\*b" }, "a*b"));
    try std.testing.expect(try matches(a, .{ .field = 0, .kind = .fuzzy, .text = "alpha", .max_edits = 1 }, "alhpa"));
    try std.testing.expect(!try matches(a, .{ .field = 0, .kind = .fuzzy, .text = "alpha", .max_edits = 1, .transpositions = false }, "alhpa"));
}

test "incremental FST matching agrees with independent DP and prunes prefixes" {
    const formats = formats_mod;
    const gpa = std.testing.allocator;
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    const a = storage.allocator();
    var terms: std.ArrayList([]const u8) = .empty;
    try terms.append(a, "");
    var begin: usize = 0;
    for (0..4) |_| {
        const end = terms.items.len;
        for (begin..end) |i| for ([_][]const u8{ "a", "b", "가", "*" }) |letter| {
            try terms.append(a, try std.mem.concat(a, u8, &.{ terms.items[i], letter }));
        };
        begin = end;
    }
    std.mem.sort([]const u8, terms.items, {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.less);
    var fst = formats.FstBuilder.init(gpa);
    defer fst.deinit();
    for (terms.items, 0..) |text, i| try fst.add(text, i);
    try fst.finish();
    const reader = try formats.FstReader.init(fst.bytes(), terms.items.len);
    for ([_][]const u8{ "", "a", "ab", "aba", "a가", "가a", "*", "?", "a*", "*a", "a?*b", "*가?", "a\\*", "**a**" }) |pattern| {
        for ([_]Kind{ .prefix, .wildcard, .fuzzy, .range, .fuzzy_prefix }) |kind| for (0..3) |edits| for ([_]bool{ false, true }) |transpositions| for (0..3) |prefix| {
            const q = Query{ .field = 0, .kind = kind, .text = pattern, .upper = "가b", .max_edits = @intCast(edits), .transpositions = transpositions, .prefix_length = prefix };
            var matcher = try Matcher.init(gpa, q);
            defer matcher.deinit();
            var it = reader.iterate(gpa);
            defer it.deinit();
            var prefix_buffer: [7]u8 = undefined;
            const literal = try matcher.literalPrefix(prefix_buffer[0 .. (edits + prefix * 2) % 8]);
            if (kind == .prefix or literal.len != 0) {
                try matcher.enterLiteralPrefix(literal);
                try it.seekPrefixParts(&.{literal});
            }
            var oracle = std.heap.ArenaAllocator.init(gpa);
            defer oracle.deinit();
            for (terms.items, 0..) |text, index| {
                if (!try matches(oracle.allocator(), q, text)) continue;
                const got = (try it.nextFiltered(&matcher)) orelse return error.MissingMatch;
                try std.testing.expectEqualStrings(text, got.term);
                try std.testing.expectEqual(@as(u64, @intCast(index)), got.output);
            }
            try std.testing.expect(try it.nextFiltered(&matcher) == null);
        };
    }
    var larger = formats.FstBuilder.init(gpa);
    defer larger.deinit();
    var buf: [32]u8 = undefined;
    for (0..5000) |i| try larger.add(try std.fmt.bufPrint(&buf, "term{d:0>5}", .{i}), i);
    try larger.finish();
    const big = try formats.FstReader.init(larger.bytes(), 5000);
    var it = big.iterate(gpa);
    defer it.deinit();
    var matcher = try Matcher.init(gpa, .{ .field = 0, .kind = .prefix, .text = "term04999" });
    defer matcher.deinit();
    try std.testing.expectEqualStrings("term04999", (try it.nextFiltered(&matcher)).?.term);
    try std.testing.expect(try it.nextFiltered(&matcher) == null);
    try std.testing.expect(matcher.work < 100);
    var limited = try Matcher.init(gpa, .{ .field = 0, .kind = .wildcard, .text = "*", .max_work = 5 });
    defer limited.deinit();
    var costly = big.iterate(gpa);
    defer costly.deinit();
    try std.testing.expectError(error.QueryTooComplex, costly.nextFiltered(&limited));
}

fn allocatedIntersection(gpa: Allocator) !void {
    const formats = formats_mod;
    var fst = formats.FstBuilder.init(gpa);
    defer fst.deinit();
    try fst.add("", 0);
    try fst.add("alpha", 1);
    try fst.add("alpine", 2);
    try fst.add("한국어", 3);
    try fst.finish();
    const reader = try formats.FstReader.init(fst.bytes(), 4);
    var matcher = try Matcher.init(gpa, .{ .field = 0, .kind = .wildcard, .text = "al*?" });
    defer matcher.deinit();
    var it = reader.iterate(gpa);
    defer it.deinit();
    var prefix_buffer: [256]u8 = undefined;
    const literal = try matcher.literalPrefix(&prefix_buffer);
    try matcher.enterLiteralPrefix(literal);
    try it.seekPrefixParts(&.{literal});
    var count: usize = 0;
    while (try it.nextFiltered(&matcher)) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "FST builder matcher and traversal release all ownership on allocation failure" {
    try allocation_test_mod.checkAllFailures(std.testing.allocator, allocatedIntersection, .{});
}

test "regex FST pruning, shared segment states, long UTF8 paths and explicit work failure" {
    const formats = formats_mod;
    const a = std.testing.allocator;
    var fst = formats.FstBuilder.init(a);
    defer fst.deinit();
    var buf: [64]u8 = undefined;
    for (0..5000) |i| try fst.add(try std.fmt.bufPrint(&buf, "term{d:0>5}", .{i}), i);
    try fst.finish();
    const reader = try formats.FstReader.init(fst.bytes(), 5000);
    var matcher = try Matcher.init(a, .{ .field = 0, .kind = .regex, .text = "term0499[89]" });
    defer matcher.deinit();
    for (0..2) |segment| {
        matcher.resetPath();
        var it = reader.iterate(a);
        defer it.deinit();
        var prefix_buffer: [256]u8 = undefined;
        const literal = try matcher.literalPrefix(prefix_buffer[0..if (segment == 0) @as(usize, 0) else prefix_buffer.len]);
        try matcher.enterLiteralPrefix(literal);
        try it.seekPrefixParts(&.{literal});
        try std.testing.expectEqualStrings("term04998", (try it.nextFiltered(&matcher)).?.term);
        try std.testing.expectEqualStrings("term04999", (try it.nextFiltered(&matcher)).?.term);
        try std.testing.expect(try it.nextFiltered(&matcher) == null);
    }
    try std.testing.expect(matcher.rejected > 0);
    try std.testing.expect(matcher.work < 1000);
    var unicode = try Matcher.init(a, .{ .field = 0, .kind = .regex, .text = "(가|😀)+" });
    defer unicode.deinit();
    for (0..2000) |_| for ("가😀") |byte| try std.testing.expect(try unicode.push(byte));
    try std.testing.expect(unicode.accept());
    for (0..14000) |_| unicode.pop();
    try std.testing.expect(!unicode.accept());
    try std.testing.expectError(error.CorruptFile, unicode.push(0xff));
    var limited = try Matcher.init(a, .{ .field = 0, .kind = .regex, .text = ".*", .max_work = 60 });
    defer limited.deinit();
    var it = reader.iterate(a);
    defer it.deinit();
    var failed = false;
    while (true) {
        const entry = it.nextFiltered(&limited) catch |err| {
            try std.testing.expectEqual(error.QueryTooComplex, err);
            failed = true;
            break;
        };
        if (entry == null) break;
    }
    try std.testing.expect(failed);
}
fn allocatedRegexIntersection(a: Allocator) !void {
    var matcher = try Matcher.init(a, .{ .field = 0, .kind = .regex, .text = "([a-b]|😀)+&~(.*bb.*)" });
    defer matcher.deinit();
    for ("a😀ab") |byte| if (!try matcher.push(byte)) return error.MissingMatch;
    if (!matcher.accept()) return error.MissingMatch;
    for (0.."a😀ab".len) |_| matcher.pop();
    matcher.resetPath();
}
test "regex incremental FST states release all allocations on failures" {
    try allocation_test_mod.checkAllFailures(std.testing.allocator, allocatedRegexIntersection, .{});
}

test "fuzzy boost uses positive Unicode edit distance with exact prefix and transpositions" {
    const Case = struct { query: []const u8, word: []const u8, edits: u8, prefix: usize, transpose: bool = true, boost: f32 };
    for ([_]Case{
        .{ .query = "alpha", .word = "alhpa", .edits = 1, .prefix = 0, .boost = 0.5 },
        .{ .query = "abcd", .word = "ab", .edits = 2, .prefix = 0, .boost = @as(f32, 1) / 3 },
        .{ .query = "a", .word = "abc", .edits = 2, .prefix = 0, .boost = @as(f32, 1) / 3 },
        .{ .query = "", .word = "ab", .edits = 2, .prefix = 0, .boost = @as(f32, 1) / 3 },
        .{ .query = "", .word = "", .edits = 0, .prefix = 0, .boost = 1 },
        .{ .query = "abcd", .word = "abdc", .edits = 1, .prefix = 2, .boost = 0.5 },
        .{ .query = "abcd", .word = "abdc", .edits = 2, .prefix = 2, .transpose = false, .boost = @as(f32, 1) / 3 },
        .{ .query = "한국어", .word = "한가어", .edits = 1, .prefix = 1, .boost = 0.5 },
        .{ .query = "😀a", .word = "😀b", .edits = 1, .prefix = 1, .boost = 0.5 },
    }) |case| {
        var matcher = try Matcher.init(std.testing.allocator, .{ .field = 0, .kind = .fuzzy, .text = case.query, .max_edits = case.edits, .prefix_length = case.prefix, .transpositions = case.transpose });
        defer matcher.deinit();
        for (case.word) |byte| try std.testing.expect(try matcher.push(byte));
        try std.testing.expect(matcher.accept());
        try std.testing.expectEqual(case.boost, matcher.boost());
    }
}

test "fuzzy prefix sink preserves UTF8 validity and bounded rows across long tails and reset" {
    const a = std.testing.allocator;
    var matcher = try Matcher.init(a, .{ .field = 0, .kind = .fuzzy_prefix, .text = "alpha", .max_edits = 1 });
    defer matcher.deinit();
    for ("alhpa") |byte| try std.testing.expect(try matcher.push(byte));
    try std.testing.expect(matcher.accept());
    try std.testing.expectEqual(@as(f32, 1), matcher.boost());
    const rows = matcher.rows.items.len;
    for (0..32760) |_| try std.testing.expect(try matcher.push('z'));
    try std.testing.expect(matcher.accept());
    try std.testing.expectEqual(rows, matcher.rows.items.len);
    try std.testing.expect(matcher.work < 33000);
    // Accepting a prefix must still reject malformed UTF8 and partial scalars.
    try std.testing.expectError(error.CorruptFile, matcher.push(0xff));
    try std.testing.expect(try matcher.push(0xea));
    try std.testing.expect(!matcher.accept());
    try std.testing.expectError(error.CorruptFile, matcher.push('a'));
    matcher.resetPath();
    try std.testing.expect(!matcher.accept());
    try std.testing.expect(!try matcher.push('z') or !matcher.accept());
    matcher.resetPath();
    for ("alpha") |byte| try std.testing.expect(try matcher.push(byte));
    try std.testing.expect(matcher.accept());
    var empty = try Matcher.init(a, .{ .field = 0, .kind = .fuzzy_prefix, .text = "", .prefix_length = 20, .max_edits = 0 });
    defer empty.deinit();
    try std.testing.expect(empty.accept());
    for ("한국어") |byte| try std.testing.expect(try empty.push(byte));
    try std.testing.expect(empty.accept());
    try std.testing.expectEqual(@as(usize, 1), empty.rows.items.len);
    var limited = try Matcher.init(a, .{ .field = 0, .kind = .fuzzy_prefix, .text = "", .max_work = 3 });
    defer limited.deinit();
    try std.testing.expect(try limited.push('a'));
    try std.testing.expect(try limited.push('b'));
    try std.testing.expectError(error.QueryTooComplex, limited.push('c'));
}
