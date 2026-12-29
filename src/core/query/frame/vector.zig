//! Owned exact vector source. Reuses native row kernels and prepared scoring expressions.
const std = @import("std");
const contract = @import("../../vector/search.zig");
const extra = @import("../../vector/extra.zig");
const columns = @import("../../vector/column.zig");
const rows = @import("../../vector/row.zig");
const Sparse = @import("../../vector/prepared_sparse.zig").PreparedSparseQuery;
const reader_mod = @import("../../index/read/reader.zig");
const A = std.mem.Allocator;
const execution = @import("../../runtime/execution.zig");
const memory = @import("../../runtime/memory.zig");
pub const PreparedVectorQuery = opaque {
    const Data = struct { allocator: A, budget: memory.Budget, arena: std.heap.ArenaAllocator, references: std.atomic.Value(usize) = .init(1), snapshot: [32]u8, fingerprint: [32]u8, field: u16, metric: columns.Metric, query: contract.PreparedScoringQuery, dense: []const columns.PreparedQuery };
    fn data(self: *const PreparedVectorQuery) *Data {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    pub const PreparationOptions = struct {
        max_workspace_bytes: usize = (contract.Options{}).max_workspace_bytes,
        max_work: usize = (contract.Options{}).max_work,
        cancelled: ?*const std.atomic.Value(bool) = null,
        fn vectorOptions(self: @This()) contract.Options {
            return .{ .max_workspace_bytes = self.max_workspace_bytes, .max_work = self.max_work, .cancelled = self.cancelled };
        }
    };
    pub const Input = union(enum) { local: struct { field: u16, query: contract.ScoringQuery, corpus: ?*const reader_mod.PreparedQuery = null }, global_sparse: *const Sparse };
    /// Local IDF and explicit global weights share the existing preparation;
    /// effective references are then copied so their original owners may end.
    pub fn prepare(a: A, reader: *const reader_mod.IndexReader, input: Input, limits: PreparationOptions) !*PreparedVectorQuery {
        const options = limits.vectorOptions();
        try options.validate();
        var scope = execution.Scope{ .cancelled = options.cancelled, .max_work = options.max_work, .local_only = true };
        scope.enter();
        defer scope.leave();
        if (options.max_workspace_bytes < @sizeOf(Data)) return error.QueryTooComplex;
        const owned = try a.create(Data);
        errdefer a.destroy(owned);
        owned.budget = .{ .backing = a, .max_bytes = options.max_workspace_bytes - @sizeOf(Data), .refund = true };
        return build(owned, a, reader, input, options) catch |err| if (err == error.OutOfMemory and owned.budget.limited) error.QueryTooComplex else err;
    }
    fn build(owned: *Data, a: A, reader: *const reader_mod.IndexReader, input: Input, options: contract.Options) !*PreparedVectorQuery {
        var control = contract.Execution{ .options = options };
        try control.check();
        var arena = std.heap.ArenaAllocator.init(owned.budget.allocator());
        errdefer arena.deinit();
        const storage = arena.allocator();
        const field = switch (input) {
            .local => |raw| raw.field,
            .global_sparse => |s| s.fieldId(),
        };
        const source = switch (input) {
            .local => |raw| (try reader.prepareVectorScoringQuery(storage, raw.field, raw.query, raw.corpus, &control)).source,
            .global_sparse => |raw| blk: {
                try raw.checkSchema(reader.native_base.schemaBinding().fingerprint());
                break :blk raw.borrow().source;
            },
        };
        const references = try storage.alloc(contract.Input, source.referenceCount());
        for (references, 0..) |*reference, i| {
            try control.check();
            reference.* = try extra.copy(storage, source.referenceAt(i));
        }
        const copied = try source.replaceReferences(storage, references);
        const prepared = try contract.PreparedScoringQuery.prepare(storage, copied, &control);
        const def = reader.schema.field(field);
        const dense = try storage.alloc(columns.PreparedQuery, if (references[0] == .dense) references.len else 0);
        for (dense, references[0..dense.len]) |*query, reference| query.* = try columns.PreparedQuery.init(reference.dense, def.dimensions, def.metric);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("wimble-typed-vector-v2");
        hash.update(&reader.snapshot_hash);
        var number: [2]u8 = undefined;
        std.mem.writeInt(u16, &number, field, .little);
        hash.update(&number);
        hashScoringQuery(&hash, copied);
        if (input == .global_sparse) hash.update(&input.global_sparse.effectiveFingerprint());
        const budget = owned.budget;
        owned.* = .{ .allocator = a, .budget = budget, .arena = arena, .snapshot = reader.snapshot_hash, .fingerprint = hash.finalResult(), .field = field, .metric = def.metric, .query = prepared, .dense = dense };
        return @ptrCast(owned);
    }
    fn hashU32(h: *std.crypto.hash.sha2.Sha256, v: u32) void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        h.update(&b);
    }
    fn hashF32(h: *std.crypto.hash.sha2.Sha256, v: f32) void {
        const canonical: f32 = if (v == 0) 0 else v;
        hashU32(h, @bitCast(canonical));
    }
    fn hashInput(h: *std.crypto.hash.sha2.Sha256, inp: contract.Input) void {
        h.update(&.{@intFromEnum(inp)});
        switch (inp) {
            .dense => |vals| {
                hashU32(h, @intCast(vals.len));
                if (@import("builtin").cpu.arch.endian() == .little) {
                    var has_neg_zero = false;
                    for (vals) |v| {
                        if (@as(u32, @bitCast(v)) == 0x8000_0000) {
                            has_neg_zero = true;
                            break;
                        }
                    }
                    if (!has_neg_zero) {
                        h.update(std.mem.sliceAsBytes(vals));
                        return;
                    }
                }
                for (vals) |v| hashF32(h, v);
            },
            .sparse => |sp| {
                hashU32(h, @intCast(sp.indices.len));
                for (sp.indices) |idx| hashU32(h, idx);
                for (sp.values) |v| hashF32(h, v);
            },
            .multi_dense => |md| {
                hashU32(h, md.rows);
                hashU32(h, @intCast(md.values.len));
                for (md.values) |v| hashF32(h, v);
            },
        }
    }
    fn hashScoringQuery(h: *std.crypto.hash.sha2.Sha256, q: contract.ScoringQuery) void {
        h.update(&.{@intFromEnum(q)});
        switch (q) {
            .nearest => |inp| hashInput(h, inp),
            .recommend_best_score, .recommend_sum_scores => |rec| {
                hashU32(h, @intCast(rec.positives.len));
                for (rec.positives) |p| hashInput(h, p);
                hashU32(h, @intCast(rec.negatives.len));
                for (rec.negatives) |n| hashInput(h, n);
            },
            .context => |ctx| {
                hashU32(h, @intCast(ctx.pairs.len));
                for (ctx.pairs) |pair| {
                    hashInput(h, pair.positive);
                    hashInput(h, pair.negative);
                }
            },
            .discover => |disc| {
                hashInput(h, disc.target);
                hashU32(h, @intCast(disc.pairs.len));
                for (disc.pairs) |pair| {
                    hashInput(h, pair.positive);
                    hashInput(h, pair.negative);
                }
            },
            .feedback => |fb| {
                hashInput(h, fb.target);
                hashF32(h, fb.coefficients.a);
                hashF32(h, fb.coefficients.b);
                hashF32(h, fb.coefficients.c);
                hashU32(h, @intCast(fb.items.len));
                for (fb.items) |it| {
                    hashInput(h, it.vector);
                    hashF32(h, it.score);
                }
            },
        }
    }
    pub fn snapshot(self: *const PreparedVectorQuery) [32]u8 {
        return self.data().snapshot;
    }
    pub fn fingerprint(self: *const PreparedVectorQuery) [32]u8 {
        return self.data().fingerprint;
    }
    /// Immutable effective references; no local IDF is applied again.
    pub fn scoring(self: *const PreparedVectorQuery) *const contract.PreparedScoringQuery {
        return &self.data().query;
    }
    pub fn memoryBytes(self: *const PreparedVectorQuery) usize {
        return @sizeOf(Data) + self.data().budget.requested;
    }
    pub fn fieldId(self: *const PreparedVectorQuery) u16 {
        return self.data().field;
    }
    pub fn denseNearest(self: *const PreparedVectorQuery) ?columns.PreparedQuery {
        const d = self.data();
        if (d.query.source != .nearest or d.dense.len == 0) return null;
        return d.dense[0];
    }
    pub fn sparseNearest(self: *const PreparedVectorQuery) ?contract.Sparse {
        const d = self.data();
        return switch (d.query.source) {
            .nearest => |inp| switch (inp) {
                .sparse => |sp| sp,
                else => null,
            },
            else => null,
        };
    }
    pub fn score(self: *const PreparedVectorQuery, row: rows.Row, control: *contract.Execution) !f32 {
        const d = self.data();
        return d.query.score(struct {
            data: *const Data,
            row: rows.Row,
            control: *contract.Execution,
            pub fn similarityAt(state: @This(), index: usize) !f32 {
                const reference = state.data.query.source.referenceAt(index);
                return switch (state.row) {
                    .dense => |r| blk: {
                        try state.control.evaluate();
                        break :blk r.reader.scorePrepared(r.field, r.doc, state.data.dense[index]);
                    },
                    .extended => |r| r.field.scoreControlled(r.doc, reference, state.control),
                };
            }
        }{ .data = d, .row = row, .control = control });
    }
    pub fn retain(self: *const PreparedVectorQuery) !*PreparedVectorQuery {
        try @import("../../runtime/reference.zig").retain(&self.data().references);
        return @constCast(self);
    }
    pub fn release(self: *PreparedVectorQuery) void {
        const d = self.data();
        if (d.references.fetchSub(1, .acq_rel) != 1) return;
        const a = d.allocator;
        d.arena.deinit();
        a.destroy(d);
    }
};
