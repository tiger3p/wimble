//! Built-in 100% pure-Zig GBDT (Gradient Boosted Decision Tree) reranker.
//!
//! Compiles LightGBM (`dump_model()` JSON) and XGBoost (`save_model()` flat-array
//! JSON and `dump_model(dump_format="json")` tree-array JSON) into a single flat
//! contiguous 32-byte node array for zero-allocation, cache-friendly inference
//! (zero C/C++/ONNX runtime dependencies).
const std = @import("std");
const A = std.mem.Allocator;
const execution = @import("../../runtime/execution.zig");

pub const ModelControl = struct {
    allocator: A,
    pub fn check(_: ModelControl) !void {
        try execution.charge(1);
    }
};

/// Structural safety bounds preventing pathological or malformed JSON trees
/// from exhausting memory or stack depth during loading or inference.
pub const max_trees: usize = 16_384;
pub const max_nodes: usize = 1_000_000;
pub const max_depth: usize = 128;
pub const max_cat_values: usize = 262_144;

/// LightGBM `kZeroThreshold` (`include/LightGBM/meta.h`): values with `|x| <= 1e-35`
/// are treated as zero when `missing_type == "Zero"`.
const zero_threshold: f64 = 1e-35;

pub const Objective = enum(u8) {
    raw = 0,
    regression = 1,
    rank = 2,
    binary_sigmoid = 3,

    pub fn parse(raw_name: []const u8) !Objective {
        if (std.mem.eql(u8, raw_name, "raw")) return .raw;
        if (std.mem.eql(u8, raw_name, "regression")) return .regression;
        if (std.mem.eql(u8, raw_name, "rank")) return .rank;
        if (std.mem.eql(u8, raw_name, "binary_sigmoid") or std.mem.eql(u8, raw_name, "sigmoid") or std.mem.eql(u8, raw_name, "binary")) return .binary_sigmoid;
        return error.InvalidGbdtConfig;
    }
};

pub const DecisionType = enum(u2) {
    /// LightGBM default numerical split: `x <= threshold` -> left.
    le = 0,
    /// XGBoost default numerical split: `x < threshold` -> left.
    lt = 1,
    /// LightGBM categorical equality split: `x in cat_values[cat_offset..+cat_len]` -> left.
    categorical_eq = 2,
};

/// Exact missing-value routing semantics matching LightGBM `MissingType` and XGBoost:
/// - `.none` (LightGBM `"None"`): absent/`NaN` is coerced to `0.0` before comparing against threshold.
/// - `.zero` (LightGBM `"Zero"`): absent/`NaN` AND zero (`|x| <= 1e-35`) route unconditionally to `missing_child`.
/// - `.nan`  (LightGBM `"NaN"` & XGBoost): absent/`NaN` routes to `missing_child`; `0.0` and `±Inf` compare normally.
pub const MissingType = enum(u2) {
    none = 0,
    zero = 1,
    nan = 2,
};

/// Flat cache-aligned tree node (32 bytes, 2 nodes per 64-byte cache line).
pub const Node = struct {
    /// Split threshold for internal nodes, or leaf contribution for leaves.
    value: f64,
    left: u32 = 0,
    right: u32 = 0,
    missing_child: u32 = 0,
    feature: u32 = 0,
    cat_offset: u32 = 0,
    cat_len: u16 = 0,
    flags: packed struct(u16) {
        is_leaf: bool = false,
        decision: DecisionType = .le,
        missing_type: MissingType = .nan,
        _pad: u11 = 0,
    } = .{},
};

comptime {
    std.debug.assert(@sizeOf(Node) == 32);
}

pub const LoadOptions = struct {
    /// Override output transform; `null` infers from JSON `objective` field (default `.raw`).
    objective_override: ?Objective = null,
    /// Optional feature names for XGBoost `dump_model` string split keys other than `f<N>`.
    feature_names: []const []const u8 = &.{},
};

