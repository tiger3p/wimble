//! Bounded Unicode regular-language derivatives. The immutable, hash-consed DAG
//! and cached transitions form a lazy DFA; no backtracking or per-term parsing.

const allocation_test_mod = @import("../testing/allocations.zig");
const analyzer_mod = @import("../analysis/analyzer.zig");
const unicode_data_mod = @import("data/unicode_core_data.zig");
const execution_mod = @import("../runtime/execution.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Error = error{ ExternalAnalyzerFailure, OutOfMemory, InvalidQuery, QueryTooComplex, SearchCancelled };
pub const Flags = packed struct(u8) {
    intersection: bool = true,
    complement: bool = true,
    empty: bool = true,
    any_string: bool = true,
    named: bool = true,
    interval: bool = true,
    reserved: u2 = 0,
    pub const none: Flags = @bitCast(@as(u8, 0));
};
/// Named expressions describe independent languages (ALL syntax, case sensitive).
pub const Named = struct { name: []const u8, expression: []const u8 };
pub const Options = struct {
    normalization_provider: ?analyzer_mod.Normalizer = null,
    normalization_chain: ?analyzer_mod.Chain = null,
    flags: Flags = .{},
    /// ASCII folding for search; Unicode simple folding for capture replacement.
    ascii_case_insensitive: bool = false,
    named: []const Named = &.{},
    max_nodes: usize = 10000,
    max_states: usize = 10000,
    max_memory: usize = 32 * 1024 * 1024,
};
const Id = u32;
const Range = unicode_data_mod.Range;
const Tag = enum(u8) { empty, epsilon, full, chars, cat, alt, intersection, star, complement, start, end, word_boundary, non_word_boundary, context, start_line, end_line, capture };
const Node = struct { tag: Tag, nullable: bool, ids: []const Id = &.{}, ranges: []const Range = &.{} };
const Transition = struct { state: Id, scalar: u32, context: u8 };
// Even pdq sort reserves partition scratch. Most regex canonical lists contain
// only a few items; insertion sort avoids that cost without changing their set.
fn sortCanonical(comptime T: type, items: []T, comptime less: fn (void, T, T) bool) void {
    if (items.len <= 16) {
        std.sort.insertion(T, items, {}, less);
    } else {
        std.mem.sortUnstable(T, items, {}, less);
    }
}

const NodeKey = struct {
    tag: Tag,
    ids: []const Id,
    ranges: []const Range,
    const Context = struct {
        pub fn hash(_: @This(), key: NodeKey) u64 {
            var h = std.hash.Wyhash.init(@backingInt(key.tag));
            std.hash.autoHash(&h, key.ids.len);
            h.update(std.mem.sliceAsBytes(key.ids));
            for (key.ranges) |r| {
                std.hash.autoHash(&h, r.lo);
                std.hash.autoHash(&h, r.hi);
            }
            return h.final();
        }
        pub fn eql(_: @This(), a: NodeKey, b: NodeKey) bool {
            if (a.tag != b.tag or !std.mem.eql(Id, a.ids, b.ids) or a.ranges.len != b.ranges.len) return false;
            for (a.ranges, b.ranges) |x, y| if (x.lo != y.lo or x.hi != y.hi) return false;
            return true;
        }
    };
};

// Account every live engine allocation, including hash-table capacity, scratch
// arrays and arena chunks. Exceeding this cap is distinguishable from genuine OOM.
const Memory = struct {
    parent: Allocator,
    limit: usize,
    used: usize = 0,
    exceeded: bool = false,
    fn allocator(self: *Memory) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn allowed(self: *Memory, size: usize) bool {
        if (size > self.limit - self.used) {
            self.exceeded = true;
            return false;
        }
        return true;
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        if (!self.allowed(len)) return null;
        const ptr = self.parent.rawAlloc(len, alignment, ra) orelse return null;
        self.used += len;
        return ptr;
    }
    fn resize(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        if (len > bytes.len and !self.allowed(len - bytes.len)) return false;
        if (!self.parent.rawResize(bytes, alignment, len, ra)) return false;
        self.used = self.used - bytes.len + len;
        return true;
    }
    fn remap(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        if (len > bytes.len and !self.allowed(len - bytes.len)) return null;
        const ptr = self.parent.rawRemap(bytes, alignment, len, ra) orelse return null;
        self.used = self.used - bytes.len + len;
        return ptr;
    }
    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(bytes, alignment, ra);
        self.used -= bytes.len;
    }
};

