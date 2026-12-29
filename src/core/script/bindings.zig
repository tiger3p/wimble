//! Numeric expression bytecode plus typed field bindings and metric schemas.
//! The bytecode interpreter itself performs no I/O, allocation, jumps or callbacks.
const schema_mod = @import("../model/schema.zig");
const value_source_mod = @import("../values/source.zig");
const value_binding_mod = @import("../query/prepare/value_binding.zig");
const strings_mod = @import("../values/strings.zig");
const float_mod = @import("../values/float.zig");
const program_mod = @import("program.zig");

pub const Instruction = program_mod.Instruction;
pub const Program = program_mod.Program;
pub const validate = program_mod.validate;
pub const run = program_mod.run;
pub const Field = struct {
    field: u16,
    selector: strings_mod.Field.Selector = .min,
    json: ?value_binding_mod.JsonBinding = null,
    spatial: ?value_binding_mod.SpatialBinding = null,
    /// Preserve existing non-JSON script plan fingerprints.
    pub fn jsonStringify(self: Field, writer: anytype) !void {
        try writer.beginObject();
        try writer.objectField("field");
        try writer.write(self.field);
        try writer.objectField("selector");
        try writer.write(self.selector);
        if (self.json) |binding| {
            try writer.objectField("json");
            try writer.write(binding);
        }
        if (self.spatial) |binding| {
            try writer.objectField("spatial");
            try writer.write(binding);
        }
        try writer.endObject();
    }
};
pub const Document = struct { program: Program, inputs: []const Field };
/// Fixed numeric state. Map binds old state, then selected document inputs;
/// reduce binds left state, then right state. All writes are simultaneous.
pub const Metric = struct {
    inputs: []const Field = &.{},
    initial: []const ?f64,
    map: []const Program,
    reduce: []const Program = &.{},
    finalize: Program,
    /// Caller promises an associative reducer and a neutral initial state.
    /// Required for partial/parallel collection; floating rounding may differ.
    mergeable: bool = false,
};
pub const MetricResult = struct { value: ?f128, state: []const ?f128 };
pub fn validateField(definition: *const schema_mod.Schema, input: Field, budget: anytype) !void {
    if (!(try value_source_mod.field(definition, input.field, input.json, input.spatial)).type.isNumeric()) return error.NotNumericField;
    if (input.json) |binding| for (binding.path) |part| try budget.charge(1 + part.len);
}
pub fn decode(kind: schema_mod.FieldType, encoded: u64) !f128 {
    if (kind == .boolean and encoded > 1) return error.CorruptFile;
    return switch (kind) {
        .u64, .boolean => @floatFromInt(encoded),
        .i64, .date => @floatFromInt(@as(i64, @bitCast(encoded ^ (@as(u64, 1) << 63)))),
        .f64, .f32 => if (float_mod.valid(encoded, kind == .f32)) float_mod.decode(encoded) else error.CorruptFile,
        else => error.NotNumericField,
    };
}