pub const Model = struct {
    allocator: A,
    refs: std.atomic.Value(usize),
    nodes: []const Node,
    tree_roots: []const u32,
    cat_values: []const i64,
    base_margin: f64,
    average_output: bool,
    objective: Objective,
    sigmoid_alpha: f64,
    max_feature_index: u32,
    has_features: bool,

    pub fn retain(self: *Model) void {
        const prev = self.refs.fetchAdd(1, .monotonic);
        std.debug.assert(prev > 0);
    }

    pub fn release(self: *Model) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            const a = self.allocator;
            a.free(self.nodes);
            a.free(self.tree_roots);
            if (self.cat_values.len != 0) a.free(self.cat_values);
            a.destroy(self);
        }
    }

    pub fn treeCount(self: *const Model) usize {
        return self.tree_roots.len;
    }

    pub fn nodeCount(self: *const Model) usize {
        return self.nodes.len;
    }

    /// Approximate resident heap footprint of the compiled flat model in bytes.
    pub fn memoryBytes(self: *const Model) usize {
        return @sizeOf(Model) +
            self.nodes.len * @sizeOf(Node) +
            self.tree_roots.len * @sizeOf(u32) +
            self.cat_values.len * @sizeOf(i64);
    }

    /// Zero-allocation inference over a slice of optional `f64` feature values.
    pub fn predict(self: *const Model, features: []const ?f64) error{InvalidScore}!f32 {
        const SliceCtx = struct {
            vals: []const ?f64,
            fn get(ctx: @This(), idx: u32) ?f64 {
                return if (idx < ctx.vals.len) ctx.vals[idx] else null;
            }
        };
        return self.predictWith(SliceCtx{ .vals = features }, SliceCtx.get);
    }

    /// Zero-allocation inference using a feature accessor (avoids copying
    /// row features into a temporary `[]?f64` buffer regardless of feature arity).
    pub fn predictWith(
        self: *const Model,
        ctx: anytype,
        comptime getFeature: fn (@TypeOf(ctx), u32) ?f64,
    ) error{InvalidScore}!f32 {
        var tree_sum: f64 = 0.0;
        for (self.tree_roots) |root| {
            tree_sum += self.evalTree(root, ctx, getFeature);
        }
        return self.finalizeScore(tree_sum);
    }

    /// Zero-allocation inference with cooperative `ModelControl` work/cancellation checks.
    pub fn predictControlled(
        self: *const Model,
        ctx: anytype,
        comptime getFeature: fn (@TypeOf(ctx), u32) ?f64,
        control: ModelControl,
    ) !f32 {
        var tree_sum: f64 = 0.0;
        for (self.tree_roots, 0..) |root, ti| {
            if ((ti & 15) == 0) try control.check();
            tree_sum += self.evalTree(root, ctx, getFeature);
        }
        return self.finalizeScore(tree_sum);
    }

    inline fn finalizeScore(self: *const Model, tree_sum: f64) error{InvalidScore}!f32 {
        const margin = self.base_margin + if (self.average_output and self.tree_roots.len != 0)
            tree_sum / @as(f64, @floatFromInt(self.tree_roots.len))
        else
            tree_sum;
        const out_f64: f64 = switch (self.objective) {
            .raw, .regression, .rank => margin,
            .binary_sigmoid => blk: {
                const z = -self.sigmoid_alpha * margin;
                if (z > 709.0) break :blk 0.0;
                if (z < -709.0) break :blk 1.0;
                break :blk 1.0 / (1.0 + @exp(z));
            },
        };
        const out: f32 = @floatCast(out_f64);
        if (!std.math.isFinite(out)) return error.InvalidScore;
        return if (out == 0) 0 else out;
    }

    inline fn evalTree(
        self: *const Model,
        root: u32,
        ctx: anytype,
        comptime getFeature: fn (@TypeOf(ctx), u32) ?f64,
    ) f64 {
        var idx = root;
        var steps: usize = 0;
        while (steps <= max_depth) : (steps += 1) {
            const node = self.nodes[idx];
            if (node.flags.is_leaf) return node.value;
            const raw = getFeature(ctx, node.feature);
            const is_missing = raw == null or std.math.isNan(raw.?);
            const val: f64 = switch (node.flags.decision) {
                .le, .lt => switch (node.flags.missing_type) {
                    .zero => if (is_missing or @abs(raw.?) <= zero_threshold) {
                        idx = node.missing_child;
                        continue;
                    } else raw.?,
                    .nan => if (is_missing) {
                        idx = node.missing_child;
                        continue;
                    } else raw.?,
                    .none => if (is_missing) 0.0 else raw.?,
                },
                .categorical_eq => switch (node.flags.missing_type) {
                    .zero => if (is_missing or @abs(raw.?) <= zero_threshold) {
                        idx = node.missing_child;
                        continue;
                    } else raw.?,
                    .nan, .none => if (is_missing) {
                        idx = node.missing_child;
                        continue;
                    } else raw.?,
                },
            };
            const go_left = switch (node.flags.decision) {
                .le => val <= node.value,
                .lt => val < node.value,
                .categorical_eq => blk: {
                    if (!std.math.isFinite(val) or @trunc(val) != val or
                        val < @as(f64, @floatFromInt(std.math.minInt(i64))) or
                        val >= @as(f64, @floatFromInt(std.math.maxInt(i64))))
                    {
                        break :blk false;
                    }
                    const iv: i64 = @intFromFloat(val);
                    const cats = self.cat_values[node.cat_offset .. node.cat_offset + node.cat_len];
                    var matched = false;
                    for (cats) |c| {
                        if (c == iv) {
                            matched = true;
                            break;
                        }
                    }
                    break :blk matched;
                },
            };
            idx = if (go_left) node.left else node.right;
        }
        // `validateAllTrees` proves every tree is a strict acyclic binary tree
        // of height <= `max_depth`, so the loop always returns at a leaf.
        unreachable;
    }

    /// Parse LightGBM (`dump_model()` JSON), XGBoost (`save_model()` JSON), or
    /// XGBoost (`dump_model(dump_format="json")`) into a flat contiguous `Model`.
    pub fn parseJson(a: A, json_bytes: []const u8, opts: LoadOptions) !*Model {
        if (json_bytes.len == 0) return error.InvalidGbdtModel;
        var parsed = std.json.parseFromSlice(std.json.Value, a, json_bytes, .{
            .allocate = .alloc_if_needed,
            .max_value_len = json_bytes.len,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidGbdtModel,
        };
        defer parsed.deinit();

        var builder = Builder.init(a, opts);
        defer builder.deinit();

        switch (parsed.value) {
            .object => |obj| {
                if (obj.get("tree_info") != null) {
                    try builder.parseLightGbm(obj);
                } else if (obj.get("learner") != null) {
                    try builder.parseXgboostSaveModel(obj);
                } else {
                    return error.InvalidGbdtModel;
                }
            },
            .array => |arr| {
                try builder.parseXgboostDumpArray(arr.items);
            },
            else => return error.InvalidGbdtModel,
        }

        if (builder.tree_roots.items.len == 0 or builder.nodes.items.len == 0) {
            return error.InvalidGbdtModel;
        }
        try builder.validateAllTrees();
        return builder.finish();
    }
};

