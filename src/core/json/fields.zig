//! Bounded dynamic typed JSON columns. Paths are length-delimited key segments;
//! scalar projections flatten arrays; object events retain occurrence boundaries.
const allocation_test_mod = @import("../testing/allocations.zig");
const path_mod = @import("path.zig");
const codec = @import("codec.zig");
const options_mod = @import("options.zig");
const index_mod = @import("../testing/index.zig");
const execution = @import("../runtime/execution.zig");
const strings_mod = @import("../values/strings.zig");
const query_memory_mod = @import("../runtime/memory.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");
const vector_index_mod = @import("../vector/index.zig");

const std = @import("std");
const TestIndex = index_mod.Index;
const A = std.mem.Allocator;

pub const Options = options_mod.Options;

pub const Value = codec.Value;
pub const Range = struct { min: ?Value = null, max: ?Value = null, include_min: bool = true, include_max: bool = true };
pub const Predicate = union(enum) { exists: void, equal: Value, range: Range };
pub const Query = struct { field: u16, path: []const []const u8, predicate: Predicate = .exists, encoded_path: []const u8 = &.{} };
fn numeric(v: Value) ?f128 {
    return switch (v) {
        .i64 => |x| @floatFromInt(x),
        .u64 => |x| @floatFromInt(x),
        .f64 => |x| if (std.math.isFinite(x)) @floatCast(x) else null,
        else => null,
    };
}
pub fn order(a: Value, b: Value) ?std.math.Order {
    if (numeric(a)) |x| {
        const y = numeric(b) orelse return null;
        return std.math.order(x, y);
    }
    if (a == .string and b == .string) return std.mem.order(u8, a.string, b.string);
    if (a == .boolean and b == .boolean) return std.math.order(@intFromBool(a.boolean), @intFromBool(b.boolean));
    return null;
}
pub fn matches(p: Predicate, v: Value) bool {
    switch (p) {
        .exists => return true,
        .equal => |x| return (order(v, x) orelse return false) == .eq,
        .range => |r| {
            if (r.min) |min| {
                const cmp = order(v, min) orelse return false;
                if (cmp == .lt or (cmp == .eq and !r.include_min)) return false;
            }
            if (r.max) |max| {
                const cmp = order(v, max) orelse return false;
                if (cmp == .gt or (cmp == .eq and !r.include_max)) return false;
            }
            return true;
        },
    }
}

/// Shared flattened-path predicate for checked file rows and prepared RAM rows.
/// Consume the selected value completely, preserving checked-tail failures.
pub fn matchesRow(a: A, row: anytype, query: Query) !bool {
    for (0..row.len()) |i| {
        var it = codec.RowIterator{ .events = try row.events(a, i) };
        var matched = false;
        while (try it.next()) |entry| {
            if (std.mem.eql(u8, entry.path, query.encoded_path) and matches(query.predicate, entry.value)) matched = true;
        }
        if (matched) return true;
    }
    return false;
}
pub fn literal(text: []const u8) !Value {
    if (std.mem.eql(u8, text, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, text, "false")) return .{ .boolean = false };
    if (text.len == 0) return error.InvalidJsonNumber;
    if (std.mem.indexOfAny(u8, text, ".eE") != null) {
        const v = std.fmt.parseFloat(f64, text) catch return error.InvalidJsonNumber;
        if (!std.math.isFinite(v)) return error.InvalidJsonNumber;
        return .{ .f64 = if (v == 0) 0 else v };
    }
    if (text[0] == '-') return .{ .i64 = std.fmt.parseInt(i64, text, 10) catch return error.InvalidJsonNumber };
    const v = std.fmt.parseInt(u64, text, 10) catch return error.InvalidJsonNumber;
    return if (v <= std.math.maxInt(i64)) .{ .i64 = @intCast(v) } else .{ .u64 = v };
}
fn validValue(v: Value) !void {
    switch (v) {
        .string => |s| if (s.len > 16 * 1024 * 1024 or !std.unicode.utf8ValidateSlice(s)) return error.InvalidQuery,
        .f64 => |x| if (!std.math.isFinite(x)) return error.InvalidQuery,
        else => {},
    }
}
fn cloneValue(a: A, v: Value) !Value {
    try validValue(v);
    return if (v == .string) .{ .string = try a.dupe(u8, v.string) } else v;
}
/// Allocator must belong to the caller's request arena, including error paths.
pub fn prepare(a: A, q: Query, options: Options) !Query {
    if (q.path.len == 0 or q.path.len > 128) return error.InvalidQuery;
    const canonical = try canonicalPath(a, q.path, options.expand_dots);
    defer a.free(canonical);
    const path = try a.alloc([]const u8, canonical.len);
    for (canonical, path) |s, *out| out.* = try a.dupe(u8, s);
    const encoded = try encodePath(a, path);
    return .{ .field = q.field, .path = path, .predicate = try preparePredicate(a, q.predicate), .encoded_path = encoded };
}
/// Shared checked preparation for scalar and correlated JSON predicates.
pub fn preparePredicate(a: A, input: Predicate) !Predicate {
    var predicate = input;
    switch (input) {
        .equal => |v| predicate = .{ .equal = try cloneValue(a, v) },
        .range => |r| {
            if (r.min) |v| try validValue(v);
            if (r.max) |v| try validValue(v);
            if (r.min) |min| if (r.max) |max| if ((order(min, max) orelse return error.InvalidQuery) == .gt) return error.InvalidQuery;
            if (r.min) |v| if (v == .boolean) return error.InvalidQuery;
            if (r.max) |v| if (v == .boolean) return error.InvalidQuery;
            predicate = .{ .range = .{ .min = if (r.min) |v| try cloneValue(a, v) else null, .max = if (r.max) |v| try cloneValue(a, v) else null, .include_min = r.include_min, .include_max = r.include_max } };
        },
        else => {},
    }
    return predicate;
}
pub const encodePath = path_mod.encodePath;
pub const splitPath = path_mod.splitPath;
const canonicalPath = path_mod.canonicalPath;

