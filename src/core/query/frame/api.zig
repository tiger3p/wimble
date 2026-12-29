//! Pure local typed execution: immutable inputs, synchronous reader borrow, owned output.
pub const model = @import("model.zig");
pub const OwnedColumnSet = model.OwnedColumnSet;
pub const PreparedColumns = model.PreparedColumns;
pub const OwnedRows = model.OwnedRows;
pub const CandidateRows = model.CandidateRows;
pub const PreparedTieOrder = @import("tie.zig").PreparedTieOrder;
pub const PreparedVectorQuery = model.PreparedVectorQuery;
pub const ExecutionFrame = @import("owner.zig").ExecutionFrame;
pub const PreparedAfterKey = @import("owner.zig").PreparedAfterKey;
pub const vectorWindow = @import("../../index/read/reader.zig").IndexReader.vectorWindow;
pub const RankedCollector = @import("collect.zig").RankedCollector;
pub const Partial = @import("collect.zig").Partial;
pub const RankedRows = @import("collect.zig").RankedRows;
pub const collect = @import("collect.zig").collect;
pub const Result = @import("collect.zig").Result;
pub const AggregateResult = @import("aggregate.zig").Result;
pub const hll = @import("hll.zig");
const tests = @import("integration_test.zig");
test {
    _ = hll;
    _ = tests;
}
