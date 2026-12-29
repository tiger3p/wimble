//! Sparse IDF over the scoring snapshot, independent of result eligibility.
const segment_reader_mod = @import("../../index/read/segment_reader.zig");
const vector_contract = @import("../../vector/search.zig");
const schema_mod = @import("../../model/schema.zig");
const context_mod = @import("../prepare/context.zig");
const execution_mod = @import("../../runtime/execution.zig");
const lowering = @import("../prepare/lowering.zig");
const extra_mod = @import("../../vector/extra.zig");
const std = @import("std");

/// Caller owns the returned weights; indices still borrow the original query.
/// Open validated base rows and postings. Their segment owners must stay
/// alive and unchanged through this synchronous preparation and collection.
pub noinline fn transform(allocator: std.mem.Allocator, schema: *const schema_mod.Schema, segments: []segment_reader_mod.SegmentReader, field_id: u16, query: vector_contract.Sparse, corpus: ?*const context_mod.Prepared, execution: *vector_contract.Execution) !vector_contract.Sparse {
    if (query.indices.len == 0) return query;
    const frequencies = try allocator.alloc(u64, query.indices.len);
    defer allocator.free(frequencies);
    @memset(frequencies, 0);
    var documents: u64 = 0;
    for (segments) |*seg| {
        try execution.check();
        if (corpus) |filter| {
            documents += try countCorpusSegment(allocator, schema, segments, seg, field_id, query.indices, filter, frequencies, execution);
            continue;
        }
        // Already maintained by the snapshot owner, including clears/deletes.
        documents += try seg.liveVectorCount(field_id);
        const field = seg.vector_extra.?.field(field_id) orelse return error.CorruptFile;
        for (query.indices, frequencies) |dimension, *frequency| {
            try execution.check();
            const list = field.postingList(dimension);
            if (seg.del == null) {
                // Exact count metadata of this validated, complete base domain.
                frequency.* += list.count;
            } else {
                for (0..list.count) |index| {
                    try execution.check();
                    const doc = list.doc(index);
                    if (seg.isDeleted(doc)) continue;
                    frequency.* += 1;
                }
            }
        }
    }
    const weights = try allocator.alloc(f32, query.values.len);
    errdefer allocator.free(weights);
    for (query.values, frequencies, weights) |weight, frequency, *mapped| {
        try execution.check();
        // Qdrant Edge 0.8.0 VectorQueryContext::fancy_idf: f32 IDF
        // multiplies query weights only. Missing dimensions have df = 0.
        if (frequency > documents) return error.CorruptFile;
        mapped.* = try @import("../../vector/idf.zig").weight(weight, documents, frequency);
    }
    return .{ .indices = query.indices, .values = weights };
}

/// Keep the optional corpus owner and lowering state outside the global-IDF
/// frame. The default path retains its compact posting-count loop.
noinline fn countCorpusSegment(allocator: std.mem.Allocator, schema: *const schema_mod.Schema, segments: []segment_reader_mod.SegmentReader, seg: *segment_reader_mod.SegmentReader, field_id: u16, dimensions: []const u32, filter: *const context_mod.Prepared, frequencies: []u64, execution: *vector_contract.Execution) !u64 {
    // Materialize the corpus once, then intersect query-dimension postings
    // with it. Opening every matching sparse row repeats the same dimension
    // lookup for the whole corpus and makes corpus density determine cost.
    var storage = std.heap.ArenaAllocator.init(allocator);
    defer storage.deinit();
    var selection = vector_contract.EligibilityBuilder{ .allocator = allocator, .docs = seg.meta.num_docs };
    defer selection.deinit();
    const live = vector_contract.Eligibility{
        .docs = seg.meta.num_docs,
        .present = if (try seg.liveVectorCount(field_id) == seg.meta.num_docs) null else seg.vectorPresence(field_id),
        .deletion_view = if (seg.del) |*deleted| deleted else null,
    };
    var membership = live;
    const direct_range = if (filter.root == .range) seg.payload.documentRange(filter.root.range.field, filter.root.range.min, filter.root.range.max) else null;
    if (direct_range) |predicate| {
        const candidates = try predicate.materialize(allocator);
        selection.count = candidates.count;
        switch (candidates.values) {
            .bitmap => |bits| selection.dense = bits,
            .ids => |ids| selection.ids = .fromOwnedSlice(@constCast(ids)),
        }
        membership.filter = selection.view().filter;
    } else {
        var scorer = (try (lowering.Context{ .schema = schema, .segments = segments }).compileNodeMode(storage.allocator(), seg, filter.root, filter.statistics, .membership)) orelse return 0;
        while (try scorer.next()) {
            const doc = scorer.doc();
            if (live.contains(doc)) try selection.add(doc, execution);
        }
        membership = selection.view();
    }

    const documents = try countMembers(membership, execution);
    try countPostings(seg, field_id, dimensions, frequencies, membership, execution);
    return documents;
}

fn countMembers(membership: vector_contract.Eligibility, execution: *vector_contract.Execution) !u64 {
    var count: u64 = 0;
    var iterator = membership.iterator();
    while (try iterator.snapshotWord(execution)) |word| {
        count += @popCount(word.bits);
        iterator.finishWord();
    }
    return count;
}

fn countPostings(seg: *segment_reader_mod.SegmentReader, field_id: u16, dimensions: []const u32, frequencies: []u64, membership: vector_contract.Eligibility, execution: *vector_contract.Execution) !void {
    const field = seg.vector_extra.?.field(field_id) orelse return error.CorruptFile;
    const scope = execution_mod.borrowCurrent();
    if (execution_mod.borrowLocalWork(scope)) |borrowed| {
        var work = borrowed;
        defer work.finish();
        return countPostingsWithWork(true, field, dimensions, frequencies, membership, &work, execution);
    }
    return countPostingsWithWork(false, field, dimensions, frequencies, membership, scope, execution);
}

fn countPostingsWithWork(comptime local_work: bool, field: extra_mod.Reader.Field, dimensions: []const u32, frequencies: []u64, membership: vector_contract.Eligibility, work: if (local_work) *execution_mod.LocalWork else ?*execution_mod.Scope, execution: *vector_contract.Execution) !void {
    for (dimensions, frequencies) |dimension, *frequency| {
        const list = field.postingList(dimension);
        for (0..list.count) |index| {
            if (local_work) try execution.checkLocalWork(work) else try execution.checkInScope(work);
            const doc = list.doc(index);
            if (!membership.contains(doc)) continue;
            frequency.* += 1;
        }
    }
}