fn Encoder(comptime emit: bool) type {
    return struct {
        a: A,
        options: Options,
        output: if (emit) std.ArrayList(u8) else usize = if (emit) .empty else 0,
        path: std.ArrayList(u8) = .empty,
        path_segments: usize = 0,
        nodes: usize = 0,
        values: u32 = 0,
        fn append(e: *@This(), bytes: []const u8) !void {
            try execution.charge(bytes.len + 1);
            if (bytes.len > (e.options.max_bytes + 8) -| e.outputLength()) return error.JsonTooComplex;
            if (emit) try e.output.appendSlice(e.a, bytes) else e.output += bytes.len;
        }
        fn outputLength(e: *const @This()) usize {
            return if (emit) e.output.items.len else e.output;
        }
        fn integer(e: *@This(), comptime T: type, n: T) !void {
            var bytes: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &bytes, n, .little);
            try e.append(&bytes);
        }
        fn push(e: *@This(), key: []const u8) !void {
            if (e.path_segments == 128) return error.JsonTooComplex;
            if (!path_mod.fitsSegment(e.path.items.len, key.len)) return error.JsonTooComplex;
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, @intCast(key.len), .little);
            try e.path.appendSlice(e.a, &bytes);
            try e.path.appendSlice(e.a, key);
            e.path_segments += 1;
        }
        fn walk(e: *@This(), v: std.json.Value, depth: usize) anyerror!void {
            try execution.charge(1);
            e.nodes += 1;
            if (depth > e.options.max_depth or e.nodes > e.options.max_nodes) return error.JsonTooComplex;
            switch (v) {
                .object => |object| {
                    try e.integer(u8, @backingInt(codec.Tag.object));
                    try e.integer(u32, @intCast(e.path.items.len));
                    try e.append(e.path.items);
                    var it = object.iterator();
                    while (it.next()) |entry| {
                        const start = e.path.items.len;
                        const segments = e.path_segments;
                        defer {
                            e.path.items.len = start;
                            e.path_segments = segments;
                        }
                        if (e.options.expand_dots) {
                            var parts = std.mem.splitScalar(u8, entry.key_ptr.*, '.');
                            while (parts.next()) |part| try e.push(part);
                        } else try e.push(entry.key_ptr.*);
                        try e.walk(entry.value_ptr.*, depth + 1);
                    }
                    try e.integer(u8, @backingInt(codec.Tag.end));
                },
                .array => |array| for (array.items) |item| try e.walk(item, depth + 1),
                .null => {},
                else => {
                    if (e.values == e.options.max_values) return error.JsonTooComplex;
                    const value: Value = switch (v) {
                        .string => |s| .{ .string = s },
                        .bool => |b| .{ .boolean = b },
                        .number_string => |s| try literal(s),
                        else => return error.InvalidJson,
                    };
                    try e.integer(u8, @backingInt(codec.Tag.leaf));
                    try e.integer(u32, @intCast(e.path.items.len));
                    try e.append(e.path.items);
                    try e.integer(u8, @backingInt(value));
                    switch (value) {
                        .string => |s| {
                            try e.integer(u32, @intCast(s.len));
                            try e.append(s);
                        },
                        .boolean => |b| {
                            try e.integer(u32, 1);
                            try e.integer(u8, @intFromBool(b));
                        },
                        .i64 => |n| {
                            try e.integer(u32, 8);
                            try e.integer(i64, n);
                        },
                        .u64 => |n| {
                            try e.integer(u32, 8);
                            try e.integer(u64, n);
                        },
                        .f64 => |n| {
                            try e.integer(u32, 8);
                            try e.integer(u64, @bitCast(n));
                        },
                    }
                    e.values += 1;
                },
            }
        }
    };
}
pub fn encode(a: A, options: Options, text: []const u8) ![]const u8 {
    return encodeInput(true, true, a, options, text);
}
/// Only initial ingestion may use this constructor: the writer retains the
/// original stored JSON at the same field ordinal and document address.
pub fn encodeStored(a: A, options: Options, text: []const u8) ![]const u8 {
    return encodeInput(true, false, a, options, text);
}
/// Check source JSON and its complete encoded extent without allocating an
/// encoded image. Validation and writing share the same parser/walk/limits.
pub fn validateText(a: A, options: Options, text: []const u8) !void {
    return encodeInput(false, true, a, options, text);
}
/// Shared pre-parse bounds for source encoding and ordered JSON edits.
pub fn checkText(options: Options, text: []const u8) !void {
    try options.validate();
    if (text.len > options.max_bytes) return error.JsonTooComplex;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    try execution.charge(text.len);
    // Bound nesting before allocating the generic JSON tree.
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (text) |c| {
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                quoted = false;
            }
        } else if (c == '"') {
            quoted = true;
        } else if (c == '{' or c == '[') {
            depth += 1;
            if (depth > options.max_depth) return error.JsonTooComplex;
        } else if (c == '}' or c == ']') {
            depth -|= 1;
        }
    }
}
fn encodeInput(comptime emit: bool, comptime inline_source: bool, a: A, options: Options, text: []const u8) !(if (emit) []const u8 else void) {
    try checkText(options, text);
    const parsed = std.json.parseFromSlice(std.json.Value, a, text, .{ .parse_numbers = false }) catch |err| return if (err == error.OutOfMemory) err else error.InvalidJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidJson;
    var e = Encoder(emit){ .a = a, .options = options };
    defer e.path.deinit(a);
    errdefer if (emit) e.output.deinit(a);
    // The source and header are unavoidable output bytes. Reserve that lower
    // bound once, before event appends, instead of growing again for the source.
    if (emit) try e.output.ensureTotalCapacity(a, codec.header_len + if (inline_source) text.len else 0);
    try e.append("ZJS3");

    try e.integer(u32, 0);
    try e.integer(u32, 0);
    try e.integer(u32, if (inline_source) @intCast(text.len) else 0);
    try e.walk(parsed.value, 0);
    const event_end: u32 = @intCast(e.outputLength());
    // Source and event limits are independent, preserving the previous input limit.
    if (inline_source) {
        try execution.charge(text.len + 1);
        if (emit) try e.output.appendSlice(a, text) else e.output += text.len;
    }
    if (emit) {
        std.mem.writeInt(u32, e.output.items[8..12], event_end, .little);
        std.mem.writeInt(u32, e.output.items[4..8], e.values, .little);
        return e.output.toOwnedSlice(a);
    }
}
pub const source = codec.source;
pub const Entry = codec.Entry;
pub const Event = codec.Event;
pub const Events = codec.Events;
pub const Iterator = codec.Iterator;
/// Proves event decoding and source framing, not the source's JSON syntax.
/// Search-only consumers do not parse source text they never expose.
pub fn validateEvents(options: Options, bytes: []const u8) !?[]const u8 {
    var it = try Iterator.init(bytes, options);
    while (try it.next() != null) {}
    return source(bytes, options);
}
pub fn validate(options: Options, bytes: []const u8) !void {
    const raw = try validateEvents(options, bytes) orelse return;
    try execution.charge(raw.len);
    // Only the raw boundary scans source. Search consumes the event slice.
    // Writer construction couples source and events; persisted integrity preserves
    // that image. This validator checks framing and source domains, not equivalence.
    var stack: [512]u8 = undefined;
    var allocator = std.heap.FixedBufferAllocator.init(&stack);
    var scanner = std.json.Scanner.initCompleteInput(allocator.allocator(), raw);
    defer scanner.deinit();
    const Context = enum { array, key, value };
    var contexts: [128]Context = undefined;
    var depth: usize = 0;
    var nodes: usize = 0;
    var values: usize = 0;
    while (true) {
        const token = scanner.next() catch return error.CorruptFile;
        switch (token) {
            .end_of_document => break,
            .object_end, .array_end => {
                depth -= 1;
                continue;
            },
            .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => continue,
            .string => if (depth > 0 and contexts[depth - 1] == .key) {
                contexts[depth - 1] = .value;
                continue;
            },
            .number => |text| {
                _ = literal(text) catch return error.CorruptFile;
            },
            else => {},
        }
        if (nodes == 0 and token != .object_begin) return error.CorruptFile;
        nodes += 1;
        if (nodes > options.max_nodes) return error.CorruptFile;
        if (depth > 0 and contexts[depth - 1] == .value) contexts[depth - 1] = .key;
        if (token == .object_begin or token == .array_begin) {
            if (depth >= options.max_depth or depth == contexts.len) return error.CorruptFile;
            contexts[depth] = if (token == .object_begin) .key else .array;
            depth += 1;
        } else if (token != .null) {
            values += 1;
            if (values > options.max_values) return error.CorruptFile;
        }
    }
}

