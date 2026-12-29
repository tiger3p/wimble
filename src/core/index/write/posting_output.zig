//! Seal borrowed posting buffers into term, posting, position and statistics files.
//! Owns file abort/finish and temporary encoding work; never publishes a manifest.
const directory = @import("../catalog/directory.zig");
const schema_mod = @import("../../model/schema.zig");
const posting_buffer = @import("posting_buffer.zig");
const term_dict_codec = @import("../../storage/terms.zig");
const posting_codec = @import("../../storage/postings.zig");
const term_stats_mod = @import("../../storage/term_stats.zig");
const segment_stats = @import("segment_stats.zig");
const std = @import("std");

/// Borrowed for this synchronous write. The caller must not mutate buffers.
pub const Input = struct {
    schema: *const schema_mod.Schema,
    documents: u32,
    fields: []const ?*posting_buffer.FieldMem,
    norms: []const std.ArrayList(u8),
    doc_counts: []const u32 = &.{},
    total_tokens: []const u64,
    stats_out: ?*segment_stats.SegmentStats.Builder = null,
};

pub fn write(gpa: std.mem.Allocator, io: std.Io, dir: *directory.Directory, segid_str: []const u8, input: Input) !void {
    // .term + .idx + .pos — 파일 싱크로 직접 기록
    const term_fs = try directory.FileSink.create(gpa, io, dir, segid_str, directory.ext_term);
    var term_fs_finished = false;
    errdefer if (!term_fs_finished) term_fs.abort();
    const idx_fs = try directory.FileSink.create(gpa, io, dir, segid_str, directory.ext_idx);
    var idx_fs_finished = false;
    errdefer if (!idx_fs_finished) idx_fs.abort();
    const pos_fs = try directory.FileSink.create(gpa, io, dir, segid_str, directory.ext_pos);
    var pos_fs_finished = false;
    errdefer if (!pos_fs_finished) pos_fs.abort();
    var tdw = term_dict_codec.TermDictWriter.init(gpa, term_fs.sink()) catch |err| return term_fs.resolveError(err);
    defer tdw.deinit();
    var idx_sink = idx_fs.sink();
    var pos_sink = pos_fs.sink();
    var postings_workspace = posting_codec.PostingsWorkspace.init(gpa);
    defer postings_workspace.deinit();
    var pos_scratch: std.ArrayList(u32) = .empty;
    defer pos_scratch.deinit(gpa);
    const stats_fs = try directory.FileSink.create(gpa, io, dir, segid_str, directory.ext_term_stats);
    var stats_finished = false;
    errdefer if (!stats_finished) stats_fs.abort();
    var stats_writer = term_stats_mod.Writer.init(gpa, stats_fs.sink(), input.documents, input.schema.numFields()) catch |err| return stats_fs.resolveError(err);
    defer stats_writer.deinit();

    const nf = input.schema.numFields();
    var fid: u16 = 0;
    while (fid < nf) : (fid += 1) {
        const fm = input.fields[fid] orelse continue;
        const def = input.schema.field(fid);
        try tdw.beginField(fid);
        if (input.stats_out) |sb| {
            const field_docs: u32 = if (fid < input.doc_counts.len) input.doc_counts[fid] else 0;
            const field_tokens: u64 = if (fid < input.total_tokens.len) input.total_tokens[fid] else 0;
            try sb.beginField(fid, field_docs, field_tokens);
        }
        // 용어 정렬 (인덱스 정렬 — 맵의 key/value 대응 유지)
        const keys = fm.map.keys();
        const order = try @import("../term_order.zig").create(gpa, keys);
        defer gpa.free(order);
        const norm_col: []const u8 = if (input.schema.hasNorms(fid)) input.norms[input.schema.normColumnOf(fid).?].items else &.{};
        const sctx = posting_codec.BlockScoreCtx{ .norm_column = norm_col };
        for (order) |ref| {
            const i = ref.index;
            const term = keys[i];
            const td = &fm.map.values()[i];
            const df: u32 = switch (td.*) {
                .empty => return error.CorruptFile,
                .small => |*v| v.docs,
                .multiple => |*v| v.docs,
            };
            const encoded = (switch (td.*) {
                .empty => unreachable,
                .small => |*v| blk: {
                    const posting = v.view();
                    break :blk posting_codec.writePostingsWithWorkspace(&idx_sink, &pos_sink, &postings_workspace, posting.docids, posting.freqs, posting.positions, def.positions, sctx);
                },
                .multiple => |*v| posting_codec.writePostingRows(&idx_sink, &pos_sink, &postings_workspace, df, v.rows(&fm.arena, def.positions, &pos_scratch, gpa), def.positions, sctx),
            }) catch |err| return idx_fs.resolveError(pos_fs.resolveError(err));
            try tdw.addTerm(term, .{ .doc_freq = df, .postings_offset = encoded.offset });
            try stats_writer.append(.{ .field = fid, .offset = encoded.offset, .doc_freq = df, .total_term_freq = encoded.total_term_freq });
            if (input.stats_out) |sb| try sb.recordTerm(fid, term, df, encoded.total_term_freq);
        }
        tdw.endField() catch |err| return term_fs.resolveError(err);
    }
    // Column/store finalization does not need posting scratch. The deferred
    // deinit remains safe after this early release and also covers failure.
    postings_workspace.deinit();
    tdw.finish() catch |err| return term_fs.resolveError(err);
    try term_fs.finish();
    term_fs_finished = true;
    try idx_fs.finish();
    idx_fs_finished = true;
    try pos_fs.finish();
    pos_fs_finished = true;
    stats_writer.finish() catch |err| return stats_fs.resolveError(err);
    try stats_fs.finish();
    stats_finished = true;
}
