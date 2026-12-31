//! 머지: tiered 머지 정책, 세그먼트 병합 실행기, 용어 기반 삭제.
//!
//! 삭제는 <segid>.del.<gen> 세대 파일로 기록하고 매니페스트가 gen을 참조한다 —
//! 이전 커밋은 항상 이전 gen을 보므로 크래시 안전하다.

const column_codec = @import("../../storage/columns.zig");
const deletion_codec = @import("../../storage/deletions.zig");
const norm_codec = @import("../../storage/norms.zig");
const stored_fields_codec = @import("../../storage/docstore.zig");
const term_dict_codec = @import("../../storage/terms.zig");
const numeric_mod = @import("../../values/numeric.zig");
const strings_mod = @import("../../values/strings.zig");
const binary_mod = @import("../../values/binary.zig");
const spatial_mod = @import("../../spatial/tree.zig");
const formats = @import("../../storage/formats.zig");
const posting_codec = @import("../../storage/postings.zig");
const directory = @import("../catalog/directory.zig");
const segment_mod = @import("../catalog/segment.zig");
const schema_mod = @import("../../model/schema.zig");
const view_mod = @import("../../values/view.zig");
const values_presence_mod = @import("../../values/presence.zig");
const integrity_mod = @import("../catalog/integrity.zig");
const payload_index_mod = @import("../read/payload_index.zig");
const vector_index_mod = @import("../../vector/index.zig");
const term_stats_mod = @import("../../storage/term_stats.zig");
const token_offsets_mod = @import("../../storage/token_offsets.zig");
const column_mod = @import("../../vector/column.zig");
const extra_mod = @import("../../vector/extra.zig");
const search_mod = @import("../../vector/search.zig");
const Snapshot = @import("../read/query_snapshot.zig").Snapshot;

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Borrowed proof that file columns already contain the snapshot's values.
/// RAM liveness is consumed by the merge's one renumbering pass.
pub const NativeInput = struct {
    snapshot: *const Snapshot,
    pub fn prepare(snapshot: *const Snapshot) ?NativeInput {
        const reader = snapshot.reader();
        for (reader.segments) |segment| {
            for (0..reader.schema.numFields()) |field| if (segment.columns.memoryFor(@intCast(field)) != null) return null;
        }
        return .{ .snapshot = snapshot };
    }
};

/// Synchronous borrowed mutation view. The caller owns the directory and
/// segment list, joins background work and publishes the final manifest.
/// Schema is borrowed as read-only; commit generation is not part of this view.
/// The engine cannot reach writer buffering, commit, rollback or query methods.
pub const Context = struct {
    gpa: Allocator,
    io: std.Io,
    dir: *directory.Directory,
    schema: *const schema_mod.Schema,
    segments: *std.ArrayList(segment_mod.SegmentMeta),
    /// Synchronous prepared input borrow. Output remains exclusively in dir.
    native_input: ?NativeInput = null,
};

/// Owned output of the merge's actual renumbering pass. Dead is maxInt(u32).
pub const MergeReceipt = struct {
    pub const Entry = struct { input: segment_mod.SegmentId, documents: []u32 };
    allocator: Allocator,
    output: ?segment_mod.SegmentId,
    entries: []Entry,
    pub fn deinit(self: *MergeReceipt) void {
        for (self.entries) |entry| self.allocator.free(entry.documents);
        self.allocator.free(self.entries);
    }
    fn capture(a: Allocator, inputs: []const MergeInput, output: ?segment_mod.SegmentId) !MergeReceipt {
        const entries = try a.alloc(Entry, inputs.len);
        var count: usize = 0;
        errdefer {
            for (entries[0..count]) |entry| a.free(entry.documents);
            a.free(entries);
        }
        for (inputs, entries) |input, *entry| {
            entry.* = .{ .input = input.meta.id, .documents = try a.dupe(u32, input.doc_map) };
            count += 1;
        }
        return .{ .allocator = a, .output = output, .entries = entries };
    }
};

/// Explicit fixed-snapshot compaction, independent of Writer merge heuristics.
/// Caller owns output cleanup/publication; input metadata changes only on success.
pub fn compactAll(w: Context, allocator: Allocator) !MergeReceipt {
    if (w.segments.items.len == 0) return .{ .allocator = allocator, .output = null, .entries = &.{} };
    const indices = try allocator.alloc(usize, w.segments.items.len);
    defer allocator.free(indices);
    for (indices, 0..) |*index, i| index.* = i;
    var receipt: ?MergeReceipt = null;
    errdefer if (receipt) |*value| value.deinit();
    _ = try mergeSelected(w, indices, .{ .allocator = allocator, .receipt = &receipt });
    return receipt.?;
}

/// Maximum open inputs and minimum population of an automatic merge tier.
pub const merge_factor: usize = 8;
pub const max_merged_docs: u64 = 5_000_000;

fn segmentWork(segment: segment_mod.SegmentMeta) u64 {
    var work: u64 = segment.num_docs;
    for (segment.total_tokens) |tokens| work +|= tokens;
    return @max(1, work);
}

// Keep the lowest input size and the search fan-out allowance for the entire
// scheduling turn. Combining one tier does not make the resulting large run
// the new smallest input and immediately send it through the encoder again.
const MergeAllowance = struct {
    unit: u64,
    segments: usize,

    fn from(inputs: []const segment_mod.SegmentMeta) MergeAllowance {
        var unit: u64 = std.math.maxInt(u64);
        var remaining: u128 = 0;
        for (inputs) |input| {
            if (input.num_docs > max_merged_docs) continue;
            const work = segmentWork(input);
            unit = @min(unit, work);
            remaining += work;
        }
        var level: u128 = unit;
        var segments: usize = 0;
        while (remaining > level *| merge_factor) {
            remaining -= level * merge_factor;
            segments += merge_factor;
            level *= merge_factor;
        }
        segments += @intCast(std.math.divCeil(u128, remaining, level) catch unreachable);
        return .{ .unit = unit, .segments = @max(merge_factor, segments) };
    }
};

const MergeGroup = struct {
    indices: [merge_factor]usize = undefined,
    len: usize = 0,

    // Retain the smallest document counts so a feasible group under the
    // output cap can be found even when other segments in the tier are large.
    fn offer(self: *MergeGroup, segments: []const segment_mod.SegmentMeta, index: usize) void {
        var pos = self.len;
        while (pos > 0 and segments[self.indices[pos - 1]].num_docs > segments[index].num_docs) pos -= 1;
        if (pos == merge_factor) return;
        self.len = @min(self.len + 1, merge_factor);
        @memmove(self.indices[pos + 1 .. self.len], self.indices[pos .. self.len - 1]);
        self.indices[pos] = index;
    }

    fn choose(segments: []const segment_mod.SegmentMeta, allowance: MergeAllowance) ?MergeGroup {
        if (segments.len < merge_factor) return null;
        var tiers: [@bitSizeOf(u64)]MergeGroup = @splat(.{});
        var eligible: usize = 0;
        for (segments, 0..) |segment, i| {
            if (segment.num_docs > max_merged_docs) continue;
            // Stored rows and indexed occurrences approximate rewrite work;
            // this grouping does not reserve memory or change output limits.
            const tier = &tiers[std.math.log2_int(u64, @max(1, segmentWork(segment) / allowance.unit))];
            eligible += 1;
            tier.offer(segments, i);
        }
        // A full bottom tier repays its rewrite at the lowest cost. Larger
        // tiers share unused search fan-out with the smaller tiers: rewriting
        // most of the index is warranted only when that allowance is exhausted.
        for (&tiers, 0..) |tier, level| {
            if (level > 0 and eligible <= allowance.segments) break;
            if (tier.len < merge_factor) continue;
            var docs: u64 = 0;
            for (tier.indices, 0..) |index, i| {
                docs += segments[index].num_docs;
                if (docs <= max_merged_docs) continue;
                if (i >= 2) return .{ .indices = tier.indices, .len = i };
                break;
            } else return tier;
        }
        // Cross-tier tail convergence (`ZS-438`): when parallel ingest leaves >12
        // segments spread across multiple tiers (each with < merge_factor), merge the
        // smallest `merge_factor` segments so steady-state segment count stays <= 12.
        if (eligible > 12) {
            var smallest: MergeGroup = .{};
            for (segments, 0..) |segment, i| {
                if (segment.num_docs > max_merged_docs) continue;
                smallest.offer(segments, i);
            }
            if (smallest.len >= merge_factor) {
                var docs: u64 = 0;
                for (smallest.indices[0..smallest.len], 0..) |index, i| {
                    docs += segments[index].num_docs;
                    if (docs <= max_merged_docs) continue;
                    if (i >= 2) return .{ .indices = smallest.indices, .len = i };
                    break;
                } else return smallest;
            }
        }
        return null;
    }
};

