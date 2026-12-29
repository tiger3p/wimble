//! Test-only convenience wrappers around production workspace-based postings writers.
const std = @import("std");
const storage_io = @import("../storage/io.zig");
const postings_mod = @import("../storage/postings.zig");

const Allocator = std.mem.Allocator;
const Error = storage_io.Error;
const Sink = storage_io.Sink;
const ListSink = storage_io.ListSink;
const BlockScoreCtx = postings_mod.BlockScoreCtx;
const PostingsWorkspace = postings_mod.PostingsWorkspace;

pub fn writePostings(
    sink: *Sink,
    positions_sink: *Sink,
    gpa: Allocator,
    doc_ids: []const u32,
    freqs: []const u32,
    positions: []const u32,
    has_positions: bool,
    score_ctx: ?BlockScoreCtx,
) Error!u64 {
    var workspace = PostingsWorkspace.init(gpa);
    defer workspace.deinit();
    return (try postings_mod.writePostingsWithWorkspace(sink, positions_sink, &workspace, doc_ids, freqs, positions, has_positions, score_ctx)).offset;
}

pub fn appendPostings(
    list: *std.ArrayList(u8),
    positions_list: *std.ArrayList(u8),
    gpa: Allocator,
    doc_ids: []const u32,
    freqs: []const u32,
    positions: []const u32,
    has_positions: bool,
) Error!u64 {
    var ls = ListSink{ .list = list, .gpa = gpa };
    var sk = ls.sink();
    sk.pos = @intCast(list.items.len);
    var ps = ListSink{ .list = positions_list, .gpa = gpa };
    var position_sink = ps.sink();
    position_sink.pos = @intCast(positions_list.items.len);
    return writePostings(&sk, &position_sink, gpa, doc_ids, freqs, positions, has_positions, null);
}
