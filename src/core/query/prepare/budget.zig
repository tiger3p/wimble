//! One shared preparation budget across AST rewrites and snapshot statistics.
const execution_mod = @import("../../runtime/execution.zig");

pub const Budget = struct {
    nodes: usize = 0,
    term_bytes: usize = 0,
    work: usize = 0,
    local_constant_terms: usize = 0,

    pub fn remainingNodes(self: Budget) usize {
        return 4096 - self.nodes;
    }
    pub fn remainingWork(self: Budget) usize {
        return 10_000_000 - self.work;
    }
    pub fn remainingTermBytes(self: Budget) usize {
        return 16 * 1024 * 1024 - self.term_bytes;
    }
    pub fn addTermBytes(self: *Budget, amount: usize) execution_mod.Error!void {
        if (amount > self.remainingTermBytes()) return error.QueryTooComplex;
        self.term_bytes += amount;
    }
    pub fn addNodes(self: *Budget, amount: usize) execution_mod.Error!void {
        if (amount > self.remainingNodes()) return error.QueryTooComplex;
        self.nodes += amount;
    }
    pub fn addWork(self: *Budget, amount: usize) execution_mod.Error!void {
        if (amount > self.remainingWork()) return error.QueryTooComplex;
        self.work += amount;
    }
    pub fn enter(self: *Budget, depth: usize) execution_mod.Error!void {
        try execution_mod.charge(1);
        if (depth > 64) return error.QueryTooComplex;
        try self.addNodes(1);
    }
};