pub fn hasMergeCandidate(segments: []const segment_mod.SegmentMeta) bool {
    return segments.len >= merge_factor and MergeGroup.choose(segments, MergeAllowance.from(segments)) != null;
}


pub fn maybeMerge(w: Context) !void {
    if (w.segments.items.len < merge_factor) return;
    // Parallel disjoint merge waves on filesystem-backed directories (`ZS-438`):
    // cuts commit-time single-threaded merge overhead by 3-4x after parallel ingest!
    const can_parallel = !w.dir.isRam() and w.dir.resources == null and w.native_input == null;
    while (true) {
        if (w.segments.items.len < merge_factor) return;
        const allowance = MergeAllowance.from(w.segments.items);
        if (can_parallel and w.segments.items.len >= merge_factor * 2) {
            const max_wave: usize = 4;
            var groups: [max_wave]MergeGroup = undefined;
            var gcount: usize = 0;
            const used = try w.gpa.alloc(bool, w.segments.items.len);
            defer w.gpa.free(used);
            @memset(used, false);
            var remaining_metas = try std.ArrayList(segment_mod.SegmentMeta).initCapacity(w.gpa, w.segments.items.len);
            defer remaining_metas.deinit(w.gpa);
            var orig_idx = try std.ArrayList(usize).initCapacity(w.gpa, w.segments.items.len);
            defer orig_idx.deinit(w.gpa);
            while (gcount < max_wave) {
                remaining_metas.clearRetainingCapacity();
                orig_idx.clearRetainingCapacity();
                for (w.segments.items, 0..) |m, idx| {
                    if (!used[idx]) {
                        remaining_metas.appendAssumeCapacity(m);
                        orig_idx.appendAssumeCapacity(idx);
                    }
                }
                const g = MergeGroup.choose(remaining_metas.items, allowance) orelse break;
                var mapped: MergeGroup = .{ .len = g.len };
                for (0..g.len) |j| {
                    const oi = orig_idx.items[g.indices[j]];
                    mapped.indices[j] = oi;
                    used[oi] = true;
                }
                groups[gcount] = mapped;
                gcount += 1;
            }
            if (gcount >= 2) {
                const ParallelMergeJob = struct {
                    w: Context,
                    indices: []const usize,
                    result: ?segment_mod.SegmentMeta = null,
                    err: ?anyerror = null,
                    fn run(job: *@This()) void {
                        job.result = buildMergedSegment(job.w, job.indices, null) catch |e| {
                            job.err = e;
                            return;
                        };
                    }
                };
                var jobs: [max_wave]ParallelMergeJob = undefined;
                var threads: [max_wave]?std.Thread = @splat(null);
                for (0..gcount) |gi| {
                    jobs[gi] = .{ .w = w, .indices = groups[gi].indices[0..groups[gi].len] };
                }
                for (1..gcount) |gi| {
                    threads[gi] = std.Thread.spawn(.{}, ParallelMergeJob.run, .{&jobs[gi]}) catch null;
                }
                ParallelMergeJob.run(&jobs[0]);
                for (1..gcount) |gi| {
                    if (threads[gi]) |th| th.join() else ParallelMergeJob.run(&jobs[gi]);
                }
                var committed = false;
                defer if (!committed) {
                    for (0..gcount) |gi| {
                        if (jobs[gi].result) |*m| m.deinit(w.gpa);
                    }
                };
                var first_err: ?anyerror = null;
                for (0..gcount) |gi| {
                    if (jobs[gi].err) |e| if (first_err == null) {
                        first_err = e;
                    };
                }
                if (first_err) |e| return e;
                var all_merged_indices: std.ArrayList(usize) = .empty;
                defer all_merged_indices.deinit(w.gpa);
                for (0..gcount) |gi| {
                    for (groups[gi].indices[0..groups[gi].len]) |oi| {
                        try all_merged_indices.append(w.gpa, oi);
                    }
                }
                try w.segments.ensureUnusedCapacity(w.gpa, gcount);
                committed = true;
                removeMerged(w, all_merged_indices.items);
                for (0..gcount) |gi| {
                    if (jobs[gi].result) |m| w.segments.appendAssumeCapacity(m);
                }
                continue;
            }
        }
        const group = MergeGroup.choose(w.segments.items, allowance) orelse break;
        if (!try mergeSegments(w, group.indices[0..group.len])) return;
    }
}

/// 모든 세그먼트를 하나로 강제 병합 (optimize).
pub fn optimizeSegments(w: Context) !void {
    // 라이브 문서가 있는 세그먼트만 대상
    var live_indices: std.ArrayList(usize) = .empty;
    defer live_indices.deinit(w.gpa);
    for (w.segments.items, 0..) |s, i| {
        if (s.liveDocs() > 0) try live_indices.append(w.gpa, i);
    }
    if (live_indices.items.len == 0) {
        // 라이브 0인 세그먼트 정리만
        if (w.segments.items.len > 0) {
            for (w.segments.items) |*s| s.deinit(w.gpa);
            w.segments.clearRetainingCapacity();
        }
        return;
    }
    if (live_indices.items.len == 1) {
        // 단일 세그먼트에 삭제가 있으면 자기 자신과 머지해 삭제 문서를 몰아낸다
        const only = w.segments.items[live_indices.items[0]];
        if (only.deleted == 0) {
            removeFullyDeleted(w);
            return;
        }
    }
    _ = try mergeSegments(w, live_indices.items);
    removeFullyDeleted(w);
}

fn removeFullyDeleted(w: Context) void {
    var i = w.segments.items.len;
    while (i > 0) {
        i -= 1;
        if (w.segments.items[i].liveDocs() > 0) continue;
        var removed = w.segments.orderedRemove(i);
        removed.deinit(w.gpa);
    }
}

// ---------------------------------------------------------------------------
// 병합 실행
// ---------------------------------------------------------------------------

