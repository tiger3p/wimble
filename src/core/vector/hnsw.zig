//! Immutable per-segment HNSW. Eligibility gates result admission, never graph navigation.
const distance_mod = @import("hnsw_distance.zig");
const vectors = @import("column.zig");
const formats = @import("../storage/formats.zig");
const io_codec = @import("../storage/io.zig");
const checksum_mod = @import("../storage/checksum.zig");
const directory = @import("../index/catalog/directory.zig");
const contract = @import("search.zig");
const config_mod = @import("config.zig");
const execution_mod = @import("../runtime/execution.zig");
const query_memory_mod = @import("../runtime/memory.zig");
const rotated = @import("rotated.zig");
const product = @import("product.zig");
const scalar8 = @import("scalar8.zig");
const binary = @import("binary.zig");
const kernel = @import("kernel.zig");
const tree_mod = @import("../spatial/tree.zig");

const std = @import("std");
const builtin = @import("builtin");

const A = std.mem.Allocator;
pub const absent = std.math.maxInt(u64);
const no_doc = std.math.maxInt(u32);
const magic: u32 = 0x57414e4e;
const max_level: u8 = 16;
const graph_version: u16 = 3;


const prefetchSlice = distance_mod.prefetchSlice;
pub const scoreOriginalNavigationRow = distance_mod.scoreOriginalNavigationRow;
pub const QueryDistance = distance_mod.QueryDistance;
pub const ScalarQueryDistance = distance_mod.ScalarQueryDistance;
pub const BinaryQueryDistance = distance_mod.BinaryQueryDistance;
pub const ProductQueryDistance = distance_mod.ProductQueryDistance;
pub const RotatedQueryDistance = distance_mod.RotatedQueryDistance;

fn maxPayloadBlock(count: u32, m: u8) usize {
    const degree = @as(usize, m) * 2;
    return @max(degree, @as(usize, count) * 4 / degree);
}

