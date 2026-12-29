//! Borrowed original vector row for ExecutionFrame scoring.

const vectors = @import("column.zig");
const extra = @import("extra.zig");

pub const Row = union(enum) {
    dense: struct { reader: vectors.Reader, field: vectors.Reader.Field, doc: u32 },
    extended: struct { field: extra.Reader.Field, doc: u32 },
    pub fn present(self: Row) bool {
        return switch (self) {
            .dense => |r| r.reader.present(r.field, r.doc),
            .extended => |r| r.field.present(r.doc),
        };
    }
};