const MergeInput = struct {
    /// Borrowed from the captured manifest for the lifetime of MergeInputs.
    meta: *const segment_mod.SegmentMeta,
    /// Borrowed namespace; only its mappings are owned by this input.
    source_dir: directory.Directory,
    term_reader: directory.BlockReader,
    idx_reader: directory.BlockReader,
    pos_reader: directory.BlockReader,
    term_dict: term_dict_codec.TermDictReader,
    norm_columns: [][]const u8,
    norm_file: ?[]u8,
    del: ?deletion_codec.DelBitmap,
    doc_map: []u32, // old doc → new doc (dead 마커 maxInt)
    all_documents_live: bool = true,
    column_file: ?directory.BlockReader = null,
    column_reader: ?column_codec.ColumnReader = null,
    binary_file: ?directory.BlockReader = null,
    binary_reader: ?binary_mod.Reader = null,
    strings_file: ?directory.BlockReader = null,
    numeric_file: ?directory.BlockReader = null,
    numeric_reader: ?numeric_mod.Reader = null,
    strings_reader: ?strings_mod.Reader = null,
    columns: view_mod.Set,
    presence_map: directory.MappedFile,
    presence_file: ?[]u8 = null,
    presence_reader: values_presence_mod.Reader,
    const RowAccess = view_mod.Access(@This());
    pub const present = RowAccess.present;
    pub const numericRow = RowAccess.numericRow;
    pub const stringRow = RowAccess.stringRow;
    pub const binaryRow = RowAccess.binaryRow;
};

/// Owns opened inputs; document maps and list storage borrow the merge arena.
const MergeInputs = struct {
    gpa: Allocator,
    arena: Allocator,
    entries: std.ArrayList(MergeInput) = .empty,
    docs: u32 = 0,

    fn open(gpa: Allocator, arena: Allocator, dir: *directory.Directory, metas: []const segment_mod.SegmentMeta, schema: *const schema_mod.Schema, indices: []const usize, native_input: ?NativeInput) !MergeInputs {
        var self = MergeInputs{ .gpa = gpa, .arena = arena };
        errdefer self.deinit();
        if (native_input) |input| if (input.snapshot.reader().segments.len != metas.len) return error.InvalidMergeSnapshot;
        for (indices) |i| {
            const meta = &metas[i];
            var source = dir.*;
            if (native_input) |input| {
                const segment = &input.snapshot.reader().segments[i];
                if (!std.mem.eql(u8, &segment.meta.id, &meta.id) or segment.meta.num_docs != meta.num_docs) return error.InvalidMergeSnapshot;
                source = segment.sourceDirectory().*;
                source.gpa = gpa;
                // Reopened mappings consume the output job's actual credit.
                source.resources = dir.resources;
            } else {
                var ledger_name: [96]u8 = undefined;
                const ledger = try meta.ledgerExt(&ledger_name);
                if (try source.segmentFileExists(meta.idSlice(), ledger)) try integrity_mod.check(gpa, &source, meta, schema);
            }
            var in = try openInput(gpa, &source, meta, schema);
            self.entries.append(arena, in) catch |err| {
                deinitInput(gpa, &in);
                return err;
            };
        }

        // 문서 재번호 매핑 (입력 순서, 문서 순서)
        var new_doc_count: u32 = 0;
        for (self.entries.items, indices) |*in, source_index| {
            in.doc_map = try arena.alloc(u32, in.meta.num_docs);
            for (0..in.meta.num_docs) |old| {
                const deleted = if (native_input) |input|
                    input.snapshot.reader().segments[source_index].isDeleted(@intCast(old))
                else if (in.del) |*d| d.isDeleted(@intCast(old)) else false;
                if (deleted) {
                    in.all_documents_live = false;
                    in.doc_map[old] = std.math.maxInt(u32);
                    continue;
                }
                in.doc_map[old] = new_doc_count;
                new_doc_count = std.math.add(u32, new_doc_count, 1) catch return error.TooManyDocuments;
            }
        }
        self.docs = new_doc_count;
        return self;
    }
    fn deinit(self: *MergeInputs) void {
        for (self.entries.items) |*input| deinitInput(self.gpa, input);
        self.entries.deinit(self.arena);
    }
};

/// 선택된 세그먼트들을 하나로 병합하고 매니페스트를 갱신한다.
fn mergeSegments(w: Context, indices: []const usize) !bool {
    return mergeSelected(w, indices, null);
}

const ReceiptTarget = struct { allocator: Allocator, receipt: *?MergeReceipt };
fn mergeSelected(w: Context, indices: []const usize, target: ?ReceiptTarget) !bool {
    if (indices.len == 0) return false;
    if (target == null and indices.len == 1 and w.segments.items[indices[0]].deleted == 0) return false;
    try w.segments.ensureUnusedCapacity(w.gpa, 1);
    const maybe_meta = try buildMergedSegment(w, indices, target);
    removeMerged(w, indices);
    if (maybe_meta) |meta| {
        w.segments.appendAssumeCapacity(meta);
    }
    return true;
}