test "JSON text validation shares encoded limits work and failure cleanup" {
    const a = std.testing.allocator;
    const Check = struct {
        fn run(allocator: A, options: Options, text: []const u8) !void {
            try validateText(allocator, options, text);
        }
    };
    const cases = [_]struct { text: []const u8, options: Options = .{} }{
        .{ .text = "{\"a.b\":[1,true,null,{\"x\":\"\\uD83D\\uDE00\"}]}" },
        .{ .text = "{\"a.b\":[1,2]}", .options = .{ .expand_dots = true } },
        .{ .text = "{\"n\":18446744073709551615}" },
        .{ .text = "{\"n\":18446744073709551616}" },
        .{ .text = "{\"x\":1,\"x\":2}" },
        .{ .text = "{\"x\":[1,2]}", .options = .{ .max_values = 1 } },
        .{ .text = "{\"x\":[1,2]}", .options = .{ .max_nodes = 2 } },
        .{ .text = "{\"x\":{\"y\":1}}", .options = .{ .max_depth = 1 } },
        .{ .text = "{\"x\":1}", .options = .{ .max_bytes = 12 } },
        .{ .text = "{\"x\":1" },
        .{ .text = "[]" },
        .{ .text = "{\"x\":\"\xff\"}" },
    };
    for (cases) |case| {
        var writing = execution.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize) };
        writing.enter();
        const image = encode(a, case.options, case.text);
        writing.leave();
        var checking = execution.Scope{ .cancelled = null, .max_work = std.math.maxInt(usize) };
        checking.enter();
        const checked = validateText(a, case.options, case.text);
        checking.leave();
        if (image) |bytes| {
            defer a.free(bytes);
            try checked;
            try validate(case.options, bytes);
            try allocation_test_mod.checkAllFailures(a, Check.run, .{ case.options, case.text });
        } else |err| {
            try std.testing.expectError(err, checked);
        }
        try std.testing.expectEqual(writing.work.load(.monotonic), checking.work.load(.monotonic));
    }
    var limited = execution.Scope{ .cancelled = null, .max_work = 1 };
    limited.enter();
    defer limited.leave();
    try std.testing.expectError(error.QueryTooComplex, validateText(a, .{}, "{}"));
    var cancelled = std.atomic.Value(bool).init(true);
    var stopped = execution.Scope{ .cancelled = &cancelled, .max_work = 100 };
    stopped.enter();
    defer stopped.leave();
    try std.testing.expectError(error.SearchCancelled, validateText(a, .{}, "{}"));
}