pub const Engine = struct {
    memory: *Memory,
    arena: std.heap.ArenaAllocator,
    nodes: std.ArrayList(Node) = .empty,
    interned: std.HashMapUnmanaged(NodeKey, Id, NodeKey.Context, 80) = .empty,
    transitions: std.AutoHashMapUnmanaged(Transition, Id) = .empty,
    states: std.AutoHashMapUnmanaged(Id, void) = .empty,
    boundaries: std.ArrayList(u32) = .empty,
    names: std.StringHashMapUnmanaged(Id) = .empty,
    options: Options,
    root: Id = 0,
    assertions: bool = false,
    word_class: Id = 0,
    unicode_assertions: bool = false,
    captures: std.StringHashMapUnmanaged(u32) = .empty,
    capture_mode: bool = false,
    capture_count: u32 = 0,
    boundary_context: u8 = 0,
    work: usize = 0,
    max_work: usize,
    pub fn init(gpa: Allocator, expression: []const u8, options: Options, max_work: usize) Error!Engine {
        return initMode(gpa, expression, options, max_work, false);
    }
    /// Ordered capture AST for regex_capture.Matcher; pure DFA init stays unchanged.
    pub fn initCaptures(gpa: Allocator, expression: []const u8, options: Options, max_work: usize) Error!Engine {
        if (options.normalization_chain != null or options.normalization_provider != null) return error.InvalidQuery;
        return initMode(gpa, expression, options, max_work, true);
    }
    fn initMode(gpa: Allocator, expression: []const u8, options: Options, max_work: usize, capture_mode: bool) Error!Engine {
        if (max_work == 0 or options.max_nodes < 3 or options.max_nodes > 1_000_000 or options.max_states == 0 or options.max_states > 1_000_000 or options.max_memory == 0 or options.max_memory > 32 * 1024 * 1024 or expression.len > 65536 or options.named.len > 1024) return error.QueryTooComplex;
        if (options.flags.reserved != 0 or !std.unicode.utf8ValidateSlice(expression)) return error.InvalidQuery;
        const memory = try gpa.create(Memory);
        memory.* = .{ .parent = gpa, .limit = options.max_memory };
        var self = Engine{ .memory = memory, .arena = std.heap.ArenaAllocator.init(memory.allocator()), .options = options, .max_work = max_work, .capture_mode = capture_mode };
        errdefer self.deinit();
        self.build(expression) catch |err| return self.translate(err);
        return self;
    }
    fn translate(self: *const Engine, err: Error) Error {
        return if (err == error.OutOfMemory and self.memory.exceeded) error.QueryTooComplex else err;
    }
    fn build(self: *Engine, expression: []const u8) Error!void {
        for (self.options.named, 0..) |entry, i| {
            try self.charge(entry.name.len + entry.expression.len + 1);
            if (entry.name.len == 0 or entry.expression.len > 65536 or !std.unicode.utf8ValidateSlice(entry.name) or !std.unicode.utf8ValidateSlice(entry.expression) or std.mem.indexOfAny(u8, entry.name, "<->") != null) return error.InvalidQuery;
            for (self.options.named[0..i]) |other| {
                try self.charge(@min(other.name.len, entry.name.len) + 1);
                if (std.mem.eql(u8, other.name, entry.name)) return error.InvalidQuery;
            }
        }
        // Options survive the caller's input storage. Keep even metadata owned so
        // the engine never exposes dangling chain or named-expression slices.
        const owned = self.arena.allocator();
        const names = try owned.dupe(Named, self.options.named);
        for (names) |*entry| {
            entry.name = try owned.dupe(u8, entry.name);
            entry.expression = try owned.dupe(u8, entry.expression);
        }
        self.options.named = names;
        if (self.options.normalization_provider) |n| self.options.normalization_provider = try n.clone(owned);
        if (self.options.normalization_chain) |*chain| {
            try self.charge(chain.filters.len + 1);
            chain.* = try chain.clone(owned);
        }
        _ = try self.intern(.empty, &.{}, &.{});
        _ = try self.intern(.epsilon, &.{}, &.{});
        _ = try self.intern(.full, &.{}, &.{});
        var name_stack: [64][]const u8 = undefined;
        var p = Parser{ .engine = self, .text = expression, .flags = if (self.capture_mode) .none else self.options.flags, .fold = self.options.ascii_case_insensitive, .name_stack = &name_stack };
        self.root = try p.parse();
        if (self.assertions) self.root = try self.intern(.context, &.{ self.root, 1 }, &.{});
        const a = self.memory.allocator();
        try self.boundaries.append(a, 0);
        try self.boundaries.append(a, 0x110000);
        for (self.nodes.items) |node| for (node.ranges) |range| {
            try self.boundaries.append(a, range.lo);
            try self.boundaries.append(a, range.hi + 1);
        };
        sortCanonical(u32, self.boundaries.items, std.sort.asc(u32));
        var used: usize = 0;
        for (self.boundaries.items) |value| {
            if (used == 0 or self.boundaries.items[used - 1] != value) {
                self.boundaries.items[used] = value;
                used += 1;
            }
        }
        self.boundaries.shrinkRetainingCapacity(used);
        try self.states.put(a, self.root, {});
    }
    pub fn deinit(self: *Engine) void {
        const a = self.memory.allocator();
        self.names.deinit(a);
        self.captures.deinit(a);
        self.states.deinit(a);
        self.boundaries.deinit(a);
        self.transitions.deinit(a);
        self.interned.deinit(a);
        self.nodes.deinit(a);
        self.arena.deinit();
        const parent = self.memory.parent;
        std.debug.assert(self.memory.used == 0);
        parent.destroy(self.memory);
    }
    pub fn charge(self: *Engine, units: usize) Error!void {
        try execution_mod.charge(units);
        if (units > self.max_work - self.work) return error.QueryTooComplex;
        self.work += units;
    }
    pub fn accept(self: *const Engine, state: Id) bool {
        return self.nodes.items[state].nullable;
    }
    /// A conservative prefix of every accepted string, after parsing/folding.
    /// Buffer exhaustion only shortens the seek; it never limits the language.
    pub fn literalPrefix(self: *Engine, buffer: []u8) Error![]const u8 {
        var used: usize = 0;
        _ = try self.appendLiteralPrefix(self.root, buffer, &used, 0);
        return buffer[0..used];
    }
    fn appendLiteralPrefix(self: *Engine, id: Id, buffer: []u8, used: *usize, depth: usize) Error!bool {
        try self.charge(1);
        if (depth > 128) return false;
        const node = self.nodes.items[id];
        switch (node.tag) {
            .epsilon => return true,
            .chars => {
                if (node.ranges.len != 1 or node.ranges[0].lo != node.ranges[0].hi) return false;
                const cp: u21 = @intCast(node.ranges[0].lo);
                const size = std.unicode.utf8CodepointSequenceLength(cp) catch return false;
                if (size > buffer.len - used.*) return false;
                used.* += std.unicode.utf8Encode(cp, buffer[used.*..]) catch return false;
                return true;
            },
            .cat => {
                for (node.ids) |child| if (!try self.appendLiteralPrefix(child, buffer, used, depth + 1)) return false;
                return true;
            },
            else => return false,
        }
    }
    pub fn advance(self: *Engine, state: Id, cp: u21) Error!Id {
        if (state >= self.nodes.items.len or cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) return error.InvalidQuery;
        return self.advanceInternal(state, cp) catch |err| self.translate(err);
    }
    fn advanceInternal(self: *Engine, state: Id, cp: u21) Error!Id {
        const wrapper = self.nodes.items[state];
        const raw = if (wrapper.tag == .context) wrapper.ids[0] else state;
        const previous: u8 = if (wrapper.tag == .context) @intCast(wrapper.ids[1]) else 0;
        const word = if (self.unicode_assertions) try self.characterContains(self.word_class, cp) else false;
        self.boundary_context = previous | (if (word) @as(u8, 8) else 0) | (if (cp == '\n') @as(u8, 16) else 0);
        // Only original character-set endpoints can distinguish transitions.
        var lo: usize = 0;
        var hi = self.boundaries.items.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.boundaries.items[mid] <= cp) lo = mid else hi = mid;
        }
        const derived = try self.derivative(raw, self.boundaries.items[lo], 0);
        const previous_flags = (if (word) @as(u32, 2) else 0) | (if (cp == '\n') @as(u32, 4) else 0);
        const next = if (self.assertions and derived != 0) try self.intern(.context, &.{ derived, previous_flags }, &.{}) else derived;
        if (!self.states.contains(next)) {
            if (self.states.count() >= self.options.max_states) return error.QueryTooComplex;
            try self.states.put(self.memory.allocator(), next, {});
        }
        return next;
    }
    fn intern(self: *Engine, tag: Tag, ids: []const Id, ranges: []const Range) Error!Id {
        try self.charge(1 + ids.len + ranges.len);
        const a = self.memory.allocator();
        // Probe with borrowed structural data. Only new nodes need owned slices;
        // repeated derivatives allocate neither a serialized key nor a copy.
        if (self.interned.get(.{ .tag = tag, .ids = ids, .ranges = ranges })) |id| return id;
        if (self.nodes.items.len >= self.options.max_nodes) return error.QueryTooComplex;
        const id: Id = @intCast(self.nodes.items.len);
        const nullable = switch (tag) {
            .start, .end, .word_boundary, .non_word_boundary, .start_line, .end_line => false,
            .context => try self.nullableAt(ids[0], @as(u8, @intCast(ids[1])) | 32, 0),
            .capture => self.nodes.items[ids[0]].nullable,
            .empty, .chars => false,
            .epsilon, .full => true,
            .star => if (ids.len == 3) self.nodes.items[ids[0]].nullable else true,
            .complement => !self.nodes.items[ids[0]].nullable,
            .alt => blk: {
                for (ids) |child| if (self.nodes.items[child].nullable) break :blk true;
                break :blk false;
            },
            .cat, .intersection => blk: {
                for (ids) |child| if (!self.nodes.items[child].nullable) break :blk false;
                break :blk true;
            },
        };
        const owned = self.arena.allocator();
        try self.interned.ensureUnusedCapacity(a, 1);
        const node = Node{ .tag = tag, .nullable = nullable, .ids = try owned.dupe(Id, ids), .ranges = try owned.dupe(Range, ranges) };
        try self.nodes.append(a, node);
        self.interned.putAssumeCapacity(.{ .tag = tag, .ids = node.ids, .ranges = node.ranges }, id);
        return id;
    }
    fn join(self: *Engine, tag: Tag, source: []const Id) Error!Id {
        const a = self.memory.allocator();
        var ids: std.ArrayList(Id) = .empty;
        defer ids.deinit(a);
        for (source) |id| {
            try self.charge(1);
            if ((tag == .cat or tag == .intersection) and id == 0) return 0;
            if (tag == .alt and id == 2) return 2;
            if ((tag == .cat and id == 1) or (tag == .alt and id == 0) or (tag == .intersection and id == 2)) continue;
            const node = self.nodes.items[id];
            if (node.tag == tag) {
                try self.charge(node.ids.len);
                try ids.appendSlice(a, node.ids);
            } else try ids.append(a, id);
        }
        if (tag != .cat and !(self.capture_mode and tag == .alt)) {
            try self.charge(ids.items.len * (1 + std.math.log2_int(usize, @max(@as(usize, 1), ids.items.len))));
            // Canonical IDs are a set; equal IDs are removed below. Avoid the
            // stable sort's 512-entry scratch buffer on every derivative.
            sortCanonical(Id, ids.items, std.sort.asc(Id));
            var used: usize = 0;
            for (ids.items) |id| if (used == 0 or ids.items[used - 1] != id) {
                ids.items[used] = id;
                used += 1;
            };
            ids.shrinkRetainingCapacity(used);
            // L & ~L is empty; L | ~L is universal, even when L has epsilon.
            for (ids.items) |id| {
                if (self.nodes.items[id].tag != .complement) continue;
                const want = self.nodes.items[id].ids[0];
                var low: usize = 0;
                var high = ids.items.len;
                while (low < high) {
                    try self.charge(1);
                    const mid = low + (high - low) / 2;
                    if (ids.items[mid] < want) low = mid + 1 else high = mid;
                }
                if (low < ids.items.len and ids.items[low] == want) return if (tag == .alt) 2 else 0;
            }
        }
        if (ids.items.len == 0) return switch (tag) {
            .cat => 1,
            .alt => 0,
            .intersection => 2,
            else => unreachable,
        };
        if (ids.items.len == 1) return ids.items[0];
        return self.intern(tag, ids.items, &.{});
    }
    fn negate(self: *Engine, id: Id) Error!Id {
        if (id == 0) return 2;
        if (id == 2) return 0;
        if (self.nodes.items[id].tag == .complement) return self.nodes.items[id].ids[0];
        return self.intern(.complement, &.{id}, &.{});
    }
    fn star(self: *Engine, id: Id) Error!Id {
        if (id == 0 or id == 1) return 1;
        if (id == 2 or self.nodes.items[id].tag == .star) return id;
        return self.intern(.star, &.{id}, &.{});
    }
    fn orderedStar(self: *Engine, id: Id, greedy: bool) Error!Id {
        if (!self.capture_mode) return self.star(id);
        return self.intern(.star, &.{ id, @intFromBool(greedy) }, &.{});
    }
    fn group(self: *Engine, id: Id, index: u32) Error!Id {
        return if (self.capture_mode) self.intern(.capture, &.{ id, index }, &.{}) else id;
    }
    fn nextCapture(self: *Engine) Error!u32 {
        if (!self.capture_mode) return 0;
        if (self.capture_count == 16) return error.QueryTooComplex;
        self.capture_count += 1;
        return self.capture_count;
    }
    fn chars(self: *Engine, source: []const Range) Error!Id {
        const a = self.memory.allocator();
        const ranges = try a.dupe(Range, source);
        defer a.free(ranges);
        sortCanonical(Range, ranges, struct {
            fn less(_: void, x: Range, y: Range) bool {
                return x.lo < y.lo;
            }
        }.less);
        var used: usize = 0;
        for (ranges) |range| {
            if (range.lo > range.hi) continue;
            if (used != 0 and range.lo <= ranges[used - 1].hi + 1) {
                ranges[used - 1].hi = @max(ranges[used - 1].hi, range.hi);
            } else {
                ranges[used] = range;
                used += 1;
            }
        }
        return if (used == 0) 0 else self.intern(.chars, &.{}, ranges[0..used]);
    }
    fn predefinedClass(self: *Engine, comptime name: []const u8) Error!Id {
        const data = unicode_data_mod;
        const ranges = @field(data, name);
        try self.charge(ranges.len);
        return self.chars(&ranges);
    }
    fn contains(self: *Engine, id: Id, cp: u21) bool {
        const ranges = self.nodes.items[id].ranges;
        var lo: usize = 0;
        var hi = ranges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (ranges[mid].hi < cp) lo = mid + 1 else hi = mid;
        }
        return lo < ranges.len and ranges[lo].lo <= cp;
    }
    fn unicodeFold(self: *Engine, source: Id) Error!Id {
        if (source == 0) return 0;
        const a = self.memory.allocator();
        var id = source;
        // Simple mappings lead to canonical representatives. Two passes include
        // inverse siblings such as K/k/Kelvin regardless of table ordering.
        for (0..2) |_| {
            var ranges: std.ArrayList(Range) = .empty;
            defer ranges.deinit(a);
            try ranges.appendSlice(a, self.nodes.items[id].ranges);
            for (unicode_data_mod.folds) |pair| {
                try self.charge(1);
                if (self.contains(id, pair.from) or self.contains(id, pair.to)) {
                    try ranges.append(a, .{ .lo = pair.from, .hi = pair.from });
                    try ranges.append(a, .{ .lo = pair.to, .hi = pair.to });
                }
            }
            id = try self.chars(ranges.items);
        }
        return id;
    }
    fn normalizedText(self: *Engine, text: []const u8) Error![]u8 {
        try self.charge(text.len + 1);
        return analyzer_mod.normalizeWithProvider(self.memory.allocator(), text, self.options.normalization_chain, self.options.normalization_provider) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NormalizationTooLarge, error.TooManyPositions => return error.QueryTooComplex,
            error.InvalidUtf8, error.InvalidAnalyzerConfig, error.MissingAnalyzerProvider, error.MissingAnalyzerNormalizer, error.AnalyzerProviderVersionMismatch, error.UnsupportedTokenGraph => return error.InvalidQuery,
            error.ExternalAnalyzerFailure => return error.ExternalAnalyzerFailure,
            error.SearchCancelled => return error.SearchCancelled,
        };
    }
    fn normalizedScalar(self: *Engine, cp: u21) Error!u21 {
        if ((self.options.normalization_chain == null and self.options.normalization_provider == null)) return cp;
        var bytes: [4]u8 = undefined;
        const size = std.unicode.utf8Encode(cp, &bytes) catch return error.InvalidQuery;
        const text = try self.normalizedText(bytes[0..size]);
        defer self.memory.allocator().free(text);
        const view = std.unicode.Utf8View.init(text) catch return error.InvalidQuery;
        var it = view.iterator();
        const value = it.nextCodepoint() orelse return error.InvalidQuery;
        if (it.nextCodepoint() != null) return error.InvalidQuery;
        return value;
    }
    fn literalText(self: *Engine, text: []const u8, fold: bool) Error!Id {
        const a = self.memory.allocator();
        const normalized = try self.normalizedText(text);
        defer a.free(normalized);
        var ids: std.ArrayList(Id) = .empty;
        defer ids.deinit(a);
        var it = (std.unicode.Utf8View.init(normalized) catch return error.InvalidQuery).iterator();
        while (it.nextCodepoint()) |cp| try ids.append(a, try self.rawLiteral(cp, fold));
        return self.join(.cat, ids.items);
    }
    fn literal(self: *Engine, cp: u21, fold: bool) Error!Id {
        if ((self.options.normalization_chain == null and self.options.normalization_provider == null)) return self.rawLiteral(cp, fold);
        var bytes: [4]u8 = undefined;
        const size = std.unicode.utf8Encode(cp, &bytes) catch return error.InvalidQuery;
        return self.literalText(bytes[0..size], fold);
    }
    fn rawLiteral(self: *Engine, cp: u21, fold: bool) Error!Id {
        if (fold and self.capture_mode) return self.unicodeFold(try self.chars(&.{.{ .lo = cp, .hi = cp }}));
        var ranges = [_]Range{ .{ .lo = cp, .hi = cp }, .{ .lo = cp, .hi = cp } };
        if (fold and cp < 128 and std.ascii.isAlphabetic(@intCast(cp))) {
            const byte: u8 = @intCast(cp);
            const other = if (std.ascii.isLower(byte)) std.ascii.toUpper(byte) else std.ascii.toLower(byte);
            ranges[1] = .{ .lo = other, .hi = other };
        }
        return self.chars(&ranges);
    }
    fn derivative(self: *Engine, id: Id, cp: u32, depth: usize) Error!Id {
        try self.charge(1);
        if (depth > 128) return error.QueryTooComplex;
        const key = Transition{ .state = id, .scalar = cp, .context = self.boundary_context };
        if (self.transitions.get(key)) |next| return next;
        const node = self.nodes.items[id]; // Stable owned slices, not a pointer into the growing array.
        const a = self.memory.allocator();
        var children: std.ArrayList(Id) = .empty;
        defer children.deinit(a);
        const next: Id = switch (node.tag) {
            .start, .end, .word_boundary, .non_word_boundary, .start_line, .end_line => 0,
            .context => unreachable,
            .capture => try self.derivative(node.ids[0], cp, depth + 1),
            .empty, .epsilon => 0,
            .full => 2,
            .chars => blk: {
                for (node.ranges) |range| {
                    try self.charge(1);
                    if (cp >= range.lo and cp <= range.hi) break :blk 1;
                }
                break :blk 0;
            },
            .alt, .intersection => blk: {
                for (node.ids) |child| try children.append(a, try self.derivative(child, cp, depth + 1));
                break :blk try self.join(node.tag, children.items);
            },
            .complement => try self.negate(try self.derivative(node.ids[0], cp, depth + 1)),
            .star => try self.join(.cat, &.{ try self.derivative(node.ids[0], cp, depth + 1), id }),
            .cat => blk: {
                var suffix: std.ArrayList(Id) = .empty;
                defer suffix.deinit(a);
                for (node.ids, 0..) |child, i| {
                    const derived = try self.derivative(child, cp, depth + 1);
                    const nullable = if (self.assertions) try self.nullableAt(child, self.boundary_context, depth + 1) else self.nodes.items[child].nullable;
                    // An empty derivative contributes no alternative. In
                    // particular a non-nullable prefix rejects this scalar
                    // without constructing and then discarding its suffix.
                    if (derived != 0) {
                        const candidate = if (derived == 1)
                            try self.join(.cat, node.ids[i + 1 ..])
                        else candidate: {
                            suffix.clearRetainingCapacity();
                            try suffix.append(a, derived);
                            try self.charge(node.ids.len - i - 1);
                            try suffix.appendSlice(a, node.ids[i + 1 ..]);
                            break :candidate try self.join(.cat, suffix.items);
                        };
                        if (!nullable and children.items.len == 0) break :blk candidate;
                        try children.append(a, candidate);
                    }
                    if (!nullable) break;
                }
                break :blk try self.join(.alt, children.items);
            },
        };
        try self.transitions.put(a, key, next);
        return next;
    }
    fn characterContains(self: *Engine, id: Id, cp: u32) Error!bool {
        try self.charge(1);
        const node = self.nodes.items[id];
        if (node.tag == .chars) {
            var lo: usize = 0;
            var hi = node.ranges.len;
            while (lo < hi) {
                try self.charge(1);
                const mid = lo + (hi - lo) / 2;
                const range = node.ranges[mid];
                if (cp < range.lo) hi = mid else if (cp > range.hi) lo = mid + 1 else return true;
            }
        }
        if (node.tag == .alt) for (node.ids) |child| {
            if (try self.characterContains(child, cp)) return true;
        };
        return false;
    }
    fn nullableAt(self: *Engine, id: Id, context: u8, depth: usize) Error!bool {
        try self.charge(1);
        if (depth > 128) return error.QueryTooComplex;
        const node = self.nodes.items[id];
        const previous_word = context & 2 != 0;
        const next_word = context & 8 != 0;
        return switch (node.tag) {
            .start => context & 1 != 0,
            .end => context & 32 != 0,
            .word_boundary => previous_word != next_word,
            .non_word_boundary => previous_word == next_word,
            .start_line => context & (1 | 4) != 0,
            .end_line => context & (32 | 16) != 0,
            .cat, .intersection => blk: {
                for (node.ids) |child| if (!try self.nullableAt(child, context, depth + 1)) break :blk false;
                break :blk true;
            },
            .alt => blk: {
                for (node.ids) |child| if (try self.nullableAt(child, context, depth + 1)) break :blk true;
                break :blk false;
            },
            .complement => !try self.nullableAt(node.ids[0], context, depth + 1),
            .capture => try self.nullableAt(node.ids[0], context, depth + 1),
            else => node.nullable,
        };
    }
    fn assertion(self: *Engine, tag: Tag) Error!Id {
        if (!self.unicode_assertions) {
            self.word_class = try self.predefinedClass("word");
            self.unicode_assertions = true;
        }
        self.assertions = true;
        return self.intern(tag, &.{}, &.{});
    }
    pub fn captureAllocator(self: *Engine) Allocator {
        return self.memory.allocator();
    }
    pub fn captureBoundary(self: *Engine, id: Id, context: u8) Error!bool {
        return self.nullableAt(id, context, 0);
    }
    pub fn captureScalar(self: *Engine, id: Id, cp: u21, depth: usize) Error!bool {
        try self.charge(1);
        if (depth > 128) return error.QueryTooComplex;
        const node = self.nodes.items[id];
        switch (node.tag) {
            .chars => return self.characterContains(id, cp),
            .alt => {
                for (node.ids) |child| if (try self.captureScalar(child, cp, depth + 1)) return true;
                return false;
            },
            .intersection => {
                for (node.ids) |child| if (!try self.captureScalar(child, cp, depth + 1)) return false;
                return true;
            },
            .complement => return !try self.captureScalar(node.ids[0], cp, depth + 1),
            .empty => return false,
            else => return error.InvalidQuery,
        }
    }
    pub fn captureContext(self: *Engine, previous: ?u21, current: ?u21, start: bool) Error!u8 {
        var result: u8 = if (start) 1 else 0;
        if (current == null) result |= 32;
        if (previous) |cp| {
            if (self.unicode_assertions and try self.characterContains(self.word_class, cp)) result |= 2;
            if (cp == '\n') result |= 4;
        }
        if (current) |cp| {
            if (self.unicode_assertions and try self.characterContains(self.word_class, cp)) result |= 8;
            if (cp == '\n') result |= 16;
        }
        return result;
    }
};