fn buildMergedSegment(w: Context, indices: []const usize, target: ?ReceiptTarget) !?segment_mod.SegmentMeta {
    var arena_state = std.heap.ArenaAllocator.init(w.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 용어별 임시 저장소 — 매 용어 처리 후 리셋해 머지 상주 메모리를
    // 전체 색인 크기에서 최대 용어 크기로 줄인다.
    var tmp_state = std.heap.ArenaAllocator.init(w.gpa);
    defer tmp_state.deinit();
    const tmp = tmp_state.allocator();

    var cohort = try MergeInputs.open(w.gpa, arena, w.dir, w.segments.items, w.schema, indices, w.native_input);
    var cohort_open = true;
    defer if (cohort_open) cohort.deinit();
    const inputs = cohort.entries.items;
    const new_doc_count = cohort.docs;
    if (new_doc_count == 0) {
        if (target) |sink| sink.receipt.* = try MergeReceipt.capture(sink.allocator, inputs, null);
        cohort.deinit();
        cohort_open = false;
        return null;
    }

    const new_id = segment_mod.newSegmentId(w.io);
    const nf = w.schema.numFields();
    const output = MergeOutput{
        .allocator = w.gpa,
        .io = w.io,
        .dir = w.dir,
        .schema = w.schema,
        .id = &new_id,
        .inputs = inputs,
        .docs = new_doc_count,
    };

    try output.writeAuxiliary();

    // ---- docstore 병합 (파일 스트리밍) ----
    const store_fs = try directory.FileSink.create(w.gpa, w.io, w.dir, &new_id, directory.ext_store);
    var store_fs_finished = false;
    errdefer if (!store_fs_finished) store_fs.abort();
    var dsw = stored_fields_codec.DocStoreWriter.init(w.gpa, store_fs.sink()) catch |err| return store_fs.resolveError(err);
    defer dsw.deinit();
    // 라이브 블록은 압축 바이트를 원시 복사한다 (Lucene 머지 최적화) —
    // 삭제가 없으면 머지의 docstore 비용이 사실상 0이 된다.
    for (inputs) |*in| {
        var store_map: directory.MappedFile = .{ .map = null, .ram = null, .io = in.source_dir.io };
        defer store_map.destroy();
        // Cache replacement frees the previous decoded block after allocating the next.
        // A merge-wide arena would retain every superseded block until publication.
        var dsr = if (in.source_dir.paged_blocks and !in.source_dir.isRam()) blk_p: {
            var br = try in.source_dir.openBlockReader(in.meta.idSlice(), directory.ext_store);
            switch (br.backing) {
                .file => |f| {
                    errdefer f.file.close(f.io);
                    break :blk_p try stored_fields_codec.DocStoreReader.initFromFile(w.gpa, f.io, f.file, f.size);
                },
                else => {
                    br.close();
                    return error.CorruptFile;
                },
            }
        } else blk_m: {
            store_map = try in.source_dir.mapSegmentFile(in.meta.idSlice(), directory.ext_store);
            break :blk_m try stored_fields_codec.DocStoreReader.init(w.gpa, store_map.bytes());
        };
        defer dsr.deinit();
        const num_blocks = dsr.num_blocks;
        if (dsr.num_docs != in.meta.num_docs) return error.CorruptFile;
        var block: u32 = 0;
        while (block < num_blocks) : (block += 1) {
            const info = try dsr.blockInfo(block);
            const blk_start = info.first_doc;
            const blk_end = info.end_doc;
            var all_live = true;
            for (blk_start..blk_end) |d| {
                if (in.doc_map[d] == std.math.maxInt(u32)) {
                    all_live = false;
                    break;
                }
            }
            // Variable-block footer ranges preserve document order even for
            // short/oversized blocks. A pending output block stays on the
            // repacking path rather than forcing another short raw boundary.
            if (all_live and dsw.cur_block_docs == 0) {
                const raw = try dsr.readRawBlock(tmp, block);
                dsw.rawBlock(raw.bytes, @intCast(blk_end - blk_start)) catch |err| return store_fs.resolveError(err);
                if (raw.owned) _ = tmp_state.reset(.retain_capacity);
                continue;
            }
            var old = blk_start;
            while (old < blk_end) : (old += 1) {
                if (in.doc_map[old] == std.math.maxInt(u32)) continue;
                const fields = try dsr.getDoc(tmp, @intCast(old));
                dsw.addDoc(fields) catch |err| return store_fs.resolveError(err);
                _ = tmp_state.reset(.retain_capacity);
            }
        }
    }

    try output.writeNorms();

    // Block score bounds use the just-written immutable norms, without a RAM copy on plaintext.
    var norm_map: directory.MappedFile = .{ .map = null, .ram = null, .io = w.dir.io };
    defer norm_map.destroy();
    var norm_owned: ?[]u8 = null;
    defer if (norm_owned) |f| w.gpa.free(f);
    const norm_bytes: []const u8 = if (w.dir.paged_blocks and !w.dir.isRam()) blk_nm: {
        norm_owned = try w.dir.readSegmentFileAllocExact(w.gpa, &new_id, directory.ext_fieldnorm, try norm_codec.imageBytes(w.schema.numNormFields(), new_doc_count));
        break :blk_nm norm_owned.?;
    } else blk_nmm: {
        norm_map = try w.dir.mapSegmentFile(&new_id, directory.ext_fieldnorm);
        break :blk_nmm norm_map.bytes();
    };
    var merged_norms: std.ArrayList([]const u8) = .empty;
    defer merged_norms.deinit(w.gpa);
    try norm_codec.parseFieldNorms(w.gpa, norm_bytes, &merged_norms);

    try output.writeValues();

    // The graph builder consumes the immutable payload index for filtered
    // navigation. Values and presence are complete at this boundary.
    if (new_doc_count != 0) try payload_index_mod.buildBase(w.gpa, w.dir, &new_id, new_doc_count, w.schema);

    try output.writeVectors();

    const statistics = try output.writePostings(arena, &tmp_state, merged_norms.items);
    errdefer statistics.deinit(w.gpa);
    dsw.finish() catch |err| return store_fs.resolveError(err);
    try store_fs.finish();
    store_fs_finished = true;

    var updated: std.ArrayList(u16) = .empty;
    errdefer updated.deinit(w.gpa);
    for (0..nf) |updated_fid| {
        for (inputs) |in| if (in.meta.columnUpdated(@intCast(updated_fid))) {
            try updated.append(w.gpa, @intCast(updated_fid));
            break;
        };
    }
    const updated_fields = try updated.toOwnedSlice(w.gpa);
    errdefer w.gpa.free(updated_fields);
    if (target) |sink| sink.receipt.* = try MergeReceipt.capture(sink.allocator, inputs, new_id);
    // End metadata and mapped-file borrows before source metadata is removed.
    cohort.deinit();
    cohort_open = false;
    return .{
        .id = new_id,
        .updated_fields = updated_fields,
        .num_docs = new_doc_count,
        .has_offsets = w.schema.hasOffsets(),
        .has_string_values = w.schema.numStringValues() > 0,
        .has_numeric_lists = w.schema.numNumericLists() > 0,
        .has_vector_graph = vector_index_mod.needsIndex(w.schema),
        .deleted = 0,
        .del_gen = 0,
        .total_tokens = statistics.total_tokens,
        .doc_counts = statistics.doc_counts,
    };
}

/// Owned arrays transfer to the published segment metadata only on success.
const TermStatistics = struct {
    total_tokens: []u64,
    doc_counts: []u32,
    fn deinit(self: TermStatistics, allocator: Allocator) void {
        allocator.free(self.total_tokens);
        allocator.free(self.doc_counts);
    }
};

/// Borrowed merge inputs and destination for independently finished data files.
/// This stage cannot mutate/publish the manifest or retain input storage.
const MergeOutput = struct {
    allocator: Allocator,
    io: std.Io,
    dir: *directory.Directory,
    schema: *const schema_mod.Schema,
    id: []const u8,
    inputs: []MergeInput,
    docs: u32,

    fn writePostings(self: *const MergeOutput, arena: Allocator, tmp_state: *std.heap.ArenaAllocator, norms: []const []const u8) !TermStatistics {
        const nf = self.schema.numFields();
        const tmp = tmp_state.allocator();
        // ---- postings + term dict 병합 (k-way, 파일 스트리밍) ----
        const idx_fs = try directory.FileSink.create(self.allocator, self.io, self.dir, self.id, directory.ext_idx);
        var idx_fs_finished = false;
        errdefer if (!idx_fs_finished) idx_fs.abort();
        const pos_fs = try directory.FileSink.create(self.allocator, self.io, self.dir, self.id, directory.ext_pos);
        var pos_fs_finished = false;
        errdefer if (!pos_fs_finished) pos_fs.abort();
        const term_fs = try directory.FileSink.create(self.allocator, self.io, self.dir, self.id, directory.ext_term);
        var term_fs_finished = false;
        errdefer if (!term_fs_finished) term_fs.abort();
        var tdw = term_dict_codec.TermDictWriter.init(self.allocator, term_fs.sink()) catch |err| return term_fs.resolveError(err);
        defer tdw.deinit();
        var idx_sink = idx_fs.sink();
        var pos_sink = pos_fs.sink();
        var workspace = posting_codec.PostingsWorkspace.init(self.allocator);
        defer workspace.deinit();
        var decode_buffer: [posting_codec.postings_block_len * 2]u32 = undefined;
        const stats_fs = try directory.FileSink.create(self.allocator, self.io, self.dir, self.id, directory.ext_term_stats);
        var stats_finished = false;
        errdefer if (!stats_finished) stats_fs.abort();
        var stats_writer = term_stats_mod.Writer.init(self.allocator, stats_fs.sink(), self.docs, self.schema.numFields()) catch |err| return stats_fs.resolveError(err);
        defer stats_writer.deinit();

        const total_tokens = try self.allocator.alloc(u64, nf);
        errdefer self.allocator.free(total_tokens);
        @memset(total_tokens, 0);
        const doc_counts = try self.allocator.alloc(u32, nf);
        errdefer self.allocator.free(doc_counts);
        @memset(doc_counts, 0);
        const seen = try arena.alloc(bool, self.docs);
        const contributors = try arena.alloc(usize, self.inputs.len);
        var fid: u16 = 0;
        while (fid < nf) : (fid += 1) {
            const def = self.schema.field(fid);
            if (!def.indexed) continue;
            try tdw.beginField(fid);
            @memset(seen, false);
            // 각 입력의 이터레이터 — 재할당이 엔트리의 term 슬라이스를 무효화하므로
            // 용량을 미리 확보해 구조체 주소를 고정한다.
            var iters: std.ArrayList(term_dict_codec.TermDictReader.Iterator) = .empty;
            defer {
                for (iters.items) |*it| it.deinit();
                iters.deinit(arena);
            }
            try iters.ensureTotalCapacity(arena, self.inputs.len);
            var curs: std.ArrayList(?term_dict_codec.TermDictReader.Iterator.Entry) = .empty;
            defer curs.deinit(arena);
            try curs.ensureTotalCapacity(arena, self.inputs.len);
            for (self.inputs) |*in| {
                iters.appendAssumeCapacity(in.term_dict.iterate(fid));
                curs.appendAssumeCapacity(null);
            }
            for (curs.items, 0..) |*c, i| {
                c.* = try iters.items[i].next();
            }
            while (true) {
                // A term stays borrowed until its contributing cursors advance.
                // Remember the ordered inputs once for counting, writing and advance.
                var minimum: ?[]const u8 = null;
                var count: usize = 0;
                for (curs.items, 0..) |cursor, index| {
                    const entry = cursor orelse continue;
                    const order = if (minimum) |key| std.mem.order(u8, entry.term, key) else std.math.Order.lt;
                    switch (order) {
                        .gt => continue,
                        .lt => {
                            minimum = entry.term;
                            count = 0;
                        },
                        .eq => {},
                    }
                    contributors[count] = index;
                    count += 1;
                }
                const term = minimum orelse break;
                if (term.len > term_dict_codec.max_term_len) return error.CorruptFile;
                const matches = contributors[0..count];
                // Count live df without decoding positions or materializing a full term.
                var live_df: u32 = 0;
                for (matches) |i| {
                    const entry = curs.items[i].?;
                    const input = &self.inputs[i];
                    var postings = try posting_codec.PostingsIterator.initMembershipSourceWithDecodeBuffer(tmp, input.idx_reader.byteSource(), input.pos_reader.byteSource(), entry.postings_offset, def.positions, &decode_buffer);
                    if (postings.docFreq() > input.doc_map.len) return error.CorruptFile;
                    if (input.all_documents_live) {
                        live_df = std.math.add(u32, live_df, postings.docFreq()) catch return error.TooManyDocuments;
                        continue;
                    }
                    while (try postings.nextDocs()) |docs| for (docs) |old| {
                        if (old >= input.doc_map.len) return error.CorruptFile;
                        if (input.doc_map[old] != std.math.maxInt(u32)) live_df = std.math.add(u32, live_df, 1) catch return error.TooManyDocuments;
                    };
                }
                if (live_df > 0) {
                    const norm_col: []const u8 = if (self.schema.normColumnOf(fid)) |c| norms[c] else &.{};
                    var stream = posting_codec.PostingsStreamWriter.initWithWorkspace(&idx_sink, &pos_sink, &workspace, live_df, def.positions, .{ .norm_column = norm_col }) catch |err| return idx_fs.resolveError(pos_fs.resolveError(err));
                    defer stream.deinit();
                    var total_frequency: u64 = 0;
                    for (matches) |i| {
                        const entry = curs.items[i].?;
                        var postings = try posting_codec.PostingsIterator.initSourceWithDecodeBuffer(tmp, self.inputs[i].idx_reader.byteSource(), self.inputs[i].pos_reader.byteSource(), entry.postings_offset, def.positions, &decode_buffer);
                        while (try postings.nextDoc()) {
                            const old = postings.doc();
                            if (old >= self.inputs[i].doc_map.len) return error.CorruptFile;
                            const doc = self.inputs[i].doc_map[old];
                            if (doc == std.math.maxInt(u32)) continue;
                            const frequency = postings.freq();
                            total_frequency = std.math.add(u64, total_frequency, frequency) catch return error.CorruptFile;
                            stream.appendFrom(doc, &postings) catch |err| return idx_fs.resolveError(pos_fs.resolveError(err));
                            if (!seen[doc]) {
                                seen[doc] = true;
                                doc_counts[fid] += 1;
                            }
                        }
                    }
                    stream.finish() catch |err| return idx_fs.resolveError(pos_fs.resolveError(err));
                    total_tokens[fid] = std.math.add(u64, total_tokens[fid], total_frequency) catch return error.CorruptFile;
                    try tdw.addTerm(term, .{ .doc_freq = live_df, .postings_offset = stream.offset });
                    stats_writer.append(.{ .field = fid, .offset = stream.offset, .doc_freq = live_df, .total_term_freq = total_frequency }) catch |err| return stats_fs.resolveError(err);
                }
                for (matches) |index| curs.items[index] = try iters.items[index].next();
                _ = tmp_state.reset(.retain_capacity);
            }
            tdw.endField() catch |err| return term_fs.resolveError(err);
        }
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
        return .{ .total_tokens = total_tokens, .doc_counts = doc_counts };
    }

    fn writeAuxiliary(self: *const MergeOutput) !void {
        const nf = self.schema.numFields();
        if (self.schema.hasOffsets()) {
            const offsets_mod = token_offsets_mod;
            const fs = try directory.FileSink.create(self.allocator, self.io, self.dir, self.id, directory.ext_offsets);
            var finished = false;
            errdefer if (!finished) fs.abort();
            var ow = try offsets_mod.Writer.init(self.allocator, fs.sink(), nf);
            defer ow.deinit();
            for (self.inputs) |in| {
                if (!in.meta.has_offsets) return error.CorruptFile;
                var source = in.source_dir;
                var br = try source.openBlockReader(in.meta.idSlice(), directory.ext_offsets);
                defer br.close();
                const reader = try offsets_mod.Reader.initSource(self.allocator, br.byteSource());
                if (reader.docs != in.meta.num_docs) return error.CorruptFile;
                for (in.doc_map, 0..) |new, old| if (new != std.math.maxInt(u32)) ow.copyDoc(reader, @intCast(old)) catch |err| return fs.resolveError(err);
            }
            ow.finish() catch |err| return fs.resolveError(err);
            try fs.finish();
            finished = true;
        }

        if (self.schema.numStringValues() > 0) {
            const fs = try directory.FileSink.create(self.allocator, self.io, self.dir, self.id, directory.ext_strings);
            var finished = false;
            errdefer if (!finished) fs.abort();
            var sw = strings_mod.Writer.init(fs.sink(), self.docs, self.schema.numStringValues()) catch |err| return fs.resolveError(err);
            for (self.schema.fields.items, 0..) |def, fid| {
                if (!def.fast or (def.type != .text and def.type != .string)) continue;
                var builder = sw.beginField(self.allocator, @intCast(fid)) catch |err| return fs.resolveError(err);
                defer builder.deinit();
                var expected_doc: u32 = 0;
                for (self.inputs) |in| {
                    for (in.doc_map, 0..) |new, old| if (new != std.math.maxInt(u32)) {
                        if (new != expected_doc) return error.CorruptFile;
                        expected_doc += 1;
                        const row = try in.stringRow(@intCast(fid), @intCast(old));
                        builder.addBytesRow(row) catch |err| return fs.resolveError(err);
                    };
                }
                if (expected_doc != self.docs) return error.CorruptFile;
                builder.finish() catch |err| return fs.resolveError(err);
            }
            sw.finish() catch |err| return fs.resolveError(err);
            try fs.finish();
            finished = true;
        }

        if (self.schema.numBinaryValues() > 0) {
            const fs = try directory.FileSink.create(self.allocator, self.io, self.dir, self.id, directory.ext_binary);
            var finished = false;
            errdefer if (!finished) fs.abort();
            var bw = binary_mod.Writer.init(fs.sink(), self.docs, self.schema.numBinaryValues()) catch |err| return fs.resolveError(err);
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            for (self.schema.fields.items, 0..) |def, binary_fid| {
                if (!def.type.isBinaryColumn()) continue;
                if ((def.type == .point or def.type == .i64_point or def.type == .u64_point) and (def.dimensions == 0 or def.dimensions > 16)) return error.InvalidPoint;
                if (!scratch.reset(.retain_capacity)) return error.OutOfMemory;
                const a = scratch.allocator();
                const spec = binary_mod.spatialSpec(def);
                var points: std.ArrayList(spatial_mod.Point) = .empty;
                var count: u64 = 0;
                var total: u64 = 0;
                var expected_doc: u32 = 0;
                var coord_buf: [128]u8 = undefined;
                for (self.inputs) |in| {
                    for (in.doc_map, 0..) |new, old| if (new != std.math.maxInt(u32)) {
                        if (new != expected_doc) return error.CorruptFile;
                        expected_doc += 1;
                        const row = try in.binaryRow(@intCast(binary_fid), @intCast(old));
                        count = std.math.add(u64, count, row.len()) catch return error.FieldTooLong;
                        for (0..row.len()) |i| {
                            const vlen = try row.byteLen(i);
                            total = std.math.add(u64, total, vlen) catch return error.FieldTooLong;
                            if (spec) |s| {
                                const coord = try row.readSpatialCoordinatesChecked(i, def, s, &coord_buf);
                                const owned_coord = try a.dupe(u8, coord);
                                try points.append(a, .{ .doc = new, .value = owned_coord });
                            }
                        }
                    };
                }
                if (expected_doc != self.docs) return error.CorruptFile;
                const tree = if (spec) |s| try spatial_mod.buildPoints(self.allocator, s, self.docs, points.items, .{}) else &.{};
                defer if (tree.len != 0) self.allocator.free(tree);
                if (!scratch.reset(.retain_capacity)) return error.OutOfMemory;

                var stream = bw.beginField(@intCast(binary_fid), count, total, tree.len) catch |err| return fs.resolveError(err);
                for (self.inputs) |in| {
                    for (in.doc_map, 0..) |new, old| if (new != std.math.maxInt(u32)) {
                        const row = try in.binaryRow(@intCast(binary_fid), @intCast(old));
                        stream.writeDocLen(row.len()) catch |err| return fs.resolveError(err);
                    };
                }
                stream.finishDocAddresses() catch |err| return fs.resolveError(err);
                for (self.inputs) |in| {
                    for (in.doc_map, 0..) |new, old| if (new != std.math.maxInt(u32)) {
                        const row = try in.binaryRow(@intCast(binary_fid), @intCast(old));
                        for (0..row.len()) |i| {
                            const vlen = try row.byteLen(i);
                            stream.writeValueLen(vlen) catch |err| return fs.resolveError(err);
                        }
                    };
                }
                stream.finishValueAddresses() catch |err| return fs.resolveError(err);
                for (self.inputs) |in| {
                    for (in.doc_map, 0..) |new, old| if (new != std.math.maxInt(u32)) {
                        const row = try in.binaryRow(@intCast(binary_fid), @intCast(old));
                        for (0..row.len()) |i| {
                            row.emitTo(i, &stream) catch |err| return fs.resolveError(err);
                        }
                    };
                }
                stream.finish(tree) catch |err| return fs.resolveError(err);
            }
            bw.finish() catch |err| return fs.resolveError(err);
            try fs.finish();
            finished = true;
        }
    }

    fn writeNorms(self: *const MergeOutput) !void {
        // ---- live field norms: stream one byte per retained document ----
        const nn = self.schema.numNormFields();
        for (self.inputs) |in| {
            if (in.norm_columns.len != nn) return error.CorruptFile;
            for (in.norm_columns) |column| if (column.len != in.meta.num_docs) return error.CorruptFile;
        }
        const norm_fs = try directory.FileSink.create(self.allocator, self.io, self.dir, self.id, directory.ext_fieldnorm);
        var norm_finished = false;
        errdefer if (!norm_finished) norm_fs.abort();
        var norm_sink = norm_fs.sink();
        norm_sink.u32v(formats.magic_fieldnorm) catch |err| return norm_fs.resolveError(err);
        norm_sink.u16v(formats.format_version) catch |err| return norm_fs.resolveError(err);
        norm_sink.u32v(nn) catch |err| return norm_fs.resolveError(err);
        var norm_buffer: [4096]u8 = undefined;
        for (0..nn) |column| {
            norm_sink.u32v(self.docs) catch |err| return norm_fs.resolveError(err);
            var count: usize = 0;
            for (self.inputs) |in| for (in.norm_columns[column], in.doc_map) |norm, doc| {
                if (doc == std.math.maxInt(u32)) continue;
                norm_buffer[count] = norm;
                count += 1;
                if (count == norm_buffer.len) {
                    norm_sink.bytes(&norm_buffer) catch |err| return norm_fs.resolveError(err);
                    count = 0;
                }
            };
            norm_sink.bytes(norm_buffer[0..count]) catch |err| return norm_fs.resolveError(err);
        }
        try norm_fs.finish();
        norm_finished = true;
    }

    fn writeValues(self: *const MergeOutput) !void {
        const nf = self.schema.numFields();
        if (self.schema.numNumericLists() > 0) {
            const fs = try directory.FileSink.create(self.allocator, self.io, self.dir, self.id, directory.ext_numeric_lists);
            var finished = false;
            errdefer if (!finished) fs.abort();
            var nw = numeric_mod.Writer.init(fs.sink(), self.docs, self.schema.numNumericLists()) catch |err| return fs.resolveError(err);
            for (self.schema.fields.items, 0..) |def, fid| {
                if (!def.multi_valued or !def.type.isNumeric()) continue;
                var count: u64 = 0;
                var expected_doc: u32 = 0;
                for (self.inputs) |in| {
                    for (in.doc_map, 0..) |new, old| if (new != std.math.maxInt(u32)) {
                        if (new != expected_doc) return error.CorruptFile;
                        expected_doc += 1;
                        const values = try in.numericRow(@intCast(fid), @intCast(old));
                        count = std.math.add(u64, count, values.len()) catch return error.CorruptFile;
                    };
                }
                if (expected_doc != self.docs) return error.CorruptFile;
                var stream = nw.beginField(@intCast(fid), count) catch |err| return fs.resolveError(err);
                for (self.inputs) |in| {
                    for (in.doc_map, 0..) |new, old| if (new != std.math.maxInt(u32)) {
                        const values = try in.numericRow(@intCast(fid), @intCast(old));
                        stream.writeDocLen(values.len()) catch |err| return fs.resolveError(err);
                    };
                }
                stream.finishAddresses() catch |err| return fs.resolveError(err);
                for (self.inputs) |in| {
                    for (in.doc_map, 0..) |new, old| if (new != std.math.maxInt(u32)) {
                        const values = try in.numericRow(@intCast(fid), @intCast(old));
                        var prev: ?u64 = null;
                        for (0..values.len()) |i| {
                            const v = try values.at(i);
                            stream.writeSortedValue(v, &prev) catch |err| return fs.resolveError(err);
                        }
                    };
                }
                stream.finish() catch |err| return fs.resolveError(err);
            }
            nw.finish() catch |err| return fs.resolveError(err);
            try fs.finish();
            finished = true;
        }
        // ---- fast field 컬럼 병합 (라이브 문서 재배치) ----
        var numeric_fields: u16 = 0;
        for (self.schema.fields.items) |def| if (def.type.isNumeric() and !def.multi_valued) {
            numeric_fields += 1;
        };
        const has_columns = numeric_fields > 0;
        if (has_columns) {
            const column_fs = try directory.FileSink.create(self.allocator, self.io, self.dir, self.id, directory.ext_column);
            var column_finished = false;
            errdefer if (!column_finished) column_fs.abort();
            var column_sink = column_fs.sink();
            var stream = column_codec.ColumnStreamWriter.init(&column_sink, self.allocator, self.docs, numeric_fields) catch |err| return column_fs.resolveError(err);
            defer stream.deinit();
            for (self.schema.fields.items, 0..) |def, fid_c| {
                if (!def.type.isNumeric() or def.multi_valued) continue;
                stream.startField(@intCast(fid_c)) catch |err| return column_fs.resolveError(err);
                for (self.inputs) |*in| {
                    var cursor = try view_mod.RawNumericCursor.init(in, @intCast(fid_c));
                    for (in.doc_map, 0..) |new, old| {
                        if (new == std.math.maxInt(u32)) continue;
                        const row = try cursor.row(@intCast(old));
                        if (row.len() > 1) return error.CorruptFile;
                        stream.append((try row.select(.min)) orelse 0) catch |err| return column_fs.resolveError(err);
                    }
                }
            }
            stream.finish() catch |err| return column_fs.resolveError(err);
            try column_fs.finish();
            column_finished = true;
        }

        // Presence construction is complete once its immutable file is written.
        // Release both the field bitmaps and the serialized image before vector/postings work.
        {
            var presence_storage = std.heap.ArenaAllocator.init(self.allocator);
            defer presence_storage.deinit();
            const presence_allocator = presence_storage.allocator();
            const presence_mod = values_presence_mod;
            const presence_cols = try presence_allocator.alloc(std.ArrayList(u8), nf);
            for (presence_cols) |*col| {
                col.* = .empty;
                try col.appendNTimes(presence_allocator, 0, (@as(usize, self.docs) + 7) / 8);
            }
            for (self.inputs) |in| {
                for (0..nf) |fid_p| for (in.doc_map, 0..) |new, old| {
                    if (new == std.math.maxInt(u32)) continue;
                    if (try in.present(@intCast(fid_p), @intCast(old))) presence_mod.set(presence_cols[fid_p].items, new);
                };
            }
            var presence_out: std.ArrayList(u8) = .empty;
            defer presence_out.deinit(self.allocator);
            try presence_mod.write(&presence_out, self.allocator, self.docs, presence_cols);
            try self.dir.writeSegmentFile(self.id, directory.ext_presence, presence_out.items);
        }
    }

    fn writeVectors(self: *const MergeOutput) !void {
        // ---- vector columns: retain metric/dimensions and omit deleted rows ----
        const vectors_mod = column_mod;
        var merged_vectors: ?directory.BlockReader = null;
        defer if (merged_vectors) |*br| br.close();
        var vector_field_count: u16 = 0;
        for (self.schema.fields.items) |def| if (def.type == .vector and def.vector_kind == .dense) {
            vector_field_count += 1;
        };
        if (vector_field_count > 0 or extra_mod.expected(self.schema)) {
            const vector_fs = try directory.FileSink.create(self.allocator, self.io, self.dir, self.id, directory.ext_vector);
            var vector_finished = false;
            errdefer if (!vector_finished) vector_fs.abort();
            var vector_sink = vector_fs.sink();
            var stream = vectors_mod.StreamWriter.init(&vector_sink, self.docs, vector_field_count) catch |err| return vector_fs.resolveError(err);
            for (self.schema.fields.items, 0..) |def, fid_v| {
                if (def.type != .vector or def.vector_kind != .dense) continue;
                stream.startField(@intCast(fid_v), def.dimensions, def.metric, def.vector_datatype) catch |err| return vector_fs.resolveError(err);
                for (self.inputs) |in| {
                    var source = in.source_dir;
                    var vec_br = try source.openBlockReader(in.meta.idSlice(), directory.ext_vector);
                    defer vec_br.close();
                    const vr = try vectors_mod.Reader.initSource(vec_br.byteSource());
                    const field = vr.field(@intCast(fid_v)) orelse return error.CorruptFile;
                    if (vr.num_docs != in.meta.num_docs or field.dimensions != def.dimensions or field.metric != def.metric or field.datatype != def.vector_datatype) return error.CorruptFile;
                    for (in.doc_map, 0..) |new, old| {
                        if (new == std.math.maxInt(u32)) continue;
                        stream.copyRow(vr, field, @intCast(old)) catch |err| return vector_fs.resolveError(err);
                    }
                }
            }
            stream.finish() catch |err| return vector_fs.resolveError(err);
            try vector_fs.finish();
            vector_finished = true;
            merged_vectors = try self.dir.openBlockReader(self.id, directory.ext_vector);
            try vector_index_mod.build(self.allocator, self.dir, self.id, try vectors_mod.Reader.initTrustedSource(merged_vectors.?.byteSource()), self.schema);
        }
        if (extra_mod.expected(self.schema)) {
            const extra = extra_mod;
            var count: u16 = 0;
            for (self.schema.fields.items) |def| if (def.type == .vector and (def.vector_kind != .dense or def.vector_index.quantization != .none)) {
                count += 1;
            };
            const fs = try directory.FileSink.create(self.allocator, self.io, self.dir, self.id, "vextra");
            var finished = false;
            errdefer if (!finished) fs.abort();
            var sink = fs.sink();
            var stream = extra.StreamWriter.init(&sink, self.docs, count) catch |err| return fs.resolveError(err);
            for (self.schema.fields.items, 0..) |def, fid| {
                if (def.type != .vector or (def.vector_kind == .dense and def.vector_index.quantization == .none)) continue;
                if (def.vector_kind == .dense) {
                    const reader = try vectors_mod.Reader.initSource((merged_vectors orelse return error.CorruptFile).byteSource());
                    const field = reader.field(@intCast(fid)) orelse return error.CorruptFile;
                    if (reader.num_docs != self.docs or field.dimensions != def.dimensions or field.metric != def.metric or field.datatype != def.vector_datatype) return error.CorruptFile;
                    stream.field(self.allocator, .{ .field = @intCast(fid), .kind = .dense, .dimensions = def.dimensions, .metric = def.metric, .datatype = def.vector_datatype, .quantization = def.vector_index.quantization, .rows = .{ .mapped_dense = .{ .reader = reader, .field = field } } }) catch |err| return fs.resolveError(err);
                    continue;
                }
                var field_storage = std.heap.ArenaAllocator.init(self.allocator);
                defer field_storage.deinit();
                const a = field_storage.allocator();
                const rows = try a.alloc(?search_mod.Input, self.docs);
                @memset(rows, null);
                for (self.inputs) |in| {
                    var source = in.source_dir;
                    var extra_br = try source.openBlockReader(in.meta.idSlice(), "vextra");
                    defer extra_br.close();
                    const vr = try extra.Reader.initSource(extra_br.byteSource());
                    const vf = vr.field(@intCast(fid)) orelse return error.CorruptFile;
                    for (in.doc_map, 0..) |new, old| {
                        if (new == std.math.maxInt(u32)) continue;
                        rows[new] = try vf.get(a, @intCast(old));
                    }
                }
                // Rows must survive this field; serializer/graph buffers can be freed independently.
                stream.field(self.allocator, .{
                    .field = @intCast(fid),
                    .kind = def.vector_kind,
                    .dimensions = def.dimensions,
                    .metric = def.metric,
                    .datatype = def.vector_datatype,
                    .quantization = def.vector_index.quantization,
                    .rows = .{ .inputs = rows },
                    .hnsw = if (def.vector_kind == .multi_dense and def.vector_index.algorithm == .hnsw) def.vector_index.hnsw else null,
                    .muvera = if (def.vector_kind == .multi_dense and def.vector_index.algorithm == .muvera) .{ .muvera = def.vector_index.muvera, .hnsw = def.vector_index.hnsw } else null,
                }) catch |err| return fs.resolveError(err);
            }
            stream.finish() catch |err| return fs.resolveError(err);
            try fs.finish();
            finished = true;
        }
    }
};

fn removeMerged(w: Context, indices: []const usize) void {
    // No allocation after mutation begins. Descending traversal preserves indices.
    var i = w.segments.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.indexOfScalar(usize, indices, i) == null) continue;
        var s = w.segments.orderedRemove(i);
        s.deinit(w.gpa);
    }
}