pub const OwnedValues = struct {
    allocator: A,
    storage: *std.heap.ArenaAllocator,
    items: []const Value,
    requested_bytes: usize,
    pub fn deinit(self: *@This()) void {
        self.storage.deinit();
        self.allocator.destroy(self.storage);
        self.* = undefined;
    }
};
pub fn readOwned(a: A, row: anytype, path: []const []const u8, options: strings_mod.ReadOptions, json_options: Options) !OwnedValues {
    if (options.max_values == 0 or options.max_bytes == 0) return error.InvalidQuery;
    const storage = try a.create(std.heap.ArenaAllocator);
    storage.* = .init(a);
    errdefer {
        storage.deinit();
        a.destroy(storage);
    }
    var budget = query_memory_mod.Budget{ .backing = storage.allocator(), .max_bytes = options.max_bytes };
    const allocator = budget.allocator();
    return readOwnedInner(a, storage, allocator, &budget, row, path, options, json_options) catch |err| return if (budget.limited and err == error.OutOfMemory) error.QueryTooComplex else err;
}
fn readOwnedInner(a: A, storage: *std.heap.ArenaAllocator, allocator: A, budget: *query_memory_mod.Budget, row: anytype, path: []const []const u8, options: strings_mod.ReadOptions, json_options: Options) !OwnedValues {
    const canonical = try canonicalPath(allocator, path, json_options.expand_dots);
    const encoded = try encodePath(allocator, canonical);
    var values: std.ArrayList(Value) = .empty;
    if (row) |r| for (0..r.len()) |i| {
        var it = if (@hasDecl(@TypeOf(r), "jsonIterator")) try r.jsonIterator(allocator, i) else try Iterator.init(try r.at(allocator, i), json_options);
        while (try it.next()) |entry| {
            if (!std.mem.eql(u8, encoded, entry.path)) continue;
            if (values.items.len == options.max_values) return error.QueryTooComplex;
            const value = if (entry.value == .string) Value{ .string = try allocator.dupe(u8, entry.value.string) } else entry.value;
            try values.append(allocator, value);
        }
    };
    const items = try values.toOwnedSlice(allocator);
    return .{ .allocator = a, .storage = storage, .items = items, .requested_bytes = budget.requested };
}

test "JSON path byte limits agree across schema query and document encoding" {
    const a = std.testing.allocator;
    const key = try a.alloc(u8, 16 * 1024 - 4);
    defer a.free(key);
    @memset(key, 'k');
    // Two length headers plus this key exactly fill the path limit.
    const valid_path = [_][]const u8{ key[0 .. key.len - 4], "" };
    const invalid_path = [_][]const u8{ key, "" };
    for ([_]bool{ false, true }) |expand| {
        const options = Options{ .expand_dots = expand };
        const invalid = if (expand)
            try std.fmt.allocPrint(a, "{{\"{s}.\":1}}", .{key})
        else
            try std.fmt.allocPrint(a, "{{\"{s}\":{{\"\":1}}}}", .{key});
        defer a.free(invalid);
        if (encode(a, options, invalid)) |bytes| {
            defer a.free(bytes);
            // Before the fix, the writer emits a path its own reader rejects.
            try validate(options, bytes);
            return error.AcceptedOversizedJsonPath;
        } else |err| try std.testing.expectEqual(error.JsonTooComplex, err);

        var schema = lib_mod.schema.Schema.init(a);
        defer schema.deinit();
        _ = try schema.addField(.{ .name = "valid", .type = .json, .json_options = .{ .expand_dots = expand, .indexed_paths = &.{&valid_path} } });
        try std.testing.expectError(error.InvalidJsonConfig, schema.addField(.{ .name = "invalid", .type = .json, .json_options = .{ .expand_dots = expand, .indexed_paths = &.{&invalid_path} } }));
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const prepared = try prepare(alloc, .{ .field = 0, .path = &valid_path }, options);
        try std.testing.expectEqual(@as(usize, 16 * 1024), prepared.encoded_path.len);
        try std.testing.expectError(error.InvalidQuery, prepare(alloc, .{ .field = 0, .path = &invalid_path }, options));
        try std.testing.expectError(error.InvalidQuery, lib_mod.json_text.prefix(alloc, &invalid_path, options));
        const valid = if (expand)
            try std.fmt.allocPrint(a, "{{\"{s}.\":1}}", .{valid_path[0]})
        else
            try std.fmt.allocPrint(a, "{{\"{s}\":{{\"\":1}}}}", .{valid_path[0]});
        defer a.free(valid);
        const bytes = try encode(a, options, valid);
        defer a.free(bytes);
        try validate(options, bytes);
        var it = try Iterator.init(bytes, options);
        const entry = (try it.next()).?;
        try std.testing.expectEqualSlices(u8, prepared.encoded_path, entry.path);
        try std.testing.expectEqual(@as(i64, 1), entry.value.i64);
        try std.testing.expectEqual(@as(?Entry, null), try it.next());

        var fixture = try TestIndex.init();
        defer fixture.deinit();
        var writer = try lib_mod.IndexWriter.create(a, std.testing.io, fixture.path(), &schema);
        defer writer.deinit();
        try std.testing.expectError(error.JsonTooComplex, writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = invalid }} }));
        // A rejected input must not poison the writer or leak a partial document.
        try writer.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = valid }} });
        try writer.commit();
        var reader = try lib_mod.IndexReader.open(a, std.testing.io, fixture.path());
        defer reader.deinit();
        try std.testing.expectEqual(@as(u64, 1), try reader.count(alloc, .{ .root = .{ .json_path = .{ .field = 0, .path = &valid_path, .predicate = .{ .equal = .{ .i64 = 1 } } } } }));
        try std.testing.expectError(error.InvalidQuery, reader.count(alloc, .{ .root = .{ .json_path = .{ .field = 0, .path = &invalid_path } } }));
    }
}

