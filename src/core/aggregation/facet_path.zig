//! Canonical facet paths. Raw preserves the original slash-separated contract;
//! escaped distinguishes component slashes/backslashes without changing storage.
const allocation_test_mod = @import("../testing/allocations.zig");
const std = @import("std");
pub const Encoding = enum { raw, escaped };

pub fn validate(path: []const u8, encoding: Encoding) !void {
    if (path.len == 0 or path[0] != '/' or !std.unicode.utf8ValidateSlice(path)) return error.InvalidFacetPath;
    if (path.len == 1) return;
    var start: usize = 1;
    while (true) {
        const end = try componentEnd(path, start, encoding);
        if (end == start) return error.InvalidFacetPath;
        if (end == path.len) return;
        start = end + 1;
    }
}

fn componentEnd(path: []const u8, start: usize, encoding: Encoding) !usize {
    var i = start;
    while (i < path.len) : (i += 1) {
        switch (path[i]) {
            '/' => return i,
            0 => if (encoding == .escaped) return error.InvalidFacetPath,
            '\\' => if (encoding == .escaped) {
                i += 1;
                if (i == path.len or (path[i] != '/' and path[i] != '\\')) return error.InvalidFacetPath;
            },
            else => {},
        }
    }
    return path.len;
}

/// Returns a borrowed canonical prefix at exactly `depth` below root.
/// Root itself and shallower paths do not form descendant buckets.
pub fn descendant(path: []const u8, root: []const u8, depth: usize, encoding: Encoding) !?[]const u8 {
    try validate(root, encoding);
    if (depth == 0) return error.InvalidQuery;
    return descendantValidatedRoot(path, root, depth, encoding);
}

/// Caller validates root once before collecting documents.
pub fn descendantValidatedRoot(path: []const u8, root: []const u8, depth: usize, encoding: Encoding) !?[]const u8 {
    try validate(path, encoding);
    var offset: usize = if (std.mem.eql(u8, root, "/")) 1 else blk: {
        if (!std.mem.startsWith(u8, path, root) or path.len <= root.len or path[root.len] != '/') return null;
        break :blk root.len + 1;
    };
    if (offset >= path.len) return null;
    for (0..depth) |i| {
        const end = try componentEnd(path, offset, encoding);
        if (i + 1 == depth) return path[0..end];
        if (end == path.len) return null;
        offset = end + 1;
    }
    return error.InvalidQuery;
}

/// Caller owns the returned canonical escaped path. Empty component list is root.
pub fn encode(allocator: std.mem.Allocator, components: []const []const u8) ![]u8 {
    if (components.len == 0) return allocator.dupe(u8, "/");
    var size: usize = 0;
    for (components) |component| {
        if (component.len == 0 or !std.unicode.utf8ValidateSlice(component) or std.mem.indexOfScalar(u8, component, 0) != null) return error.InvalidFacetPath;
        size = std.math.add(usize, size, 1) catch return error.QueryTooComplex;
        for (component) |byte| size = std.math.add(usize, size, if (byte == '/' or byte == '\\') @as(usize, 2) else 1) catch return error.QueryTooComplex;
    }
    const result = try allocator.alloc(u8, size);
    var i: usize = 0;
    for (components) |component| {
        result[i] = '/';
        i += 1;
        for (component) |byte| {
            if (byte == '/' or byte == '\\') {
                result[i] = '\\';
                i += 1;
            }
            result[i] = byte;
            i += 1;
        }
    }
    return result;
}

pub const Decoded = struct {
    allocator: std.mem.Allocator,
    storage: []u8,
    components: [][]const u8,
    pub fn deinit(self: *Decoded) void {
        self.allocator.free(self.components);
        self.allocator.free(self.storage);
        self.* = undefined;
    }
};

/// Components own their backing bytes; they do not borrow the input path.
pub fn decode(allocator: std.mem.Allocator, path: []const u8, encoding: Encoding) !Decoded {
    try validate(path, encoding);
    var count: usize = 0;
    var start: usize = 1;
    while (start < path.len) {
        count += 1;
        start = (try componentEnd(path, start, encoding)) + 1;
    }
    const components = try allocator.alloc([]const u8, count);
    errdefer allocator.free(components);
    const storage = try allocator.alloc(u8, path.len);
    errdefer allocator.free(storage);
    var input: usize = 1;
    var output: usize = 0;
    for (components) |*component| {
        const begin = output;
        const end = try componentEnd(path, input, encoding);
        while (input < end) : (input += 1) {
            if (encoding == .escaped and path[input] == '\\') input += 1;
            storage[output] = path[input];
            output += 1;
        }
        component.* = storage[begin..output];
        input = end + 1;
    }
    return .{ .allocator = allocator, .storage = storage, .components = components };
}

test "facet path escaped roundtrip boundaries and invalid inputs" {
    const a = std.testing.allocator;
    const components = [_][]const u8{ "한/글", "a\\b", "/", "\\", "leaf" };
    const path = try encode(a, &components);
    defer a.free(path);
    try std.testing.expectEqualStrings("/한\\/글/a\\\\b/\\//\\\\/leaf", path);
    var decoded = try decode(a, path, .escaped);
    defer decoded.deinit();
    for (components, decoded.components) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    try std.testing.expectEqualStrings("/한\\/글/a\\\\b", (try descendant(path, "/한\\/글", 1, .escaped)).?);
    try std.testing.expect((try descendant("/한\\/글씨/x", "/한\\/글", 1, .escaped)) == null);
    try std.testing.expect((try descendant("/a\\/b", "/a", 1, .escaped)) == null);
    try std.testing.expect((try descendant("/a", "/a", 1, .escaped)) == null);
    try std.testing.expect((try descendant("/a", "/", 2, .escaped)) == null);
    try std.testing.expectEqualStrings("/a\\", (try descendant("/a\\/b", "/", 1, .raw)).?);
    var root = try decode(a, "/", .escaped);
    defer root.deinit();
    try std.testing.expectEqual(@as(usize, 0), root.components.len);
    for ([_][]const u8{ "", "a", "//", "/a/", "/a//b", "/a\\", "/a\\q", "/a\x00b", "/\xff" }) |invalid| {
        try std.testing.expectError(error.InvalidFacetPath, validate(invalid, .escaped));
    }
    try std.testing.expectError(error.InvalidFacetPath, encode(a, &.{""}));
    try std.testing.expectError(error.InvalidFacetPath, encode(a, &.{"a\x00b"}));
    try std.testing.expectError(error.InvalidQuery, descendant("/a", "/", 0, .escaped));
}

fn allocationRoundtrip(a: std.mem.Allocator) !void {
    const path = try encode(a, &.{ "a/b", "c\\d" });
    defer a.free(path);
    var decoded = try decode(a, path, .escaped);
    defer decoded.deinit();
    try std.testing.expectEqualStrings("c\\d", decoded.components[1]);
}
test "facet path allocation failure cleanup" {
    try allocation_test_mod.checkAllFailures(std.testing.allocator, allocationRoundtrip, .{});
}
