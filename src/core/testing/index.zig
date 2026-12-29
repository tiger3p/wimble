//! Test-only ownership of one isolated on-disk index path.
//! Uses std.testing's temporary directory, without adding an engine or runner.
const std = @import("std");

pub const Index = struct {
    temporary: std.testing.TmpDir,
    bytes: [std.fs.max_path_bytes]u8,
    length: usize,

    pub fn init() !Index {
        var result = Index{ .temporary = std.testing.tmpDir(.{}), .bytes = undefined, .length = 0 };
        errdefer result.temporary.cleanup();
        var parent: [std.fs.max_path_bytes]u8 = undefined;
        const length = try result.temporary.dir.realPath(std.testing.io, &parent);
        const full = try std.fmt.bufPrint(&result.bytes, "{s}/index", .{parent[0..length]});
        result.length = full.len;
        return result;
    }

    /// Borrow until deinit; no slice points into the temporary init stack.
    pub fn path(self: *const Index) []const u8 {
        return self.bytes[0..self.length];
    }

    pub fn deinit(self: *Index) void {
        self.temporary.cleanup();
        self.* = undefined;
    }
};

test "index fixtures own distinct paths and independent cleanup" {
    var first = try Index.init();
    var first_live = true;
    defer if (first_live) first.deinit();
    var second = try Index.init();
    defer second.deinit();
    try std.testing.expect(!std.mem.eql(u8, first.path(), second.path()));
    const io = std.testing.io;
    try std.Io.Dir.cwd().createDirPath(io, first.path());
    try std.Io.Dir.cwd().createDirPath(io, second.path());
    first.deinit();
    first_live = false;
    // Cleaning one fixture must leave the other fixture's actual directory openable.
    var surviving = try std.Io.Dir.cwd().openDir(io, second.path(), .{});
    surviving.close(io);
}