test "JSON child path proof retains total component limit and suffix checks" {
    const a = std.testing.allocator;
    var parent: [253]u8 = undefined;
    for (&parent, 0..) |*byte, i| byte.* = if (i % 2 == 0) 'p' else '.';
    const text = try std.fmt.allocPrint(a, "{{\"{s}\":{{\"x\":1}}}}", .{parent});
    defer a.free(text);
    const bytes = try encode(a, .{ .expand_dots = true }, text);
    defer a.free(bytes);
    _ = try validateEvents(.{}, bytes);
    var events = try Events.init(bytes, .{});
    while (try events.next()) |event| if (event == .leaf) {
        const begin = @intFromPtr(event.leaf.path.ptr) - @intFromPtr(bytes.ptr);
        const end = begin + event.leaf.path.len;
        // A 127-component parent plus one child is valid; an extra empty
        // component must not evade the limit when prefix checks are reused.
        const overflow = try a.alloc(u8, bytes.len + 4);
        defer a.free(overflow);
        @memcpy(overflow[0..end], bytes[0..end]);
        @memset(overflow[end..][0..4], 0);
        @memcpy(overflow[end + 4 ..], bytes[end..]);
        std.mem.writeInt(u32, overflow[begin - 4 ..][0..4], @intCast(event.leaf.path.len + 4), .little);
        std.mem.writeInt(u32, overflow[8..12], std.mem.readInt(u32, bytes[8..12], .little) + 4, .little);
        try std.testing.expectError(error.CorruptFile, validateEvents(.{}, overflow));
        @constCast(bytes)[end - 1] = 0xff;
        try std.testing.expectError(error.CorruptFile, validateEvents(.{}, bytes));
        return;
    };
    return error.MissingLeaf;
}

test "JSON typed codec exact numeric domain escaped paths arrays and bounded corruption" {
    const a = std.testing.allocator;
    const input = "{\"n\":[9007199254740993,9007199254740992,18446744073709551615,-9223372036854775808,1.25,true,\"1\",null],\"a.b\":{\"\":\"literal\"},\"a\":{\"b\":\"nested\"},\"empty\":[],\"nul\\u0000key\":\"한글\"}";
    const bytes = try encode(a, .{}, input);
    defer a.free(bytes);
    try validate(.{}, bytes);
    const path = try encodePath(a, &.{"n"});
    defer a.free(path);
    var it = try Iterator.init(bytes, .{});
    var n: usize = 0;
    while (try it.next()) |entry| {
        if (!std.mem.eql(u8, entry.path, path)) continue;
        switch (n) {
            0 => try std.testing.expectEqual(@as(i64, 9007199254740993), entry.value.i64),
            1 => try std.testing.expectEqual(@as(i64, 9007199254740992), entry.value.i64),
            2 => try std.testing.expectEqual(std.math.maxInt(u64), entry.value.u64),
            3 => try std.testing.expectEqual(std.math.minInt(i64), entry.value.i64),
            4 => try std.testing.expectEqual(@as(f64, 1.25), entry.value.f64),
            5 => try std.testing.expect(entry.value.boolean),
            6 => try std.testing.expectEqualStrings("1", entry.value.string),
            else => return error.UnexpectedJsonLeaf,
        }
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 7), n);
    try std.testing.expectEqual(std.math.Order.gt, order(.{ .i64 = 9007199254740993 }, .{ .f64 = 9007199254740992 }).?);
    try std.testing.expectEqual(std.math.Order.lt, order(.{ .u64 = std.math.maxInt(u64) }, .{ .f64 = 18446744073709551616 }).?);
    for ([_][]const u8{ "[]", "true", "1", "{", "{\"x\":1,\"x\":2}" }) |text| try std.testing.expectError(error.InvalidJson, encode(a, .{}, text));
    try std.testing.expectError(error.InvalidJsonNumber, encode(a, .{}, "{\"n\":18446744073709551616}"));
    try std.testing.expectError(error.InvalidJsonNumber, encode(a, .{}, "{\"n\":1e999}"));
    try std.testing.expectError(error.JsonTooComplex, encode(a, .{ .max_depth = 1 }, "{\"x\":{\"y\":1}}"));
    try std.testing.expectError(error.JsonTooComplex, encode(a, .{ .max_nodes = 1 }, "{\"x\":1}"));
    try std.testing.expectError(error.JsonTooComplex, encode(a, .{ .max_values = 1 }, "{\"x\":[1,2]}"));
    try std.testing.expectError(error.JsonTooComplex, encode(a, .{ .max_bytes = 8 }, "{\"x\":1}"));
    for (0..bytes.len) |len| try std.testing.expectError(error.CorruptFile, validate(.{}, bytes[0..len]));
    const corrupt = try a.dupe(u8, bytes);
    defer a.free(corrupt);
    corrupt[8] = 99;
    try std.testing.expectError(error.CorruptFile, validate(.{}, corrupt));
    const AllocationCheck = struct {
        fn run(allocator: A) !void {
            const encoded = try encode(allocator, .{ .expand_dots = true }, input);
            defer allocator.free(encoded);
            try validate(.{}, encoded);
        }
    };
    try allocation_test_mod.checkAllFailures(a, AllocationCheck.run, .{});
}