fn openInput(gpa: Allocator, dir: *directory.Directory, meta: *const segment_mod.SegmentMeta, schema: *const schema_mod.Schema) !MergeInput {
    const id = meta.idSlice();

    var term_reader = try dir.openBlockReader(id, directory.ext_term);
    errdefer term_reader.close();
    var idx_reader = try dir.openBlockReader(id, directory.ext_idx);
    errdefer idx_reader.close();
    var pos_reader = try dir.openBlockReader(id, directory.ext_pos);
    errdefer pos_reader.close();
    var term_dict = try term_dict_codec.TermDictReader.initSource(gpa, term_reader.byteSource());
    errdefer term_dict.deinit();

    var norm_columns: std.ArrayList([]const u8) = .empty;
    errdefer norm_columns.deinit(gpa);
    var norm_file: ?[]u8 = null;
    errdefer if (norm_file) |f| gpa.free(f);
    if (try dir.segmentFileExists(id, directory.ext_fieldnorm)) {
        norm_file = try dir.readSegmentFileAllocExact(gpa, id, directory.ext_fieldnorm, try norm_codec.imageBytes(schema.numNormFields(), meta.num_docs));
        try norm_codec.parseFieldNorms(gpa, norm_file.?, &norm_columns);
    }
    var column_file: ?directory.BlockReader = null;
    errdefer if (column_file) |*cf| cf.close();
    var column_reader: ?column_codec.ColumnReader = null;
    if (try dir.segmentFileExists(id, directory.ext_column)) {
        column_file = try dir.openBlockReader(id, directory.ext_column);
        column_reader = try column_codec.ColumnReader.initSource(column_file.?.byteSource());
    }

    var numeric_file: ?directory.BlockReader = null;
    errdefer if (numeric_file) |*nf| nf.close();
    var numeric_reader: ?numeric_mod.Reader = null;
    if (meta.has_numeric_lists) {
        numeric_file = try dir.openBlockReader(id, directory.ext_numeric_lists);
        numeric_reader = try numeric_mod.Reader.initSource(numeric_file.?.byteSource());
        if (numeric_reader.?.docs != meta.num_docs) return error.CorruptFile;
    }
    var binary_file: ?directory.BlockReader = null;
    errdefer if (binary_file) |*bf| bf.close();
    var binary_reader: ?binary_mod.Reader = null;
    if (schema.numBinaryValues() > 0) {
        binary_file = try dir.openBlockReader(id, directory.ext_binary);
        binary_reader = try binary_mod.Reader.initSource(binary_file.?.byteSource());
        if (binary_reader.?.docs != meta.num_docs or binary_reader.?.fields != schema.numBinaryValues()) return error.CorruptFile;
    }
    var strings_file: ?directory.BlockReader = null;
    errdefer if (strings_file) |*sf| sf.close();
    var strings_reader: ?strings_mod.Reader = null;
    if (meta.has_string_values) {
        strings_file = try dir.openBlockReader(id, directory.ext_strings);
        strings_reader = try strings_mod.Reader.initSource(strings_file.?.byteSource());
        if (strings_reader.?.docs != meta.num_docs) return error.CorruptFile;
    }
    var columns = try view_mod.Set.open(gpa, dir, id, meta.num_docs, meta.column_views, schema);
    errdefer columns.deinit();
    var presence_map: directory.MappedFile = .{ .map = null, .ram = null, .io = dir.io };
    errdefer presence_map.destroy();
    var presence_file: ?[]u8 = null;
    errdefer if (presence_file) |f| gpa.free(f);
    const presence_bytes: []const u8 = if (dir.paged_blocks and !dir.isRam()) blk_mp: {
        const want = 16 + values_presence_mod.maskBytes(meta.num_docs) * @as(usize, schema.numFields());
        presence_file = try dir.readSegmentFileAllocExact(gpa, id, directory.ext_presence, want);
        break :blk_mp presence_file.?;
    } else blk_mpm: {
        presence_map = try dir.mapSegmentFile(id, directory.ext_presence);
        break :blk_mpm presence_map.bytes();
    };
    const presence_reader = try values_presence_mod.Reader.init(presence_bytes, meta.num_docs, schema.numFields());
    var del: ?deletion_codec.DelBitmap = null;
    errdefer if (del) |*d| d.deinit(gpa);
    if (meta.del_gen > 0) {
        var name_buf: [32]u8 = undefined;
        const ext = std.fmt.bufPrint(&name_buf, "del.{d}", .{meta.del_gen}) catch unreachable;
        const del_bytes = try dir.readSegmentFileAllocExact(gpa, id, ext, deletion_codec.imageBytes(meta.num_docs));
        defer gpa.free(del_bytes);
        del = try deletion_codec.DelBitmap.parse(gpa, del_bytes);
        if (del.?.num_docs != meta.num_docs or del.?.deleted_count != meta.deleted) return error.CorruptFile;
    }
    return .{
        .source_dir = dir.*,
        .columns = columns,
        .presence_map = presence_map,
        .presence_file = presence_file,
        .presence_reader = presence_reader,
        .meta = meta,
        .term_reader = term_reader,
        .idx_reader = idx_reader,
        .pos_reader = pos_reader,
        .term_dict = term_dict,
        .norm_columns = try norm_columns.toOwnedSlice(gpa),
        .norm_file = norm_file,
        .del = del,
        .doc_map = &.{},
        .column_file = column_file,
        .column_reader = column_reader,
        .binary_file = binary_file,
        .binary_reader = binary_reader,
        .strings_file = strings_file,
        .numeric_file = numeric_file,
        .numeric_reader = numeric_reader,
        .strings_reader = strings_reader,
    };
}