const Parser = struct {
    engine: *Engine,
    text: []const u8,
    flags: Flags,
    fold: bool,
    i: usize = 0,
    depth: usize = 0,
    name_depth: usize = 0,
    name_stack: *[64][]const u8,
    dot_all: bool = false,
    multiline: bool = false,
    directive: bool = false,
    const SavedFlags = struct { fold: bool, dot_all: bool, multiline: bool };
    fn saveFlags(self: *const Parser) SavedFlags {
        return .{ .fold = self.fold, .dot_all = self.dot_all, .multiline = self.multiline };
    }
    fn isCapture(self: *const Parser) bool {
        return self.engine.capture_mode;
    }
    fn take(self: *Parser, c: u8) Error!bool {
        if (self.i < self.text.len and self.text[self.i] == c) {
            self.i += 1;
            return true;
        }
        return false;
    }
    fn cp(self: *Parser) Error!u21 {
        if (self.i == self.text.len) return error.InvalidQuery;
        const len = std.unicode.utf8ByteSequenceLength(self.text[self.i]) catch return error.InvalidQuery;
        const value = std.unicode.utf8Decode(self.text[self.i..][0..len]) catch return error.InvalidQuery;
        self.i += len;
        try self.engine.charge(len);
        return value;
    }
    fn parse(self: *Parser) Error!Id {
        if (self.text.len == 0) return 1;
        const id = try self.expression(.alt);
        if (self.i != self.text.len) return error.InvalidQuery;
        return id;
    }
    fn expression(self: *Parser, tag: Tag) Error!Id {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > 64) return error.QueryTooComplex;
        const a = self.engine.memory.allocator();
        var ids: std.ArrayList(Id) = .empty;
        defer ids.deinit(a);
        if (self.isCapture() and tag == .cat and (self.i == self.text.len or self.text[self.i] == ')' or self.text[self.i] == '|')) return 1;
        while (true) {
            try ids.append(a, switch (tag) {
                .alt => try self.expression(.intersection),
                .intersection => try self.expression(.cat),
                .cat => try self.repeat(),
                else => unreachable,
            });
            if (tag == .alt) {
                if (!try self.take('|')) break;
            } else if (tag == .intersection) {
                if (!self.flags.intersection or !try self.take('&')) break;
            } else if (self.i == self.text.len or self.text[self.i] == ')' or self.text[self.i] == '|' or (self.flags.intersection and self.text[self.i] == '&')) break;
        }
        return self.engine.join(tag, ids.items);
    }
    fn integer(self: *Parser) Error!u32 {
        const begin = self.i;
        while (self.i < self.text.len and std.ascii.isDigit(self.text[self.i])) self.i += 1;
        if (begin == self.i) return error.InvalidQuery;
        try self.engine.charge(self.i - begin);
        return std.fmt.parseInt(u31, self.text[begin..self.i], 10) catch return error.InvalidQuery;
    }
    fn repeat(self: *Parser) Error!Id {
        var id = try self.atom();
        if (self.isCapture() and self.directive and self.i < self.text.len and std.mem.indexOfScalar(u8, "?*+{", self.text[self.i]) != null) return error.InvalidQuery;
        if (self.engine.capture_mode) return self.captureRepeat(id);
        while (self.i < self.text.len) {
            if (try self.take('?')) id = try self.engine.join(.alt, &.{ 1, id }) else if (try self.take('*')) id = try self.engine.star(id) else if (try self.take('+')) id = try self.engine.join(.cat, &.{ id, try self.engine.star(id) }) else if (try self.take('{')) {
                const min = try self.integer();
                var max: ?u32 = min;
                if (try self.take(',')) max = if (self.i < self.text.len and self.text[self.i] != '}') try self.integer() else null;
                if (!try self.take('}') or (max != null and min > max.?)) return error.InvalidQuery;
                const count = max orelse min;
                if (count > 4096) return error.QueryTooComplex;
                const a = self.engine.memory.allocator();
                var items: std.ArrayList(Id) = .empty;
                defer items.deinit(a);
                try self.engine.charge(count);
                try items.appendNTimes(a, id, min);
                if (max) |end| {
                    const optional = try self.engine.join(.alt, &.{ 1, id });
                    try items.appendNTimes(a, optional, end - min);
                } else try items.append(a, try self.engine.star(id));
                id = try self.engine.join(.cat, items.items);
            } else break;
        }
        return id;
    }
    fn captureRepeat(self: *Parser, id: Id) Error!Id {
        var minimum: u32 = undefined;
        var maximum: ?u32 = undefined;
        if (try self.take('?')) {
            minimum = 0;
            maximum = 1;
        } else if (try self.take('*')) {
            minimum = 0;
            maximum = null;
        } else if (try self.take('+')) {
            minimum = 1;
            maximum = null;
        } else if (try self.take('{')) {
            minimum = try self.integer();
            maximum = minimum;
            if (try self.take(',')) maximum = if (self.i < self.text.len and self.text[self.i] != '}') try self.integer() else null;
            if (!try self.take('}') or (maximum != null and minimum > maximum.?)) return error.InvalidQuery;
        } else return id;
        if ((maximum orelse minimum) > 4096) return error.QueryTooComplex;
        const greedy = !try self.take('?');
        const a = self.engine.memory.allocator();
        var parts: std.ArrayList(Id) = .empty;
        defer parts.deinit(a);
        try self.engine.charge(maximum orelse minimum);
        if (maximum) |end| {
            try parts.appendNTimes(a, id, minimum);
            const optional = try self.engine.join(.alt, if (greedy) &.{ id, 1 } else &.{ 1, id });
            try parts.appendNTimes(a, optional, end - minimum);
        } else if (minimum == 0) {
            try parts.append(a, try self.engine.orderedStar(id, greedy));
        } else {
            try parts.appendNTimes(a, id, minimum - 1);
            // The final mandatory repetition shares the loop body, including
            // its epsilon closure and capture slots (x+, not x followed by x*).
            try parts.append(a, try self.engine.intern(.star, &.{ id, @intFromBool(greedy), 1 }, &.{}));
        }
        return self.engine.join(.cat, parts.items);
    }
    fn predefined(self: *Parser, c: u21) Error!?Id {
        if (self.isCapture()) {
            if (c == 'p' or c == 'P') return error.InvalidQuery;
            const scalar: ?u21 = switch (c) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'f' => 12,
                'v' => 11,
                'a' => 7,
                'x', 'u', 'U' => try self.hexEscape(c),
                else => null,
            };
            if (scalar) |value| return try self.engine.literal(value, self.fold);
            const id = switch (c) {
                'd', 'D' => try self.engine.predefinedClass("digit"),
                's', 'S' => try self.engine.predefinedClass("white_space"),
                'w', 'W' => try self.engine.predefinedClass("word"),
                else => null,
            };
            if (id) |value| return if (std.ascii.isUpper(@intCast(c))) try self.notClass(value) else value;
        }
        const digit = try self.engine.chars(&.{.{ .lo = '0', .hi = '9' }});
        const id = switch (c) {
            'd', 'D' => digit,
            'w', 'W' => try self.engine.chars(&.{ .{ .lo = 'a', .hi = 'z' }, .{ .lo = 'A', .hi = 'Z' }, .{ .lo = '0', .hi = '9' }, .{ .lo = '_', .hi = '_' } }),
            's', 'S' => try self.engine.chars(&.{ .{ .lo = ' ', .hi = ' ' }, .{ .lo = '\t', .hi = '\n' }, .{ .lo = '\r', .hi = '\r' } }),
            else => {
                if (c < 128 and (std.ascii.isAlphabetic(@intCast(c)) or (self.isCapture() and std.ascii.isDigit(@intCast(c))))) return error.InvalidQuery;
                return null;
            },
        };
        if (c < 128 and std.ascii.isUpper(@intCast(c))) return try self.engine.join(.intersection, &.{ try self.engine.chars(&.{.{ .lo = 0, .hi = 0x10ffff }}), try self.engine.negate(id) });
        return id;
    }
    fn notClass(self: *Parser, id: Id) Error!Id {
        return self.engine.join(.intersection, &.{ try self.engine.chars(&.{.{ .lo = 0, .hi = 0x10ffff }}), try self.engine.negate(id) });
    }
    fn hexEscape(self: *Parser, kind: u21) Error!u21 {
        const begin = self.i;
        var hex_digits: []const u8 = undefined;
        if (try self.take('{')) {
            const start = self.i;
            while (self.i < self.text.len and self.text[self.i] != '}') self.i += 1;
            hex_digits = self.text[start..self.i];
            if (!try self.take('}')) return error.InvalidQuery;
        } else {
            const count: usize = if (kind == 'x') 2 else if (kind == 'u') 4 else 8;
            if (count > self.text.len - self.i) return error.InvalidQuery;
            self.i += count;
            hex_digits = self.text[begin..self.i];
        }
        try self.engine.charge(self.i - begin);
        if (hex_digits.len == 0 or hex_digits.len > 8) return error.InvalidQuery;
        const value = std.fmt.parseInt(u21, hex_digits, 16) catch return error.InvalidQuery;
        if (value > 0x10ffff or (value >= 0xd800 and value <= 0xdfff)) return error.InvalidQuery;
        return value;
    }
    const ClassUnit = struct { id: Id, scalar: ?u21 = null };
    fn classUnit(self: *Parser) Error!ClassUnit {
        if (self.i < self.text.len and self.text[self.i] == '[') return error.InvalidQuery;
        const escaped = try self.take('\\');
        var value = try self.cp();
        if (escaped) {
            switch (value) {
                'n' => value = '\n',
                'r' => value = '\r',
                't' => value = '\t',
                'a' => value = 7,
                'f' => value = 12,
                'v' => value = 11,
                'x', 'u', 'U' => value = try self.hexEscape(value),
                else => if (try self.predefined(value)) |id| return .{ .id = id },
            }
        }
        const normalized = try self.engine.normalizedScalar(value);
        return .{ .id = try self.engine.rawLiteral(normalized, self.fold), .scalar = normalized };
    }
    fn captureClass(self: *Parser) Error!Id {
        const negative = try self.take('^');
        const a = self.engine.memory.allocator();
        var items: std.ArrayList(Id) = .empty;
        defer items.deinit(a);
        while (self.i < self.text.len and self.text[self.i] != ']') {
            if (self.i + 1 < self.text.len and std.mem.indexOfScalar(u8, "&-~", self.text[self.i]) != null and self.text[self.i] == self.text[self.i + 1]) return error.InvalidQuery;
            var unit = try self.classUnit();
            if (self.i + 1 < self.text.len and self.text[self.i] == '-' and self.text[self.i + 1] != ']') {
                self.i += 1;
                const last = try self.classUnit();
                const low = unit.scalar orelse return error.InvalidQuery;
                const high = last.scalar orelse return error.InvalidQuery;
                if (low > high) return error.InvalidQuery;
                unit.id = try self.engine.chars(&.{.{ .lo = low, .hi = high }});
                if (self.fold) unit.id = try self.engine.unicodeFold(unit.id);
            }
            try items.append(a, unit.id);
        }
        if (items.items.len == 0 or !try self.take(']')) return error.InvalidQuery;
        const id = try self.engine.join(.alt, items.items);
        return if (negative) try self.notClass(id) else id;
    }
    fn namedGroup(self: *Parser) Error!Id {
        const begin = self.i;
        while (self.i < self.text.len and self.text[self.i] != '>') {
            const first = self.i == begin;
            const value = try self.cp();
            const valid = value < 128 and (value == '_' or std.ascii.isAlphabetic(@intCast(value)) or (!first and std.ascii.isDigit(@intCast(value))));
            if (!valid) return error.InvalidQuery;
        }
        const name = self.text[begin..self.i];
        if (name.len == 0 or name.len > 1024 or !try self.take('>') or self.engine.captures.contains(name)) return error.InvalidQuery;
        const capture = try self.engine.nextCapture();
        try self.engine.captures.put(self.engine.memory.allocator(), try self.engine.arena.allocator().dupe(u8, name), capture);
        const saved = self.saveFlags();
        defer self.restoreFlags(saved);
        const id = try self.expression(.alt);
        if (!try self.take(')')) return error.InvalidQuery;
        self.directive = false;
        return self.engine.group(id, capture);
    }
    fn restoreFlags(self: *Parser, saved: SavedFlags) void {
        self.fold = saved.fold;
        self.dot_all = saved.dot_all;
        self.multiline = saved.multiline;
    }
    fn atom(self: *Parser) Error!Id {
        self.directive = false;
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > 64) return error.QueryTooComplex;
        if (self.flags.complement and try self.take('~')) return self.engine.negate(try self.atom());
        if (try self.take('[')) {
            if (self.isCapture()) return self.captureClass();
            const negative = try self.take('^');
            const a = self.engine.memory.allocator();
            var ids: std.ArrayList(Id) = .empty;
            defer ids.deinit(a);
            while (true) {
                const escaped = try self.take('\\');
                const first = try self.cp();
                if (escaped) {
                    if (try self.predefined(first)) |id| {
                        if (self.i + 1 < self.text.len and self.text[self.i] == '-' and self.text[self.i + 1] != ']') return error.InvalidQuery;
                        try ids.append(a, id);
                        if (self.i < self.text.len and self.text[self.i] == ']') break;
                        continue;
                    }
                }
                if (self.i + 1 < self.text.len and self.text[self.i] == '-' and self.text[self.i + 1] != ']') {
                    self.i += 1;
                    const escaped_last = try self.take('\\');
                    const last = try self.cp();
                    if (escaped_last) if (try self.predefined(last)) |_| return error.InvalidQuery;
                    if (first > last) return error.InvalidQuery;
                    const low = try self.engine.normalizedScalar(first);
                    const high = try self.engine.normalizedScalar(last);
                    if (low > high) return error.InvalidQuery;
                    try ids.append(a, try self.engine.chars(&.{.{ .lo = low, .hi = high }}));
                } else try ids.append(a, try self.engine.rawLiteral(try self.engine.normalizedScalar(first), self.fold));
                if (self.i == self.text.len or self.text[self.i] == ']') break;
            }
            if (!try self.take(']')) return error.InvalidQuery;
            const id = try self.engine.join(.alt, ids.items);
            if (!negative) return id;
            return self.engine.join(.intersection, &.{ try self.engine.chars(&.{.{ .lo = 0, .hi = 0x10ffff }}), try self.engine.negate(id) });
        }
        if (try self.take('.')) {
            return if (self.isCapture() and !self.dot_all) self.engine.chars(&.{ .{ .lo = 0, .hi = 9 }, .{ .lo = 11, .hi = 0x10ffff } }) else self.engine.chars(&.{.{ .lo = 0, .hi = 0x10ffff }});
        }
        if (self.flags.empty and try self.take('#')) return 0;
        if (self.flags.any_string and try self.take('@')) return 2;
        if (try self.take('(')) {
            if (self.isCapture() and try self.take('?')) {
                if (try self.take('<')) return self.namedGroup();
                const previous = self.saveFlags();
                var enable = true;
                var seen: u8 = 0;
                var after_dash = false;
                while (true) {
                    if (self.i == self.text.len or self.text[self.i] == ':' or self.text[self.i] == ')') break;
                    const flag = try self.cp();
                    const bit: u8 = switch (flag) {
                        '-' => 1,
                        'i' => 2,
                        's' => 4,
                        'm' => 8,
                        else => return error.InvalidQuery,
                    };
                    if (seen & bit != 0) return error.InvalidQuery;
                    seen |= bit;
                    if (flag != '-' and !enable) after_dash = true;
                    switch (flag) {
                        '-' => enable = false,
                        'i' => self.fold = enable,
                        's' => self.dot_all = enable,
                        'm' => self.multiline = enable,
                        else => return error.InvalidQuery,
                    }
                }
                if (!enable and !after_dash) return error.InvalidQuery;
                if (try self.take(')')) {
                    if (seen == 0) return error.InvalidQuery;
                    self.directive = true;
                    return 1;
                }
                if (!try self.take(':')) return error.InvalidQuery;
                defer self.restoreFlags(previous);
                if (try self.take(')')) return 1;
                const id = try self.expression(.alt);
                if (!try self.take(')')) return error.InvalidQuery;
                self.directive = false;
                return id;
            }
            const previous = self.saveFlags();
            defer self.restoreFlags(previous);
            const capture = try self.engine.nextCapture();
            if (try self.take(')')) return self.engine.group(1, capture);
            const id = try self.expression(.alt);
            if (!try self.take(')')) return error.InvalidQuery;
            self.directive = false;
            return self.engine.group(id, capture);
        }
        if (!self.isCapture() and try self.take('"')) {
            const begin = self.i;
            while (self.i < self.text.len and self.text[self.i] != '"') _ = try self.cp();
            const text = self.text[begin..self.i];
            if (!try self.take('"')) return error.InvalidQuery;
            return self.engine.literalText(text, self.fold);
        }
        if ((self.flags.named or self.flags.interval) and try self.take('<')) {
            const begin = self.i;
            while (self.i < self.text.len and self.text[self.i] != '>') _ = try self.cp();
            const body = self.text[begin..self.i];
            if (!try self.take('>')) return error.InvalidQuery;
            if (std.mem.indexOfScalar(u8, body, '-')) |dash| {
                if (!self.flags.interval or dash == 0 or dash + 1 == body.len) return error.InvalidQuery;
                const left = std.fmt.parseInt(u31, body[0..dash], 10) catch return error.InvalidQuery;
                const right = std.fmt.parseInt(u31, body[dash + 1 ..], 10) catch return error.InvalidQuery;
                const width = if (dash == body.len - dash - 1) dash else 0;
                return self.interval(@min(left, right), @max(left, right), width);
            }
            if (!self.flags.named or body.len == 0) return error.InvalidQuery;
            if (self.engine.names.get(body)) |id| return id;
            for (self.name_stack[0..self.name_depth]) |name| if (std.mem.eql(u8, name, body)) return error.InvalidQuery;
            if (self.name_depth == self.name_stack.len) return error.QueryTooComplex;
            for (self.engine.options.named) |entry| if (std.mem.eql(u8, entry.name, body)) {
                self.name_stack[self.name_depth] = body;
                var nested = Parser{ .engine = self.engine, .text = entry.expression, .flags = .{}, .fold = false, .depth = self.depth, .name_depth = self.name_depth + 1, .name_stack = self.name_stack };
                const id = try nested.parse();
                try self.engine.names.put(self.engine.memory.allocator(), entry.name, id);
                return id;
            };
            return error.InvalidQuery;
        }
        const escaped = try self.take('\\');
        const begin = self.i;
        const value = try self.cp();
        if (self.isCapture()) {
            if (!escaped and value == '^') return self.engine.assertion(if (self.multiline) .start_line else .start);
            if (!escaped and value == '$') return self.engine.assertion(if (self.multiline) .end_line else .end);
            if (escaped and value == 'A') return self.engine.assertion(.start);
            if (escaped and value == 'z') return self.engine.assertion(.end);
            if (escaped and value == 'b') return self.engine.assertion(.word_boundary);
            if (escaped and value == 'B') return self.engine.assertion(.non_word_boundary);
        }
        if (self.isCapture() and !escaped and std.mem.indexOfScalar(u8, "^$*+?{}]", @as(u8, @intCast(@min(value, 255)))) != null) return error.InvalidQuery;
        if (escaped) if (try self.predefined(value)) |id| return id;
        if (!escaped and (self.engine.options.normalization_chain != null or self.engine.options.normalization_provider != null)) {
            // Combine an unquantified literal run, but leave the last atom alone if
            // followed by a quantifier (ab* means a followed by repeated b).
            while (self.i < self.text.len) {
                if (std.mem.indexOfScalar(u8, ".?*+{}()|&~#@[]<>\"\\", self.text[self.i]) != null) break;
                const size = std.unicode.utf8ByteSequenceLength(self.text[self.i]) catch return error.InvalidQuery;
                const after = self.i + size;
                if (after < self.text.len and std.mem.indexOfScalar(u8, "?*+{", self.text[after]) != null) break;
                _ = try self.cp();
            }
            return self.engine.literalText(self.text[begin..self.i], self.fold);
        }
        return self.engine.literal(value, self.fold);
    }
    fn interval(self: *Parser, min: u32, max: u32, fixed: usize) Error!Id {
        if (fixed > 64) return error.QueryTooComplex;
        var leftbuf: [64]u8 = undefined;
        var rightbuf: [64]u8 = undefined;
        const mintext = std.fmt.bufPrint(&leftbuf, "{d}", .{min}) catch unreachable;
        const maxtext = std.fmt.bufPrint(&rightbuf, "{d}", .{max}) catch unreachable;
        const a = self.engine.memory.allocator();
        var alternatives: std.ArrayList(Id) = .empty;
        defer alternatives.deinit(a);
        const start = if (fixed > 0) fixed else mintext.len;
        const end = if (fixed > 0) fixed else maxtext.len;
        for (start..end + 1) |width| {
            var low: [64]u8 = undefined;
            var high: [64]u8 = undefined;
            @memset(low[0..width], '0');
            @memset(high[0..width], '9');
            if (fixed > 0 or width == mintext.len) @memcpy(low[width - mintext.len .. width], mintext);
            if (fixed > 0 or width == maxtext.len) {
                @memset(high[0..width], '0');
                @memcpy(high[width - maxtext.len .. width], maxtext);
            }
            // Variable width uses canonical digits; leading zeros are handled by 0*.
            if (fixed == 0 and width > 1) low[0] = @max(low[0], '1');
            var memo: [65][4]?Id = @splat(@splat(null));
            try alternatives.append(a, try self.digits(low[0..width], high[0..width], 0, true, true, &memo));
        }
        const id = try self.engine.join(.alt, alternatives.items);
        return if (fixed > 0) id else self.engine.join(.cat, &.{ try self.engine.star(try self.engine.literal('0', false)), id });
    }
    fn digits(self: *Parser, low: []const u8, high: []const u8, i: usize, lower: bool, upper: bool, memo: *[65][4]?Id) Error!Id {
        if (i == low.len) return 1;
        const key: usize = @as(usize, @intFromBool(lower)) + 2 * @as(usize, @intFromBool(upper));
        if (memo[i][key]) |id| return id;
        const min = if (lower) low[i] else '0';
        const max = if (upper) high[i] else '9';
        var alternatives: [10]Id = undefined;
        var count: usize = 0;
        for (min..@as(usize, max) + 1) |digit| {
            alternatives[count] = try self.engine.join(.cat, &.{ try self.engine.literal(@intCast(digit), false), try self.digits(low, high, i + 1, lower and digit == min, upper and digit == max, memo) });
            count += 1;
        }
        const id = try self.engine.join(.alt, alternatives[0..count]);
        memo[i][key] = id;
        return id;
    }
};