test "JSON typed paths persist parser scopes updates NRT merge filters and owned lifetimes" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const dir_path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "meta", .type = .json, .multi_valued = true });
    _ = try schema.addField(.{ .name = "expanded", .type = .json, .json_options = .{ .expand_dots = true } });
    _ = try schema.addField(.{ .name = "id", .type = .string });
    _ = try schema.addField(.{ .name = "vector", .type = .vector, .dimensions = 2, .metric = .l2 });
    const inputs = [_][]const u8{
        "{\"n\":9007199254740993,\"a.b\":\"literal\",\"a\":{\"b\":\"nested\"},\"flag\":true,\"s\":\"123\",\"arr\":[{\"x\":1,\"y\":10},{\"x\":10,\"y\":1}],\"texts\":[\"raw text\",\"raw text\"],\"null\":null}",
        "{\"n\":9007199254740992,\"flag\":false,\"s\":\"other\",\"float\":1.25}",
        "{\"n\":18446744073709551615,\"empty\":[],\"obj\":{},\"texts\":\"second\"}",
        "{}",
    };
    var w = try zs.IndexWriter.create(a, io, dir_path, &schema);
    defer w.deinit();
    for (inputs, 0..) |input, i| {
        const vector = [2]f32{ @floatFromInt(i), 0 };
        try w.addEncodedDocument(.{ .fields = &.{ .{ .field_id = 0, .value = input }, .{ .field_id = 1, .value = "{\"a.b\":\"expanded\"}" }, .{ .field_id = 2, .value = if (i == 0) "first" else "other" } }, .vectors = &.{.{ .field_id = 3, .values = &vector }} });
        if (i == 0) try w.flushSegment();
    }
    try w.commit();
    var old = try zs.IndexReader.open(a, io, dir_path);
    defer old.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]struct { text: []const u8, count: u64 }{
        .{ .text = "meta.n:9007199254740993", .count = 1 },
        .{ .text = "meta.n:18446744073709551615", .count = 1 },
        .{ .text = "meta.n:[9007199254740993 TO *]", .count = 2 },
        .{ .text = "meta.n:{9007199254740992 TO 18446744073709551615}", .count = 1 },
        .{ .text = "meta.flag:true", .count = 1 },
        .{ .text = "meta.s:\"123\"", .count = 1 },
        .{ .text = "meta.s:123", .count = 0 },
        .{ .text = "meta.s:[\"123\" TO \"123\"]", .count = 1 },
        .{ .text = "meta.a\\.b:literal", .count = 1 },
        .{ .text = "meta.a.b:nested", .count = 1 },
        .{ .text = "expanded.a.b:expanded", .count = 4 },
        .{ .text = "expanded.a\\.b:expanded", .count = 4 },
        .{ .text = "meta.arr.x:1 AND meta.arr.y:1", .count = 1 }, // Deliberate flattened-array contract.
        .{ .text = "meta.texts:\"raw text\"", .count = 1 },
        .{ .text = "meta.n:(9007199254740993 OR 18446744073709551615)", .count = 2 },
        .{ .text = "meta.n:*", .count = 3 },
        .{ .text = "meta.null:*", .count = 0 },
        .{ .text = "meta.empty:*", .count = 0 },
        .{ .text = "meta.obj:*", .count = 0 },
        .{ .text = "meta:*", .count = 4 },
    }) |case| {
        const query = try zs.query_parser.parse(alloc, &old.schema, case.text);
        try std.testing.expectEqual(case.count, try old.count(alloc, query));
        try std.testing.expectEqualSlices(zs.search.Hit, try old.searchExhaustive(alloc, query, 10), try old.search(alloc, query, 10));
    }
    try std.testing.expectError(error.InvalidQuery, zs.query_parser.parse(alloc, &old.schema, "meta.n:18446744073709551616"));
    const exact = try zs.query_parser.parse(alloc, &old.schema, "meta.n:9007199254740993");
    var key = [_]u8{'n'};
    const caller_path = [_][]const u8{&key};
    const query: zs.search.Query = .{ .root = .{ .json_path = .{ .field = 0, .path = &caller_path, .predicate = .{ .equal = .{ .i64 = 9007199254740993 } } } } };
    var prepared = try old.prepare(a, query);
    defer prepared.deinit();
    key[0] = 's';
    try std.testing.expectEqual(@as(u64, 1), try old.countPrepared(alloc, &prepared));
    var texts = try old.jsonValues(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, &.{"texts"}, .{});
    defer texts.deinit();
    try std.testing.expectEqual(@as(usize, 2), texts.items.len);
    try std.testing.expectEqualStrings("raw text", texts.items[1].string);
    var retained: OwnedValues = undefined;
    {
        var temporary = try zs.IndexReader.open(a, io, dir_path);
        defer temporary.deinit();
        retained = try temporary.jsonValues(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, &.{"texts"}, .{});
    }
    defer retained.deinit();
    try std.testing.expectEqualStrings("raw text", retained.items[0].string);
    try std.testing.expectError(error.QueryTooComplex, old.jsonValues(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, &.{"texts"}, .{ .max_values = 1 }));
    try std.testing.expectError(error.QueryTooComplex, old.jsonValues(a, .{ .segment_ord = 0, .doc_id = 0 }, 0, &.{"texts"}, .{ .max_bytes = 1 }));
    var owned = try old.searchOwnedPrepared(a, &prepared, &.{}, 1, null, .{});
    defer owned.deinit();
    try std.testing.expectError(error.QueryTooComplex, old.searchOwned(a, exact, &.{}, 1, null, .{ .max_work = 10 }));
    var explanation = try old.explain(a, exact, .{ .segment_ord = 0, .doc_id = 0 }, .{});
    defer explanation.deinit();
    try std.testing.expect(explanation.root.matched);
    for ([_]vector_index_mod.Options{ .{ .mode = .exact }, .{ .mode = .ann, .visit_limit = 1 } }) |options| {
        const vector = try old.knnSearchPrepared(alloc, 3, &.{ 3, 0 }, 1, &prepared, options);
        try std.testing.expectEqual(@as(usize, 1), vector.hits.len);
        try std.testing.expectEqual(@as(u32, 0), vector.hits[0].segment_ord);
    }
    const AllocationCheck = struct {
        fn run(allocator: A, r: *zs.IndexReader, q: zs.search.Query) !void {
            var p = try r.prepare(allocator, q);
            defer p.deinit();
            var v = try r.jsonValues(allocator, .{ .segment_ord = 0, .doc_id = 0 }, 0, &.{"texts"}, .{});
            defer v.deinit();
            var result = try r.searchOwnedPrepared(allocator, &p, &.{}, 1, null, .{});
            defer result.deinit();
        }
    };
    try allocation_test_mod.checkAllFailures(a, AllocationCheck.run, .{ &old, exact });
    const target = try zs.query_parser.parse(alloc, &old.schema, "meta.n:9007199254740992");
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(target));
    try w.addEncodedDocument(.{ .fields = &.{.{ .field_id = 0, .value = "{\"n\":9007199254740993,\"texts\":\"changed\"}" }} });
    var nrt = try w.reader();
    defer nrt.deinit();
    try std.testing.expectEqual(@as(u64, 2), try nrt.count(alloc, exact));
    try std.testing.expectEqual(@as(u64, 1), try old.countPrepared(alloc, &prepared));
    try std.testing.expectError(error.StalePreparedQuery, nrt.countPrepared(alloc, &prepared));
    try std.testing.expectEqual(@as(usize, 1), try w.deleteQuery(try zs.query_parser.parse(alloc, &nrt.schema, "meta.n:18446744073709551615")));
    try w.optimize();
    try w.commit();
    var merged = try zs.IndexReader.open(a, io, dir_path);
    defer merged.deinit();
    try std.testing.expectEqual(@as(u64, 2), try merged.count(alloc, exact));
    try zs.integrity.checkIndex(a, io, dir_path);
    try std.testing.expectEqual(@as(usize, 2), try w.deleteQuery(exact));
    var cleared = try w.reader();
    defer cleared.deinit();
    try std.testing.expectEqual(@as(u64, 0), try cleared.count(alloc, exact));
    try std.testing.expectEqualStrings("raw text", texts.items[0].string);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    const manifest = try dir.readFileAlloc(io, "meta.json", a, .limited(1 << 20));
    defer a.free(manifest);
    const parsed_manifest = try std.json.parseFromSlice(std.json.Value, a, manifest, .{});
    defer parsed_manifest.deinit();
    // JSON options are invalid when attached to a non-JSON field.
    for (parsed_manifest.value.object.getPtr("schema").?.array.items) |*field| {
        const type_value = field.object.getPtr("type").?;
        if (std.mem.eql(u8, type_value.string, "json")) type_value.* = .{ .string = "string" };
    }
    const options_only = try std.json.Stringify.valueAlloc(a, parsed_manifest.value, .{});
    defer a.free(options_only);
    try dir.writeFile(io, .{ .sub_path = "meta.json", .data = options_only });
    // Manifest loading propagates Schema.addField validation errors unchanged.
    const opened = zs.IndexReader.open(a, io, dir_path);
    defer if (opened) |value| {
        var unexpected = value;
        unexpected.deinit();
    } else |_| {};
    try std.testing.expectError(error.InvalidJsonConfig, opened);
    try dir.writeFile(io, .{ .sub_path = "meta.json", .data = manifest });
}