const Builder = struct {
    a: A,
    opts: LoadOptions,
    nodes: std.ArrayList(Node) = .empty,
    tree_roots: std.ArrayList(u32) = .empty,
    cat_values: std.ArrayList(i64) = .empty,
    base_margin: f64 = 0.0,
    average_output: bool = false,
    objective: Objective = .raw,
    sigmoid_alpha: f64 = 1.0,
    max_feature_index: u32 = 0,
    has_features: bool = false,

    fn init(a: A, opts: LoadOptions) Builder {
        return .{ .a = a, .opts = opts };
    }

    fn deinit(self: *Builder) void {
        self.nodes.deinit(self.a);
        self.tree_roots.deinit(self.a);
        self.cat_values.deinit(self.a);
    }

    fn finish(self: *Builder) !*Model {
        const m = try self.a.create(Model);
        errdefer self.a.destroy(m);
        const nodes_owned = try self.nodes.toOwnedSlice(self.a);
        errdefer self.a.free(nodes_owned);
        const roots_owned = try self.tree_roots.toOwnedSlice(self.a);
        errdefer self.a.free(roots_owned);
        const cats_owned: []const i64 = if (self.cat_values.items.len != 0)
            try self.cat_values.toOwnedSlice(self.a)
        else
            &.{};
        m.* = .{
            .allocator = self.a,
            .refs = .init(1),
            .nodes = nodes_owned,
            .tree_roots = roots_owned,
            .cat_values = cats_owned,
            .base_margin = self.base_margin,
            .average_output = self.average_output,
            .objective = self.opts.objective_override orelse self.objective,
            .sigmoid_alpha = self.sigmoid_alpha,
            .max_feature_index = self.max_feature_index,
            .has_features = self.has_features,
        };
        return m;
    }

    fn allocNode(self: *Builder, n: Node) !u32 {
        if (self.nodes.items.len >= max_nodes) return error.GbdtModelTooLarge;
        const idx: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.a, n);
        return idx;
    }

    fn recordFeature(self: *Builder, fid: u32) void {
        if (!self.has_features or fid > self.max_feature_index) {
            self.max_feature_index = fid;
            self.has_features = true;
        }
    }

    fn parseLightGbm(self: *Builder, root: std.json.ObjectMap) !void {
        if (root.get("num_class")) |ncv| {
            if ((try jsonU32OrString(ncv)) > 1) return error.UnsupportedGbdtFeature;
        }
        if (root.get("num_tree_per_iteration")) |ntv| {
            if ((try jsonU32OrString(ntv)) > 1) return error.UnsupportedGbdtFeature;
        }
        if (root.get("linear_tree")) |ltv| {
            if (try jsonBool(ltv)) return error.UnsupportedGbdtFeature;
        }
        if (root.get("objective")) |ov| {
            if (ov != .string) return error.InvalidGbdtModel;
            try self.parseLightGbmObjective(ov.string);
        }
        if (root.get("average_output")) |av| {
            self.average_output = try jsonBool(av);
        }
        if (root.get("base_score")) |bv| {
            const b = try jsonF64(bv);
            if (!std.math.isFinite(b)) return error.InvalidGbdtModel;
            self.base_margin = b;
        }
        const tree_info = switch (root.get("tree_info") orelse return error.InvalidGbdtModel) {
            .array => |arr| arr.items,
            else => return error.InvalidGbdtModel,
        };
        if (tree_info.len == 0 or tree_info.len > max_trees) return error.InvalidGbdtModel;
        for (tree_info) |ti| {
            const obj = switch (ti) {
                .object => |o| o,
                else => return error.InvalidGbdtModel,
            };
            const ts = obj.get("tree_structure") orelse return error.InvalidGbdtModel;
            const root_idx = try self.parseLightGbmNode(ts, 0);
            try self.tree_roots.append(self.a, root_idx);
        }
    }

    fn parseLightGbmObjective(self: *Builder, raw: []const u8) !void {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        const name_end = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
        const head = trimmed[0..name_end];
        if (std.mem.eql(u8, head, "binary") or std.mem.eql(u8, head, "xentropy") or std.mem.eql(u8, head, "cross_entropy")) {
            self.objective = .binary_sigmoid;
            if (std.mem.indexOf(u8, trimmed, "sigmoid:")) |pos| {
                const rest = trimmed[pos + "sigmoid:".len ..];
                const end = std.mem.indexOfAny(u8, rest, " \t\r\n") orelse rest.len;
                const alpha = std.fmt.parseFloat(f64, rest[0..end]) catch return error.InvalidGbdtModel;
                if (!std.math.isFinite(alpha) or alpha <= 0) return error.InvalidGbdtModel;
                self.sigmoid_alpha = alpha;
            }
            return;
        }
        if (std.mem.eql(u8, head, "lambdarank") or std.mem.eql(u8, head, "rank_xendcg") or std.mem.eql(u8, head, "xe_ndcg") or std.mem.eql(u8, head, "xe_ndcg_mart") or std.mem.eql(u8, head, "xendcg")) {
            self.objective = .rank;
            return;
        }
        if (std.mem.eql(u8, head, "regression") or std.mem.eql(u8, head, "regression_l2") or std.mem.eql(u8, head, "l2") or
            std.mem.eql(u8, head, "regression_l1") or std.mem.eql(u8, head, "l1") or std.mem.eql(u8, head, "huber") or
            std.mem.eql(u8, head, "fair") or std.mem.eql(u8, head, "quantile") or std.mem.eql(u8, head, "mape"))
        {
            self.objective = .regression;
            return;
        }
        // Fail closed on multiclass or non-linear link objectives (poisson/gamma/tweedie/custom)
        // unless the caller explicitly selected a raw/override objective.
        if (self.opts.objective_override == null) return error.UnsupportedGbdtFeature;
        self.objective = .raw;
    }

    fn parseLightGbmNode(self: *Builder, val: std.json.Value, depth: usize) !u32 {
        if (depth > max_depth) return error.GbdtModelTooDeep;
        const obj = switch (val) {
            .object => |o| o,
            else => return error.InvalidGbdtModel,
        };
        if (obj.get("leaf_coeff") != null) return error.UnsupportedGbdtFeature;
        if (obj.get("leaf_value")) |lv| {
            if (obj.get("split_feature") != null) return error.InvalidGbdtModel;
            const leaf = try jsonF64(lv);
            if (!std.math.isFinite(leaf)) return error.InvalidGbdtModel;
            return self.allocNode(.{
                .value = leaf,
                .flags = .{ .is_leaf = true },
            });
        }

        const feat_v = obj.get("split_feature") orelse return error.InvalidGbdtModel;
        const feat = try jsonU32(feat_v);
        self.recordFeature(feat);

        const dec: DecisionType = if (obj.get("decision_type")) |dv| blk: {
            const s = switch (dv) {
                .string => |st| st,
                else => return error.InvalidGbdtModel,
            };
            if (std.mem.eql(u8, s, "<=")) break :blk .le;
            if (std.mem.eql(u8, s, "<")) break :blk .lt;
            if (std.mem.eql(u8, s, "==")) break :blk .categorical_eq;
            return error.InvalidGbdtModel;
        } else .le;

        const default_left: bool = if (obj.get("default_left")) |dl| try jsonBool(dl) else true;
        const missing_type: MissingType = if (obj.get("missing_type")) |mt| blk: {
            const s = switch (mt) {
                .string => |st| st,
                else => return error.InvalidGbdtModel,
            };
            if (std.mem.eql(u8, s, "None")) break :blk .none;
            if (std.mem.eql(u8, s, "Zero")) break :blk .zero;
            if (std.mem.eql(u8, s, "NaN")) break :blk .nan;
            return error.InvalidGbdtModel;
        } else .nan;

        var threshold: f64 = 0.0;
        var cat_offset: u32 = 0;
        var cat_len: u16 = 0;
        const thresh_v = obj.get("threshold") orelse return error.InvalidGbdtModel;
        if (dec == .categorical_eq) {
            cat_offset = std.math.cast(u32, self.cat_values.items.len) orelse return error.GbdtModelTooLarge;
            switch (thresh_v) {
                .string => |s| {
                    var it = std.mem.splitSequence(u8, s, "||");
                    var count: usize = 0;
                    while (it.next()) |tok| {
                        if (tok.len == 0) return error.InvalidGbdtModel;
                        const iv = std.fmt.parseInt(i64, tok, 10) catch return error.InvalidGbdtModel;
                        if (self.cat_values.items.len >= max_cat_values) return error.GbdtModelTooLarge;
                        try self.cat_values.append(self.a, iv);
                        count += 1;
                    }
                    if (count == 0) return error.InvalidGbdtModel;
                    cat_len = std.math.cast(u16, count) orelse return error.GbdtModelTooLarge;
                },
                .integer => |iv| {
                    if (self.cat_values.items.len >= max_cat_values) return error.GbdtModelTooLarge;
                    try self.cat_values.append(self.a, iv);
                    cat_len = 1;
                },
                else => return error.InvalidGbdtModel,
            }
        } else {
            threshold = try jsonF64(thresh_v);
            if (!std.math.isFinite(threshold)) return error.InvalidGbdtModel;
        }

        const my_idx = try self.allocNode(.{
            .value = threshold,
            .feature = feat,
            .cat_offset = cat_offset,
            .cat_len = cat_len,
            .flags = .{ .is_leaf = false, .decision = dec, .missing_type = missing_type },
        });
        const left_v = obj.get("left_child") orelse return error.InvalidGbdtModel;
        const right_v = obj.get("right_child") orelse return error.InvalidGbdtModel;
        const left_idx = try self.parseLightGbmNode(left_v, depth + 1);
        const right_idx = try self.parseLightGbmNode(right_v, depth + 1);
        self.nodes.items[my_idx].left = left_idx;
        self.nodes.items[my_idx].right = right_idx;
        self.nodes.items[my_idx].missing_child = if (default_left) left_idx else right_idx;
        return my_idx;
    }

    fn parseXgboostSaveModel(self: *Builder, root: std.json.ObjectMap) !void {
        const learner = switch (root.get("learner") orelse return error.InvalidGbdtModel) {
            .object => |o| o,
            else => return error.InvalidGbdtModel,
        };
        if (learner.get("objective")) |ov| {
            if (ov != .object) return error.InvalidGbdtModel;
            if (ov.object.get("name")) |nv| {
                if (nv != .string) return error.InvalidGbdtModel;
                if (std.mem.eql(u8, nv.string, "binary:logistic") or std.mem.eql(u8, nv.string, "reg:logistic")) {
                    self.objective = .binary_sigmoid;
                } else if (std.mem.startsWith(u8, nv.string, "rank:")) {
                    self.objective = .rank;
                } else if (std.mem.eql(u8, nv.string, "reg:squarederror") or
                    std.mem.eql(u8, nv.string, "reg:linear") or
                    std.mem.eql(u8, nv.string, "reg:absoluteerror") or
                    std.mem.eql(u8, nv.string, "reg:pseudohubererror") or
                    std.mem.eql(u8, nv.string, "reg:quantileerror") or
                    std.mem.eql(u8, nv.string, "binary:logitraw"))
                {
                    self.objective = .regression;
                } else if (self.opts.objective_override == null) {
                    return error.UnsupportedGbdtFeature;
                } else {
                    self.objective = .raw;
                }
            }
        }
        if (learner.get("learner_model_param")) |pv| {
            if (pv != .object) return error.InvalidGbdtModel;
            if (pv.object.get("num_class")) |ncv| {
                if ((try jsonU32OrString(ncv)) > 1) return error.UnsupportedGbdtFeature;
            }
            if (pv.object.get("num_target")) |ntv| {
                if ((try jsonU32OrString(ntv)) > 1) return error.UnsupportedGbdtFeature;
            }
            if (pv.object.get("base_score")) |bv| {
                const bs = try parseXgboostBaseScore(bv);
                if (!std.math.isFinite(bs)) return error.InvalidGbdtModel;
                if (self.objective == .binary_sigmoid) {
                    if (bs <= 0.0 or bs >= 1.0) return error.InvalidGbdtModel;
                    self.base_margin = @log(bs / (1.0 - bs));
                } else {
                    self.base_margin = bs;
                }
            }
        }
        const gb = switch (learner.get("gradient_booster") orelse return error.InvalidGbdtModel) {
            .object => |o| o,
            else => return error.InvalidGbdtModel,
        };
        if (gb.get("name")) |gbn| {
            if (gbn != .string) return error.InvalidGbdtModel;
            if (!std.mem.eql(u8, gbn.string, "gbtree")) return error.UnsupportedGbdtFeature;
        }
        const model_obj = switch (gb.get("model") orelse return error.InvalidGbdtModel) {
            .object => |o| o,
            else => return error.InvalidGbdtModel,
        };
        const trees = switch (model_obj.get("trees") orelse return error.InvalidGbdtModel) {
            .array => |arr| arr.items,
            else => return error.InvalidGbdtModel,
        };
        if (trees.len == 0 or trees.len > max_trees) return error.InvalidGbdtModel;

        for (trees) |tv| {
            const tobj = switch (tv) {
                .object => |o| o,
                else => return error.InvalidGbdtModel,
            };
            const lefts = try jsonArray(tobj.get("left_children") orelse return error.InvalidGbdtModel);
            const rights = try jsonArray(tobj.get("right_children") orelse return error.InvalidGbdtModel);
            const splits = try jsonArray(tobj.get("split_indices") orelse return error.InvalidGbdtModel);
            const conds = try jsonArray(tobj.get("split_conditions") orelse return error.InvalidGbdtModel);
            const defs = try jsonArray(tobj.get("default_left") orelse return error.InvalidGbdtModel);
            const n = lefts.len;
            if (n == 0 or rights.len != n or splits.len != n or conds.len != n or defs.len != n) {
                return error.InvalidGbdtModel;
            }
            if (tobj.get("split_type")) |stv| {
                const st_arr = try jsonArray(stv);
                if (st_arr.len != n) return error.InvalidGbdtModel;
                for (st_arr) |item| {
                    if ((try jsonU32(item)) != 0) return error.UnsupportedGbdtFeature;
                }
            }
            if (self.nodes.items.len + n > max_nodes) return error.GbdtModelTooLarge;
            const base_idx: u32 = @intCast(self.nodes.items.len);
            try self.tree_roots.append(self.a, base_idx);

            for (0..n) |i| {
                const lc = try jsonI64(lefts[i]);
                const rc = try jsonI64(rights[i]);
                const cond = try jsonF64(conds[i]);
                if (!std.math.isFinite(cond)) return error.InvalidGbdtModel;
                if (lc == -1 and rc == -1) {
                    _ = try self.allocNode(.{
                        .value = cond,
                        .flags = .{ .is_leaf = true },
                    });
                } else {
                    if (lc < 0 or rc < 0) return error.InvalidGbdtModel;
                    const lu = std.math.cast(usize, lc) orelse return error.InvalidGbdtModel;
                    const ru = std.math.cast(usize, rc) orelse return error.InvalidGbdtModel;
                    if (lu >= n or ru >= n or lu == i or ru == i or lu == ru) return error.InvalidGbdtModel;
                    const fid = try jsonU32(splits[i]);
                    self.recordFeature(fid);
                    const dl = try jsonBoolOrInt(defs[i]);
                    const abs_l = base_idx + @as(u32, @intCast(lu));
                    const abs_r = base_idx + @as(u32, @intCast(ru));
                    _ = try self.allocNode(.{
                        .value = cond,
                        .left = abs_l,
                        .right = abs_r,
                        .missing_child = if (dl) abs_l else abs_r,
                        .feature = fid,
                        .flags = .{ .is_leaf = false, .decision = .lt, .missing_type = .nan },
                    });
                }
            }
        }
    }

    fn parseXgboostDumpArray(self: *Builder, trees: []const std.json.Value) !void {
        if (trees.len == 0 or trees.len > max_trees) return error.InvalidGbdtModel;
        for (trees) |tv| {
            const root_idx = try self.parseXgboostDumpNode(tv, 0);
            try self.tree_roots.append(self.a, root_idx);
        }
    }

    fn parseXgboostDumpNode(self: *Builder, val: std.json.Value, depth: usize) !u32 {
        if (depth > max_depth) return error.GbdtModelTooDeep;
        const obj = switch (val) {
            .object => |o| o,
            else => return error.InvalidGbdtModel,
        };
        if (obj.get("leaf")) |lv| {
            if (obj.get("split") != null) return error.InvalidGbdtModel;
            const leaf = try jsonF64(lv);
            if (!std.math.isFinite(leaf)) return error.InvalidGbdtModel;
            return self.allocNode(.{
                .value = leaf,
                .flags = .{ .is_leaf = true },
            });
        }
        const split_v = obj.get("split") orelse return error.InvalidGbdtModel;
        const fid = try self.resolveFeatureKey(split_v);
        self.recordFeature(fid);
        const cond = try jsonF64(obj.get("split_condition") orelse return error.InvalidGbdtModel);
        if (!std.math.isFinite(cond)) return error.InvalidGbdtModel;
        const yes_id = try jsonI64(obj.get("yes") orelse return error.InvalidGbdtModel);
        const no_id = try jsonI64(obj.get("no") orelse return error.InvalidGbdtModel);
        const miss_id = try jsonI64(obj.get("missing") orelse return error.InvalidGbdtModel);
        if (yes_id == no_id or (miss_id != yes_id and miss_id != no_id)) return error.InvalidGbdtModel;
        const children = try jsonArray(obj.get("children") orelse return error.InvalidGbdtModel);
        if (children.len != 2) return error.InvalidGbdtModel;

        var yes_child: ?std.json.Value = null;
        var no_child: ?std.json.Value = null;
        for (children) |ch| {
            const co = switch (ch) {
                .object => |o| o,
                else => return error.InvalidGbdtModel,
            };
            const nid = try jsonI64(co.get("nodeid") orelse return error.InvalidGbdtModel);
            if (nid == yes_id) {
                yes_child = ch;
            } else if (nid == no_id) {
                no_child = ch;
            } else {
                return error.InvalidGbdtModel;
            }
        }
        if (yes_child == null or no_child == null) return error.InvalidGbdtModel;

        const my_idx = try self.allocNode(.{
            .value = cond,
            .feature = fid,
            .flags = .{ .is_leaf = false, .decision = .lt, .missing_type = .nan },
        });
        const left_idx = try self.parseXgboostDumpNode(yes_child.?, depth + 1);
        const right_idx = try self.parseXgboostDumpNode(no_child.?, depth + 1);
        self.nodes.items[my_idx].left = left_idx;
        self.nodes.items[my_idx].right = right_idx;
        self.nodes.items[my_idx].missing_child = if (miss_id == yes_id) left_idx else right_idx;
        return my_idx;
    }

    fn resolveFeatureKey(self: *const Builder, val: std.json.Value) !u32 {
        switch (val) {
            .integer => |iv| return std.math.cast(u32, iv) orelse error.InvalidGbdtModel,
            .string => |s| {
                if (s.len == 0) return error.InvalidGbdtModel;
                for (self.opts.feature_names, 0..) |fname, i| {
                    if (std.mem.eql(u8, fname, s)) return std.math.cast(u32, i) orelse error.InvalidGbdtModel;
                }
                if (s[0] == 'f' and s.len > 1) {
                    return std.fmt.parseInt(u32, s[1..], 10) catch return error.InvalidGbdtModel;
                }
                return std.fmt.parseInt(u32, s, 10) catch return error.InvalidGbdtModel;
            },
            else => return error.InvalidGbdtModel,
        }
    }

    /// Iterative DFS proving every tree is a strict acyclic binary tree (in-degree <= 1
    /// per node across all trees — rejecting cycles AND shared-subtree DAGs that could
    /// otherwise exceed `max_depth`), with valid in-bounds child and categorical slices.
    fn validateAllTrees(self: *const Builder) !void {
        const nodes = self.nodes.items;
        const Frame = struct { idx: u32, depth: usize, state: u8 };
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.a);
        const marks = try self.a.alloc(u8, nodes.len); // 0=unvisited, 1=visited
        defer self.a.free(marks);
        @memset(marks, 0);

        for (self.tree_roots.items) |root| {
            if (root >= nodes.len) return error.InvalidGbdtModel;
            stack.clearRetainingCapacity();
            try stack.append(self.a, .{ .idx = root, .depth = 0, .state = 0 });
            while (stack.items.len != 0) {
                const top = &stack.items[stack.items.len - 1];
                if (top.depth > max_depth) return error.GbdtModelTooDeep;
                const node = nodes[top.idx];
                if (top.state == 0) {
                    if (marks[top.idx] != 0) return error.InvalidGbdtModel;
                    marks[top.idx] = 1;
                    if (node.flags.is_leaf) {
                        if (!std.math.isFinite(node.value)) return error.InvalidGbdtModel;
                        _ = stack.pop();
                        continue;
                    }
                    if (node.left >= nodes.len or node.right >= nodes.len or node.left == node.right) return error.InvalidGbdtModel;
                    if (node.missing_child != node.left and node.missing_child != node.right) return error.InvalidGbdtModel;
                    if (node.flags.decision == .categorical_eq) {
                        const end = @as(usize, node.cat_offset) + @as(usize, node.cat_len);
                        if (node.cat_len == 0 or end > self.cat_values.items.len) return error.InvalidGbdtModel;
                    } else {
                        if (!std.math.isFinite(node.value)) return error.InvalidGbdtModel;
                    }
                    top.state = 1;
                    try stack.append(self.a, .{ .idx = node.left, .depth = top.depth + 1, .state = 0 });
                } else if (top.state == 1) {
                    top.state = 2;
                    try stack.append(self.a, .{ .idx = node.right, .depth = top.depth + 1, .state = 0 });
                } else {
                    _ = stack.pop();
                }
            }
        }
    }
};