fn accepts(engine: *Engine, text: []const u8) !bool {
    const view = std.unicode.Utf8View.init(text) catch return error.InvalidQuery;
    var it = view.iterator();
    var state = engine.root;
    while (it.nextCodepoint()) |cp| state = try engine.advance(state, cp);
    return engine.accept(state);
}
test "compiled regular languages, intervals, Unicode, optional flags and named languages" {
    const Case = struct { expression: []const u8, yes: []const []const u8, no: []const []const u8 };
    for ([_]Case{
        .{ .expression = "(a?b?)c", .yes = &.{ "c", "ac", "bc", "abc" }, .no = &.{ "", "ab", "bac", "cc" } },
        .{ .expression = "(ab|())cd", .yes = &.{ "cd", "abcd" }, .no = &.{ "acd", "abd", "abxcd" } },
        .{ .expression = "a*ab", .yes = &.{ "ab", "aab", "aaaab" }, .no = &.{ "b", "a", "aba" } },

        .{ .expression = "a(b|가){1,2}c?", .yes = &.{ "ab", "a가", "ab가c" }, .no = &.{ "", "a", "abb가", "ac" } },
        .{ .expression = "[a-c]+&~(.*b.*)", .yes = &.{ "a", "accc" }, .no = &.{ "", "b", "abac", "d" } },
        .{ .expression = "~(ab)", .yes = &.{ "", "a", "abc", "😀\n" }, .no = &.{"ab"} },
        .{ .expression = "#|()", .yes = &.{""}, .no = &.{ "a", "\n" } },
        .{ .expression = ".", .yes = &.{ "😀", "\n", "\x00" }, .no = &.{ "", "ab" } },
        .{ .expression = "[^a-c]", .yes = &.{ "가", "\n", "d" }, .no = &.{ "", "a", "ab" } },
        .{ .expression = "\"a*b\"", .yes = &.{"a*b"}, .no = &.{ "ab", "aaab" } },
        .{ .expression = "\\d+", .yes = &.{ "0", "01239" }, .no = &.{ "", "가", "d" } },
        .{ .expression = "[\\D]", .yes = &.{ "x", "가" }, .no = &.{ "0", "12", "" } },
        .{ .expression = "<001-012>", .yes = &.{ "001", "012", "009" }, .no = &.{ "1", "0001", "000", "013" } },
        .{ .expression = "<9-12>", .yes = &.{ "9", "09", "00012", "10" }, .no = &.{ "", "8", "13" } },
        .{ .expression = "<12-9>", .yes = &.{ "9", "09", "00012" }, .no = &.{ "8", "13" } },
        .{ .expression = "<0-10>", .yes = &.{ "0", "000", "01", "10" }, .no = &.{ "", "11" } },
        .{ .expression = "(ab){2,}", .yes = &.{ "abab", "ababab" }, .no = &.{ "", "ab", "ababa" } },
    }) |case| {
        var engine = try Engine.init(std.testing.allocator, case.expression, .{}, 1_000_000);
        defer engine.deinit();
        var prefix_buffer: [256]u8 = undefined;
        for ([_]usize{ 0, 1, 2, 3, 4, 7, 256 }) |capacity| {
            const prefix = try engine.literalPrefix(prefix_buffer[0..capacity]);
            try std.testing.expect(std.unicode.utf8ValidateSlice(prefix));
            for (case.yes) |text| try std.testing.expect(std.mem.startsWith(u8, text, prefix));
        }
        for (case.yes) |text| try std.testing.expect(try accepts(&engine, text));
        for (case.no) |text| try std.testing.expect(!try accepts(&engine, text));
    }
    var literal = try Engine.init(std.testing.allocator, "a&~#@<x>", .{ .flags = .none }, 1_000_000);
    defer literal.deinit();
    try std.testing.expect(try accepts(&literal, "a&~#@<x>"));
    var named = try Engine.init(std.testing.allocator, "<pair>+", .{ .named = &.{ .{ .name = "letter", .expression = "[a-b]" }, .{ .name = "pair", .expression = "<letter><01-03>" } } }, 1_000_000);
    defer named.deinit();
    try std.testing.expect(try accepts(&named, "a01b03"));
    try std.testing.expect(!try accepts(&named, "a1"));
    var fold = try Engine.init(std.testing.allocator, "Ab|[a-z]|[A]", .{ .ascii_case_insensitive = true }, 1_000_000);
    defer fold.deinit();
    for ([_][]const u8{ "AB", "ab", "aB", "a", "A", "z" }) |text| try std.testing.expect(try accepts(&fold, text));
    try std.testing.expect(!try accepts(&fold, "Z")); // Native Lucene does not fold ranges.
}
test "regex invalid syntax, cycles, explicit state/work/memory limits and genuine OOM" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "(", "a|", "[a", "a{", "a{2,1}", "\\", "\\n", "<nope>", "<1--2>", "<2147483648-2>", "\xff", "\"x" }) |pattern| try std.testing.expectError(error.InvalidQuery, Engine.init(a, pattern, .{}, 1_000_000));
    try std.testing.expectError(error.InvalidQuery, Engine.init(a, "<x>", .{ .named = &.{ .{ .name = "x", .expression = "<y>" }, .{ .name = "y", .expression = "<x>" } } }, 1_000_000));
    try std.testing.expectError(error.QueryTooComplex, Engine.init(a, "abc", .{}, 3));
    try std.testing.expectError(error.QueryTooComplex, Engine.init(a, "a{100000}", .{}, 1_000_000));
    try std.testing.expectError(error.QueryTooComplex, Engine.init(a, "abc", .{ .max_memory = 64 }, 1_000_000));
    var engine = try Engine.init(a, "ab", .{ .max_states = 1 }, 1_000_000);
    defer engine.deinit();
    try std.testing.expectError(error.QueryTooComplex, engine.advance(engine.root, 'a'));
    var runtime_limit = try Engine.init(a, "ab", .{}, 1_000_000);
    defer runtime_limit.deinit();
    runtime_limit.memory.limit = runtime_limit.memory.used;
    try std.testing.expectError(error.QueryTooComplex, runtime_limit.advance(runtime_limit.root, 'a'));
    try std.testing.expectError(error.InvalidQuery, runtime_limit.advance(runtime_limit.root, 0x110000));
    var failed = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, Engine.init(failed.allocator(), "abc", .{}, 1_000_000));
}
fn failureRegex(a: Allocator) !void {
    var engine = try Engine.init(a, "([a-b]+&~(.*bb.*))|<01-23>", .{}, 100_000);
    defer engine.deinit();
    if (!try accepts(&engine, "abab") or try accepts(&engine, "bb")) return error.IncorrectMatch;
    _ = try accepts(&engine, "23");
}
test "regex compile and cached transitions release every allocation on failure" {
    try allocation_test_mod.checkAllFailures(std.testing.allocator, failureRegex, .{});
}

