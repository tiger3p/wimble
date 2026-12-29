//! Public IndexReader adapter for the snapshot-only sort-plan builder.
const builder = @import("../../query/collect/sort_plan.zig");
const reader_mod = @import("reader.zig");
const search = @import("../../query/model.zig");
const std = @import("std");

pub const block_docs = builder.block_docs;
pub const Options = builder.Options;
pub const Entry = builder.Entry;
pub const Block = builder.Block;
pub const Metrics = builder.Metrics;
pub const Plan = builder.Plan;

pub fn build(reader: *const reader_mod.IndexReader, allocator: std.mem.Allocator, sorts: []const search.SortSpec, options: Options) !Plan {
    return reader.prepareSort(allocator, sorts, options);
}