test "JSON typed paths pinned Tantivy raw terms escaped keys and flattened arrays" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "meta", .type = .json });
    _ = try schema.addField(.{ .name = "expanded", .type = .json, .json_options = .{ .expand_dots = true } });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const docs = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/fixtures/tantivy_json_docs.jsonl", alloc, .limited(1 << 20));
    var rows = std.mem.tokenizeScalar(u8, docs, '\n');
    while (rows.next()) |row| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, row, .{ .parse_numbers = false });
        defer parsed.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = 0, .value = try std.json.Stringify.valueAlloc(alloc, parsed.value.object.get("meta").?, .{}) },
            .{ .field_id = 1, .value = try std.json.Stringify.valueAlloc(alloc, parsed.value.object.get("expanded").?, .{}) },
        } });
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    const fixture = try std.Io.Dir.cwd().readFileAlloc(io, "testdata/fixtures/tantivy_json_paths.tsv", alloc, .limited(1 << 20));
    rows = std.mem.tokenizeScalar(u8, fixture, '\n');
    var count: usize = 0;
    while (rows.next()) |row| {
        var cells = std.mem.splitScalar(u8, row, '\t');
        var query = try zs.query_parser.parse(alloc, &reader.schema, cells.next().?);
        // Both adapters explicitly wrap the entire query, including Boolean sums.
        // The TSV retains Tantivy's unwrapped native scores in a separate column.
        const child = try alloc.create(zs.search.Node);
        child.* = query.root;
        query.root = .{ .constant_score = child };
        const hits = try reader.search(alloc, query, 20);
        try std.testing.expectEqualSlices(zs.search.Hit, try reader.searchExhaustive(alloc, query, 20), hits);
        var ids = std.mem.tokenizeScalar(u8, cells.next().?, ',');
        for (hits) |hit| {
            try std.testing.expectEqual(try std.fmt.parseInt(u32, ids.next() orelse return error.MissingNativeHit, 10), hit.doc_id);
            try std.testing.expectEqual(@as(u32, 0), hit.segment_ord);
            try std.testing.expectEqual(@as(f32, 1), hit.score);
        }
        try std.testing.expect(ids.next() == null);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 14), count);
}

