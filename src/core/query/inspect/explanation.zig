//! Owned score explanations. All strings/details survive query and reader destruction.
const execution_mod = @import("../../runtime/execution.zig");

const std = @import("std");
pub const Address = struct { segment_ord: u32, doc_id: u32 };
pub const Options = struct { max_bytes: usize = 32 * 1024 * 1024, max_nodes: usize = 16384 };
pub const Relation = enum { root, must, should, must_not, child, factor, field };
pub const Node = struct {
    matched: bool,
    value: f32,
    description: []const u8,
    relation: Relation = .child,
    details: []const Node = &.{},
};
pub const Tree = struct {
    allocator: std.mem.Allocator,
    storage: *std.heap.ArenaAllocator,
    root: Node,
    pub fn deinit(self: *Tree) void {
        self.storage.deinit();
        self.allocator.destroy(self.storage);
        self.* = undefined;
    }
};
pub const Context = struct {
    allocator: std.mem.Allocator,
    remaining: usize,
    pub fn node(self: *Context, matched: bool, value: f32, description: []const u8, details: []const Node) !Node {
        if (self.remaining == 0) return error.QueryTooComplex;
        self.remaining -= 1;
        return .{ .matched = matched, .value = value, .description = try self.allocator.dupe(u8, description), .details = try self.allocator.dupe(Node, details) };
    }
    /// Copy untrusted provider structure; no borrowed labels or children escape.
    pub fn copy(self: *Context, source: Node, depth: usize) !Node {
        try execution_mod.charge(1);
        if (depth > 64 or self.remaining == 0) return error.QueryTooComplex;
        if (!std.math.isFinite(source.value) or !std.unicode.utf8ValidateSlice(source.description)) return error.InvalidExplanation;
        self.remaining -= 1;
        const label = try self.allocator.dupe(u8, source.description);
        if (source.details.len > self.remaining) return error.QueryTooComplex;
        const children = try self.allocator.alloc(Node, source.details.len);
        for (source.details, children) |child, *owned| owned.* = try self.copy(child, depth + 1);
        return .{ .matched = source.matched, .value = source.value, .description = label, .relation = source.relation, .details = children };
    }
    pub fn factor(self: *Context, value: f32, description: []const u8) !Node {
        var result = try self.node(true, value, description, &.{});
        result.relation = .factor;
        return result;
    }
};
