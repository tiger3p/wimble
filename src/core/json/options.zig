//! Persisted JSON field options and ownership, independent of value codecs.
const path_mod = @import("path.zig");
const std = @import("std");
const A = std.mem.Allocator;

pub const Options = struct {
    analyzed_strings: bool = false,
    /// Explicit canonical key-segment paths receiving exact filter indexes (at most 256).
    indexed_paths: []const []const []const u8 = &.{},
    expand_dots: bool = false,
    max_depth: usize = 64,
    max_nodes: usize = 100_000,
    max_values: usize = 65_536,
    max_bytes: usize = 16 * 1024 * 1024,
    pub fn validate(o: Options) !void {
        if (o.indexed_paths.len > 256) return error.InvalidJsonConfig;
        for (o.indexed_paths) |path| {
            if (path.len == 0 or path.len > 128) return error.InvalidJsonConfig;
            var bytes: usize = 0;
            for (path) |part| {
                if (!std.unicode.utf8ValidateSlice(part) or !path_mod.fitsSegment(bytes, part.len)) return error.InvalidJsonConfig;
                bytes += part.len + 4;
            }
        }
        if (o.max_depth == 0 or o.max_depth > 128 or o.max_nodes == 0 or o.max_nodes > 1_000_000 or o.max_values == 0 or o.max_values > 1_000_000 or o.max_bytes < 8 or o.max_bytes > 64 * 1024 * 1024) return error.InvalidJsonConfig;
    }
    pub fn eql(left: Options, right: Options) bool {
        if (left.analyzed_strings != right.analyzed_strings or left.expand_dots != right.expand_dots or left.max_depth != right.max_depth or left.max_nodes != right.max_nodes or left.max_values != right.max_values or left.max_bytes != right.max_bytes or left.indexed_paths.len != right.indexed_paths.len) return false;
        for (left.indexed_paths, right.indexed_paths) |l, r| {
            if (l.len != r.len) return false;
            for (l, r) |a, b| if (!std.mem.eql(u8, a, b)) return false;
        }
        return true;
    }
    pub fn clone(o: Options, a: A) !Options {
        try o.validate();
        var result = o;
        const paths = try a.alloc([]const []const u8, o.indexed_paths.len);
        var initialized: usize = 0;
        errdefer {
            for (paths[0..initialized]) |path| {
                for (path) |part| a.free(part);
                a.free(path);
            }
            a.free(paths);
        }
        for (o.indexed_paths, paths) |path, *target| {
            const canonical = path_mod.canonicalPath(a, path, o.expand_dots) catch |err| return if (err == error.OutOfMemory) err else error.InvalidJsonConfig;
            defer a.free(canonical);
            const encoded = path_mod.encodePath(a, canonical) catch |err| return if (err == error.OutOfMemory) err else error.InvalidJsonConfig;
            defer a.free(encoded);
            for (paths[0..initialized]) |previous| {
                if (previous.len != canonical.len) continue;
                var same = true;
                for (previous, canonical) |left, right| same = same and std.mem.eql(u8, left, right);
                if (same) return error.InvalidJsonConfig;
            }
            const owned = try a.alloc([]const u8, canonical.len);
            errdefer a.free(owned);
            var copied: usize = 0;
            errdefer for (owned[0..copied]) |part| a.free(part);
            for (canonical, owned) |part, *copy| {
                copy.* = try a.dupe(u8, part);
                copied += 1;
            }
            target.* = owned;
            initialized += 1;
        }
        result.indexed_paths = paths;
        return result;
    }
    pub fn deinit(o: Options, a: A) void {
        for (o.indexed_paths) |path| {
            for (path) |part| a.free(part);
            a.free(path);
        }
        a.free(o.indexed_paths);
    }
};
