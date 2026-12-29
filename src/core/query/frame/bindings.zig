//! Schema and slot resolution shared by frame, canonical order and collectors.
const std = @import("std");
const model = @import("model.zig");
const source_plan = @import("../../values/source_plan.zig");
const binding_mod = @import("../prepare/value_binding.zig");
const reader_mod = @import("../../index/read/reader.zig");
const A = std.mem.Allocator;
const Bound = model.values.Bound;
pub fn bindRow(a: A, reader: *const reader_mod.IndexReader, columns: ?*const model.PreparedColumns, types: []const model.Type, raw: model.Binding) !Bound {
    const bound: Bound = switch (raw.value) {
        .computed => |index| if (index < types.len) .{ .type = types[index], .selector = raw.selector, .source = .{ .computed = index } } else return error.InvalidExpression,
        .local => |slot| result: {
            const owner = columns orelse return error.UnpreparedValue;
            const index = try owner.findColumn(slot);
            break :result .{ .type = owner.typeAt(index), .selector = raw.selector, .source = .{ .local = .{ .owner = owner, .column = index } } };
        },
        .native => |native| result: {
            const def = try binding_mod.field(&reader.schema, native.field, native.json, native.spatial);
            if ((def.type == .string or def.type == .text) and !def.fast) return error.NotStringFastField;
            break :result .{ .type = try model.Type.fromField(def), .selector = raw.selector, .source = .{ .native = try source_plan.prepare(a, &reader.schema, native.field, native.json, native.spatial, model.Budget{}) } };
        },
    };
    if (!bound.type.multi and bound.selector != null) return error.UnexpectedSelector;
    return bound;
}
pub fn bind(a: A, reader: *const reader_mod.IndexReader, columns: ?*const model.PreparedColumns, types: []const model.Type, raw: model.Binding) !Bound {
    const bound = try bindRow(a, reader, columns, types, raw);
    if (bound.type.multi and bound.selector == null) return error.SelectorRequired;
    if (!bound.type.multi and bound.selector != null) return error.UnexpectedSelector;
    return bound;
}