pub const Mode = contract.Mode;
pub const Options = contract.Options;
pub const Stats = contract.Stats;
pub const Candidate = contract.Candidate;
pub const Outcome = contract.Outcome;
pub const bit = contract.bit;
pub const setBit = contract.setBit;
pub const maskBytes = contract.maskBytes;
pub const BuildOptions = config_mod.Hnsw;
pub fn better(a: anytype, b: @TypeOf(a)) bool {
    return a.score > b.score or (a.score == b.score and a.doc < b.doc);
}
const HeapOrder = enum { best, worst };
fn CandidateHeap(comptime Item: type, comptime order: HeapOrder) type {
    return struct {
        const Self = @This();
        items: std.ArrayList(Item) = .empty,
        inline fn before(_: Self, a: Item, b: Item) bool {
            return if (order == .best) better(a, b) else better(b, a);
        }
        fn push(self: *Self, a: A, item: Item) !void {
            try self.items.append(a, item);
            self.siftUpLast();
        }
        fn pushAssumeCapacity(self: *Self, item: Item) void {
            self.items.appendAssumeCapacity(item);
            self.siftUpLast();
        }
        fn siftUpLast(self: *Self) void {
            var i = self.items.items.len - 1;
            const item = self.items.items[i];
            while (i > 0) {
                const parent = (i - 1) / 2;
                const parent_item = self.items.items[parent];
                if (!self.before(item, parent_item)) break;
                self.items.items[i] = parent_item;
                i = parent;
            }
            self.items.items[i] = item;
        }
        fn pop(self: *Self) Item {
            const result = self.items.items[0];
            const last = self.items.pop().?;
            if (self.items.items.len > 0) {
                self.items.items[0] = last;
                self.siftDown();
            }
            return result;
        }
        fn replaceTop(self: *Self, item: Item) void {
            std.debug.assert(self.items.items.len > 0);
            self.items.items[0] = item;
            self.siftDown();
        }
        fn siftDown(self: *Self) void {
            const item = self.items.items[0];
            var i: usize = 0;
            while (2 * i + 1 < self.items.items.len) {
                var child = 2 * i + 1;
                if (child + 1 < self.items.items.len and self.before(self.items.items[child + 1], self.items.items[child])) child += 1;
                if (!self.before(self.items.items[child], item)) break;
                self.items.items[i] = self.items.items[child];
                i = child;
            }
            self.items.items[i] = item;
        }
    };
}
const BestHeap = CandidateHeap(Candidate, .best);
const WorstHeap = CandidateHeap(Candidate, .worst);
/// Original-row ANN query distance. Quantized fields use their dedicated
/// `ScalarQueryDistance`, `BinaryQueryDistance`, `ProductQueryDistance`, or
/// `RotatedQueryDistance` owners instead of runtime quantization branches here.
const no_level: u8 = 255;
const Node = struct {
    level: u8 = no_level,
    l0_len: u8 = 0,
    upper: []std.ArrayList(u32) = &.{},
    upper_scores: []std.ArrayList(f64) = &.{},
    payload_links: []std.ArrayList(u32) = &.{},
    base_navigation_degree: u8 = 0,
    filtered_navigation_degree: u8 = 0,
    // Only the diversity-selected prefix; fallback fill is deliberately excluded.
    processed: [max_level + 1]u8 = @splat(0),
    pub inline fn isPresent(self: Node) bool {
        return self.level != no_level;
    }
    inline fn levelCount(self: Node) usize {
        return if (self.level == no_level) 0 else @as(usize, self.level) + 1;
    }
};
pub const Builder = struct {
    allocator: A,
    nodes: []Node,
    seen: []u32,
    l0_docs: []u32,
    l0_scores: []f64 = &.{},
    l0_stride: usize,
    l0_score_stride: usize,
    epoch: u32 = 0,
    frontier: BestHeap = .{},
    retained: WorstHeap = .{},
    entry: u32 = no_doc,
    top_level: u8 = 0,
    count: u32 = 0,
    options: BuildOptions,
    pub fn init(a: A, count: u32, options: BuildOptions, binary_shortcuts: bool) !Builder {
        if (options.m < 2 or options.m > 64 or options.ef_construction < options.m or options.visit_limit == 0) return error.InvalidAnnOptions;
        const nodes = try a.alloc(Node, count);
        errdefer a.free(nodes);
        @memset(nodes, .{});
        const seen = try a.alloc(u32, count);
        errdefer a.free(seen);
        @memset(seen, 0);
        const l0_stride = @as(usize, options.m) * (if (binary_shortcuts) @as(usize, 3) else 2) + 3;
        const l0_score_stride = @as(usize, options.m) * 2 + 1;
        const l0_docs = try a.alloc(u32, try std.math.mul(usize, count, l0_stride));
        return .{
            .allocator = a,
            .nodes = nodes,
            .seen = seen,
            .l0_docs = l0_docs,
            .l0_stride = l0_stride,
            .l0_score_stride = l0_score_stride,
            .options = options,
        };
    }
    pub fn deinit(self: *Builder) void {
        for (self.nodes) |node| {
            for (node.upper) |*links| links.deinit(self.allocator);
            if (node.upper.len > 0) self.allocator.free(node.upper);
            for (node.upper_scores) |*scores| scores.deinit(self.allocator);
            if (node.upper_scores.len > 0) self.allocator.free(node.upper_scores);
            for (node.payload_links) |*links| links.deinit(self.allocator);
            if (node.payload_links.len > 0) self.allocator.free(node.payload_links);
        }
        self.allocator.free(self.nodes);
        self.allocator.free(self.seen);
        self.allocator.free(self.l0_docs);
        if (self.l0_scores.len > 0) self.allocator.free(self.l0_scores);
        self.frontier.items.deinit(self.allocator);
        self.retained.items.deinit(self.allocator);
    }
    pub inline fn levelDocs(self: *const Builder, doc: u32, level: usize) []const u32 {
        if (level == 0) {
            const base = @as(usize, doc) * self.l0_stride;
            return self.l0_docs[base..][0..self.nodes[doc].l0_len];
        }
        return self.nodes[doc].upper[level - 1].items;
    }
    inline fn levelScores(self: *const Builder, doc: u32, level: usize) []const f64 {
        if (level == 0) {
            const base = @as(usize, doc) * self.l0_score_stride;
            return self.l0_scores[base..][0..self.nodes[doc].l0_len];
        }
        return self.nodes[doc].upper_scores[level - 1].items;
    }
    fn setLevelLinks(self: *Builder, doc: u32, level: usize, items: []const Candidate, comptime cache_scores: bool) !void {
        if (level == 0) {
            const base = @as(usize, doc) * self.l0_stride;
            const dst = self.l0_docs[base..][0..items.len];
            for (items, dst) |cand, *d| d.* = cand.doc;
            if (cache_scores) {
                const sbase = @as(usize, doc) * self.l0_score_stride;
                const sdst = self.l0_scores[sbase..][0..items.len];
                for (items, sdst) |cand, *s| s.* = cand.score;
            }
            self.nodes[doc].l0_len = @intCast(items.len);
            return;
        }
        const links = &self.nodes[doc].upper[level - 1];
        links.clearRetainingCapacity();
        try links.ensureUnusedCapacity(self.allocator, items.len);
        for (items) |cand| links.appendAssumeCapacity(cand.doc);
        if (cache_scores) {
            const scores = &self.nodes[doc].upper_scores[level - 1];
            scores.clearRetainingCapacity();
            try scores.ensureUnusedCapacity(self.allocator, items.len);
            for (items) |cand| scores.appendAssumeCapacity(cand.score);
        }
    }
    fn appendLevelLink(self: *Builder, doc: u32, level: usize, target: u32, score: f64, comptime cache_scores: bool) !usize {
        if (level == 0) {
            const idx = self.nodes[doc].l0_len;
            self.l0_docs[@as(usize, doc) * self.l0_stride + idx] = target;
            if (cache_scores) self.l0_scores[@as(usize, doc) * self.l0_score_stride + idx] = score;
            self.nodes[doc].l0_len = idx + 1;
            return @as(usize, idx) + 1;
        }
        const links = &self.nodes[doc].upper[level - 1];
        try links.append(self.allocator, target);
        if (cache_scores) {
            errdefer _ = links.pop();
            try self.nodes[doc].upper_scores[level - 1].append(self.allocator, score);
        }
        return links.items.len;
    }
    inline fn appendL0DocOnly(self: *Builder, doc: u32, target: u32) void {
        const idx = self.nodes[doc].l0_len;
        self.l0_docs[@as(usize, doc) * self.l0_stride + idx] = target;
        self.nodes[doc].l0_len = idx + 1;
    }
    fn evaluate(self: *Builder, distance: anytype, doc: u32, visits: *u32) !Candidate {
        if (visits.* >= self.options.visit_limit) return error.GraphBuildLimit;
        visits.* += 1;
        return .{ .doc = doc, .score = try distance.score(doc) };
    }
    fn greedy(self: *Builder, distance: anytype, initial: Candidate, level: usize, visits: *u32) !Candidate {
        const Dist = @TypeOf(distance);
        const has_uncharged = comptime @hasDecl(Dist, "scoreUncharged");
        const has_prefetch = comptime @hasDecl(Dist, "prefetch");
        const scope = execution_mod.borrowCurrent();
        var lw: ?execution_mod.LocalWork = if (has_uncharged) execution_mod.borrowLocalWork(scope) else null;
        defer if (lw) |*w| w.finish();
        var best = initial;
        while (true) {
            const previous = best.doc;
            const links = self.levelDocs(previous, level);
            if (has_prefetch and links.len > 0) distance.prefetch(links[0]);
            for (links, 0..) |doc, li| {
                if (has_prefetch and li + 1 < links.len) distance.prefetch(links[li + 1]);
                if (visits.* >= self.options.visit_limit) return error.GraphBuildLimit;
                visits.* += 1;
                const score = if (has_uncharged) blk: {
                    const wu = distance.workUnits();
                    if (lw) |*w| {
                        try w.charge(wu);
                    } else if (scope != null) {
                        try execution_mod.chargeScope(scope, wu);
                    }
                    break :blk distance.scoreUncharged(doc);
                } else try distance.score(doc);
                const candidate = Candidate{ .doc = doc, .score = score };
                if (better(candidate, best)) best = candidate;
            }
            if (best.doc == previous) return best;
        }
    }
    fn layer(self: *Builder, distance: anytype, initial: Candidate, level: usize, visits: *u32) ![]Candidate {
        const Dist = @TypeOf(distance);
        const has_uncharged = comptime @hasDecl(Dist, "scoreUncharged");
        const has_prefetch = comptime @hasDecl(Dist, "prefetch");
        self.epoch +%= 1;
        if (self.epoch == 0) {
            @memset(self.seen, 0);
            self.epoch = 1;
        }
        self.frontier.items.clearRetainingCapacity();
        self.retained.items.clearRetainingCapacity();
        try self.frontier.push(self.allocator, initial);
        try self.retained.push(self.allocator, initial);
        self.seen[initial.doc] = self.epoch;
        const scope = execution_mod.borrowCurrent();
        var lw: ?execution_mod.LocalWork = if (has_uncharged) execution_mod.borrowLocalWork(scope) else null;
        defer if (lw) |*w| w.finish();
        while (self.frontier.items.items.len > 0) {
            const current = self.frontier.pop();
            if (self.retained.items.items.len >= self.options.ef_construction and better(self.retained.items.items[0], current)) break;
            const links = self.levelDocs(current.doc, level);
            var unseen: [130]u32 = undefined;
            var ucount: usize = 0;
            for (links) |doc| {
                if (self.seen[doc] == self.epoch) continue;
                unseen[ucount] = doc;
                ucount += 1;
            }
            if (ucount == 0) continue;
            try self.frontier.items.ensureUnusedCapacity(self.allocator, ucount);
            try self.retained.items.ensureUnusedCapacity(self.allocator, @min(ucount, self.options.ef_construction -| self.retained.items.items.len));
            if (has_prefetch) {
                distance.prefetch(unseen[0]);
                if (ucount > 1) distance.prefetch(unseen[1]);
            }
            for (unseen[0..ucount], 0..) |doc, ui| {
                if (has_prefetch and ui + 2 < ucount) distance.prefetch(unseen[ui + 2]);
                self.seen[doc] = self.epoch;
                if (visits.* >= self.options.visit_limit) return error.GraphBuildLimit;
                visits.* += 1;
                const score = if (has_uncharged) blk: {
                    const wu = distance.workUnits();
                    if (lw) |*w| {
                        try w.charge(wu);
                    } else if (scope != null) {
                        try execution_mod.chargeScope(scope, wu);
                    }
                    break :blk distance.scoreUncharged(doc);
                } else try distance.score(doc);
                const candidate = Candidate{ .doc = doc, .score = score };
                if (self.retained.items.items.len < self.options.ef_construction) {
                    self.frontier.pushAssumeCapacity(candidate);
                    self.retained.pushAssumeCapacity(candidate);
                } else if (better(candidate, self.retained.items.items[0])) {
                    self.frontier.pushAssumeCapacity(candidate);
                    self.retained.replaceTop(candidate);
                }
            }
        }
        std.mem.sort(Candidate, self.retained.items.items, {}, struct {
            fn less(_: void, a: Candidate, b: Candidate) bool {
                return better(a, b);
            }
        }.less);
        return self.retained.items.items;
    }
    pub const Selection = struct { count: usize, processed: u8 };
    pub fn select(distance: anytype, candidates: []const Candidate, selected: []Candidate, known: []const u32) !Selection {
        const Dist = @TypeOf(distance);
        const has_fast = comptime @hasDecl(Dist, "from") and @hasDecl(Dist, "scoreUncharged");
        const has_prefetch = comptime @hasDecl(Dist, "prefetch");
        const scope = execution_mod.borrowCurrent();
        var lw: ?execution_mod.LocalWork = if (has_fast) execution_mod.borrowLocalWork(scope) else null;
        defer if (lw) |*w| w.finish();
        var count: usize = 0;
        var selected_known: [128]bool = undefined;
        for (candidates) |candidate| {
            const candidate_known = known.len != 0 and std.mem.indexOfScalar(u32, known, candidate.doc) != null;
            var diverse = true;
            if (has_fast) {
                const cand_dist = distance.from(candidate.doc);
                const wu = cand_dist.workUnits();
                if (has_prefetch and count > 0) cand_dist.prefetch(selected[0].doc);
                for (selected[0..count], 0..) |prior, i| {
                    if (candidate_known and selected_known[i]) {
                        if (lw) |*w| {
                            try w.charge(1);
                        } else if (scope != null) {
                            try execution_mod.chargeScope(scope, 1);
                        }
                        continue;
                    }
                    if (has_prefetch and i + 1 < count) cand_dist.prefetch(selected[i + 1].doc);
                    if (lw) |*w| {
                        try w.charge(wu);
                    } else if (scope != null) {
                        try execution_mod.chargeScope(scope, wu);
                    }
                    if (cand_dist.scoreUncharged(prior.doc) > candidate.score) {
                        diverse = false;
                        break;
                    }
                }
            } else {
                for (selected[0..count], 0..) |prior, i| {
                    if (candidate_known and selected_known[i]) {
                        try execution_mod.charge(1);
                        continue;
                    }
                    if (try distance.between(candidate.doc, prior.doc) > candidate.score) {
                        diverse = false;
                        break;
                    }
                }
            }
            if (diverse) {
                selected_known[count] = candidate_known;
                selected[count] = candidate;
                count += 1;
                if (count == selected.len) return .{ .count = count, .processed = @intCast(count) };
            }
        }
        const processed: u8 = @intCast(count);
        // Keep the nearest pruned neighbors if the diverse set does not fill capacity.
        for (candidates) |candidate| {
            var already = false;
            for (selected[0..count]) |s| {
                if (s.doc == candidate.doc) {
                    already = true;
                    break;
                }
            }
            if (already) continue;
            selected[count] = candidate;
            count += 1;
            if (count == selected.len) break;
        }
        return .{ .count = count, .processed = processed };
    }
    fn connect(self: *Builder, distance: anytype, doc: u32, level: usize, neighbors: []const Candidate, comptime cache_scores: bool) !void {
        const cap: usize = if (level == 0) @as(usize, self.options.m) * 2 else self.options.m;
        try self.setLevelLinks(doc, level, neighbors, cache_scores);
        for (neighbors) |nb| {
            const neighbor = nb.doc;
            const new_len = try self.appendLevelLink(neighbor, level, doc, nb.score, cache_scores);
            if (new_len <= cap) continue;
            var candidates: [129]Candidate = undefined;
            const cur_docs = self.levelDocs(neighbor, level);
            if (cache_scores) {
                try execution_mod.charge(cur_docs.len);
                const cur_scores = self.levelScores(neighbor, level);
                for (cur_docs, cur_scores, candidates[0..cur_docs.len]) |id, sc, *out| {
                    out.* = .{ .doc = id, .score = sc };
                }
            } else {
                for (cur_docs, candidates[0..cur_docs.len]) |id, *out| {
                    out.* = .{ .doc = id, .score = try distance.between(neighbor, id) };
                }
            }
            std.mem.sort(Candidate, candidates[0..cur_docs.len], {}, struct {
                fn less(_: void, a: Candidate, b: Candidate) bool {
                    return better(a, b);
                }
            }.less);
            var selected: [128]Candidate = undefined;
            const known = cur_docs[0..self.nodes[neighbor].processed[level]];
            const selection = try select(distance, candidates[0..cur_docs.len], selected[0..cap], known);
            try self.setLevelLinks(neighbor, level, selected[0..selection.count], cache_scores);
            self.nodes[neighbor].processed[level] = selection.processed;
        }
    }
    pub fn build(self: *Builder, source: anytype, fid: u16) !void {
        const Source = @TypeOf(source);
        const symmetric = comptime (@hasDecl(Source, "symmetric_distance") and Source.symmetric_distance);
        if (symmetric and self.l0_scores.len == 0 and self.nodes.len > 0) {
            self.l0_scores = try self.allocator.alloc(f64, try std.math.mul(usize, self.nodes.len, self.l0_score_stride));
        }
        try self.buildImpl(source, fid, symmetric);
    }
    inline fn lockNode(locks: []std.atomic.Value(u8), u: u32) void {
        while (locks[u].cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }
    inline fn unlockNode(locks: []std.atomic.Value(u8), u: u32) void {
        locks[u].store(0, .release);
    }
    fn buildParallelL0(self: *Builder, source: anytype, fid: u16, comptime cache_scores: bool) !void {
        var par_docs: std.ArrayList(u32) = .empty;
        defer par_docs.deinit(self.allocator);
        try par_docs.ensureTotalCapacity(self.allocator, source.docCount());

        // Phase 1 (sequential): seed prefix (first 256 present docs) + all upper-layer nodes
        // (`level > 0`, ~6% of corpus) so `entry`, `top_level`, and all upper layers are
        // completely populated and immutable read-only before parallel Layer-0 insertion (`ZS-451`).
        const seed_target: u32 = 256;
        for (0..source.docCount()) |ordinal| {
            const doc: u32 = @intCast(ordinal);
            if (!source.present(doc)) continue;
            var bytes: [6]u8 = undefined;
            std.mem.writeInt(u32, bytes[0..4], doc, .little);
            std.mem.writeInt(u16, bytes[4..6], fid, .little);
            var random = std.hash.Wyhash.hash(self.options.seed, &bytes);
            var level: u8 = 0;
            while (level < max_level and random % self.options.m == 0) : (level += 1) random /= self.options.m;
            if (level > 0) {
                self.nodes[doc].upper = try self.allocator.alloc(std.ArrayList(u32), level);
                @memset(self.nodes[doc].upper, .empty);
                if (cache_scores) {
                    self.nodes[doc].upper_scores = try self.allocator.alloc(std.ArrayList(f64), level);
                    @memset(self.nodes[doc].upper_scores, .empty);
                }
            }
            self.nodes[doc].level = level;
            self.count += 1;
            if (self.entry == no_doc) {
                self.entry = doc;
                self.top_level = level;
                continue;
            }
            if (level > 0 or self.count <= seed_target) {
                const distance = source.distance(doc);
                var visits: u32 = 0;
                var entry = try self.evaluate(distance, self.entry, &visits);
                var layer_id: usize = self.top_level;
                while (layer_id > level) : (layer_id -= 1) entry = try self.greedy(distance, entry, layer_id, &visits);
                while (true) {
                    const found = try self.layer(distance, entry, layer_id, &visits);
                    entry = found[0];
                    var selected: [128]Candidate = undefined;
                    const cap: usize = if (layer_id == 0) @as(usize, self.options.m) * 2 else self.options.m;
                    const selection = try select(distance, found, selected[0..cap], &.{});
                    try self.connect(distance, doc, layer_id, selected[0..selection.count], cache_scores);
                    self.nodes[doc].processed[layer_id] = selection.processed;
                    if (layer_id == 0) break;
                    layer_id -= 1;
                }
                if (level > self.top_level) {
                    self.entry = doc;
                    self.top_level = level;
                }
            } else {
                par_docs.appendAssumeCapacity(doc);
            }
        }

        if (par_docs.items.len == 0) return;

        // Phase 2 (parallel Layer-0 insertion): strict single-node lock discipline (at most 1
        // per-node spinlock held at any instant => deadlock-free) over fixed-stride `l0_docs`/`l0_scores`.
        const locks = try self.allocator.alloc(std.atomic.Value(u8), self.nodes.len);
        defer self.allocator.free(locks);
        for (locks) |*lk| lk.* = .init(0);
        const versions = try self.allocator.alloc(u32, self.nodes.len);
        defer self.allocator.free(versions);
        @memset(versions, 0);

        const max_workers: usize = 8;
        const cpu_n = std.Thread.getCpuCount() catch 4;
        const n_workers: usize = @min(max_workers, @max(@as(usize, 1), @min(cpu_n, par_docs.items.len / 64)));

        const SourceT = @TypeOf(source);
        const WorkerState = struct {
            builder: *Builder,
            source: SourceT,
            docs: []const u32,
            locks: []std.atomic.Value(u8),
            versions: []u32,
            alloc_lock: *std.atomic.Value(u8),
            next_idx: *std.atomic.Value(usize),
            seen: []u32,
            epoch: u32 = 0,
            frontier: BestHeap = .{},
            retained: WorstHeap = .{},
            err: ?anyerror = null,

            fn ensureFrontier(ws: *@This(), extra: usize) !void {
                if (ws.frontier.items.capacity - ws.frontier.items.items.len >= extra) return;
                while (ws.alloc_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
                defer ws.alloc_lock.store(0, .release);
                try ws.frontier.items.ensureUnusedCapacity(ws.builder.allocator, extra);
            }
            fn ensureRetained(ws: *@This(), extra: usize) !void {
                if (ws.retained.items.capacity - ws.retained.items.items.len >= extra) return;
                while (ws.alloc_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
                defer ws.alloc_lock.store(0, .release);
                try ws.retained.items.ensureUnusedCapacity(ws.builder.allocator, extra);
            }

            fn run(ws: *@This()) void {
                ws.runInner() catch |e| {
                    ws.err = e;
                };
            }
            fn runInner(ws: *@This()) !void {
                const b = ws.builder;
                const cap: usize = @as(usize, b.options.m) * 2;
                const chunk: usize = 32;
                while (true) {
                    const start = ws.next_idx.fetchAdd(chunk, .monotonic);
                    if (start >= ws.docs.len) break;
                    const end = @min(start + chunk, ws.docs.len);
                    for (ws.docs[start..end]) |doc| {
                        const distance = ws.source.distance(doc);
                        var visits: u32 = 0;
                        var entry = try b.evaluate(distance, b.entry, &visits);
                        var layer_id: usize = b.top_level;
                        while (layer_id > 0) : (layer_id -= 1) {
                            entry = try b.greedy(distance, entry, layer_id, &visits);
                        }
                        // Layer-0 beam search with brief per-node lock copy of neighbor IDs
                        ws.epoch +%= 1;
                        if (ws.epoch == 0) {
                            @memset(ws.seen, 0);
                            ws.epoch = 1;
                        }
                        ws.frontier.items.clearRetainingCapacity();
                        ws.retained.items.clearRetainingCapacity();
                        try ws.ensureFrontier(1);
                        try ws.ensureRetained(1);
                        ws.frontier.pushAssumeCapacity(entry);
                        ws.retained.pushAssumeCapacity(entry);
                        ws.seen[entry.doc] = ws.epoch;
                        while (ws.frontier.items.items.len > 0) {
                            const current = ws.frontier.pop();
                            if (ws.retained.items.items.len >= b.options.ef_construction and better(ws.retained.items.items[0], current)) break;
                            var links_buf: [130]u32 = undefined;
                            var link_n: usize = 0;
                            lockNode(ws.locks, current.doc);
                            const cur_links = b.levelDocs(current.doc, 0);
                            link_n = cur_links.len;
                            @memcpy(links_buf[0..link_n], cur_links);
                            unlockNode(ws.locks, current.doc);

                            var unseen: [130]u32 = undefined;
                            var ucount: usize = 0;
                            for (links_buf[0..link_n]) |nb_doc| {
                                if (ws.seen[nb_doc] == ws.epoch) continue;
                                unseen[ucount] = nb_doc;
                                ucount += 1;
                            }
                            if (ucount == 0) continue;
                            try ws.ensureFrontier(ucount);
                            try ws.ensureRetained(@min(ucount, b.options.ef_construction -| ws.retained.items.items.len));
                            distance.prefetch(unseen[0]);
                            if (ucount > 1) distance.prefetch(unseen[1]);
                            for (unseen[0..ucount], 0..) |nb_doc, ui| {
                                if (ui + 2 < ucount) distance.prefetch(unseen[ui + 2]);
                                ws.seen[nb_doc] = ws.epoch;
                                if (visits >= b.options.visit_limit) return error.GraphBuildLimit;
                                visits += 1;
                                const sc = distance.scoreUncharged(nb_doc);
                                const candidate = Candidate{ .doc = nb_doc, .score = sc };
                                if (ws.retained.items.items.len < b.options.ef_construction) {
                                    ws.frontier.pushAssumeCapacity(candidate);
                                    ws.retained.pushAssumeCapacity(candidate);
                                } else if (better(candidate, ws.retained.items.items[0])) {
                                    ws.frontier.pushAssumeCapacity(candidate);
                                    ws.retained.replaceTop(candidate);
                                }
                            }
                        }
                        std.mem.sort(Candidate, ws.retained.items.items, {}, struct {
                            fn less(_: void, a: Candidate, c: Candidate) bool {
                                return better(a, c);
                            }
                        }.less);
                        var selected: [128]Candidate = undefined;
                        const selection = try select(distance, ws.retained.items.items, selected[0..cap], &.{});
                        const chosen = selected[0..selection.count];
                        // Write `doc`'s outgoing Layer-0 links under `doc`'s lock
                        lockNode(ws.locks, doc);
                        try b.setLevelLinks(doc, 0, chosen, cache_scores);
                        b.nodes[doc].processed[0] = selection.processed;
                        ws.versions[doc] +%= 1;
                        unlockNode(ws.locks, doc);
                        // Add reverse Layer-0 links one neighbor at a time. When pruning is needed,
                        // snapshot under the lock and run `select()` completely lock-free with
                        // optimistic version validation (bounded 2-retry fallback prevents starvation).
                        for (chosen) |nb| {
                            const neighbor = nb.doc;
                            var attempt: u8 = 0;
                            while (true) : (attempt += 1) {
                                var snap_docs: [129]u32 = undefined;
                                var snap_scores: [129]f64 = undefined;
                                var snap_len: usize = 0;
                                var known_len: usize = 0;
                                var snap_ver: u32 = 0;
                                var locked_fallback = false;

                                lockNode(ws.locks, neighbor);
                                const cur_len: usize = b.nodes[neighbor].l0_len;
                                if (cur_len < cap) {
                                    _ = try b.appendLevelLink(neighbor, 0, doc, nb.score, cache_scores);
                                    ws.versions[neighbor] +%= 1;
                                    unlockNode(ws.locks, neighbor);
                                    break;
                                }
                                const cur_docs = b.levelDocs(neighbor, 0);
                                @memcpy(snap_docs[0..cur_len], cur_docs);
                                snap_docs[cur_len] = doc;
                                if (cache_scores) {
                                    @memcpy(snap_scores[0..cur_len], b.levelScores(neighbor, 0));
                                    snap_scores[cur_len] = nb.score;
                                }
                                snap_len = cur_len + 1;
                                known_len = b.nodes[neighbor].processed[0];
                                snap_ver = ws.versions[neighbor];
                                if (attempt >= 2) {
                                    locked_fallback = true;
                                } else {
                                    unlockNode(ws.locks, neighbor);
                                }
                                errdefer if (locked_fallback) unlockNode(ws.locks, neighbor);

                                var candidates: [129]Candidate = undefined;
                                if (cache_scores) {
                                    for (snap_docs[0..snap_len], snap_scores[0..snap_len], candidates[0..snap_len]) |id, sc, *out| {
                                        out.* = .{ .doc = id, .score = sc };
                                    }
                                } else {
                                    for (snap_docs[0..snap_len], candidates[0..snap_len]) |id, *out| {
                                        out.* = .{ .doc = id, .score = try distance.between(neighbor, id) };
                                    }
                                }
                                std.mem.sort(Candidate, candidates[0..snap_len], {}, struct {
                                    fn less(_: void, a: Candidate, c: Candidate) bool {
                                        return better(a, c);
                                    }
                                }.less);
                                var nb_selected: [128]Candidate = undefined;
                                const nb_sel = try select(distance, candidates[0..snap_len], nb_selected[0..cap], snap_docs[0..known_len]);

                                if (locked_fallback) {
                                    try b.setLevelLinks(neighbor, 0, nb_selected[0..nb_sel.count], cache_scores);
                                    b.nodes[neighbor].processed[0] = nb_sel.processed;
                                    ws.versions[neighbor] +%= 1;
                                    unlockNode(ws.locks, neighbor);
                                    break;
                                }
                                lockNode(ws.locks, neighbor);
                                if (ws.versions[neighbor] == snap_ver) {
                                    try b.setLevelLinks(neighbor, 0, nb_selected[0..nb_sel.count], cache_scores);
                                    b.nodes[neighbor].processed[0] = nb_sel.processed;
                                    ws.versions[neighbor] +%= 1;
                                    unlockNode(ws.locks, neighbor);
                                    break;
                                }
                                unlockNode(ws.locks, neighbor);
                            }
                        }
                    }
                }
            }
        };

        var next_idx = std.atomic.Value(usize).init(0);
        var alloc_lock = std.atomic.Value(u8).init(0);
        var workers: [max_workers]WorkerState = undefined;
        var init_n: usize = 0;
        defer {
            for (0..init_n) |wi| {
                self.allocator.free(workers[wi].seen);
                workers[wi].frontier.items.deinit(self.allocator);
                workers[wi].retained.items.deinit(self.allocator);
            }
        }
        for (0..n_workers) |wi| {
            const w_seen = try self.allocator.alloc(u32, self.nodes.len);
            @memset(w_seen, 0);
            workers[wi] = .{
                .builder = self,
                .source = source,
                .docs = par_docs.items,
                .locks = locks,
                .versions = versions,
                .alloc_lock = &alloc_lock,
                .next_idx = &next_idx,
                .seen = w_seen,
            };
            init_n += 1;
            try workers[wi].frontier.items.ensureTotalCapacity(self.allocator, @max(@as(usize, self.options.ef_construction) * 4, 256));
            try workers[wi].retained.items.ensureTotalCapacity(self.allocator, @as(usize, self.options.ef_construction) + 4);
        }

        var threads: [max_workers]?std.Thread = @splat(null);
        for (1..n_workers) |wi| {
            threads[wi] = std.Thread.spawn(.{}, WorkerState.run, .{&workers[wi]}) catch null;
        }
        WorkerState.run(&workers[0]);
        for (1..n_workers) |wi| {
            if (threads[wi]) |th| th.join() else WorkerState.run(&workers[wi]);
        }
        for (0..n_workers) |wi| {
            if (workers[wi].err) |e| return e;
        }
    }
    fn buildImpl(self: *Builder, source: anytype, fid: u16, comptime cache_scores: bool) !void {
        const Source = @TypeOf(source);
        const can_par = comptime (@hasDecl(Source, "thread_safe_distance") and Source.thread_safe_distance);
        const scope_unbounded = blk_su: {
            var cur = execution_mod.borrowCurrent();
            while (cur) |sc| : (cur = sc.parent) {
                if (sc.cancelled != null or sc.max_work != std.math.maxInt(usize)) break :blk_su false;
            }
            break :blk_su true;
        };
        if (can_par and source.docCount() >= 2048 and scope_unbounded) {
            try self.buildParallelL0(source, fid, cache_scores);
        } else for (0..source.docCount()) |ordinal| {
            try execution_mod.charge(1);
            const doc: u32 = @intCast(ordinal);
            if (!source.present(doc)) continue;
            var bytes: [6]u8 = undefined;
            std.mem.writeInt(u32, bytes[0..4], doc, .little);
            std.mem.writeInt(u16, bytes[4..6], fid, .little);
            var random = std.hash.Wyhash.hash(self.options.seed, &bytes);
            var level: u8 = 0;
            while (level < max_level and random % self.options.m == 0) : (level += 1) random /= self.options.m;
            if (level > 0) {
                self.nodes[doc].upper = try self.allocator.alloc(std.ArrayList(u32), level);
                @memset(self.nodes[doc].upper, .empty);
                if (cache_scores) {
                    self.nodes[doc].upper_scores = try self.allocator.alloc(std.ArrayList(f64), level);
                    @memset(self.nodes[doc].upper_scores, .empty);
                }
            }
            self.nodes[doc].level = level;
            self.count += 1;
            if (self.entry == no_doc) {
                self.entry = doc;
                self.top_level = level;
                continue;
            }
            const distance = source.distance(doc);
            var visits: u32 = 0;
            var entry = try self.evaluate(distance, self.entry, &visits);
            var layer_id: usize = self.top_level;
            while (layer_id > level) : (layer_id -= 1) entry = try self.greedy(distance, entry, layer_id, &visits);
            while (true) {
                const found = try self.layer(distance, entry, layer_id, &visits);
                entry = found[0];
                var selected: [128]Candidate = undefined;
                const cap: usize = if (layer_id == 0) @as(usize, self.options.m) * 2 else self.options.m;
                const selection = try select(distance, found, selected[0..cap], &.{});
                try self.connect(distance, doc, layer_id, selected[0..selection.count], cache_scores);
                self.nodes[doc].processed[layer_id] = selection.processed;
                if (layer_id == 0) break;
                layer_id -= 1;
            }
            if (level > self.top_level) {
                self.entry = doc;
                self.top_level = level;
            }
        }
        // Keep the integrity/reachability spine after the metric-selected prefix.
        // Version 2 persists both lengths so ANN navigation does not consume it.
        var previous: ?u32 = null;
        for (self.nodes, 0..) |*node, ordinal| {
            try execution_mod.charge(1);
            if (!node.isPresent()) continue;
            node.base_navigation_degree = node.l0_len;
            node.filtered_navigation_degree = node.base_navigation_degree;
            const doc: u32 = @intCast(ordinal);
            if (previous) |prior| {
                if (std.mem.indexOfScalar(u32, self.levelDocs(doc, 0), prior) == null) self.appendL0DocOnly(doc, prior);
                if (std.mem.indexOfScalar(u32, self.levelDocs(prior, 0), doc) == null) self.appendL0DocOnly(prior, doc);
            }
            previous = doc;
        }
    }

    /// Preserve the original metric graph and add only local binary shortcuts.
    /// The integrity spine remains last and is never used for ANN navigation.
    fn addBinaryShortcuts(self: *Builder, reader: vectors.Reader, field: vectors.Reader.Field, payload_fields: []const PayloadField) !void {
        const row_bytes = binary.rowBytes(field.dimensions);
        const rows = try self.allocator.alloc(u8, try std.math.mul(usize, self.nodes.len, row_bytes));
        defer self.allocator.free(rows);
        @memset(rows, 0);
        var row_buf: [16384]u8 = undefined;
        for (self.nodes, 0..) |node, ordinal| {
            if (!node.isPresent()) continue;
            try execution_mod.charge(field.dimensions);
            const raw_row = try reader.readRowBytes(field, @intCast(ordinal), &row_buf);
            binary.encodeStoredBytes(rows[ordinal * row_bytes ..][0..row_bytes], field.datatype, raw_row);
        }
        var candidates: std.ArrayList(Candidate) = .empty;
        defer candidates.deinit(self.allocator);
        for (self.nodes, 0..) |*node, ordinal| {
            if (!node.isPresent()) continue;
            const doc: u32 = @intCast(ordinal);
            self.epoch +%= 1;
            if (self.epoch == 0) {
                @memset(self.seen, 0);
                self.epoch = 1;
            }
            candidates.clearRetainingCapacity();
            const l0_all = self.levelDocs(doc, 0);
            const direct = l0_all[0..node.base_navigation_degree];
            self.seen[ordinal] = self.epoch;
            // The integrity spine is already stored after the base prefix.
            // Do not select its edges again as filtered shortcuts.
            for (l0_all) |neighbor| self.seen[neighbor] = self.epoch;
            for (direct) |neighbor| {
                const links = self.levelDocs(neighbor, 0)[0..self.nodes[neighbor].base_navigation_degree];
                for (links) |target| {
                    try execution_mod.charge(1);
                    if (self.seen[target] == self.epoch) continue;
                    self.seen[target] = self.epoch;
                    const left = rows[ordinal * row_bytes ..][0..row_bytes];
                    const right = rows[@as(usize, target) * row_bytes ..][0..row_bytes];
                    try execution_mod.charge(field.dimensions);
                    try candidates.append(self.allocator, .{ .doc = target, .score = binary.score(field.dimensions, left, right) });
                }
            }
            std.mem.sort(Candidate, candidates.items, {}, struct {
                fn less(_: void, a: Candidate, b: Candidate) bool {
                    return better(a, b);
                }
            }.less);
            const cap = @min(@as(usize, self.options.m), candidates.items.len);
            var selected: [64]Candidate = undefined;
            const distance = struct {
                rows: []const u8,
                row_bytes: usize,
                dimensions: u16,
                fn between(d: @This(), a: u32, b: u32) !f64 {
                    try execution_mod.charge(d.dimensions);
                    return binary.score(d.dimensions, d.rows[@as(usize, a) * d.row_bytes ..][0..d.row_bytes], d.rows[@as(usize, b) * d.row_bytes ..][0..d.row_bytes]);
                }
            }{ .rows = rows, .row_bytes = row_bytes, .dimensions = field.dimensions };
            const selection = try select(distance, candidates.items, selected[0..cap], &.{});
            const spine = l0_all[node.base_navigation_degree..];
            var saved_spine: [2]u32 = undefined;
            @memcpy(saved_spine[0..spine.len], spine);
            node.l0_len = node.base_navigation_degree;
            for (selected[0..selection.count]) |s| self.appendL0DocOnly(doc, s.doc);
            node.filtered_navigation_degree = node.l0_len;
            for (saved_spine[0..spine.len]) |sp| self.appendL0DocOnly(doc, sp);
        }
        try self.addPayloadShortcuts(rows, row_bytes, field.dimensions, payload_fields);
    }

    fn appendPayloadLink(self: *Builder, doc: u32, field_index: usize, target: u32) !void {
        if (doc == target or !self.nodes[target].isPresent()) return;
        const node = &self.nodes[doc];
        if (std.mem.indexOfScalar(u32, self.levelDocs(doc, 0), target) != null) return;
        const links = &node.payload_links[field_index];
        if (std.mem.indexOfScalar(u32, links.items, target) == null) try links.append(self.allocator, target);
    }

    fn addPayloadShortcuts(self: *Builder, rows: []const u8, row_bytes: usize, dimensions: u16, fields: []const PayloadField) !void {
        if (fields.len == 0) return;
        if (fields.len > std.math.maxInt(u8)) return error.InvalidAnnOptions;
        for (self.nodes) |*node| if (node.isPresent()) {
            node.payload_links = try self.allocator.alloc(std.ArrayList(u32), fields.len);
            @memset(node.payload_links, .empty);
        };
        var block: std.ArrayList(u32) = .empty;
        defer block.deinit(self.allocator);
        var candidates: std.ArrayList(Candidate) = .empty;
        defer candidates.deinit(self.allocator);
        const distance = struct {
            rows: []const u8,
            row_bytes: usize,
            dimensions: u16,
            fn between(d: @This(), a: u32, b: u32) !f64 {
                try execution_mod.charge(d.dimensions);
                return binary.score(d.dimensions, d.rows[@as(usize, a) * d.row_bytes ..][0..d.row_bytes], d.rows[@as(usize, b) * d.row_bytes ..][0..d.row_bytes]);
            }
        }{ .rows = rows, .row_bytes = row_bytes, .dimensions = dimensions };
        for (fields, 0..) |payload, field_index| {
            if (payload.tree.docs != self.nodes.len) return error.CorruptFile;
            const max_block = maxPayloadBlock(self.count, self.options.m);
            // Large value groups are split into adjacent chunks so every
            // adjacent-pair block stays within the bounded link budget.
            // Without chunking, low-cardinality fields produce no block links
            // at all while filtered navigation still engages for their ranges.
            const chunk_cap = @max(@as(usize, 1), max_block / 2);
            var previous: ?struct { start: usize, end: usize } = null;
            var start: usize = 0;
            while (start < payload.tree.count) {
                var end = start + 1;
                const key_pt = try payload.tree.pointAtValue(start);
                while (end < payload.tree.count and end - start < chunk_cap) : (end += 1) {
                    const next_pt = try payload.tree.pointAtValue(end);
                    if (!std.mem.eql(u8, key_pt.slice(), next_pt.slice())) break;
                }
                if (previous) |prior| {
                    self.epoch +%= 1;
                    if (self.epoch == 0) {
                        @memset(self.seen, 0);
                        self.epoch = 1;
                    }
                    block.clearRetainingCapacity();
                    for (prior.start..end) |index| {
                        const doc = (try payload.tree.pointAtValue(index)).doc;
                        if (!self.nodes[doc].isPresent() or self.seen[doc] == self.epoch) continue;
                        self.seen[doc] = self.epoch;
                        try block.append(self.allocator, doc);
                    }
                    if (block.items.len <= max_block) {
                        for (block.items, 0..) |doc, position| {
                            candidates.clearRetainingCapacity();
                            for (block.items) |target| {
                                if (target == doc or std.mem.indexOfScalar(u32, self.levelDocs(doc, 0), target) != null) continue;
                                try execution_mod.charge(dimensions);
                                const score = binary.score(dimensions, rows[@as(usize, doc) * row_bytes ..][0..row_bytes], rows[@as(usize, target) * row_bytes ..][0..row_bytes]);
                                try candidates.append(self.allocator, .{ .doc = target, .score = score });
                            }
                            std.mem.sort(Candidate, candidates.items, {}, struct {
                                fn less(_: void, a: Candidate, b: Candidate) bool {
                                    return better(a, b);
                                }
                            }.less);
                            var selected: [64]Candidate = undefined;
                            const cap = @min(@as(usize, self.options.m), candidates.items.len);
                            const selection = try select(distance, candidates.items, selected[0..cap], &.{});
                            // Keep the overlap spine ahead of nearest links so
                            // the bounded scorer cannot truncate connectivity.
                            if (position > 0) try self.appendPayloadLink(doc, field_index, block.items[position - 1]);
                            if (position + 1 < block.items.len) try self.appendPayloadLink(doc, field_index, block.items[position + 1]);
                            for (selected[0..selection.count]) |target| try self.appendPayloadLink(doc, field_index, target.doc);
                        }
                    }
                }
                previous = .{ .start = start, .end = end };
                start = end;
            }
        }
    }
};
const Output = struct {
    sink: *formats.Sink,
    crc: std.hash.crc.@"CRC-32/ISO-HDLC" = .init(),
    fn integer(self: *Output, comptime T: type, value: T) !void {
        try execution_mod.charge(1);
        var data: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &data, value, .little);
        try self.sink.bytes(&data);
        self.crc.update(&data);
    }
};
pub const Domain = enum(u8) { dense = 0, multi_document = 1 };
/// Unified 64B-aligned HNSW build distance (`scalar8_mode = false`: aligned f32
/// or raw fallback; `scalar8_mode = true`: symmetric i8 with ARM64 `sdot` kernel).
fn DenseBuildDistance(comptime scalar8_mode: bool) type {
    const Elem = if (scalar8_mode) i8 else f32;
    return struct {
        const Self = @This();
        reader: vectors.Reader,
        field: vectors.Reader.Field,
        packed_rows: []align(64) const Elem,
        row_factors: []const f64,
        stride: usize,
        use_factors: bool,
        query_doc: u32,
        query_row: []align(64) const Elem,
        query_factor: f64,
        query_norm: f64,

        pub inline fn workUnits(self: Self) usize {
            return self.field.dimensions;
        }
        pub inline fn from(self: Self, doc: u32) Self {
            var copy = self;
            copy.query_doc = doc;
            if (self.packed_rows.len > 0) {
                copy.query_row = @alignCast(self.packed_rows[@as(usize, doc) * self.stride ..][0..self.stride]);
            }
            copy.query_factor = if (self.use_factors) self.row_factors[doc] else 0;
            copy.query_norm = if (!scalar8_mode and self.field.metric == .cosine and !self.use_factors) (self.reader.trySquaredNorm(self.field, doc) catch 0) else 0;
            return copy;
        }
        pub inline fn prefetch(self: Self, doc: u32) void {
            if (self.packed_rows.len > 0) {
                const bytes = std.mem.sliceAsBytes(self.packed_rows[@as(usize, doc) * self.stride ..][0..self.stride]);
                prefetchSlice(bytes, if (scalar8_mode) 640 else 768);
                return;
            }
            if (self.reader.source.sliceOrNull() != null) {
                prefetchSlice(self.reader.rowBytes(self.field, doc), 128);
            }
        }
        pub fn scoreUncharged(self: Self, doc: u32) f64 {
            if (scalar8_mode) {
                const fa = self.query_factor;
                const fb = self.row_factors[doc];
                if (fa > 0 and fb > 0) {
                    const row_b: []align(64) const i8 = @alignCast(self.packed_rows[@as(usize, doc) * self.stride ..][0..self.stride]);
                    const sums = scalar8.dotAndNormInt8Simd(false, self.query_row, std.mem.sliceAsBytes(row_b));
                    const raw = @as(f64, @floatFromInt(sums.dot)) * (fa * fb);
                    if (std.math.isFinite(raw)) {
                        return if (self.field.metric == .cosine) std.math.clamp(raw, -1, 1) else raw;
                    }
                }
            } else if (self.packed_rows.len > 0) {
                const row_b: []align(64) const f32 = @alignCast(self.packed_rows[@as(usize, doc) * self.stride ..][0..self.stride]);
                const fast: f32 = switch (self.field.metric) {
                    inline else => |m| kernel.navigationAligned(m, self.query_row, row_b),
                };
                const primary: f64 = if (std.math.isFinite(fast) and @abs(fast) >= std.math.floatMin(f32))
                    @as(f64, fast)
                else fallback_blk: {
                    var qa_buf: [16384]u8 = undefined;
                    var qb_buf: [16384]u8 = undefined;
                    const qa = self.reader.readRowBytes(self.field, self.query_doc, &qa_buf) catch return 0;
                    const qb = self.reader.readRowBytes(self.field, doc, &qb_buf) catch return 0;
                    break :fallback_blk switch (self.field.metric) {
                        inline else => |m| kernel.rawRows(m, qa, qb),
                    };
                };
                return switch (self.field.metric) {
                    .dot => primary,
                    .l2, .manhattan => -primary,
                    .cosine => if (self.use_factors) blk: {
                        const scaled = primary * (self.query_factor * self.row_factors[doc]);
                        break :blk if (std.math.isFinite(scaled))
                            std.math.clamp(scaled, -1, 1)
                        else
                            kernel.cosineScore(primary, self.reader.trySquaredNorm(self.field, self.query_doc) catch 0, self.reader.trySquaredNorm(self.field, doc) catch 0);
                    } else kernel.cosineScore(primary, self.query_norm, self.reader.trySquaredNorm(self.field, doc) catch 0),
                };
            }
            var qa_buf: [16384]u8 = undefined;
            var qb_buf: [16384]u8 = undefined;
            const qa = self.reader.readRowBytes(self.field, self.query_doc, &qa_buf) catch return 0;
            const qb = self.reader.readRowBytes(self.field, doc, &qb_buf) catch return 0;
            const qnorm = if (self.field.metric == .cosine) (if (scalar8_mode) (self.reader.trySquaredNorm(self.field, self.query_doc) catch 0) else self.query_norm) else 0;
            const primary: f64 = switch (self.field.datatype) {
                .float32 => blk: {
                    if (scalar8_mode) break :blk switch (self.field.metric) {
                        inline else => |m| kernel.rawRows(m, qa, qb),
                    };
                    const fast = switch (self.field.metric) {
                        inline else => |m| kernel.navigationRows(m, qa, qb),
                    };
                    break :blk if (std.math.isFinite(fast) and @abs(fast) >= std.math.floatMin(f32)) @as(f64, fast) else switch (self.field.metric) {
                        inline else => |m| kernel.rawRows(m, qa, qb),
                    };
                },
                .float16 => switch (self.field.metric) {
                    inline else => |m| kernel.rawRows16(m, qa, qb),
                },
                .uint8 => switch (self.field.metric) {
                    inline else => |m| kernel.rawRows8(m, qa, qb),
                },
            };
            return switch (self.field.metric) {
                .dot => primary,
                .l2, .manhattan => -primary,
                .cosine => kernel.cosineScore(primary, qnorm, self.reader.trySquaredNorm(self.field, doc) catch 0),
            };
        }
        pub fn score(self: Self, doc: u32) !f64 {
            try execution_mod.charge(self.field.dimensions);
            return self.scoreUncharged(doc);
        }
        pub fn between(self: Self, a: u32, b: u32) !f64 {
            return self.from(a).score(b);
        }
    };
}

pub fn DenseBuildSource(comptime scalar8_mode: bool) type {
    const Elem = if (scalar8_mode) i8 else f32;
    const align_elems: usize = if (scalar8_mode) 64 else 16;
    return struct {
        const Self = @This();
        pub const symmetric_distance = true;
        pub const thread_safe_distance = true;
        reader: vectors.Reader,
        field: vectors.Reader.Field,
        packed_rows: []align(64) Elem = &.{},
        row_factors: []f64 = &.{},
        stride: usize = 0,
        use_factors: bool = false,

        pub fn init(a: A, reader: vectors.Reader, field: vectors.Reader.Field) !Self {
            if (scalar8_mode) std.debug.assert(field.datatype == .float32 and (field.metric == .cosine or field.metric == .dot));
            var self = Self{ .reader = reader, .field = field };
            if (field.datatype != .float32 or reader.num_docs == 0) return self;
            const stride = std.mem.alignForward(usize, field.dimensions, align_elems);
            const total = try std.math.mul(usize, reader.num_docs, stride);
            const packed_rows = try a.alignedAlloc(Elem, .@"64", total);
            errdefer a.free(packed_rows);
            var row_factors: []f64 = &.{};
            var use_factors = scalar8_mode;
            if (scalar8_mode or field.metric == .cosine) {
                row_factors = try a.alloc(f64, reader.num_docs);
                @memset(row_factors, 0);
                use_factors = true;
            }
            errdefer if (row_factors.len > 0) a.free(row_factors);

            var row_buf: [16384]u8 = undefined;
            const dims = field.dimensions;
            for (0..reader.num_docs) |doc_idx| {
                const doc: u32 = @intCast(doc_idx);
                const dst = packed_rows[doc_idx * stride ..][0..stride];
                if (!reader.present(field, doc)) {
                    @memset(dst, 0);
                    continue;
                }
                const src_bytes = try reader.readRowBytes(field, doc, &row_buf);
                if (scalar8_mode) {
                    if (scalar8.quantizeRawF32(dst[0..dims], src_bytes)) |q| {
                        if (dims < stride) @memset(dst[dims..stride], 0);
                        const factor: f64 = if (field.metric == .cosine) 1.0 / @sqrt(@as(f64, @floatFromInt(q.norm_i64))) else q.scale;
                        if (std.math.isFinite(factor) and factor > 0) row_factors[doc_idx] = factor;
                    } else {
                        @memset(dst, 0);
                    }
                } else {
                    if (builtin.cpu.arch.endian() == .little) {
                        @memcpy(std.mem.sliceAsBytes(dst[0..dims]), src_bytes);
                    } else {
                        const words = std.mem.bytesAsSlice(u32, src_bytes);
                        for (words, dst[0..dims]) |w, *out_f| out_f.* = @bitCast(@byteSwap(w));
                    }
                    if (dims < stride) @memset(dst[dims..stride], 0);
                    if (use_factors) {
                        const sq = try reader.trySquaredNorm(field, doc);
                        const inv = 1.0 / @sqrt(sq);
                        if (std.math.isFinite(inv) and inv > 0) row_factors[doc_idx] = inv else use_factors = false;
                    }
                }
            }
            self.packed_rows = packed_rows;
            self.row_factors = row_factors;
            self.stride = stride;
            self.use_factors = use_factors;
            return self;
        }
        pub fn deinit(self: *Self, a: A) void {
            if (self.packed_rows.len > 0) a.free(self.packed_rows);
            if (self.row_factors.len > 0) a.free(self.row_factors);
            self.packed_rows = &.{};
            self.row_factors = &.{};
        }
        pub fn docCount(self: Self) u32 {
            return self.reader.num_docs;
        }
        pub fn present(self: Self, doc: u32) bool {
            return self.reader.present(self.field, doc);
        }
        pub fn distance(self: Self, doc: u32) DenseBuildDistance(scalar8_mode) {
            return .{
                .reader = self.reader,
                .field = self.field,
                .packed_rows = self.packed_rows,
                .row_factors = self.row_factors,
                .stride = self.stride,
                .use_factors = self.use_factors,
                .query_doc = doc,
                .query_row = if (self.packed_rows.len > 0) @alignCast(self.packed_rows[@as(usize, doc) * self.stride ..][0..self.stride]) else &.{},
                .query_factor = if (self.use_factors) self.row_factors[doc] else 0,
                .query_norm = if (!scalar8_mode and self.field.metric == .cosine and !self.use_factors) (self.reader.trySquaredNorm(self.field, doc) catch 0) else 0,
            };
        }
    };
}
fn writeBuiltField(out: *Output, builder: *const Builder, docs: u32, fid: u16, dimensions: u16, metric: vectors.Metric, domain: Domain, options: BuildOptions, binary_shortcuts: bool, payload_fields: []const PayloadField) !void {
    var node_bytes: u64 = @as(u64, docs) * 8;
    for (builder.nodes, 0..) |node, ordinal| if (node.isPresent()) {
        const doc: u32 = @intCast(ordinal);
        node_bytes += 1;
        for (0..node.levelCount()) |lvl| node_bytes += 3 + 4 * builder.levelDocs(doc, lvl).len;
        for (node.payload_links) |links| node_bytes += 1 + 4 * links.items.len;
    };
    try out.integer(u16, fid);
    try out.integer(u16, dimensions);
    try out.integer(u8, @backingInt(metric));
    try out.integer(u8, options.m);
    try out.integer(u8, builder.top_level);
    try out.integer(u8, @backingInt(domain));
    try out.integer(u8, @intFromBool(binary_shortcuts));
    try out.integer(u8, @intCast(payload_fields.len));
    try out.integer(u16, options.ef_construction);
    try out.integer(u32, builder.count);
    try out.integer(u32, builder.entry);
    try out.integer(u64, node_bytes + @as(u64, builder.count) * 4);
    try out.integer(u64, node_bytes);
    for (payload_fields) |field| try out.integer(u16, field.fid);
    var offset: u64 = @as(u64, docs) * 8;
    for (builder.nodes, 0..) |node, ordinal| {
        try out.integer(u64, if (!node.isPresent()) absent else offset);
        if (node.isPresent()) {
            const doc: u32 = @intCast(ordinal);
            offset += 1;
            for (0..node.levelCount()) |lvl| offset += 3 + 4 * builder.levelDocs(doc, lvl).len;
            for (node.payload_links) |links| offset += 1 + 4 * links.items.len;
        }
    }
    for (builder.nodes, 0..) |node, ordinal| if (node.isPresent()) {
        const doc: u32 = @intCast(ordinal);
        try out.integer(u8, node.level);
        for (0..node.levelCount()) |lvl| {
            const links = builder.levelDocs(doc, lvl);
            const total: u8 = @intCast(links.len);
            const navigation: u8 = if (lvl == 0) node.base_navigation_degree else total;
            const filtered: u8 = if (lvl == 0) node.filtered_navigation_degree else total;
            try out.integer(u8, navigation);
            try out.integer(u8, filtered);
            try out.integer(u8, total);
            for (links) |neighbor| try out.integer(u32, neighbor);
        }
        for (node.payload_links) |links| {
            try out.integer(u8, @intCast(links.items.len));
            for (links.items) |neighbor| try out.integer(u32, neighbor);
        }
    };
    // Level-first directory gives every filtered request the same highest
    // eligible entry without scanning unrelated node records.
    var level: usize = builder.top_level;
    while (true) {
        for (builder.nodes, 0..) |node, ordinal| {
            if (node.isPresent() and node.level == level) try out.integer(u32, @intCast(ordinal));
        }
        if (level == 0) break;
        level -= 1;
    }
}
pub const PayloadField = struct { fid: u16, tree: tree_mod.Reader };
pub const FieldBuild = struct {
    fid: u16,
    options: BuildOptions = .{},
    binary_shortcuts: bool = false,
    quantization: config_mod.Quantization = .none,
    payload_fields: []const PayloadField = &.{},
};
pub fn writeFields(a: A, sink: *formats.Sink, vr: vectors.Reader, selected: []const FieldBuild) !void {
    if (sink.pos != 0 or selected.len > vr.num_fields) return error.InvalidAnnOptions;
    for (selected, 0..) |field, i| {
        try field.options.validate();
        if (vr.field(field.fid) == null or (i > 0 and selected[i - 1].fid >= field.fid)) return error.InvalidAnnOptions;
        if (field.payload_fields.len > std.math.maxInt(u8) or (!field.binary_shortcuts and field.payload_fields.len != 0)) return error.InvalidAnnOptions;
        for (field.payload_fields, 0..) |payload, j| if (payload.tree.docs != vr.num_docs or (j > 0 and field.payload_fields[j - 1].fid >= payload.fid)) return error.InvalidAnnOptions;
    }
    var out = Output{ .sink = sink };
    try out.integer(u32, magic);
    try out.integer(u16, formats.format_version);
    try out.integer(u16, graph_version);
    try out.integer(u32, vr.num_docs);
    try out.integer(u16, @intCast(selected.len));
    for (selected) |selection| {
        const fid = selection.fid;
        const options = selection.options;
        const field = vr.field(fid).?;
        var builder = try Builder.init(a, vr.num_docs, options, selection.binary_shortcuts);
        defer builder.deinit();
        const use_scalar8_build = selection.quantization.usesQuantizedBuild() and
            field.datatype == .float32 and
            (field.metric == .cosine or field.metric == .dot);
        if (use_scalar8_build) {
            var src = try DenseBuildSource(true).init(a, vr, field);
            defer src.deinit(a);
            try builder.build(src, fid);
        } else {
            var src = try DenseBuildSource(false).init(a, vr, field);
            defer src.deinit(a);
            try builder.build(src, fid);
        }
        if (selection.binary_shortcuts) try builder.addBinaryShortcuts(vr, field, selection.payload_fields);
        try writeBuiltField(&out, &builder, vr.num_docs, fid, field.dimensions, field.metric, .dense, options, selection.binary_shortcuts, selection.payload_fields);
    }
    try sink.u32v(out.crc.final());
}
/// Build one graph whose nodes are documents scored by a caller-owned domain.
/// The source exposes docCount, present and a per-document distance object.
pub fn writeScored(a: A, sink: *formats.Sink, fid: u16, dimensions: u16, metric: vectors.Metric, options: BuildOptions, source: anytype) !void {
    if (sink.pos != 0 or dimensions == 0) return error.InvalidAnnOptions;
    try options.validate();
    const docs = source.docCount();
    var out = Output{ .sink = sink };
    try out.integer(u32, magic);
    try out.integer(u16, formats.format_version);
    try out.integer(u16, graph_version);
    try out.integer(u32, docs);
    try out.integer(u16, 1);
    var builder = try Builder.init(a, docs, options, false);
    defer builder.deinit();
    try builder.build(source, fid);
    try writeBuiltField(&out, &builder, docs, fid, dimensions, metric, .multi_document, options, false, &.{});
    try sink.u32v(out.crc.final());
}

pub const Reader = struct {
    pub const neighbor_scratch_bytes: usize = 1312;
    source: io_codec.ByteSource,
    num_docs: u32,
    num_fields: u16,
    crc32: u32 = 0,
    pub const Field = struct { fid: u16, dimensions: u16, metric: vectors.Metric, domain: Domain, binary_shortcuts: bool, payload_count: u8, payload_ids_start: u64, entry_start: u64, m: u8, top_level: u8, count: u32, entry: u32, start: u64, end: u64 };

    const SeqWindow = struct {
        source: io_codec.ByteSource,
        limit: u64,
        pos: u64,
        base: u64 = 0,
        len: usize = 0,
        buf: [16384]u8 = undefined,

        fn ensure(self: *SeqWindow, need: usize) ![]const u8 {
            if (need > self.limit -| self.pos) return error.CorruptFile;
            if (self.source.sliceOrNull()) |image| {
                const start: usize = @intCast(self.pos);
                return image[start .. start + need];
            }
            if (self.pos < self.base or self.pos + need > self.base + self.len) {
                self.base = self.pos;
                const want: usize = @intCast(@min(@as(u64, self.buf.len), self.limit - self.pos));
                if (want < need) return error.CorruptFile;
                try self.source.readExact(self.base, self.buf[0..want]);
                self.len = want;
            }
            const rel: usize = @intCast(self.pos - self.base);
            return self.buf[rel .. rel + need];
        }

        fn byte(self: *SeqWindow) !u8 {
            const s = try self.ensure(1);
            self.pos += 1;
            return s[0];
        }

        fn bytes(self: *SeqWindow, n: usize) ![]const u8 {
            const s = try self.ensure(n);
            self.pos += n;
            return s;
        }
    };

    pub fn init(image: []const u8) !Reader {
        return initSource(.fromSlice(image));
    }

    pub fn integrityReceipt(self: Reader) ?checksum_mod.Receipt {
        if (self.source.len() < 18) return null;
        return .{ .size = self.source.len(), .crc32 = self.crc32 };
    }

    pub fn initSource(source: io_codec.ByteSource) !Reader {
        const total = source.len();
        if (total < 18) return error.CorruptFile;
        var hdr: [14]u8 = undefined;
        try source.readExact(0, &hdr);
        _ = try formats.verifyHeader(hdr[0..6], magic);
        if (formats.getU16(&hdr, 6) != graph_version) return error.CorruptFile;
        const end = total - 4;
        const body_crc = try source.crc32Range(0, end);
        var foot: [4]u8 = undefined;
        try source.readExact(end, &foot);
        if (body_crc != formats.getU32(&foot, 0)) return error.CorruptFile;
        const self = Reader{
            .source = source,
            .num_docs = formats.getU32(&hdr, 8),
            .num_fields = formats.getU16(&hdr, 12),
            .crc32 = checksum_mod.Crc32.extend(body_crc, &foot),
        };
        var offset: u64 = 14;
        var previous: ?u16 = null;
        for (0..self.num_fields) |_| {
            if (offset > end or end - offset < 36) return error.CorruptFile;
            const f = try self.decodeField(offset);
            if (f.end > end or f.start > f.end or f.end - f.start < @as(u64, self.num_docs) * 8) return error.CorruptFile;
            for (0..f.payload_count) |i| {
                if (i > 0 and (try source.readU16(f.payload_ids_start + (i - 1) * 2)) >= (try source.readU16(f.payload_ids_start + i * 2))) return error.CorruptFile;
            }
            if (previous) |prior| if (f.fid <= prior) return error.CorruptFile;
            previous = f.fid;
            var offset_win = SeqWindow{ .source = source, .limit = f.start + @as(u64, self.num_docs) * 8, .pos = f.start };
            var node_win = SeqWindow{ .source = source, .limit = f.entry_start, .pos = f.start + @as(u64, self.num_docs) * 8 };
            var count: u32 = 0;
            var observed_top: u8 = 0;
            var prior_present: ?u32 = null;
            var prev_l0_buf: [260]u32 = undefined;
            var prev_l0_len: usize = 0;
            for (0..self.num_docs) |ordinal| {
                const pos = formats.getU64(try offset_win.bytes(8), 0);
                if (pos == absent) continue;
                if (pos != node_win.pos - f.start or node_win.pos >= f.entry_start) return error.CorruptFile;
                const doc: u32 = @intCast(ordinal);
                const node_level = try node_win.byte();
                if (node_level > max_level) return error.CorruptFile;
                observed_top = @max(observed_top, node_level);
                count += 1;
                if (prior_present != null and std.mem.indexOfScalar(u32, prev_l0_buf[0..prev_l0_len], doc) == null) return error.CorruptFile;
                var saw_prior_in_cur_l0 = prior_present == null;
                var l0_filtered_bloom: [4]u64 = @splat(0);
                var l0_filtered_buf: [260]u32 = undefined;
                var l0_filtered_count: usize = 0;
                var cur_l0_buf: [260]u32 = undefined;
                var cur_l0_len: usize = 0;
                for (0..@as(usize, node_level) + 1) |l| {
                    if (node_win.pos > f.entry_start or f.entry_start - node_win.pos < 3) return error.CorruptFile;
                    const deg_bytes = try node_win.bytes(3);
                    const counts = try decodeDegree(deg_bytes[0], deg_bytes[1], deg_bytes[2]);
                    const navigation_cap: usize = if (l == 0) @as(usize, f.m) * 2 else f.m;
                    const filtered_cap = navigation_cap + @as(usize, if (l == 0 and f.binary_shortcuts) f.m else 0);
                    const total_cap = filtered_cap + @as(usize, if (l == 0) 2 else 0);
                    const invalid_partition = if (l == 0) counts.total - counts.filtered > 2 else counts.navigation != counts.total or counts.filtered != counts.total;
                    if (invalid_partition or counts.navigation > navigation_cap or counts.filtered > filtered_cap or (!f.binary_shortcuts and counts.filtered != counts.navigation) or counts.total > total_cap or counts.total > (f.entry_start - node_win.pos) / 4) return error.CorruptFile;
                    const nb_bytes = try node_win.bytes(@as(usize, counts.total) * 4);
                    var bloom: [4]u64 = @splat(0);
                    var seen_buf: [260]u32 = undefined;
                    for (0..counts.total) |i| {
                        const neighbor = formats.getU32(nb_bytes, i * 4);
                        if (neighbor >= self.num_docs or neighbor == ordinal) return error.CorruptFile;
                        if (l == 0) {
                            if ((try source.readU64(f.start + @as(u64, neighbor) * 8)) == absent) return error.CorruptFile;
                            if (prior_present) |p| if (neighbor == p) {
                                saw_prior_in_cur_l0 = true;
                            };
                            cur_l0_buf[i] = neighbor;
                        } else {
                            const nb_lvl = (try self.tryLevel(f, neighbor)) orelse return error.CorruptFile;
                            if (nb_lvl < l) return error.CorruptFile;
                        }
                        const bw = (neighbor >> 6) & 3;
                        const bit_m: u64 = @as(u64, 1) << @as(u6, @intCast(neighbor & 63));
                        if ((bloom[bw] & bit_m) != 0) {
                            for (seen_buf[0..i]) |prev| if (neighbor == prev) return error.CorruptFile;
                        } else {
                            bloom[bw] |= bit_m;
                        }
                        seen_buf[i] = neighbor;
                        if (l == 0 and i < counts.filtered) {
                            l0_filtered_bloom[bw] |= bit_m;
                            l0_filtered_buf[i] = neighbor;
                        }
                    }
                    if (l == 0) {
                        l0_filtered_count = counts.filtered;
                        cur_l0_len = counts.total;
                    }
                }
                if (!saw_prior_in_cur_l0) return error.CorruptFile;
                @memcpy(prev_l0_buf[0..cur_l0_len], cur_l0_buf[0..cur_l0_len]);
                prev_l0_len = cur_l0_len;
                prior_present = doc;

                for (0..f.payload_count) |_| {
                    if (node_win.pos >= f.entry_start) return error.CorruptFile;
                    const link_count = try node_win.byte();
                    if (link_count > @as(usize, f.m) * 2 + 4 or link_count > (f.entry_start - node_win.pos) / 4) return error.CorruptFile;
                    const p_bytes = try node_win.bytes(@as(usize, link_count) * 4);
                    var pbloom: [4]u64 = @splat(0);
                    var pseen_buf: [260]u32 = undefined;
                    for (0..link_count) |i| {
                        const neighbor = formats.getU32(p_bytes, i * 4);
                        if (neighbor >= self.num_docs or neighbor == ordinal or (try source.readU64(f.start + @as(u64, neighbor) * 8)) == absent) return error.CorruptFile;
                        const bw = (neighbor >> 6) & 3;
                        const bit_m: u64 = @as(u64, 1) << @as(u6, @intCast(neighbor & 63));
                        if ((l0_filtered_bloom[bw] & bit_m) != 0) {
                            for (l0_filtered_buf[0..l0_filtered_count]) |prev| if (neighbor == prev) return error.CorruptFile;
                        }
                        if ((pbloom[bw] & bit_m) != 0) {
                            for (pseen_buf[0..i]) |prev| if (neighbor == prev) return error.CorruptFile;
                        } else {
                            pbloom[bw] |= bit_m;
                        }
                        pseen_buf[i] = neighbor;
                    }
                }
            }
            if (node_win.pos != f.entry_start) return error.CorruptFile;
            var entry_win = SeqWindow{ .source = source, .limit = f.end, .pos = f.entry_start };
            var last_level: ?u8 = null;
            var last_doc: u32 = 0;
            for (0..f.count) |_| {
                const doc = formats.getU32(try entry_win.bytes(4), 0);
                const node_level = (try self.tryLevel(f, doc)) orelse return error.CorruptFile;
                if (last_level) |prior| {
                    if (node_level > prior or (node_level == prior and doc <= last_doc)) return error.CorruptFile;
                }
                last_level = node_level;
                last_doc = doc;
            }
            if (entry_win.pos != f.end or count != f.count or observed_top != f.top_level) return error.CorruptFile;
            if (count == 0) {
                if (f.entry != no_doc) return error.CorruptFile;
            } else {
                if (f.entry >= self.num_docs or (try self.tryLevel(f, f.entry)) != f.top_level) return error.CorruptFile;
            }
            offset = f.end;
        }
        if (offset != end) return error.CorruptFile;
        return self;
    }
    fn decodeField(self: Reader, offset: u64) !Field {
        const total = self.source.len();
        if (offset > total or total - offset < 36) return error.CorruptFile;
        var fhdr: [36]u8 = undefined;
        try self.source.readExact(offset, &fhdr);
        const dimensions = formats.getU16(&fhdr, 2);
        const m = fhdr[5];
        const top = fhdr[6];
        const payload_count = fhdr[9];
        if (dimensions == 0 or dimensions > 4096 or fhdr[4] > @backingInt(vectors.Metric.manhattan) or m < 2 or m > 64 or top > max_level or fhdr[7] > @backingInt(Domain.multi_document) or fhdr[8] > 1 or (fhdr[8] == 1 and fhdr[7] != @backingInt(Domain.dense)) or (payload_count != 0 and fhdr[8] == 0) or formats.getU16(&fhdr, 10) < m) return error.CorruptFile;
        const payload_ids_start = offset + 36;
        const start = payload_ids_start + @as(u64, payload_count) * 2;
        if (start > total) return error.CorruptFile;
        const size = formats.getU64(&fhdr, 20);
        if (size > total - start) return error.CorruptFile;
        const node_bytes = formats.getU64(&fhdr, 28);
        const count = formats.getU32(&fhdr, 12);
        if (count > self.num_docs or node_bytes > size or @as(u64, count) * 4 > size - node_bytes) return error.CorruptFile;
        if (node_bytes + @as(u64, count) * 4 != size) return error.CorruptFile;
        return .{ .fid = formats.getU16(&fhdr, 0), .dimensions = dimensions, .metric = @fromBackingInt(@intCast(fhdr[4])), .domain = @fromBackingInt(@intCast(fhdr[7])), .binary_shortcuts = fhdr[8] == 1, .payload_count = payload_count, .payload_ids_start = payload_ids_start, .entry_start = start + node_bytes, .m = m, .top_level = top, .count = count, .entry = formats.getU32(&fhdr, 16), .start = start, .end = start + size };
    }
    pub fn field(self: Reader, fid: u16) ?Field {
        var offset: u64 = 14;
        for (0..self.num_fields) |_| {
            const f = self.decodeField(offset) catch return null;
            if (f.fid == fid) return f;
            offset = f.end;
        }
        return null;
    }
    fn tryLevel(self: Reader, f: Field, doc: u32) !?u8 {
        if (doc >= self.num_docs) return error.CorruptFile;
        const offset = try self.source.readU64(f.start + @as(u64, doc) * 8);
        if (offset == absent) return null;
        if (offset >= f.entry_start - f.start) return error.CorruptFile;
        var b: [1]u8 = undefined;
        try self.source.readExact(f.start + offset, &b);
        if (b[0] > max_level) return error.CorruptFile;
        return b[0];
    }
    pub fn level(self: Reader, f: Field, doc: u32) ?u8 {
        return (self.tryLevel(f, doc) catch null) orelse null;
    }
    pub inline fn entryDoc(self: Reader, f: Field, ordinal: usize) !u32 {
        return self.source.readU32(f.entry_start + @as(u64, ordinal) * 4);
    }
    pub const Neighbors = struct {
        bytes: []const u8,
        extra: []const u8 = &.{},
        offset: usize = 0,
        pub fn next(self: *Neighbors) ?u32 {
            if (self.offset == self.bytes.len + self.extra.len) return null;
            const doc = if (self.offset < self.bytes.len)
                formats.getU32(self.bytes, self.offset)
            else
                formats.getU32(self.extra, self.offset - self.bytes.len);
            self.offset += 4;
            return doc;
        }
    };
    const Degree = struct { navigation: u8, filtered: u8, total: u8 };
    pub fn decodeDegree(navigation: u8, filtered: u8, total: u8) !Degree {
        const counts = Degree{ .navigation = navigation, .filtered = filtered, .total = total };
        if (counts.navigation > counts.filtered or counts.filtered > counts.total) return error.CorruptFile;
        return counts;
    }
    const NeighborBound = enum { base, filtered, all };
    fn neighborsBoundedScratch(self: Reader, f: Field, doc: u32, layer_id: u8, bound: NeighborBound, scratch: *[neighbor_scratch_bytes]u8) !Neighbors {
        if (self.source.sliceOrNull()) |image| {
            const f_start: usize = @intCast(f.start);
            const relative = formats.getU64(image, f_start + @as(usize, doc) * 8);
            var offset = f_start + @as(usize, @intCast(relative)) + 1;
            for (0..layer_id) |_| {
                const size = try decodeDegree(image[offset], image[offset + 1], image[offset + 2]);
                offset += 3 + @as(usize, size.total) * 4;
            }
            const counts = try decodeDegree(image[offset], image[offset + 1], image[offset + 2]);
            const size = switch (bound) {
                .base => counts.navigation,
                .filtered => counts.filtered,
                .all => counts.total,
            };
            return .{ .bytes = image[offset + 3 .. offset + 3 + @as(usize, size) * 4] };
        }
        const relative = try self.source.readU64(f.start + @as(u64, doc) * 8);
        var offset = f.start + relative + 1;
        if (layer_id == 0) {
            const max_l0 = @as(usize, f.m) * (if (f.binary_shortcuts) @as(usize, 3) else 2) + 2;
            const want: usize = @intCast(@min(@as(u64, 3 + max_l0 * 4), f.entry_start -| offset));
            if (want < 3) return error.CorruptFile;
            var tmp: [3 + 194 * 4]u8 = undefined;
            try self.source.readExact(offset, tmp[0..want]);
            const counts = try decodeDegree(tmp[0], tmp[1], tmp[2]);
            const size: usize = switch (bound) {
                .base => counts.navigation,
                .filtered => counts.filtered,
                .all => counts.total,
            };
            const byte_len = size * 4;
            if (3 + byte_len > want or byte_len > scratch.len) return error.CorruptFile;
            @memcpy(scratch[0..byte_len], tmp[3 .. 3 + byte_len]);
            return .{ .bytes = scratch[0..byte_len] };
        }
        for (0..layer_id) |_| {
            var deg: [3]u8 = undefined;
            try self.source.readExact(offset, &deg);
            const size = try decodeDegree(deg[0], deg[1], deg[2]);
            offset += 3 + @as(u64, size.total) * 4;
        }
        var deg: [3]u8 = undefined;
        try self.source.readExact(offset, &deg);
        const counts = try decodeDegree(deg[0], deg[1], deg[2]);
        const size: usize = switch (bound) {
            .base => counts.navigation,
            .filtered => counts.filtered,
            .all => counts.total,
        };
        const byte_len = size * 4;
        if (byte_len > scratch.len) return error.CorruptFile;
        try self.source.readExact(offset + 3, scratch[0..byte_len]);
        return .{ .bytes = scratch[0..byte_len] };
    }
    pub inline fn neighborsScratch(self: Reader, f: Field, doc: u32, layer_id: u8, scratch: *[neighbor_scratch_bytes]u8) !Neighbors {
        return self.neighborsBoundedScratch(f, doc, layer_id, .base, scratch);
    }
    pub inline fn filteredNeighborsScratch(self: Reader, f: Field, doc: u32, layer_id: u8, scratch: *[neighbor_scratch_bytes]u8) !Neighbors {
        return self.neighborsBoundedScratch(f, doc, layer_id, .filtered, scratch);
    }
    pub fn neighbors(self: Reader, f: Field, doc: u32, layer_id: u8) Neighbors {
        std.debug.assert(self.source.sliceOrNull() != null);
        var unused: [neighbor_scratch_bytes]u8 = undefined;
        return self.neighborsBoundedScratch(f, doc, layer_id, .base, &unused) catch .{ .bytes = &.{} };
    }
    pub fn filteredNeighbors(self: Reader, f: Field, doc: u32, layer_id: u8) Neighbors {
        std.debug.assert(self.source.sliceOrNull() != null);
        var unused: [neighbor_scratch_bytes]u8 = undefined;
        return self.neighborsBoundedScratch(f, doc, layer_id, .filtered, &unused) catch .{ .bytes = &.{} };
    }
    pub fn hasPayloadField(self: Reader, f: Field, fid: u16) bool {
        if (self.source.sliceOrNull()) |image| {
            const pstart: usize = @intCast(f.payload_ids_start);
            for (0..f.payload_count) |i| if (formats.getU16(image, pstart + i * 2) == fid) return true;
            return false;
        }
        for (0..f.payload_count) |i| {
            if ((self.source.readU16(f.payload_ids_start + @as(u64, i) * 2) catch return false) == fid) return true;
        }
        return false;
    }
    pub fn payloadNeighborsScratch(self: Reader, f: Field, doc: u32, fid: u16, scratch: *[neighbor_scratch_bytes]u8) !Neighbors {
        // One walk collects the level-0 filtered slice and the payload slice;
        // re-parsing the whole node per popped candidate doubled the cost.
        if (self.source.sliceOrNull()) |image| {
            var result = Neighbors{ .bytes = &.{} };
            const f_start: usize = @intCast(f.start);
            const p_start: usize = @intCast(f.payload_ids_start);
            const relative = formats.getU64(image, f_start + @as(usize, doc) * 8);
            var cursor = f_start + @as(usize, @intCast(relative)) + 1;
            const node_level = image[cursor - 1];
            const counts = try decodeDegree(image[cursor], image[cursor + 1], image[cursor + 2]);
            result.bytes = image[cursor + 3 .. cursor + 3 + @as(usize, counts.filtered) * 4];
            cursor += 3 + @as(usize, counts.total) * 4;
            for (1..@as(usize, node_level) + 1) |_| {
                const upper = try decodeDegree(image[cursor], image[cursor + 1], image[cursor + 2]);
                cursor += 3 + @as(usize, upper.total) * 4;
            }
            for (0..f.payload_count) |i| {
                const count = image[cursor];
                cursor += 1;
                if (formats.getU16(image, p_start + i * 2) == fid) {
                    result.extra = image[cursor .. cursor + @as(usize, count) * 4];
                    return result;
                }
                cursor += @as(usize, count) * 4;
            }
            return result;
        }
        const relative = try self.source.readU64(f.start + @as(u64, doc) * 8);
        var cursor = f.start + relative;
        var head: [4]u8 = undefined;
        try self.source.readExact(cursor, &head);
        const node_level = head[0];
        const counts = try decodeDegree(head[1], head[2], head[3]);
        const l0_bytes = @as(usize, counts.filtered) * 4;
        if (l0_bytes > scratch.len) return error.CorruptFile;
        try self.source.readExact(cursor + 4, scratch[0..l0_bytes]);
        var result = Neighbors{ .bytes = scratch[0..l0_bytes] };
        cursor += 4 + @as(u64, counts.total) * 4;
        for (1..@as(usize, node_level) + 1) |_| {
            var deg: [3]u8 = undefined;
            try self.source.readExact(cursor, &deg);
            const upper = try decodeDegree(deg[0], deg[1], deg[2]);
            cursor += 3 + @as(u64, upper.total) * 4;
        }
        for (0..f.payload_count) |i| {
            var cnt_b: [1]u8 = undefined;
            try self.source.readExact(cursor, &cnt_b);
            cursor += 1;
            const count: usize = cnt_b[0];
            if ((try self.source.readU16(f.payload_ids_start + @as(u64, i) * 2)) == fid) {
                const extra_bytes = count * 4;
                if (l0_bytes + extra_bytes > scratch.len) return error.CorruptFile;
                try self.source.readExact(cursor, scratch[l0_bytes .. l0_bytes + extra_bytes]);
                result.extra = scratch[l0_bytes .. l0_bytes + extra_bytes];
                return result;
            }
            cursor += @as(u64, count) * 4;
        }
        return result;
    }
    pub fn payloadNeighbors(self: Reader, f: Field, doc: u32, fid: u16) Neighbors {
        std.debug.assert(self.source.sliceOrNull() != null);
        var unused: [neighbor_scratch_bytes]u8 = undefined;
        return self.payloadNeighborsScratch(f, doc, fid, &unused) catch .{ .bytes = &.{} };
    }
    pub fn validateVectorSubset(self: Reader, vr: vectors.Reader) !void {
        if (self.num_docs != vr.num_docs or self.num_fields > vr.num_fields) return error.CorruptFile;
        var offset: u64 = 14;
        for (0..self.num_fields) |_| {
            const f = try self.decodeField(offset);
            const vf = vr.field(f.fid) orelse return error.CorruptFile;
            if (f.domain != .dense or f.dimensions != vf.dimensions or f.metric != vf.metric) return error.CorruptFile;
            for (0..self.num_docs) |doc| if (((try self.tryLevel(f, @intCast(doc))) != null) != vr.present(vf, @intCast(doc))) return error.CorruptFile;
            offset = f.end;
        }
    }
    pub fn validateScoredDomain(self: Reader, fid: u16, dimensions: u16, metric: vectors.Metric, docs: u32, source: anytype) !void {
        if (self.num_docs != docs or self.num_fields != 1) return error.CorruptFile;
        const f = self.field(fid) orelse return error.CorruptFile;
        if (f.domain != .multi_document or f.dimensions != dimensions or f.metric != metric) return error.CorruptFile;
        for (0..docs) |doc| if (((try self.tryLevel(f, @intCast(doc))) != null) != source.present(@intCast(doc))) return error.CorruptFile;
    }
};
const DenseSeen = struct {
    docs: u32,
    bits: ?[]u8 = null,
    entries: u32 = 0,
    fn deinit(self: *DenseSeen, allocator: A) void {
        if (self.bits) |bits| allocator.free(bits);
    }
    fn prepare(self: *DenseSeen, allocator: A) !void {
        if (self.bits != null) return;
        self.bits = try allocator.alloc(u8, (@as(usize, self.docs) + 7) / 8);
        @memset(self.bits.?, 0);
    }
    inline fn contains(self: *const DenseSeen, doc: u32) bool {
        if (doc >= self.docs) return false;
        return if (self.bits) |bits| bits[doc / 8] & (@as(u8, 1) << @as(u3, @intCast(doc % 8))) != 0 else false;
    }
    fn put(self: *DenseSeen, allocator: A, doc: u32) !void {
        if (doc >= self.docs) return error.CorruptFile;
        if (self.bits == null) {
            self.bits = try allocator.alloc(u8, (@as(usize, self.docs) + 7) / 8);
            @memset(self.bits.?, 0);
        }
        const mask = @as(u8, 1) << @as(u3, @intCast(doc % 8));
        const byte = &self.bits.?[doc / 8];
        if (byte.* & mask == 0) {
            byte.* |= mask;
            self.entries += 1;
        }
    }
    fn count(self: *const DenseSeen) u32 {
        return self.entries;
    }
};
const SparseSeen = struct {
    entries: std.AutoHashMapUnmanaged(u32, void) = .empty,
    inline fn deinit(self: *SparseSeen, allocator: A) void {
        self.entries.deinit(allocator);
    }
    inline fn contains(self: *const SparseSeen, doc: u32) bool {
        return self.entries.contains(doc);
    }
    inline fn put(self: *SparseSeen, allocator: A, doc: u32) !void {
        try self.entries.put(allocator, doc, {});
    }
    inline fn count(self: *const SparseSeen) u32 {
        return @intCast(self.entries.count());
    }
};

fn DenseSearch(comptime DistanceType: type, comptime SeenType: type) type {
    return struct {
        const Self = @This();
        const SearchCandidate = if (DistanceType.Score == f64) Candidate else struct { doc: u32, score: DistanceType.Score };
        const BestSearchHeap = CandidateHeap(SearchCandidate, .best);
        const WorstSearchHeap = CandidateHeap(SearchCandidate, .worst);
        const local_work_safe = SeenType == DenseSeen;
        allocator: A,
        graph: Reader,
        field: Reader.Field,
        distance: DistanceType,
        eligible: contract.Eligibility,
        filtered_navigation: bool = false,
        use_payload_overlay: bool = false,
        payload_field: ?u16 = null,
        seen: SeenType,
        frontier: BestSearchHeap = .{},
        retained: WorstSearchHeap = .{},
        ef: usize,
        limit: u32,
        evaluations: u32 = 0,
        execution: *contract.Execution,
        local_work: ?*execution_mod.LocalWork = null,
        inline fn check(self: *Self) !void {
            if (self.local_work) |work| return self.execution.checkLocalWork(work);
            return self.execution.check();
        }
        inline fn checkMany(self: *Self, amount: usize) !void {
            if (amount == 0) return;
            if (self.local_work) |work| return self.execution.checkManyLocalWork(work, amount);
            var i: usize = 0;
            while (i < amount) : (i += 1) try self.execution.check();
        }
        fn evaluate(self: *Self, doc: u32) !SearchCandidate {
            try self.check();
            return self.evaluateAfterAdmission(doc);
        }
        fn evaluateAfterAdmission(self: *Self, doc: u32) !SearchCandidate {
            // The caller already charged candidate admission. The distance is
            // the second operation and retains its own live cancellation check.
            if (self.evaluations >= self.limit) return error.VisitLimit;
            if (self.local_work) |work|
                try self.execution.evaluateLocalWork(work)
            else
                try self.execution.evaluate();
            self.evaluations += 1;
            return .{ .doc = doc, .score = try self.distance.scoreQuery(doc) };
        }
        inline fn markSeen(self: *Self, doc: u32) !void {
            try self.seen.put(self.allocator, doc);
        }
        inline fn budgetRemaining(self: *const Self) u32 {
            return self.limit - self.evaluations;
        }
    };
}

fn ScoredSearch(comptime Scorer: type, comptime SeenType: type) type {
    return struct {
        const Self = @This();
        // This capability is valid only for synchronous scorers that neither
        // allocate nor invoke callbacks until scoreWithLocalWork returns.
        const local_work_safe = SeenType == DenseSeen and @hasDecl(Scorer, "scoreWithLocalWork");
        allocator: A,
        graph: Reader,
        field: Reader.Field,
        scorer: Scorer,
        eligible: contract.Eligibility,
        filtered_navigation: bool = false,
        use_payload_overlay: bool = false,
        payload_field: ?u16 = null,
        seen: SeenType,
        frontier: BestHeap = .{},
        retained: WorstHeap = .{},
        ef: usize,
        limit: u32,
        visits: u32 = 0,
        distance_evaluations: u64 = 0,
        execution: *contract.Execution,
        local_work: ?*execution_mod.LocalWork = null,
        inline fn check(self: *Self) !void {
            if (self.local_work) |work| return self.execution.checkLocalWork(work);
            return self.execution.check();
        }
        inline fn checkMany(self: *Self, amount: usize) !void {
            if (amount == 0) return;
            if (self.local_work) |work| return self.execution.checkManyLocalWork(work, amount);
            var i: usize = 0;
            while (i < amount) : (i += 1) try self.execution.check();
        }
        fn evaluate(self: *Self, doc: u32) !Candidate {
            try self.check();
            return self.evaluateAfterAdmission(doc);
        }
        fn evaluateAfterAdmission(self: *Self, doc: u32) !Candidate {
            if (self.visits >= self.limit) return error.VisitLimit;
            self.visits += 1;
            const before = self.execution.evaluations;
            const score = if (self.local_work) |work|
                try self.scorer.scoreWithLocalWork(work, doc)
            else
                try self.scorer.score(doc);
            const evaluated = self.execution.evaluations - before;
            if (evaluated == 0) return error.CorruptFile;
            self.distance_evaluations += evaluated;
            return .{ .doc = doc, .score = score };
        }
        inline fn markSeen(self: *Self, doc: u32) !void {
            try self.seen.put(self.allocator, doc);
        }
        inline fn budgetRemaining(self: *const Self) u32 {
            return self.limit - self.visits;
        }
    };
}

inline fn admitCandidate(state: anytype, doc: u32, candidate: anytype) !void {
    // Ineligible/deleted nodes remain valid navigation nodes.
    if (state.retained.items.items.len < state.ef or better(candidate, state.retained.items.items[0])) {
        try state.frontier.push(state.allocator, candidate);
        if (state.eligible.contains(doc)) {
            if (state.retained.items.items.len < state.ef)
                try state.retained.push(state.allocator, candidate)
            else
                state.retained.replaceTop(candidate);
        }
    }
}

/// One traversal core; state owners specialize score accounting and seen-set
/// storage without duplicating candidate movement or retention semantics.
inline fn runGraph(state: anytype) !void {
    var neighbor_scratch: [Reader.neighbor_scratch_bytes]u8 = undefined;
    const filtered_navigation = state.filtered_navigation;
    var entry_doc = state.field.entry;
    var entry_level = state.field.top_level;
    if (filtered_navigation and !state.eligible.contains(entry_doc)) {
        var found = false;
        for (0..state.field.count) |ordinal| {
            try state.check();
            const doc = try state.graph.entryDoc(state.field, ordinal);
            if (!state.eligible.contains(doc)) continue;
            entry_doc = doc;
            entry_level = (try state.graph.tryLevel(state.field, doc)) orelse return error.CorruptFile;
            found = true;
            break;
        }
        if (!found) return;
    }
    var entry = try state.evaluate(entry_doc);
    var layer_id = entry_level;
    while (layer_id > 0) : (layer_id -= 1) {
        while (true) {
            const previous = entry.doc;
            var neighbors = try state.graph.neighborsScratch(state.field, previous, layer_id, &neighbor_scratch);
            {
                var local_work: ?execution_mod.LocalWork = if (comptime @TypeOf(state.*).local_work_safe) execution_mod.borrowLocalWork(execution_mod.borrowCurrent()) else null;
                if (local_work) |*work| state.local_work = work;
                defer {
                    if (local_work) |*work| work.finish();
                    state.local_work = null;
                }
                while (neighbors.next()) |doc| {
                    if (filtered_navigation and !state.eligible.contains(doc)) {
                        try state.check();
                        continue;
                    }
                    const candidate = try state.evaluate(doc);
                    if (better(candidate, entry)) entry = candidate;
                }
            }
            if (entry.doc == previous) break;
        }
    }
    try state.markSeen(entry.doc);
    try state.frontier.push(state.allocator, entry);
    if (state.eligible.contains(entry.doc)) try state.retained.push(state.allocator, entry);
    const StateT = @TypeOf(state.*);
    const has_prefetch = comptime @hasField(StateT, "distance") and @hasDecl(@FieldType(StateT, "distance"), "prefetch");
    var target_ef = @min(state.ef, @as(usize, state.field.count));
    if (state.eligible.known_count) |known| {
        target_ef = @min(target_ef, known);
    }
    if (target_ef == 0) return;
    var graph_local_work: ?execution_mod.LocalWork = if (comptime StateT.local_work_safe) execution_mod.borrowLocalWork(execution_mod.borrowCurrent()) else null;
    if (graph_local_work) |*work| state.local_work = work;
    defer {
        if (graph_local_work) |*work| work.finish();
        state.local_work = null;
    }
    while (state.frontier.items.items.len > 0) {
        const current = state.frontier.pop();
        if (state.eligible.known_count) |known| {
            if (state.retained.items.items.len >= known) break;
        }
        if (state.retained.items.items.len >= target_ef and better(state.retained.items.items[0], current)) break;
        // The pruning precondition needs ef retained entries (capped by total
        // reachable graph/eligible nodes) and one budget unit can add at most
        // one, so a remaining budget below that gap can never reach completion.
        // Fail into the caller's existing exact-fallback handling instead of
        // spending the doomed budget.
        if (@as(usize, state.budgetRemaining()) < target_ef -| state.retained.items.items.len) return error.VisitLimit;
        var neighbors = if (state.use_payload_overlay)
            try state.graph.payloadNeighborsScratch(state.field, current.doc, state.payload_field.?, &neighbor_scratch)
        else if (filtered_navigation)
            try state.graph.filteredNeighborsScratch(state.field, current.doc, 0, &neighbor_scratch)
        else
            try state.graph.neighborsScratch(state.field, current.doc, 0, &neighbor_scratch);
        if (comptime StateT.local_work_safe) try state.frontier.items.ensureUnusedCapacity(state.allocator, (neighbors.bytes.len + neighbors.extra.len) / 4);
        if (filtered_navigation) {
            var buffer: [128]u32 = undefined;
            var count: usize = 0;
            const cap = @as(usize, state.field.m) * 2;
            for ([2][]const u8{ neighbors.bytes, neighbors.extra }) |slice| {
                var offset: usize = 0;
                while (offset + 4 <= slice.len) : (offset += 4) {
                    const doc = formats.getU32(slice, offset);
                    if (state.seen.contains(doc)) continue;
                    if (!state.eligible.contains(doc)) {
                        try state.markSeen(doc);
                        continue;
                    }
                    buffer[count] = doc;
                    count += 1;
                    if (count == cap) break;
                }
                if (count == cap) break;
            }
            for (buffer[0..count]) |doc| {
                try state.check();
                const candidate = try state.evaluateAfterAdmission(doc);
                try state.markSeen(doc);
                try admitCandidate(state, doc, candidate);
            }
        } else {
            // Single chunked batch loop (128 docs/chunk >= 2*M) enables
            // lookahead prefetching without duplicating overflow/non-prefetch loops.
            while (true) {
                var unseen: [128]u32 = undefined;
                var seen_before: [128]u32 = undefined;
                var ucount: usize = 0;
                var skipped: u32 = 0;
                var more = false;
                while (neighbors.next()) |doc| {
                    if (state.seen.contains(doc)) {
                        skipped += 1;
                        continue;
                    }
                    unseen[ucount] = doc;
                    seen_before[ucount] = skipped;
                    skipped = 0;
                    ucount += 1;
                    if (ucount == unseen.len) {
                        more = true;
                        break;
                    }
                }
                if (has_prefetch) {
                    if (ucount > 0) state.distance.prefetch(unseen[0]);
                    if (ucount > 1) state.distance.prefetch(unseen[1]);
                }
                for (unseen[0..ucount], 0..) |doc, ui| {
                    if (has_prefetch and ui + 2 < ucount) state.distance.prefetch(unseen[ui + 2]);
                    try state.checkMany(seen_before[ui] + 1);
                    const candidate = try state.evaluateAfterAdmission(doc);
                    try state.markSeen(doc);
                    try admitCandidate(state, doc, candidate);
                }
                try state.checkMany(skipped);
                if (!more) break;
            }
        }
    }
}
/// Reuse the validation and norm owned by ImmutableReader.prepare. Requiring
/// its scorer keeps callers from supplying an unchecked squared norm.
pub fn searchControlledPrepared(a: A, graph: Reader, field: Reader.Field, vr: anytype, vf: vectors.Reader.Field, query: *const vectors.PreparedScorer, eligible: contract.Eligibility, k: usize, options: Options, execution: *contract.Execution) !Outcome {
    return searchControlledQuery(a, graph, field, vr, vf, query.queryView(), eligible, k, options, execution);
}

pub noinline fn searchControlledQuery(a: A, graph: Reader, field: Reader.Field, vr: anytype, vf: vectors.Reader.Field, query: vectors.PreparedQuery, eligible: contract.Eligibility, k: usize, options: Options, execution: *contract.Execution) !Outcome {
    try options.validate();
    try execution.check();
    if (query.values.len != vf.dimensions or query.metric != vf.metric) return error.InvalidQuery;
    if (graph.num_docs != vr.num_docs or field.dimensions != vf.dimensions or field.metric != vf.metric) return error.InvalidQuery;
    if (eligible.docs != graph.num_docs) return error.InvalidQuery;
    try eligible.validate();
    if (field.count == 0 or k == 0) return .{ .candidates = &.{}, .evaluations = 0, .limit_reached = false };
    if (k > 1_000_000) return error.QueryTooComplex;
    const query_norm: f64 = if (vf.datatype == .uint8 and vf.metric == .cosine and vf.quantized == null) blk: {
        var norm: kernel.SquaredNorm = .{};
        for (query.values) |v| norm.add(vectors.storedValue(.uint8, v) catch return error.InvalidQuery);
        if (norm.value == 0) return error.InvalidQuery;
        break :blk norm.value;
    } else query.squared_norm;
    const max_seen = @min(@as(usize, field.count), @as(usize, options.visit_limit));
    return searchDenseCore(a, graph, field, vr, vf, query.values, query_norm, eligible, k, options, execution, max_seen);
}

inline fn searchDenseCore(a: A, graph: Reader, field: Reader.Field, vr: anytype, vf: vectors.Reader.Field, query: []const f32, query_norm: f64, eligible: contract.Eligibility, k: usize, options: Options, execution: *contract.Execution, max_seen: usize) !Outcome {
    const dense_bytes = (@as(usize, graph.num_docs) + 7) / 8;
    const sparse_bytes = std.math.mul(usize, max_seen, 8) catch std.math.maxInt(usize);
    if (dense_bytes <= sparse_bytes) return searchDenseWithSeen(a, graph, field, vr, vf, query, query_norm, eligible, k, options, execution, DenseSeen{ .docs = graph.num_docs });
    return searchDenseWithSeen(a, graph, field, vr, vf, query, query_norm, eligible, k, options, execution, SparseSeen{});
}

inline fn searchDenseWithSeen(a: A, graph: Reader, field: Reader.Field, vr: anytype, vf: vectors.Reader.Field, query: []const f32, query_norm: f64, eligible: contract.Eligibility, k: usize, options: Options, execution: *contract.Execution, seen: anytype) !Outcome {
    var budget = query_memory_mod.Budget{ .backing = a, .max_bytes = options.max_workspace_bytes };
    const bounded = budget.allocator();
    if (vf.quantized) |navigation| switch (navigation) {
        inline else => |_, tag| {
            const Dist = switch (tag) {
                .binary => BinaryQueryDistance,
                .product8 => ProductQueryDistance,
                .rotated4 => RotatedQueryDistance,
                .scalar8 => ScalarQueryDistance,
            };
            const distance = Dist.init(bounded, vf, query, query_norm) catch |err| {
                if (budget.limited and err == error.OutOfMemory) return error.QueryTooComplex;
                return err;
            };
            defer distance.deinit(bounded);
            return searchDenseWithDistance(bounded, &budget, graph, field, eligible, k, options, execution, distance, seen);
        },
    };
    return switch (vf.datatype) {
        inline else => |datatype| switch (vf.metric) {
            inline else => |metric| searchDenseWithDistance(bounded, &budget, graph, field, eligible, k, options, execution, QueryDistance(@TypeOf(vr), datatype, metric){ .reader = vr, .field = vf, .query = query, .query_norm = query_norm }, seen),
        },
    };
}

fn searchDenseWithDistance(bounded: A, budget: *query_memory_mod.Budget, graph: Reader, field: Reader.Field, eligible: contract.Eligibility, k: usize, options: Options, execution: *contract.Execution, distance: anytype, seen: anytype) !Outcome {
    const linked_filter = if (eligible.payload_field) |fid| graph.hasPayloadField(field, fid) else false;
    const filtered_navigation = @TypeOf(distance).Score == i16 and field.binary_shortcuts and linked_filter and eligible.known_count != null;
    // The payload provenance is only set when the range excludes documents, so
    // an engaged filter always walks its block links: eligible-only navigation
    // without them loses reachability when eligible density is low.
    const use_payload_overlay = filtered_navigation;
    var state = DenseSearch(@TypeOf(distance), @TypeOf(seen)){ .allocator = bounded, .graph = graph, .field = field, .distance = distance, .eligible = eligible, .filtered_navigation = filtered_navigation, .use_payload_overlay = use_payload_overlay, .payload_field = eligible.payload_field, .seen = seen, .ef = @max(k, options.ef_search), .limit = options.visit_limit, .execution = execution };
    defer state.seen.deinit(bounded);
    defer state.frontier.items.deinit(bounded);
    defer state.retained.items.deinit(bounded);
    if (comptime @TypeOf(seen) == DenseSeen) {
        state.seen.prepare(bounded) catch |err| {
            if (budget.limited and err == error.OutOfMemory) return error.QueryTooComplex;
            return err;
        };
        const retained_capacity = @min(@as(usize, state.field.count), @as(usize, state.limit));
        state.retained.items.ensureTotalCapacity(bounded, @min(retained_capacity, state.ef) + 1) catch |err| {
            if (budget.limited and err == error.OutOfMemory) return error.QueryTooComplex;
            return err;
        };
    }
    var limited = false;
    runGraph(&state) catch |err| switch (err) {
        error.VisitLimit => limited = true,
        error.OutOfMemory => {
            if (budget.limited) return error.QueryTooComplex;
            return err;
        },
        else => return err,
    };
    const SearchCandidate = @TypeOf(state).SearchCandidate;
    const output: []Candidate = output: {
        if (comptime SearchCandidate == Candidate) {
            break :output state.retained.items.toOwnedSlice(bounded) catch |err| {
                if (budget.limited) return error.QueryTooComplex;
                return err;
            };
        }
        const result = bounded.alloc(Candidate, state.retained.items.items.len) catch |err| {
            if (budget.limited) return error.QueryTooComplex;
            return err;
        };
        for (state.retained.items.items, result) |item, *candidate| candidate.* = .{ .doc = item.doc, .score = @floatFromInt(item.score) };
        break :output result;
    };
    return .{ .candidates = output, .evaluations = state.evaluations, .limit_reached = limited, .visited_nodes = state.seen.count() };
}

/// Shared HNSW traversal for nearest and composite vector expressions. The
/// scorer may visit ineligible navigation nodes, while retention still applies
/// the same snapshot eligibility and request-wide cancellation/work budgets.
pub fn searchControlledScored(a: A, graph: Reader, field: Reader.Field, eligible: contract.Eligibility, k: usize, options: Options, execution: *contract.Execution, scorer: anytype) !Outcome {
    try options.validate();
    try execution.check();
    if (eligible.docs != graph.num_docs) return error.InvalidQuery;
    try eligible.validate();
    if (field.count == 0 or k == 0) return .{ .candidates = &.{}, .evaluations = 0, .limit_reached = false };
    if (k > 1_000_000) return error.QueryTooComplex;
    return searchScoredCore(a, graph, field, eligible, k, options, execution, scorer);
}

inline fn searchScoredCore(a: A, graph: Reader, field: Reader.Field, eligible: contract.Eligibility, k: usize, options: Options, execution: *contract.Execution, scorer: anytype) !Outcome {
    const ef = @max(k, options.ef_search);
    const dense_bytes = (@as(usize, graph.num_docs) + 7) / 8;
    const sparse_bytes = std.math.mul(usize, ef, 8) catch std.math.maxInt(usize);
    if (dense_bytes <= sparse_bytes) return searchScoredWithSeen(a, graph, field, eligible, options, execution, scorer, ef, DenseSeen{ .docs = graph.num_docs });
    return searchScoredWithSeen(a, graph, field, eligible, options, execution, scorer, ef, SparseSeen{});
}

inline fn searchScoredWithSeen(a: A, graph: Reader, field: Reader.Field, eligible: contract.Eligibility, options: Options, execution: *contract.Execution, scorer: anytype, ef: usize, seen: anytype) !Outcome {
    // Caller supplies an arena. Bound every requested query allocation, including heap growth.
    var budget = query_memory_mod.Budget{ .backing = a, .max_bytes = options.max_workspace_bytes };
    const bounded = budget.allocator();
    var state = ScoredSearch(@TypeOf(scorer), @TypeOf(seen)){ .allocator = bounded, .graph = graph, .field = field, .scorer = scorer, .eligible = eligible, .seen = seen, .ef = ef, .limit = options.visit_limit, .execution = execution };
    defer state.seen.deinit(bounded);
    defer state.frontier.items.deinit(bounded);
    defer state.retained.items.deinit(bounded);
    if (comptime @TypeOf(state).local_work_safe) {
        // runGraph reserves frontier growth per neighbor list. Prepare the two
        // remaining mutable stores before it lends the request work counter.
        state.seen.prepare(bounded) catch |err| {
            if (budget.limited and err == error.OutOfMemory) return error.QueryTooComplex;
            return err;
        };
        const retained_capacity = @min(@as(usize, state.field.count), @as(usize, state.limit));
        state.retained.items.ensureTotalCapacity(bounded, @min(retained_capacity, state.ef) + 1) catch |err| {
            if (budget.limited and err == error.OutOfMemory) return error.QueryTooComplex;
            return err;
        };
    }
    var limited = false;
    runGraph(&state) catch |err| switch (err) {
        error.VisitLimit => limited = true,
        error.OutOfMemory => {
            if (budget.limited) return error.QueryTooComplex;
            return err;
        },
        else => return err,
    };
    const output = bounded.dupe(Candidate, state.retained.items.items) catch |err| {
        if (budget.limited) return error.QueryTooComplex;
        return err;
    };
    return .{ .candidates = output, .evaluations = state.distance_evaluations, .limit_reached = limited, .visited_nodes = state.seen.count() };
}


test {
    _ = @import("hnsw_test.zig");
}
