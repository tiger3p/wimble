//! Private file-set staging. Rollback owns exactly the files this operation made.
const std = @import("std");
const directory = @import("../catalog/directory.zig");
const segment = @import("../catalog/segment.zig");
const A = std.mem.Allocator;
/// Only for a namespace proven empty before this operation, exclusively owned
/// until completion. Does not allocate while unwinding an allocation failure.
pub fn cleanupExclusive(target: *directory.Directory) void {
    target.clearSegments();
}
pub const File = struct { id: segment.SegmentId, ext: []const u8 };
pub const Stage = struct {
    allocator: A,
    scratch: std.heap.ArenaAllocator,
    target: *directory.Directory,
    files: std.ArrayList(File) = .empty,
    linked_bytes: u64 = 0,
    copied_bytes: u64 = 0,
    kept: bool = false,
    pub fn init(a: A, target: *directory.Directory) !Stage {
        try target.ensureLayout();
        if (!try target.isSegmentsEmpty()) return error.OutputNotEmpty;
        return .{ .allocator = a, .scratch = .init(a), .target = target };
    }
    pub fn deinit(self: *Stage) void {
        if (!self.kept) for (self.files.items) |file| self.target.deleteSegmentFile(&file.id, file.ext);
        self.files.deinit(self.allocator);
        self.scratch.deinit();
    }
    /// Reserve before mutation, so remembering a completed output cannot fail.
    pub fn prepare(self: *Stage, id: segment.SegmentId, ext: []const u8) !File {
        try self.files.ensureUnusedCapacity(self.allocator, 1);
        return .{ .id = id, .ext = try self.scratch.allocator().dupe(u8, ext) };
    }
    pub fn remember(self: *Stage, file: File) void {
        self.files.appendAssumeCapacity(file);
    }
    pub fn remove(self: *Stage, id: segment.SegmentId, ext: []const u8) void {
        for (self.files.items, 0..) |file, i| {
            if (std.mem.eql(u8, &file.id, &id) and std.mem.eql(u8, file.ext, ext)) {
                self.target.deleteSegmentFile(&file.id, file.ext);
                _ = self.files.swapRemove(i);
                return;
            }
        }
        unreachable; // Only this stage's successful output may be removed.
    }
    pub fn write(self: *Stage, id: segment.SegmentId, ext: []const u8, bytes: []const u8) !void {
        const file = try self.prepare(id, ext);
        self.remember(file);
        try self.target.writeSegmentFile(&id, ext, bytes);
    }
    pub fn link(self: *Stage, source: *const directory.Directory, before: segment.SegmentId, after: segment.SegmentId, ext: []const u8) !void {
        const file = try self.prepare(after, ext);
        const size = try source.segmentFileSize(&before, ext);
        const kind = try self.target.stageImmutableFile(source, &before, &after, ext);
        self.remember(file);
        switch (kind) {
            .linked => self.linked_bytes += size,
            .copied => self.copied_bytes += size,
        }
    }
};
