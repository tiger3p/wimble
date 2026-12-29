//! Domain contract suites share fixtures, not mutable execution state.
test {
    _ = @import("aggregation_test.zig");
    _ = @import("analysis_test.zig");
    _ = @import("queries_test.zig");
    _ = @import("storage_test.zig");
    _ = @import("values_test.zig");
    _ = @import("vectors_test.zig");
}
