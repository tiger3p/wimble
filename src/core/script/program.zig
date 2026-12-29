//! Internal owned proof for bounded numeric bytecode. Public script only exports
//! the raw types and checked adapters; executable proofs cannot be constructed or
//! mutated by a caller. Preparation storage must outlive every joined consumer.
const allocation_test_mod = @import("../testing/allocations.zig");
const std = @import("std");

pub const Instruction = union(enum) { constant: f64, input: u8, missing: void, add: void, sub: void, mul: void, div: void, min: void, max: void, coalesce: void, negate: void, abs: void, ln: void, log10: void, log1p: void, exp: void, sqrt: void };
pub const Program = struct { code: []const Instruction };

const Data = struct { code: []const Instruction, inputs: usize };
pub const Prepared = opaque {
    fn data(self: *const Prepared) *const Data {
        return @ptrCast(@alignCast(self));
    }
    pub fn inputCount(self: *const Prepared) usize {
        return self.data().inputs;
    }
    /// Preserve raw Program fingerprints without exposing mutable proof bytes.
    pub fn jsonStringify(self: *const Prepared, writer: anytype) !void {
        try writer.beginObject();
        try writer.objectField("code");
        try writer.write(self.data().code);
        try writer.endObject();
    }
    pub fn run(self: *const Prepared, inputs: []const ?f128, budget: anytype) !?f128 {
        // The exact binding layout belongs to this proof, including unused slots.
        if (inputs.len != self.inputCount()) return error.InvalidScript;
        return execute(.prepared, .{ .code = self.data().code }, inputs, budget);
    }
};

/// a is the preparation arena, released on success or failure by the owner.
/// Copy only after validation; neither caller code nor descriptors are retained.
pub fn prepare(a: std.mem.Allocator, program: Program, inputs: usize, budget: anytype) !*const Prepared {
    try validate(program, inputs, budget);
    const code = try a.dupe(Instruction, program.code);
    errdefer a.free(code);
    const result = try a.create(Data);
    result.* = .{ .code = code, .inputs = inputs };
    return @ptrCast(result);
}

pub fn validate(program: Program, inputs: usize, budget: anytype) !void {
    if (inputs > 64 or program.code.len == 0 or program.code.len > 4096) return error.InvalidScript;
    var depth: usize = 0;
    for (program.code) |op| {
        try budget.charge(1);
        switch (op) {
            .constant => |x| {
                if (!std.math.isFinite(x)) return error.InvalidScript;
                depth += 1;
            },
            .input => |i| {
                if (i >= inputs) return error.InvalidScript;
                depth += 1;
            },
            .missing => depth += 1,
            .negate, .abs, .ln, .log10, .log1p, .exp, .sqrt => if (depth == 0) return error.InvalidScript,
            else => {
                if (depth < 2) return error.InvalidScript;
                depth -= 1;
            },
        }
        if (depth > 64) return error.ScriptStackExceeded;
    }
    if (depth != 1) return error.InvalidScript;
}

pub fn run(program: Program, inputs: []const ?f128, budget: anytype) !?f128 {
    return execute(.raw, program, inputs, budget);
}
const Mode = enum { raw, prepared };
/// One interpreter owns arithmetic, null propagation, errors and live charges.
/// Only static bytecode guards differ; no public unchecked/trust switch exists.
fn execute(comptime mode: Mode, program: Program, inputs: []const ?f128, budget: anytype) !?f128 {
    var stack: [64]?f128 = undefined;
    var n: usize = 0;
    for (program.code) |op| {
        try budget.charge(1);
        switch (op) {
            .constant => |x| {
                if (mode == .raw) if (n == 64 or !std.math.isFinite(x)) return error.InvalidScript;
                stack[n] = x;
                n += 1;
            },
            .input => |i| {
                if (mode == .raw) if (n == 64 or i >= inputs.len) return error.InvalidScript;
                stack[n] = inputs[i];
                n += 1;
            },
            .missing => {
                if (mode == .raw) if (n == 64) return error.InvalidScript;
                stack[n] = null;
                n += 1;
            },
            .negate, .abs, .ln, .log10, .log1p, .exp, .sqrt => {
                if (mode == .raw) if (n == 0) return error.InvalidScript;
                if (stack[n - 1]) |x| {
                    stack[n - 1] = switch (op) {
                        .negate => -x,
                        .abs => @abs(x),
                        .ln => blk: {
                            const xf: f64 = @floatCast(x);
                            if (!std.math.isFinite(xf) or xf <= 0) return error.ScriptNumericOverflow;
                            break :blk @as(f128, @log(xf));
                        },
                        .log10 => blk: {
                            const xf: f64 = @floatCast(x);
                            if (!std.math.isFinite(xf) or xf <= 0) return error.ScriptNumericOverflow;
                            break :blk @as(f128, @log10(xf));
                        },
                        .log1p => blk: {
                            const xf: f64 = @floatCast(x);
                            if (!std.math.isFinite(xf) or xf <= -1.0) return error.ScriptNumericOverflow;
                            break :blk @as(f128, std.math.log1p(xf));
                        },
                        .exp => blk: {
                            const xf: f64 = @floatCast(x);
                            if (!std.math.isFinite(xf)) return error.ScriptNumericOverflow;
                            const out = @exp(xf);
                            if (!std.math.isFinite(out)) return error.ScriptNumericOverflow;
                            break :blk @as(f128, out);
                        },
                        .sqrt => blk: {
                            const xf: f64 = @floatCast(x);
                            if (!std.math.isFinite(xf) or xf < 0) return error.ScriptNumericOverflow;
                            break :blk @as(f128, @sqrt(xf));
                        },
                        else => unreachable,
                    };
                }
            },
            else => {
                if (mode == .raw) if (n < 2) return error.InvalidScript;
                const right = stack[n - 1];
                const left = stack[n - 2];
                n -= 1;
                stack[n - 1] = if (op == .coalesce) left orelse right else if (left != null and right != null) switch (op) {
                    .add => left.? + right.?,
                    .sub => left.? - right.?,
                    .mul => left.? * right.?,
                    .div => if (right.? == 0) return error.ScriptDivisionByZero else left.? / right.?,
                    .min => @min(left.?, right.?),
                    .max => @max(left.?, right.?),
                    else => unreachable,
                } else null;
            },
        }
        if (n > 0) if (stack[n - 1]) |x| if (!std.math.isFinite(x)) return error.ScriptNumericOverflow;
    }
    if (mode == .raw) if (n != 1) return error.InvalidScript;
    return stack[0];
}