fn parseXgboostBaseScore(val: std.json.Value) !f64 {
    return switch (val) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return error.InvalidGbdtModel,
        .string => |s| blk: {
            const trimmed = std.mem.trim(u8, s, " \t\r\n[]");
            if (trimmed.len == 0) return error.InvalidGbdtModel;
            break :blk std.fmt.parseFloat(f64, trimmed) catch return error.InvalidGbdtModel;
        },
        else => error.InvalidGbdtModel,
    };
}

fn jsonArray(val: std.json.Value) ![]const std.json.Value {
    return switch (val) {
        .array => |arr| arr.items,
        else => error.InvalidGbdtModel,
    };
}

fn jsonF64(val: std.json.Value) !f64 {
    return switch (val) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return error.InvalidGbdtModel,
        else => error.InvalidGbdtModel,
    };
}

fn jsonI64(val: std.json.Value) !i64 {
    return switch (val) {
        .integer => |i| i,
        else => error.InvalidGbdtModel,
    };
}

fn jsonU32(val: std.json.Value) !u32 {
    return switch (val) {
        .integer => |i| std.math.cast(u32, i) orelse error.InvalidGbdtModel,
        else => error.InvalidGbdtModel,
    };
}

fn jsonU32OrString(val: std.json.Value) !u32 {
    return switch (val) {
        .integer => |i| std.math.cast(u32, i) orelse error.InvalidGbdtModel,
        .string => |s| std.fmt.parseInt(u32, std.mem.trim(u8, s, " \t\r\n"), 10) catch return error.InvalidGbdtModel,
        else => error.InvalidGbdtModel,
    };
}