test "normalized regex syntax literal runs repetitions ranges and quoted composition" {
    const options = Options{ .normalization_chain = .{ .tokenizer = .keyword, .filters = &.{.nfkc_16} } };
    const cases = [_]struct { pattern: []const u8, yes: []const u8, no: []const u8 }{
        .{ .pattern = "＊+", .yes = "**", .no = "anything" },
        .{ .pattern = "ﬃ+", .yes = "ffiffi", .no = "ffii" },
        .{ .pattern = "[Ａ-Ｚ]+", .yes = "AZ", .no = "az" },
        .{ .pattern = "[^Ａ]", .yes = "B", .no = "A" },
        .{ .pattern = "ab*", .yes = "abbb", .no = "abab" },
        .{ .pattern = "e\u{301}", .yes = "é", .no = "e" },
        .{ .pattern = "\"e\u{301}\"+", .yes = "éé", .no = "e" },
    };
    for (cases) |c| {
        var engine = try Engine.init(std.testing.allocator, c.pattern, options, 100000);
        defer engine.deinit();
        var prefix_buffer: [256]u8 = undefined;
        const prefix = try engine.literalPrefix(&prefix_buffer);
        try std.testing.expect(std.mem.startsWith(u8, c.yes, prefix));
        try std.testing.expect(try accepts(&engine, c.yes));
        try std.testing.expect(!try accepts(&engine, c.no));
    }
    try std.testing.expectError(error.InvalidQuery, Engine.init(std.testing.allocator, "[ﬃ]", options, 100000));
}

