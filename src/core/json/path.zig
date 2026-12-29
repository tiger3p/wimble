//! Canonical JSON key-segment paths and their length-delimited encoding.
const std = @import("std");
const A = std.mem.Allocator;

/// Each segment consumes a four-byte length header, including an empty key.
pub fn fitsSegment(path_bytes: usize, segment_bytes: usize) bool {
    const limit = 16 * 1024;
    return path_bytes <= limit - 4 and segment_bytes <= limit - 4 - path_bytes;
}

pub fn encodePath(a: A, path: []const []const u8) ![]const u8 {
    if (path.len == 0 or path.len > 128) return error.InvalidQuery;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    for (path) |segment| {
        if (!std.unicode.utf8ValidateSlice(segment) or !fitsSegment(bytes.items.len, segment.len)) return error.InvalidQuery;
        var size: [4]u8 = undefined;
        std.mem.writeInt(u32, &size, @intCast(segment.len), .little);
        try bytes.appendSlice(a, &size);
        try bytes.appendSlice(a, segment);
    }
    return bytes.toOwnedSlice(a);
}

/// Short-lived validated view used only during synchronous preparation. Input
/// segments must remain unchanged until encode; the returned bytes own them.
const CanonicalData = struct {
    input: []const []const u8,
    expand: bool,
    size: usize,
};

pub const Canonical = struct {
    data: CanonicalData,

    pub fn init(path: []const []const u8, expand: bool) !Canonical {
        if (path.len == 0 or path.len > 128) return error.InvalidQuery;
        var bytes: usize = 0;
        var segments: usize = 0;
        for (path) |raw| {
            if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidQuery;
            if (expand) {
                var parts = std.mem.splitScalar(u8, raw, '.');
                while (parts.next()) |part| {
                    if (segments == 128 or !fitsSegment(bytes, part.len)) return error.InvalidQuery;
                    bytes += 4 + part.len;
                    segments += 1;
                }
            } else {
                if (segments == 128 or !fitsSegment(bytes, raw.len)) return error.InvalidQuery;
                bytes += 4 + raw.len;
                segments += 1;
            }
        }
        return .{ .data = .{ .input = path, .expand = expand, .size = bytes } };
    }

    pub fn encode(self: Canonical, a: A) ![]const u8 {
        const result = try a.alloc(u8, self.data.size);
        var at: usize = 0;
        for (self.data.input) |raw| {
            if (self.data.expand) {
                var parts = std.mem.splitScalar(u8, raw, '.');
                while (parts.next()) |part| writeSegment(result, &at, part);
            } else writeSegment(result, &at, raw);
        }
        std.debug.assert(at == result.len);
        return result;
    }
};

pub fn canonicalEncodedSize(path: []const []const u8, expand: bool) !usize {
    return (try Canonical.init(path, expand)).data.size;
}

/// Owns the canonical encoded path; callers retain no borrow of the input
/// segment array or segment bytes after this returns.
pub fn encodeCanonicalPath(a: A, path: []const []const u8, expand: bool) ![]const u8 {
    return (try Canonical.init(path, expand)).encode(a);
}

fn writeSegment(output: []u8, at: *usize, segment: []const u8) void {
    std.mem.writeInt(u32, output[at.*..][0..4], @intCast(segment.len), .little);
    at.* += 4;
    @memcpy(output[at.*..][0..segment.len], segment);
    at.* += segment.len;
}

pub fn canonicalPath(a: A, path: []const []const u8, expand: bool) ![]const []const u8 {
    if (path.len == 0 or path.len > 128) return error.InvalidQuery;
    var result: std.ArrayList([]const u8) = .empty;
    errdefer result.deinit(a);
    for (path) |segment| {
        if (expand) {
            var parts = std.mem.splitScalar(u8, segment, '.');
            while (parts.next()) |part| {
                if (result.items.len == 128) return error.InvalidQuery;
                try result.append(a, part);
            }
        } else try result.append(a, segment);
    }
    return result.toOwnedSlice(a);
}
/// Uses the caller's query arena, which owns all segments on success or error.
pub fn splitPath(a: A, raw: []const u8) ![]const []const u8 {
    var path: std.ArrayList([]const u8) = .empty;
    var segment: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\') {
            i += 1;
            if (i == raw.len) return error.InvalidQuery;
            try segment.append(a, raw[i]);
        } else if (raw[i] == '.') {
            try path.append(a, try segment.toOwnedSlice(a));
        } else try segment.append(a, raw[i]);
    }
    try path.append(a, try segment.toOwnedSlice(a));
    return path.toOwnedSlice(a);
}