test "JSON current source limits preserve input budget and reject malformed source" {
    const a = std.testing.allocator;
    const padded = "{}                              ";
    const encoded = try encode(a, .{ .max_bytes = padded.len }, padded);
    defer a.free(encoded);
    try std.testing.expect(encoded.len > padded.len);
    try validate(.{ .max_bytes = padded.len }, encoded);
    try std.testing.expectEqualStrings(padded, (try source(encoded, .{ .max_bytes = padded.len })).?);
    const end = std.mem.readInt(u32, encoded[8..12], .little);
    const malformed = [_]struct { text: []const u8, options: Options = .{} }{
        .{ .text = "{\"n\":1e999}" },
        .{ .text = "{\"n\":18446744073709551616}" },
        .{ .text = "{\"n\":[[]]}", .options = .{ .max_depth = 2 } },
        .{ .text = "{\"n\":[null,null]}", .options = .{ .max_nodes = 3 } },
        .{ .text = "{\"n\":[1,2]}", .options = .{ .max_values = 1 } },
    };
    for (malformed) |item| {
        const image = try a.alloc(u8, end + item.text.len);
        defer a.free(image);
        @memcpy(image[0..end], encoded[0..end]);
        std.mem.writeInt(u32, image[12..16], @intCast(item.text.len), .little);
        @memcpy(image[end..], item.text);
        try std.testing.expectEqualStrings(item.text, (try validateEvents(item.options, image)).?);
        try std.testing.expectError(error.CorruptFile, validate(item.options, image));
    }
}

test "ZS-361 JSON numeric order and matches return null/false on NaN without UB" {
    const nan = Value{ .f64 = std.math.nan(f64) };
    const one = Value{ .i64 = 1 };
    const one_f = Value{ .f64 = 1.0 };
    try std.testing.expect(order(nan, one) == null);
    try std.testing.expect(order(one, nan) == null);
    try std.testing.expect(order(nan, one_f) == null);
    try std.testing.expect(order(nan, nan) == null);
    try std.testing.expect(!matches(.{ .equal = one }, nan));
    try std.testing.expect(!matches(.{ .equal = nan }, one));
    try std.testing.expect(!matches(.{ .range = .{ .min = one, .max = one_f } }, nan));
    try std.testing.expect(!matches(.{ .range = .{ .min = nan } }, one));
    try std.testing.expect(matches(.exists, nan));
    for ([_]Value{ .{ .f64 = std.math.inf(f64) }, .{ .f64 = -std.math.inf(f64) } }) |non_finite| {
        try std.testing.expect(order(non_finite, one) == null);
        try std.testing.expect(order(one, non_finite) == null);
        try std.testing.expect(!matches(.{ .equal = one }, non_finite));
        try std.testing.expect(!matches(.{ .range = .{ .min = one } }, non_finite));
    }
}