test "ZS-363 regex named chain depth bound and non-capture character class edge cases" {
    const a = std.testing.allocator;
    // 1. Deep named chain enforces shared depth limit without stack overflow.
    var names_buf: [20][4]u8 = undefined;
    var exprs_buf: [20][8]u8 = undefined;
    var named: [20]Named = undefined;
    for (0..20) |idx| {
        const nm = std.fmt.bufPrint(&names_buf[idx], "n{d}", .{idx}) catch unreachable;
        const ex = if (idx + 1 < 20)
            std.fmt.bufPrint(&exprs_buf[idx], "<n{d}>", .{idx + 1}) catch unreachable
        else
            "a";
        named[idx] = .{ .name = nm, .expression = ex };
    }
    try std.testing.expectError(error.QueryTooComplex, Engine.init(a, "<n0>", .{ .named = &named }, 1_000_000));
    var shallow = try Engine.init(a, "<n16>", .{ .named = named[16..] }, 1_000_000);
    defer shallow.deinit();
    try std.testing.expect(try accepts(&shallow, "a"));

    // 2. Trailing '-' in non-capture [...] matches literal '-', and escaped range endpoints are validated.
    var trailing = try Engine.init(a, "[a-]", .{}, 100_000);
    defer trailing.deinit();
    try std.testing.expect(try accepts(&trailing, "a"));
    try std.testing.expect(try accepts(&trailing, "-"));
    try std.testing.expect(!try accepts(&trailing, "]"));
    var trailing_plus = try Engine.init(a, "[0-]a]", .{}, 100_000);
    defer trailing_plus.deinit();
    try std.testing.expect(try accepts(&trailing_plus, "0a]"));
    try std.testing.expect(try accepts(&trailing_plus, "-a]"));
    try std.testing.expect(!try accepts(&trailing_plus, "Aa]"));
    try std.testing.expectError(error.InvalidQuery, Engine.init(a, "[0-\\d]", .{}, 100_000));
    try std.testing.expectError(error.InvalidQuery, Engine.init(a, "[\\d-z]", .{}, 100_000));
    try std.testing.expectError(error.InvalidQuery, Engine.init(a, "[a-\\n]", .{}, 100_000));
}