/// Shared simultaneous state transition for raw and prepared metric programs.
/// No destination is written unless every program succeeds, including charge.
pub fn applyAll(programs: anytype, values: []?f128, bindings: []const ?f128, budget: anytype) !void {
    if (values.len > 16 or programs.len != values.len) return error.InvalidScript;
    var next: [16]?f128 = undefined;
    for (programs, next[0..values.len]) |program, *out| {
        out.* = if (@TypeOf(program) == Program) try run(program, bindings, budget) else try program.run(bindings, budget);
    }
    @memcpy(values, next[0..values.len]);
}

const TestBudget = struct {
    work: usize = 0,
    max_work: usize = std.math.maxInt(usize),
    cancel_after: ?usize = null,
    pub fn charge(self: *TestBudget, amount: usize) !void {
        if (self.cancel_after) |at| if (self.work >= at) return error.SearchCancelled;
        if (amount > self.max_work -| self.work) return error.QueryTooComplex;
        self.work += amount;
    }
};

test "prepared script owns validated code and exact binding arity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var code = [_]Instruction{ .{ .constant = 2 }, .{ .input = 0 }, .add };
    var budget = TestBudget{};
    const checked = try prepare(arena.allocator(), .{ .code = &code }, 1, &budget);
    try std.testing.expectEqual(@as(usize, 3), budget.work);
    code[0] = .{ .constant = 99 };
    code[1] = .{ .input = 63 };
    try std.testing.expectEqual(@as(f128, 7), (try checked.run(&.{5}, &budget)).?);
    try std.testing.expectEqual(@as(usize, 6), budget.work);
    try std.testing.expectError(error.InvalidScript, checked.run(&.{}, &budget));
    try std.testing.expectError(error.InvalidScript, checked.run(&.{ 5, 6 }, &budget));
    try std.testing.expectEqual(@as(usize, 6), budget.work);
    try std.testing.expectError(error.InvalidScript, run(.{ .code = &code }, &.{5}, &budget));
}