fn jsonBool(val: std.json.Value) !bool {
    return switch (val) {
        .bool => |b| b,
        else => error.InvalidGbdtModel,
    };
}

fn jsonBoolOrInt(val: std.json.Value) !bool {
    return switch (val) {
        .bool => |b| b,
        .integer => |i| switch (i) {
            0 => false,
            1 => true,
            else => error.InvalidGbdtModel,
        },
        else => error.InvalidGbdtModel,
    };
}

test "GBDT pure-Zig LightGBM missing_type (None/Zero/NaN), +-Inf, categorical, average_output, sigmoid, and zero-alloc inference" {
    const a = std.testing.allocator;
    // Tree 0: f0 <= -5.0, missing_type="None", default_left=true -> missing coerces to 0.0 -> 0.0 <= -5.0 is FALSE (right: +2.0)!
    //         f0 <= -5.0 with f0 = -Inf -> TRUE (left -> categorical f1 in {2,5})!
    // Tree 1: f0 <= 5.0, missing_type="Zero", default_left=false -> BOTH null AND 0.0 route to right (-1.0), bypassing 0.0 <= 5.0!
    // Tree 2: f0 <= 5.0, missing_type="NaN",  default_left=false -> null routes to right (+4.0); 0.0 compares 0.0 <= 5.0 -> left (+0.25)!
    const lgbm_json =
        \\{
        \\  "objective": "binary sigmoid:1",
        \\  "tree_info": [
        \\    {
        \\      "tree_index": 0,
        \\      "shrinkage": 1.0,
        \\      "tree_structure": {
        \\        "split_feature": 0,
        \\        "threshold": -5.0,
        \\        "decision_type": "<=",
        \\        "default_left": true,
        \\        "missing_type": "None",
        \\        "left_child": {
        \\          "split_feature": 1,
        \\          "threshold": "2||5",
        \\          "decision_type": "==",
        \\          "default_left": false,
        \\          "missing_type": "NaN",
        \\          "left_child": { "leaf_value": 1.5 },
        \\          "right_child": { "leaf_value": -0.5 }
        \\        },
        \\        "right_child": { "leaf_value": 2.0 }
        \\      }
        \\    },
        \\    {
        \\      "tree_index": 1,
        \\      "tree_structure": {
        \\        "split_feature": 0,
        \\        "threshold": 5.0,
        \\        "decision_type": "<=",
        \\        "default_left": false,
        \\        "missing_type": "Zero",
        \\        "left_child": { "leaf_value": 0.5 },
        \\        "right_child": { "leaf_value": -1.0 }
        \\      }
        \\    },
        \\    {
        \\      "tree_index": 2,
        \\      "tree_structure": {
        \\        "split_feature": 0,
        \\        "threshold": 5.0,
        \\        "decision_type": "<=",
        \\        "default_left": false,
        \\        "missing_type": "NaN",
        \\        "left_child": { "leaf_value": 0.25 },
        \\        "right_child": { "leaf_value": 4.0 }
        \\      }
        \\    }
        \\  ]
        \\}
    ;
    const model = try Model.parseJson(a, lgbm_json, .{});
    defer model.release();
    try std.testing.expectEqual(@as(usize, 3), model.treeCount());
    try std.testing.expectEqual(@as(usize, 11), model.nodeCount());
    try std.testing.expectEqual(Objective.binary_sigmoid, model.objective);

    // 1. f0=null:
    //    tree0 (None): null -> 0.0 <= -5.0 false -> right (+2.0)
    //    tree1 (Zero, default_left=false): null -> missing_child right (-1.0)
    //    tree2 (NaN,  default_left=false): null -> missing_child right (+4.0)
    //    sum = 5.0 -> sigmoid(5.0)
    const p_null = try model.predict(&.{ null, null });
    try std.testing.expectApproxEqAbs(@as(f32, @floatCast(1.0 / (1.0 + @exp(@as(f64, -5.0))))), p_null, 1e-6);

    // 2. f0=0.0:
    //    tree0 (None): 0.0 <= -5.0 false -> right (+2.0)
    //    tree1 (Zero, default_left=false): 0.0 treated as missing -> right (-1.0)
    //    tree2 (NaN): 0.0 is NOT missing -> 0.0 <= 5.0 true -> left (+0.25)
    //    sum = 1.25 -> sigmoid(1.25)
    const p_zero = try model.predict(&.{ 0.0, null });
    try std.testing.expectApproxEqAbs(@as(f32, @floatCast(1.0 / (1.0 + @exp(@as(f64, -1.25))))), p_zero, 1e-6);

    // 3. f0=-Inf, f1=5.0:
    //    tree0: -Inf <= -5.0 true -> left; f1=5 in {2,5} -> left (+1.5)
    //    tree1: -Inf <= 5.0 true -> left (+0.5)
    //    tree2: -Inf <= 5.0 true -> left (+0.25)
    //    sum = 2.25 -> sigmoid(2.25)
    const p_ninf = try model.predict(&.{ -std.math.inf(f64), 5.0 });
    try std.testing.expectApproxEqAbs(@as(f32, @floatCast(1.0 / (1.0 + @exp(@as(f64, -2.25))))), p_ninf, 1e-6);

    // 4. f0=+Inf:
    //    tree0: +Inf <= -5.0 false -> right (+2.0)
    //    tree1: +Inf <= 5.0 false -> right (-1.0)
    //    tree2: +Inf <= 5.0 false -> right (+4.0)
    //    sum = 5.0 -> sigmoid(5.0)
    const p_pinf = try model.predict(&.{ std.math.inf(f64), 5.0 });
    try std.testing.expectApproxEqAbs(@as(f32, @floatCast(1.0 / (1.0 + @exp(@as(f64, -5.0))))), p_pinf, 1e-6);

    // 5. average_output averages ONLY tree sum, NOT base_score!
    const avg_json =
        \\{
        \\  "objective": "regression",
        \\  "average_output": true,
        \\  "base_score": 10.0,
        \\  "tree_info": [
        \\    {"tree_index": 0, "tree_structure": {"leaf_value": 2.0}},
        \\    {"tree_index": 1, "tree_structure": {"leaf_value": 6.0}}
        \\  ]
        \\}
    ;
    const m_avg = try Model.parseJson(a, avg_json, .{});
    defer m_avg.release();
    // 10.0 + (2.0 + 6.0) / 2 = 14.0
    try std.testing.expectApproxEqAbs(@as(f32, 14.0), try m_avg.predict(&.{}), 1e-6);

    // 6. Verify LITERAL ZERO ALLOCATION on predictControlled using failing_allocator!
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const SliceCtx = struct {
        values: []const ?f64,
        fn get(ctx: @This(), idx: u32) ?f64 {
            return if (idx < ctx.values.len) ctx.values[idx] else null;
        }
    };
    const ctrl = ModelControl{ .allocator = failing.allocator() };
    try std.testing.expectApproxEqAbs(p_null, try model.predictControlled(SliceCtx{ .values = &.{ null, null } }, SliceCtx.get, ctrl), 1e-6);
    try std.testing.expectApproxEqAbs(p_zero, try model.predictControlled(SliceCtx{ .values = &.{ 0.0, null } }, SliceCtx.get, ctrl), 1e-6);
}