fn deinitInput(gpa: Allocator, in: *MergeInput) void {
    in.columns.deinit();
    if (in.presence_file) |f| gpa.free(f);
    in.presence_map.destroy();
    in.term_dict.deinit();
    if (in.numeric_file) |*nf| nf.close();
    if (in.binary_file) |*bf| bf.close();
    if (in.strings_file) |*sf| sf.close();
    if (in.del) |*d| d.deinit(gpa);
    if (in.norm_file) |f| gpa.free(f);
    gpa.free(in.norm_columns);
    if (in.column_file) |*cf| cf.close();
    in.pos_reader.close();
    in.idx_reader.close();
    in.term_reader.close();
}

test "automatic merge does not rewrite a large posting set to fill a small tier" {
    var small_tokens = [_]u64{9};
    var large_tokens = [_]u64{1_000_000};
    var segments: [merge_factor + 1]segment_mod.SegmentMeta = @splat(.{
        .id = @splat('a'),
        .num_docs = 1,
        .total_tokens = &small_tokens,
        .doc_counts = &.{},
    });
    segments[0].total_tokens = &large_tokens;
    try std.testing.expect(!hasMergeCandidate(segments[0..merge_factor]));
    const group = MergeGroup.choose(&segments, MergeAllowance.from(&segments)).?;
    try std.testing.expectEqual(merge_factor, group.len);
    for (group.indices) |index| try std.testing.expect(index != 0);
    for (segments[1..]) |*segment| segment.total_tokens = &large_tokens;
    segments[0].total_tokens = &small_tokens;
    try std.testing.expect(!hasMergeCandidate(&segments));
}