test "raw and prepared script share arithmetic null and dynamic failures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var validation = TestBudget{};
    for ([_]Instruction{ .add, .sub, .mul, .div, .min, .max, .coalesce }) |operation| {
        const code = [_]Instruction{ .{ .input = 0 }, .{ .input = 1 }, operation };
        const raw = Program{ .code = &code };
        const checked = try prepare(arena.allocator(), raw, 2, &validation);
        const expected: f128 = switch (operation) {
            .add => 10,
            .sub => 6,
            .mul => 16,
            .div => 4,
            .min => 2,
            .max, .coalesce => 8,
            else => unreachable,
        };
        for ([_][]const ?f128{ &.{ 8, 2 }, &.{ null, 2 }, &.{ 8, null }, &.{ null, null } }) |inputs| {
            var raw_work = TestBudget{};
            var prepared_work = TestBudget{};
            const wanted: ?f128 = if (operation == .coalesce) inputs[0] orelse inputs[1] else if (inputs[0] == null or inputs[1] == null) null else expected;
            try std.testing.expectEqual(wanted, try run(raw, inputs, &raw_work));
            try std.testing.expectEqual(wanted, try checked.run(inputs, &prepared_work));
            try std.testing.expectEqual(@as(usize, 3), raw_work.work);
            try std.testing.expectEqual(raw_work.work, prepared_work.work);
        }
    }
    const unary = Program{ .code = &.{ .{ .input = 0 }, .negate, .abs } };
    const checked_unary = try prepare(arena.allocator(), unary, 1, &validation);
    try std.testing.expectEqual(@as(f128, 7), (try checked_unary.run(&.{-7}, &validation)).?);
    try std.testing.expectEqual(@as(?f128, null), try checked_unary.run(&.{null}, &validation));
    const divide = Program{ .code = &.{ .{ .input = 0 }, .{ .input = 1 }, .div } };
    const checked_divide = try prepare(arena.allocator(), divide, 2, &validation);
    try std.testing.expectError(error.ScriptDivisionByZero, run(divide, &.{ 1, 0 }, &validation));
    try std.testing.expectError(error.ScriptDivisionByZero, checked_divide.run(&.{ 1, 0 }, &validation));
    try std.testing.expectEqual(@as(?f128, null), try checked_divide.run(&.{ null, 0 }, &validation));
    const multiply = Program{ .code = &.{ .{ .input = 0 }, .{ .input = 1 }, .mul } };
    const checked_multiply = try prepare(arena.allocator(), multiply, 2, &validation);
    const huge = std.math.floatMax(f128);
    try std.testing.expectError(error.ScriptNumericOverflow, run(multiply, &.{ huge, 2 }, &validation));
    try std.testing.expectError(error.ScriptNumericOverflow, checked_multiply.run(&.{ huge, 2 }, &validation));
    try std.testing.expectError(error.ScriptNumericOverflow, checked_unary.run(&.{std.math.inf(f128)}, &validation));
}

test "prepared script rejects static defects and preserves live work cancellation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var budget = TestBudget{};
    for ([_]Program{
        .{ .code = &.{} },
        .{ .code = &.{.add} },
        .{ .code = &.{.{ .input = 1 }} },
        .{ .code = &.{.{ .constant = std.math.inf(f64) }} },
        .{ .code = &.{ .missing, .missing } },
    }) |invalid| try std.testing.expectError(error.InvalidScript, prepare(arena.allocator(), invalid, 1, &budget));
    const deep = @as([65]Instruction, @splat(.missing));
    try std.testing.expectError(error.ScriptStackExceeded, prepare(arena.allocator(), .{ .code = &deep }, 0, &budget));
    const oversized = @as([4097]Instruction, @splat(.missing));
    try std.testing.expectError(error.InvalidScript, prepare(arena.allocator(), .{ .code = &oversized }, 0, &budget));
    const raw = Program{ .code = &.{ .{ .input = 0 }, .{ .constant = 2 }, .mul } };
    try std.testing.expectError(error.InvalidScript, prepare(arena.allocator(), raw, 65, &budget));
    var limited = TestBudget{ .max_work = 2 };
    try std.testing.expectError(error.QueryTooComplex, prepare(arena.allocator(), raw, 1, &limited));
    try std.testing.expectEqual(@as(usize, 2), limited.work);
    var cancelled = TestBudget{ .cancel_after = 1 };
    try std.testing.expectError(error.SearchCancelled, prepare(arena.allocator(), raw, 1, &cancelled));
    const checked = try prepare(arena.allocator(), raw, 1, &budget);
    for ([_]bool{ false, true }) |prepared| {
        var exact = TestBudget{ .max_work = 3 };
        const answer = if (prepared) try checked.run(&.{4}, &exact) else try run(raw, &.{4}, &exact);
        try std.testing.expectEqual(@as(f128, 8), answer.?);
        limited = .{ .max_work = 2 };
        if (prepared) try std.testing.expectError(error.QueryTooComplex, checked.run(&.{4}, &limited)) else try std.testing.expectError(error.QueryTooComplex, run(raw, &.{4}, &limited));
        cancelled = .{ .cancel_after = 2 };
        if (prepared) try std.testing.expectError(error.SearchCancelled, checked.run(&.{4}, &cancelled)) else try std.testing.expectError(error.SearchCancelled, run(raw, &.{4}, &cancelled));
        try std.testing.expectEqual(@as(usize, 2), cancelled.work);
    }
}

test "prepared script allocation failures release code before proof publication" {
    try allocation_test_mod.checkAllFailures(std.testing.allocator, struct {
        fn prepareOwned(a: std.mem.Allocator) !void {
            var budget = TestBudget{};
            const checked = try prepare(a, .{ .code = &.{.{ .constant = 7 }} }, 0, &budget);
            defer a.destroy(@constCast(checked.data()));
            defer a.free(checked.data().code);
            try std.testing.expectEqual(@as(f128, 7), (try checked.run(&.{}, &budget)).?);
        }
    }.prepareOwned, .{});
}