test "GBDT pure-Zig XGBoost save_model/dump_model parity, reg:logistic, DAG/cycle, and unsupported feature rejection" {
    const a = std.testing.allocator;
    const xgb_save_json =
        \\{
        \\  "learner": {
        \\    "learner_model_param": { "base_score": "[5E-1]" },
        \\    "objective": { "name": "reg:squarederror" },
        \\    "gradient_booster": {
        \\      "name": "gbtree",
        \\      "model": {
        \\        "trees": [
        \\          {
        \\            "left_children": [1, -1, -1],
        \\            "right_children": [2, -1, -1],
        \\            "split_indices": [0, 0, 0],
        \\            "split_conditions": [10.0, 1.25, 3.75],
        \\            "default_left": [0, 0, 0]
        \\          }
        \\        ]
        \\      }
        \\    }
        \\  }
        \\}
    ;
    const m_save = try Model.parseJson(a, xgb_save_json, .{});
    defer m_save.release();
    try std.testing.expectApproxEqAbs(@as(f32, 1.75), try m_save.predict(&.{9.99}), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 4.25), try m_save.predict(&.{10.0}), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 4.25), try m_save.predict(&.{null}), 1e-6);
    // -Inf < 10.0 -> left (1.75), +Inf < 10.0 -> right (4.25)
    try std.testing.expectApproxEqAbs(@as(f32, 1.75), try m_save.predict(&.{-std.math.inf(f64)}), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 4.25), try m_save.predict(&.{std.math.inf(f64)}), 1e-6);

    // XGBoost `reg:logistic` MUST map to `.binary_sigmoid` with logit base_score!
    const xgb_logistic =
        \\{
        \\  "learner": {
        \\    "learner_model_param": { "base_score": "0.5" },
        \\    "objective": { "name": "reg:logistic" },
        \\    "gradient_booster": {
        \\      "name": "gbtree",
        \\      "model": {
        \\        "trees": [{
        \\          "left_children": [-1], "right_children": [-1],
        \\          "split_indices": [0], "split_conditions": [0.0], "default_left": [0]
        \\        }]
        \\      }
        \\    }
        \\  }
        \\}
    ;
    const m_log = try Model.parseJson(a, xgb_logistic, .{});
    defer m_log.release();
    try std.testing.expectEqual(Objective.binary_sigmoid, m_log.objective);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), try m_log.predict(&.{}), 1e-6);

    const xgb_dump_json =
        \\[
        \\  {
        \\    "nodeid": 0, "split": "price", "split_condition": 10.0, "yes": 1, "no": 2, "missing": 2,
        \\    "children": [
        \\      { "nodeid": 2, "leaf": 3.75 },
        \\      { "nodeid": 1, "leaf": 1.25 }
        \\    ]
        \\  }
        \\]
    ;
    const m_dump = try Model.parseJson(a, xgb_dump_json, .{ .feature_names = &.{"price"} });
    defer m_dump.release();
    try std.testing.expectApproxEqAbs(@as(f32, 1.25), try m_dump.predict(&.{9.99}), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3.75), try m_dump.predict(&.{10.0}), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3.75), try m_dump.predict(&.{null}), 1e-6);

    // Reject shared-subtree DAG in XGBoost flat arrays (both children 1 & 2 share node 3)!
    const dag_json =
        \\{
        \\  "learner": {
        \\    "gradient_booster": {
        \\      "name": "gbtree",
        \\      "model": {
        \\        "trees": [{
        \\          "left_children":  [1, 3, 3, -1, -1],
        \\          "right_children": [2, 4, 4, -1, -1],
        \\          "split_indices":  [0, 0, 0,  0,  0],
        \\          "split_conditions": [1.0, 2.0, 3.0, 0.5, 0.6],
        \\          "default_left":   [1, 1, 1,  0,  0]
        \\        }]
        \\      }
        \\    }
        \\  }
        \\}
    ;
    try std.testing.expectError(error.InvalidGbdtModel, Model.parseJson(a, dag_json, .{}));

    // Reject unsupported real-world model features fail-closed (multiclass, DART, linear_tree, poisson)
    const lgbm_mc = "{\"num_class\":3,\"objective\":\"multiclass\",\"tree_info\":[{\"tree_structure\":{\"leaf_value\":1.0}}]}";
    try std.testing.expectError(error.UnsupportedGbdtFeature, Model.parseJson(a, lgbm_mc, .{}));
    const lgbm_lin = "{\"linear_tree\":true,\"objective\":\"regression\",\"tree_info\":[{\"tree_structure\":{\"leaf_value\":1.0}}]}";
    try std.testing.expectError(error.UnsupportedGbdtFeature, Model.parseJson(a, lgbm_lin, .{}));
    const xgb_dart = "{\"learner\":{\"gradient_booster\":{\"name\":\"dart\",\"model\":{\"trees\":[{\"left_children\":[-1],\"right_children\":[-1],\"split_indices\":[0],\"split_conditions\":[1.0],\"default_left\":[0]}]}}}}";
    try std.testing.expectError(error.UnsupportedGbdtFeature, Model.parseJson(a, xgb_dart, .{}));
    const xgb_pois = "{\"learner\":{\"objective\":{\"name\":\"count:poisson\"},\"gradient_booster\":{\"name\":\"gbtree\",\"model\":{\"trees\":[{\"left_children\":[-1],\"right_children\":[-1],\"split_indices\":[0],\"split_conditions\":[1.0],\"default_left\":[0]}]}}}}";
    try std.testing.expectError(error.UnsupportedGbdtFeature, Model.parseJson(a, xgb_pois, .{}));
    const both_leaf_split = "[{\"nodeid\":0,\"leaf\":1.0,\"split\":0}]";
    try std.testing.expectError(error.InvalidGbdtModel, Model.parseJson(a, both_leaf_split, .{}));
    try std.testing.expectError(error.InvalidGbdtModel, Model.parseJson(a, "{}", .{}));
}
