//! Sparse postings, multivector rows and optional compressed navigation values.
//! Original dense values remain in vectors; multivector originals are retained here.
const index_mod = @import("../testing/index.zig");
const formats = @import("../storage/formats.zig");
const rotated = @import("rotated.zig");
const product = @import("product.zig");
const scalar8 = @import("scalar8.zig");
const binary = @import("binary.zig");
const vectors = @import("column.zig");
const contract = @import("search.zig");
const config_mod = @import("config.zig");
const schema_mod = @import("../model/schema.zig");
const execution_mod = @import("../runtime/execution.zig");
const hnsw_mod = @import("hnsw.zig");

// Test-only module dependencies.
const lib_mod = @import("../root.zig");

const std = @import("std");
const TestIndex = index_mod.Index;

const A = std.mem.Allocator;
pub const Kind = config_mod.Kind;
pub const Quantization = config_mod.Quantization;
pub const Datatype = config_mod.Datatype;
const magic: u32 = 0x57565854;
const header_len = 16;
/// A field serializer borrows one canonical row owner. Dense memtables already
/// retain flat values and presence, while sparse/multivector callers retain Inputs.
pub const Rows = union(enum) {
    inputs: []const ?contract.Input,
    dense: struct { values: []const f32, present: []const bool },
    mapped_dense: struct { reader: vectors.Reader, field: vectors.Reader.Field },

    fn count(self: Rows, dimensions: u16) ?usize {
        return switch (self) {
            .inputs => |rows| rows.len,
            .dense => |rows| if (dimensions != 0 and rows.values.len % dimensions == 0 and rows.values.len / dimensions == rows.present.len) rows.present.len else null,
            .mapped_dense => |rows| if (rows.field.dimensions == dimensions) rows.reader.num_docs else null,
        };
    }

    fn inputAt(self: Rows, ordinal: usize) ?contract.Input {
        return switch (self) {
            .inputs => |rows| rows[ordinal],
            .dense, .mapped_dense => unreachable,
        };
    }

    fn denseAt(self: Rows, ordinal: usize, dimensions: u16) !?DenseRow {
        return switch (self) {
            .inputs => |rows| if (rows[ordinal]) |input| switch (input) {
                .dense => |values| .{ .slice = values },
                else => error.InvalidVector,
            } else null,
            .dense => |rows| if (rows.present[ordinal]) .{ .slice = rows.values[ordinal * dimensions ..][0..dimensions] } else null,
            .mapped_dense => |rows| if (rows.reader.present(rows.field, @intCast(ordinal))) .{ .mapped = .{ .reader = rows.reader, .field = rows.field, .doc = @intCast(ordinal) } } else null,
        };
    }
};
pub const Column = struct { field: u16, kind: Kind, dimensions: u16, metric: vectors.Metric, datatype: Datatype = .float32, quantization: Quantization = .none, rows: Rows, hnsw: ?config_mod.Hnsw = null };
pub fn expected(schema: *const schema_mod.Schema) bool {
    for (schema.fields.items) |def| if (def.type == .vector and (def.vector_kind != .dense or def.vector_index.quantization != .none)) return true;
    return false;
}
pub const Posting = struct { dimension: u32, doc: u32, value: f32 };
pub const SparseU8Params = struct {
    minimum: f32,
    step: f32,
};

pub fn navigationRowBytes(quantization: Quantization, dimensions: u16) usize {
    return switch (quantization) {
        .none => 0,
        .scalar8 => scalar8.rowBytes(dimensions),
        .binary => binary.rowBytes(dimensions),
        .product8 => product.rowBytes(dimensions),
        .rotated4 => rotated.rowBytes(dimensions),
    };
}

const DenseRow = union(enum) {
    slice: []const f32,
    mapped: struct { reader: vectors.Reader, field: vectors.Reader.Field, doc: u32 },

    fn count(self: DenseRow) usize {
        return switch (self) {
            .slice => |values| values.len,
            .mapped => |row| row.field.dimensions,
        };
    }

    pub fn component(self: DenseRow, dimension: usize) f32 {
        return switch (self) {
            .slice => |values| values[dimension],
            .mapped => |row| row.reader.value(row.field, row.doc, dimension),
        };
    }
};

fn validateDenseRow(row: DenseRow, dimensions: u16, metric: vectors.Metric, datatype: Datatype) !void {
    if (row.count() != dimensions) return error.InvalidVector;
    var norm: f64 = 0;
    for (0..dimensions) |dimension| {
        const stored = try vectors.storedValue(datatype, row.component(dimension));
        if (metric == .cosine) norm += @as(f64, stored) * stored;
    }
    if (metric == .cosine and norm == 0) return error.InvalidVector;
}

fn appendQuantizedRow(out: *std.ArrayList(u8), a: A, quantization: Quantization, dimensions: u16, metric: vectors.Metric, datatype: Datatype, book: []const f32, row: DenseRow) !void {
    switch (quantization) {
        .none => return error.InvalidVector,
        .scalar8 => try scalar8.appendRow(out, a, datatype, dimensions, row),
        .binary => try binary.appendRow(out, a, datatype, dimensions, row),
        .rotated4 => {
            var list = formats.ListSink{ .list = out, .gpa = a };
            var sink = list.sink();
            try rotated.encode(&sink, dimensions, metric, datatype, row, 0);
        },
        .product8 => {
            var list = formats.ListSink{ .list = out, .gpa = a };
            var sink = list.sink();
            try product.encode(&sink, book, dimensions, metric, datatype, row, 0);
        },
    }
}

fn validateQuantizedRow(quantization: Quantization, dimensions: u16, metric: vectors.Metric, row: []const u8) !void {
    switch (quantization) {
        .none => return error.CorruptFile,
        .product8 => try product.validateRow(row, dimensions),
        .rotated4 => try rotated.validateRow(row, dimensions, metric),
        .scalar8 => try scalar8.validateRow(row, dimensions),
        .binary => try binary.validateRow(row, dimensions),
    }
}

pub const sparse_block_len: usize = 256;

pub fn sparsePostingStride(datatype: Datatype) usize {
    return switch (datatype) {
        .float32 => 8,
        .float16 => 6,
        .uint8 => 5,
    };
}

/// Term directory entry layout:
///   [dimension: u32][payload_offset: u64][count: u32][max_pos: f32] (+ [min: f32][step: f32] for uint8)
pub fn sparseTermEntryBytes(datatype: Datatype) usize {
    return if (datatype == .uint8) 28 else 20;
}

pub fn sparseBlockCount(count: usize) usize {
    return if (count > sparse_block_len) (count + sparse_block_len - 1) / sparse_block_len else 0;
}

pub fn sparseBlockBytes(count: usize) usize {
    return sparseBlockCount(count) * 8;
}

pub fn sparseTermPayloadBytes(datatype: Datatype, count: usize) usize {
    return count * sparsePostingStride(datatype) + sparseBlockBytes(count);
}

pub fn sparseStoredValue(datatype: Datatype, raw_value: f32, params: SparseU8Params) !f32 {
    return switch (datatype) {
        .float32 => raw_value,
        .float16 => @as(f16, @floatCast(try vectors.storedValue(.float16, raw_value))),
        .uint8 => sparseU8Decode(sparseU8Encode(raw_value, params), params),
    };
}

pub fn sparseMaxPositive(datatype: Datatype, items: []const Posting, params: SparseU8Params) !f32 {
    var max_pos: f32 = 0;
    for (items) |p| {
        const stored = try sparseStoredValue(datatype, p.value, params);
        if (stored > max_pos) max_pos = stored;
    }
    return max_pos;
}

fn sparseU8Step(minimum: f32, maximum: f32) f32 {
    const difference = maximum - minimum;
    return if (std.math.isFinite(difference)) difference / 255.0 else @floatCast((@as(f64, maximum) - minimum) / 255.0);
}

pub fn sparseU8Params(postings: []const Posting) !SparseU8Params {
    std.debug.assert(postings.len != 0);
    var minimum = postings[0].value;
    var maximum = postings[0].value;
    for (postings[1..]) |posting| {
        minimum = @min(minimum, posting.value);
        maximum = @max(maximum, posting.value);
    }
    const step = sparseU8Step(minimum, maximum);
    if (!std.math.isFinite(step)) return error.InvalidVector;
    return .{ .minimum = minimum, .step = step };
}

pub fn sparseU8Encode(value: f32, params: SparseU8Params) u8 {
    if (params.step == 0) return 0;
    const difference = value - params.minimum;
    const normalized: f64 = if (std.math.isFinite(difference)) (difference / params.step) else (@as(f64, value) - params.minimum) / params.step;
    return @intFromFloat(std.math.clamp(@round(normalized), 0, 255));
}

pub fn sparseU8Decode(encoded: u8, params: SparseU8Params) f32 {
    const value = params.minimum + @as(f32, @floatFromInt(encoded)) * params.step;
    if (std.math.isFinite(value)) return value;
    // Only overflow uses the wider path. Ordinary persisted values keep their
    // existing float32 rounding; finite endpoint roundoff saturates to float32.
    const wide = @as(f64, params.minimum) + @as(f64, @floatFromInt(encoded)) * params.step;
    return @floatCast(std.math.clamp(wide, -@as(f64, std.math.floatMax(f32)), std.math.floatMax(f32)));
}
fn postingLess(left: Posting, right: Posting) execution_mod.Error!bool {
    try execution_mod.charge(1);
    return left.dimension < right.dimension or (left.dimension == right.dimension and left.doc < right.doc);
}
fn sift(items: []Posting, initial: usize) execution_mod.Error!void {
    var root = initial;
    while (root < items.len / 2) {
        var child = root * 2 + 1;
        if (child + 1 < items.len and try postingLess(items[child], items[child + 1])) child += 1;
        if (!try postingLess(items[root], items[child])) return;
        std.mem.swap(Posting, &items[root], &items[child]);
        root = child;
    }
}
pub fn sortPostings(items: []Posting) execution_mod.Error!void {
    var root = items.len / 2;
    while (root != 0) {
        root -= 1;
        try sift(items, root);
    }
    var end = items.len;
    while (end > 1) {
        try execution_mod.charge(1);
        end -= 1;
        std.mem.swap(Posting, &items[0], &items[end]);
        try sift(items[0..end], 0);
    }
}

/// Shared expression validation for local and explicit sparse preparation.
pub fn validateScoringQuery(source: contract.ScoringQuery, def: schema_mod.FieldDef) !void {
    const count = source.referenceCount();
    if (count == 0 or count > 1_000_000) return error.InvalidQuery;
    const query_datatype: Datatype = if (def.vector_kind == .sparse) .float32 else def.vector_datatype;
    for (0..count) |index| try validateStored(source.referenceAt(index), def.vector_kind, def.dimensions, def.metric, query_datatype);
    switch (source) {
        .recommend_best_score, .recommend_sum_scores => |query| if (query.positives.len == 0 and query.negatives.len == 0) return error.InvalidQuery,
        .context => |query| if (query.pairs.len == 0) return error.InvalidQuery,
        .feedback => |query| {
            if (!std.math.isFinite(query.coefficients.a) or !std.math.isFinite(query.coefficients.b) or !std.math.isFinite(query.coefficients.c)) return error.InvalidQuery;
            for (query.items) |item| if (!std.math.isFinite(item.score)) return error.InvalidQuery;
        },
        else => {},
    }
}

/// Preflight both structural validity and persisted datatype representation
/// (`.float16` overflow/underflow, `.uint8` post-quantization cosine norm) before
/// any document enters a memtable or flush pipeline.
pub fn validateStored(input: contract.Input, kind: Kind, dimensions: u16, metric: vectors.Metric, datatype: Datatype) !void {
    switch (input) {
        .dense => |values| {
            if (kind != .dense) return error.InvalidVector;
            try vectors.validateStored(values, dimensions, metric, datatype);
        },
        .sparse => |s| {
            if (kind != .sparse or metric != .dot or s.indices.len != s.values.len or s.indices.len > std.math.maxInt(u32)) return error.InvalidVector;
            for (s.indices, s.values, 0..) |index, value, i| {
                try execution_mod.charge(1);
                if (!std.math.isFinite(value) or (i > 0 and s.indices[i - 1] >= index)) return error.InvalidVector;
                if (datatype == .float16) _ = try vectors.storedValue(.float16, value);
            }
        },
        .multi_dense => |m| {
            if (kind != .multi_dense or dimensions == 0 or m.rows == 0 or m.values.len != @as(usize, m.rows) * dimensions) return error.InvalidVector;
            for (0..m.rows) |row| {
                try execution_mod.charge(dimensions);
                try vectors.validateStored(m.values[row * dimensions .. (row + 1) * dimensions], dimensions, metric, datatype);
            }
        },
    }
}

fn finiteInputScore(value: f64) !f32 {
    const result: f32 = @floatCast(value);
    if (!std.math.isFinite(result)) return error.InvalidVector;
    return if (result == 0) 0 else result;
}

fn scoreDense(metric: vectors.Metric, document: []const f32, query: []const f32) !f32 {
    if (document.len != query.len) return error.InvalidVector;
    var dot: f64 = 0;
    var document_norm: f64 = 0;
    var query_norm: f64 = 0;
    var distance: f64 = 0;
    var absolute_distance: f64 = 0;
    for (document, query) |d, q| {
        dot += @as(f64, d) * q;
        document_norm += @as(f64, d) * d;
        query_norm += @as(f64, q) * q;
        distance += (@as(f64, d) - q) * (@as(f64, d) - q);
        absolute_distance += @abs(@as(f64, d) - q);
    }
    return finiteInputScore(switch (metric) {
        .dot => dot,
        .l2 => 1 / (1 + distance),
        .manhattan => 1 / (1 + absolute_distance),
        .cosine => blk: {
            if (document_norm == 0 or query_norm == 0) return error.InvalidVector;
            break :blk (1 + std.math.clamp(dot / @sqrt(document_norm * query_norm), -1, 1)) / 2;
        },
    });
}

/// Score two already validated values without reopening a vector column.
/// The caller owns both values and the execution budget. MultiDense charges
/// every row pair and keeps the same MaxSim operation order as retrieval.
pub fn scoreInputs(metric: vectors.Metric, document: contract.Input, query: contract.Input, control: *contract.Execution) !f32 {
    try control.check();
    return switch (query) {
        .dense => |q| if (document == .dense) blk: {
            try control.evaluate();
            break :blk try scoreDense(metric, document.dense, q);
        } else error.InvalidVector,
        .sparse => |q| if (document == .sparse) blk: {
            try control.evaluate();
            const d = document.sparse;
            var left: usize = 0;
            var right: usize = 0;
            var dot: f64 = 0;
            while (left < q.indices.len and right < d.indices.len) {
                try execution_mod.charge(1);
                if (q.indices[left] < d.indices[right]) {
                    left += 1;
                } else if (q.indices[left] > d.indices[right]) {
                    right += 1;
                } else {
                    dot += @as(f64, q.values[left]) * d.values[right];
                    left += 1;
                    right += 1;
                }
            }
            break :blk try finiteInputScore(dot);
        } else error.InvalidVector,
        .multi_dense => |q| if (document == .multi_dense) blk: {
            const d = document.multi_dense;
            if (q.rows == 0 or d.rows == 0 or q.values.len % q.rows != 0 or d.values.len % d.rows != 0) return error.InvalidVector;
            const dimensions = q.values.len / q.rows;
            if (d.values.len / d.rows != dimensions) return error.InvalidVector;
            var sum: f64 = 0;
            for (0..q.rows) |qr| {
                const query_row = q.values[qr * dimensions ..][0..dimensions];
                var best = -std.math.inf(f32);
                for (0..d.rows) |dr| {
                    try control.evaluate();
                    try execution_mod.charge(dimensions);
                    best = @max(best, try scoreDense(metric, d.values[dr * dimensions ..][0..dimensions], query_row));
                }
                sum += best;
            }
            break :blk try finiteInputScore(sum);
        } else error.InvalidVector,
    };
}
pub fn copy(a: A, input: contract.Input) !contract.Input {
    return switch (input) {
        .dense => |d| .{ .dense = try a.dupe(f32, d) },
        .sparse => |s| blk: {
            const indices = try a.dupe(u32, s.indices);
            errdefer a.free(indices);
            break :blk .{ .sparse = .{ .indices = indices, .values = try a.dupe(f32, s.values) } };
        },
        .multi_dense => |m| .{ .multi_dense = .{ .values = try a.dupe(f32, m.values), .rows = m.rows } },
    };
}
pub fn parseJson(a: A, data: []const u8, kind: Kind, dimensions: u16, metric: vectors.Metric) !contract.Input {
    const input: contract.Input = switch (kind) {
        .dense => .{ .dense = try vectors.parseJson(a, data, dimensions, metric) },
        .sparse => blk: {
            const parsed = std.json.parseFromSlice(contract.Sparse, a, data, .{}) catch |err| return if (err == error.OutOfMemory) err else error.InvalidVector;
            defer parsed.deinit();
            try validateStored(.{ .sparse = parsed.value }, kind, dimensions, metric, .float32);
            break :blk try copy(a, .{ .sparse = parsed.value });
        },
        .multi_dense => blk: {
            const parsed = std.json.parseFromSlice([][]f32, a, data, .{}) catch |err| return if (err == error.OutOfMemory) err else error.InvalidVector;
            defer parsed.deinit();
            if (parsed.value.len == 0 or parsed.value.len > std.math.maxInt(u32)) return error.InvalidVector;
            const values = try a.alloc(f32, try std.math.mul(usize, parsed.value.len, dimensions));
            errdefer a.free(values);
            for (parsed.value, 0..) |row, i| {
                if (row.len != dimensions) return error.InvalidVector;
                @memcpy(values[i * dimensions ..][0..dimensions], row);
            }
            const result: contract.Input = .{ .multi_dense = .{ .values = values, .rows = @intCast(parsed.value.len) } };
            try validateStored(result, kind, dimensions, metric, .float32);
            break :blk result;
        },
    };
    return input;
}

const MultiBuildSource = struct {
    rows: []const ?contract.Input,
    dimensions: u16,
    metric: vectors.Metric,
    datatype: Datatype,
    pub fn docCount(self: @This()) u32 {
        return @intCast(self.rows.len);
    }
    pub fn present(self: @This(), doc: u32) bool {
        return self.rows[doc] != null;
    }
    pub fn distance(self: @This(), doc: u32) MultiBuildDistance {
        return .{ .source = self, .query_doc = doc };
    }
    fn score(self: @This(), query_doc: u32, document_doc: u32) !f64 {
        const query = self.rows[query_doc].?.multi_dense;
        const document = self.rows[document_doc].?.multi_dense;
        return switch (self.metric) {
            inline else => |metric| self.scoreMetric(metric, query, document),
        };
    }
    fn scoreMetric(self: @This(), comptime metric: vectors.Metric, query: contract.MultiDense, document: contract.MultiDense) !f64 {
        var sum: f64 = 0;
        for (0..query.rows) |query_row| {
            const query_values = query.values[query_row * self.dimensions ..][0..self.dimensions];
            var query_norm: f64 = 0;
            if (metric == .cosine) for (query_values) |value| {
                const stored = try vectors.storedValue(self.datatype, value);
                query_norm += @as(f64, stored) * stored;
            };
            var best = -std.math.inf(f64);
            for (0..document.rows) |document_row| {
                try execution_mod.charge(self.dimensions);
                const document_values = document.values[document_row * self.dimensions ..][0..self.dimensions];
                var dot: f64 = 0;
                var document_norm: f64 = 0;
                var squared_distance: f64 = 0;
                var absolute_distance: f64 = 0;
                for (query_values, document_values) |query_value, document_value| {
                    const left: f64 = try vectors.storedValue(self.datatype, query_value);
                    const right: f64 = try vectors.storedValue(self.datatype, document_value);
                    if (metric == .dot or metric == .cosine) dot += left * right;
                    if (metric == .cosine) document_norm += right * right;
                    if (metric == .l2) squared_distance += (left - right) * (left - right);
                    if (metric == .manhattan) absolute_distance += @abs(left - right);
                }
                best = @max(best, switch (metric) {
                    .dot => dot,
                    .l2 => 1 / (1 + squared_distance),
                    .manhattan => 1 / (1 + absolute_distance),
                    .cosine => (1 + std.math.clamp(dot / @sqrt(query_norm * document_norm), -1, 1)) / 2,
                });
            }
            sum += best;
        }
        return sum;
    }
};
const MultiBuildDistance = struct {
    source: MultiBuildSource,
    query_doc: u32,
    pub fn score(self: @This(), doc: u32) !f64 {
        return self.source.score(self.query_doc, doc);
    }
    pub fn between(self: @This(), left: u32, right: u32) !f64 {
        return self.source.score(left, right);
    }
};

pub fn write(out: *std.ArrayList(u8), a: A, docs: u32, columns: []const Column) !void {
    if (columns.len > std.math.maxInt(u16)) return error.InvalidVector;
    try formats.writeHeader(out, a, magic);
    try formats.putU32(out, a, docs);
    try formats.putU16(out, a, @intCast(columns.len));
    var previous: ?u16 = null;
    for (columns) |column| {
        if (column.rows.count(column.dimensions) != docs or (previous != null and previous.? >= column.field)) return error.InvalidVector;
        if (column.kind != .dense) switch (column.rows) {
            .inputs => {},
            .dense, .mapped_dense => return error.InvalidVector,
        };
        switch (column.rows) {
            .mapped_dense => |rows| if (rows.field.metric != column.metric or rows.field.datatype != column.datatype) return error.InvalidVector,
            else => {},
        }
        previous = column.field;
        if (column.kind == .dense and column.quantization == .none) return error.InvalidVector;
        if (column.kind == .sparse and column.quantization != .none) return error.InvalidVector;
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(a);
        var row_data: std.ArrayList(u8) = .empty;
        defer row_data.deinit(a);
        var postings: std.ArrayList(Posting) = .empty;
        defer postings.deinit(a);
        var row_values: std.ArrayList(f32) = .empty;
        defer row_values.deinit(a);
        var row_docs: std.ArrayList(u32) = .empty;
        defer row_docs.deinit(a);
        var trainer = product.Trainer{ .allocator = a, .dimensions = column.dimensions, .metric = column.metric };
        defer trainer.deinit();
        const book: []const f32 = if (column.quantization == .product8) trained: {
            for (0..docs) |doc| {
                try execution_mod.charge(1);
                if (column.kind == .dense) {
                    if (try column.rows.denseAt(doc, column.dimensions)) |row| {
                        try validateDenseRow(row, column.dimensions, column.metric, column.datatype);
                        try trainer.add(row, 0, column.datatype);
                    }
                } else if (column.rows.inputAt(doc)) |input| {
                    try validateStored(input, column.kind, column.dimensions, column.metric, column.datatype);
                    const multi = input.multi_dense;
                    for (0..multi.rows) |r| try trainer.add(DenseRow{ .slice = multi.values }, r * column.dimensions, column.datatype);
                }
            }
            break :trained try trainer.train();
        } else &.{};
        defer a.free(book);
        for (0..docs) |ordinal| {
            try execution_mod.charge(1);
            try formats.putU64(&body, a, row_data.items.len);
            if (column.kind == .dense) {
                const row = (try column.rows.denseAt(ordinal, column.dimensions)) orelse continue;
                try validateDenseRow(row, column.dimensions, column.metric, column.datatype);
                try appendQuantizedRow(&row_data, a, column.quantization, column.dimensions, column.metric, column.datatype, book, row);
                continue;
            }
            const input = column.rows.inputAt(ordinal) orelse continue;
            try validateStored(input, column.kind, column.dimensions, column.metric, column.datatype);
            switch (input) {
                .dense => unreachable,
                .sparse => |s| {
                    try formats.putU32(&row_data, a, @intCast(s.indices.len));
                    for (s.indices, s.values) |index, value| {
                        try execution_mod.charge(1);
                        try formats.putU32(&row_data, a, index);
                        try formats.putU32(&row_data, a, @bitCast(value));
                        try postings.append(a, .{ .dimension = index, .doc = @intCast(ordinal), .value = value });
                    }
                },
                .multi_dense => |m| {
                    if (m.rows > std.math.maxInt(u32) -| row_docs.items.len) return error.InvalidVector;
                    try formats.putU32(&row_data, a, m.rows);
                    try formats.putU32(&row_data, a, @intCast(row_docs.items.len));
                    for (m.values) |value| try row_values.append(a, try vectors.storedValue(column.datatype, value));
                    try row_docs.appendNTimes(a, @intCast(ordinal), m.rows);
                },
            }
        }
        try formats.putU64(&body, a, row_data.items.len);
        try body.appendSlice(a, row_data.items);
        switch (column.kind) {
            .dense => if (column.quantization == .product8) {
                var list = formats.ListSink{ .list = &body, .gpa = a };
                var sink = list.sink();
                try product.writeBook(&sink, book);
            },
            .sparse => {
                try sortPostings(postings.items);
                var terms: u32 = 0;
                for (postings.items, 0..) |p, i| if (i == 0 or p.dimension != postings.items[i - 1].dimension) {
                    terms += 1;
                };
                try formats.putU32(&body, a, terms);
                var begin: usize = 0;
                var payload_offset: u64 = 0;
                while (begin < postings.items.len) {
                    var end = begin + 1;
                    while (end < postings.items.len and postings.items[end].dimension == postings.items[begin].dimension) : (end += 1) {}
                    const slice = postings.items[begin..end];
                    const params = if (column.datatype == .uint8) try sparseU8Params(slice) else SparseU8Params{ .minimum = 0, .step = 0 };
                    const max_pos = try sparseMaxPositive(column.datatype, slice, params);
                    try formats.putU32(&body, a, postings.items[begin].dimension);
                    try formats.putU64(&body, a, payload_offset);
                    try formats.putU32(&body, a, @intCast(slice.len));
                    try formats.putU32(&body, a, @bitCast(max_pos));
                    if (column.datatype == .uint8) {
                        try formats.putU32(&body, a, @bitCast(params.minimum));
                        try formats.putU32(&body, a, @bitCast(params.step));
                    }
                    payload_offset += @as(u64, sparseTermPayloadBytes(column.datatype, slice.len));
                    begin = end;
                }
                begin = 0;
                while (begin < postings.items.len) {
                    var end = begin + 1;
                    while (end < postings.items.len and postings.items[end].dimension == postings.items[begin].dimension) : (end += 1) {}
                    const slice = postings.items[begin..end];
                    const params = if (column.datatype == .uint8) try sparseU8Params(slice) else SparseU8Params{ .minimum = 0, .step = 0 };
                    for (slice) |p| {
                        try execution_mod.charge(1);
                        try formats.putU32(&body, a, p.doc);
                        switch (column.datatype) {
                            .float32 => try formats.putU32(&body, a, @bitCast(p.value)),
                            .float16 => try formats.putU16(&body, a, @bitCast(@as(f16, @floatCast(try vectors.storedValue(.float16, p.value))))),
                            .uint8 => try body.append(a, sparseU8Encode(p.value, params)),
                        }
                    }
                    if (slice.len > sparse_block_len) {
                        var b_start: usize = 0;
                        while (b_start < slice.len) : (b_start += sparse_block_len) {
                            const b_end = @min(slice.len, b_start + sparse_block_len);
                            const b_max = try sparseMaxPositive(column.datatype, slice[b_start..b_end], params);
                            try formats.putU32(&body, a, slice[b_end - 1].doc);
                            try formats.putU32(&body, a, @bitCast(b_max));
                        }
                    }
                    begin = end;
                }
            },
            .multi_dense => {
                if (row_docs.items.len > std.math.maxInt(u32)) return error.InvalidVector;
                try formats.putU32(&body, a, @intCast(row_docs.items.len));
                for (row_docs.items) |doc| try formats.putU32(&body, a, doc);
                var rows_image: std.ArrayList(u8) = .empty;
                defer rows_image.deinit(a);
                const present = try a.alloc(bool, row_docs.items.len);
                defer a.free(present);
                @memset(present, true);
                try vectors.write(&rows_image, a, @intCast(row_docs.items.len), &.{.{ .field_id = column.field, .dimensions = column.dimensions, .metric = column.metric, .datatype = column.datatype, .values = row_values.items, .present = present }});
                try formats.putU64(&body, a, rows_image.items.len);
                try body.appendSlice(a, rows_image.items);
                if (column.quantization != .none) {
                    try formats.putU64(&body, a, row_docs.items.len * navigationRowBytes(column.quantization, column.dimensions) + (if (column.quantization == .product8) product.bookBytes(column.dimensions) else @as(usize, 0)));
                    for (0..row_docs.items.len) |row| {
                        const values = row_values.items[row * column.dimensions ..][0..column.dimensions];
                        try appendQuantizedRow(&body, a, column.quantization, column.dimensions, column.metric, column.datatype, book, .{ .slice = values });
                    }
                    if (column.quantization == .product8) {
                        var list = formats.ListSink{ .list = &body, .gpa = a };
                        var sink = list.sink();
                        try product.writeBook(&sink, book);
                    }
                }

                var graph: std.ArrayList(u8) = .empty;
                defer graph.deinit(a);
                if (column.hnsw) |config| {
                    const inputs = switch (column.rows) {
                        .inputs => |rows| rows,
                        .dense, .mapped_dense => return error.InvalidVector,
                    };
                    var list_sink = formats.ListSink{ .list = &graph, .gpa = a };
                    var sink = list_sink.sink();
                    try hnsw_mod.writeScored(a, &sink, column.field, column.dimensions, column.metric, config, MultiBuildSource{ .rows = inputs, .dimensions = column.dimensions, .metric = column.metric, .datatype = column.datatype });
                }
                try formats.putU64(&body, a, graph.items.len);
                try body.appendSlice(a, graph.items);
            },
        }
        try formats.putU16(out, a, column.field);
        try out.append(a, @backingInt(column.kind) | @as(u8, if (column.kind == .multi_dense) 128 else 0));
        try formats.putU16(out, a, column.dimensions);
        try out.append(a, @backingInt(column.metric));
        try out.append(a, @backingInt(column.quantization));
        try out.append(a, @backingInt(column.datatype));
        try formats.putU64(out, a, body.items.len);
        try out.appendSlice(a, body.items);
    }
    try formats.putU32(out, a, std.hash.crc.@"CRC-32/ISO-HDLC".hash(out.items));
}

pub const Reader = struct {
    image: []const u8,
    docs: u32,
    fields: u16,
    pub const Field = struct {
        pub const MultiRowRange = struct { first: u32, count: u32 };
        pub const PostingList = struct {
            bytes: []const u8,
            blocks: []const u8 = &.{},
            max_pos: f32 = 0,
            count: usize,
            datatype: Datatype,
            params: SparseU8Params = .{ .minimum = 0, .step = 0 },
            pub fn stride(self: PostingList) usize {
                return sparsePostingStride(self.datatype);
            }
            pub fn doc(self: PostingList, index: usize) u32 {
                return formats.getU32(self.bytes, index * self.stride());
            }
            pub fn value(self: PostingList, index: usize) f32 {
                const at = index * self.stride() + 4;
                return switch (self.datatype) {
                    .float32 => @bitCast(formats.getU32(self.bytes, at)),
                    .float16 => @as(f16, @bitCast(formats.getU16(self.bytes, at))),
                    .uint8 => sparseU8Decode(self.bytes[at], self.params),
                };
            }
        };
        id: u16,
        kind: Kind,
        dimensions: u16,
        metric: vectors.Metric,
        quantization: Quantization,
        datatype: Datatype,
        docs: u32,
        shared_rows: bool = false,
        offsets: []const u8,
        data: []const u8,
        extra: []const u8,
        pub fn row(self: Field, doc: u32) []const u8 {
            if (doc >= self.docs) return &.{};
            const start: usize = @intCast(formats.getU64(self.offsets, @as(usize, doc) * 8));
            const end: usize = @intCast(formats.getU64(self.offsets, (@as(usize, doc) + 1) * 8));
            return self.data[start..end];
        }
        pub fn present(self: Field, doc: u32) bool {
            return self.row(doc).len != 0;
        }
        pub fn rowCount(self: Field, doc: u32) u32 {
            const bytes = self.row(doc);
            return if (bytes.len == 0) 0 else if (self.kind == .dense) 1 else formats.getU32(bytes, 0);
        }
        pub fn multiRowRange(self: Field, doc: u32) ?MultiRowRange {
            const bytes = self.row(doc);
            if (bytes.len == 0 or self.kind != .multi_dense) return null;
            const count = formats.getU32(bytes, 0);
            if (self.shared_rows) return .{ .first = formats.getU32(bytes, 4), .count = count };
            const row_docs = self.rowDocs();
            const total = row_docs.len / 4;
            var lo: usize = 0;
            var hi: usize = total;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (formats.getU32(row_docs, mid * 4) < doc) lo = mid + 1 else hi = mid;
            }
            if (lo == total or formats.getU32(row_docs, lo * 4) != doc) return null;
            return .{ .first = @intCast(lo), .count = count };
        }
        pub fn component(self: Field, doc: u32, row_index: usize, dimension: usize) f32 {
            const bytes = self.row(doc);
            if (self.shared_rows) {
                const source = self.rows();
                return source.value(source.field(self.id).?, formats.getU32(bytes, 4) + @as(u32, @intCast(row_index)), dimension);
            }
            return @bitCast(formats.getU32(bytes, 4 + (row_index * self.dimensions + dimension) * 4));
        }
        pub fn navigationField(self: Field) vectors.Reader.Field {
            var navigation = self.rows().field(self.id).?;
            navigation.quantized = self.navigationStorage();
            return navigation;
        }
        pub fn navigationStorage(self: Field) ?vectors.Reader.Navigation {
            if (self.quantization == .none) return null;
            const offsets: ?[]const u8 = if (self.kind == .dense) self.offsets else null;
            const raw_data = if (self.kind == .dense) self.data else self.rowQuantized();
            const stride = if (self.kind == .dense) 0 else navigationRowBytes(self.quantization, self.dimensions);
            return switch (self.quantization) {
                .none => unreachable,
                .scalar8 => .{ .scalar8 = .{ .offsets = offsets, .stride = stride, .data = raw_data } },
                .binary => .{ .binary = .{ .offsets = offsets, .stride = stride, .data = raw_data } },
                .product8 => blk: {
                    const book_bytes = product.bookBytes(self.dimensions);
                    const data = if (self.kind == .dense) raw_data else raw_data[0 .. raw_data.len - book_bytes];
                    const book = if (self.kind == .dense) self.extra else raw_data[raw_data.len - book_bytes ..];
                    break :blk .{ .product8 = .{ .offsets = offsets, .stride = stride, .data = data, .book = book } };
                },
                .rotated4 => .{ .rotated4 = .{ .offsets = offsets, .stride = stride, .data = raw_data } },
            };
        }
        pub fn rowQuantized(self: Field) []const u8 {
            if (self.quantization == .none) return &.{};
            const count: usize = formats.getU32(self.extra, 0);
            const start = 4 + count * 4;
            const len: usize = @intCast(formats.getU64(self.extra, start));
            const quantized = start + 8 + len;
            const bytes: usize = @intCast(formats.getU64(self.extra, quantized));
            return self.extra[quantized + 8 ..][0..bytes];
        }
        pub fn get(self: Field, a: A, doc: u32) !?contract.Input {
            const bytes = self.row(doc);
            if (bytes.len == 0) return null;
            switch (self.kind) {
                .dense => return error.InvalidVector, // Original dense column owns exact values.
                .sparse => {
                    const count = self.rowCount(doc);
                    const indices = try a.alloc(u32, count);
                    errdefer a.free(indices);
                    const values = try a.alloc(f32, count);
                    for (indices, values, 0..) |*index, *value, i| {
                        index.* = formats.getU32(bytes, 4 + i * 8);
                        value.* = @bitCast(formats.getU32(bytes, 8 + i * 8));
                    }
                    return .{ .sparse = .{ .indices = indices, .values = values } };
                },
                .multi_dense => {
                    const row_count = self.rowCount(doc);
                    const values = try a.alloc(f32, @as(usize, row_count) * self.dimensions);
                    for (values, 0..) |*value, i| value.* = self.component(doc, i / self.dimensions, i % self.dimensions);
                    return .{ .multi_dense = .{ .rows = row_count, .values = values } };
                },
            }
        }
        pub fn postingList(self: Field, dimension: u32) PostingList {
            const terms = formats.getU32(self.extra, 0);
            const entry_bytes = sparseTermEntryBytes(self.datatype);
            var low: usize = 0;
            var high: usize = terms;
            while (low < high) {
                const mid = low + (high - low) / 2;
                if (formats.getU32(self.extra, 4 + mid * entry_bytes) < dimension) low = mid + 1 else high = mid;
            }
            if (low == terms or formats.getU32(self.extra, 4 + low * entry_bytes) != dimension) return .{ .bytes = &.{}, .count = 0, .datatype = self.datatype };
            const entry = 4 + low * entry_bytes;
            const start: usize = @intCast(formats.getU64(self.extra, entry + 4));
            const count: usize = formats.getU32(self.extra, entry + 12);
            const max_pos: f32 = @bitCast(formats.getU32(self.extra, entry + 16));
            const payload = self.extra[4 + @as(usize, terms) * entry_bytes ..];
            const params: SparseU8Params = if (self.datatype == .uint8) .{
                .minimum = @bitCast(formats.getU32(self.extra, entry + 20)),
                .step = @bitCast(formats.getU32(self.extra, entry + 24)),
            } else .{ .minimum = 0, .step = 0 };
            const posting_len = count * sparsePostingStride(self.datatype);
            const block_len = sparseBlockBytes(count);
            return .{
                .bytes = payload[start .. start + posting_len],
                .blocks = if (block_len != 0) payload[start + posting_len .. start + posting_len + block_len] else &.{},
                .max_pos = max_pos,
                .count = count,
                .datatype = self.datatype,
                .params = params,
            };
        }
        pub fn rows(self: Field) vectors.Reader {
            const count: usize = formats.getU32(self.extra, 0);
            const start = 4 + count * 4;
            const len: usize = @intCast(formats.getU64(self.extra, start));
            // Open-time validation checked every row; avoid repeated O(rows) init.
            return .{ .image = self.extra[start + 8 ..][0..len], .num_docs = @intCast(count), .num_fields = 1 };
        }
        pub fn rowDocs(self: Field) []const u8 {
            return self.extra[4 .. 4 + @as(usize, formats.getU32(self.extra, 0)) * 4];
        }
        pub fn graphImage(self: Field) []const u8 {
            const count: usize = formats.getU32(self.extra, 0);
            const start = 4 + count * 4;
            const len: usize = @intCast(formats.getU64(self.extra, start));
            var graph_start = start + 8 + len;
            if (self.quantization != .none) graph_start += 8 + @as(usize, @intCast(formats.getU64(self.extra, graph_start)));
            const graph_len: usize = @intCast(formats.getU64(self.extra, graph_start));
            return self.extra[graph_start + 8 ..][0..graph_len];
        }
        pub fn scoreControlled(self: Field, doc: u32, query: contract.Input, execution: ?*contract.Execution) !f32 {
            const bytes = self.row(doc);
            if (bytes.len == 0) return error.InvalidVector;
            switch (query) {
                .sparse => |q| {
                    if (execution) |control| try control.evaluate();
                    var left: usize = 0;
                    var right: usize = 0;
                    var sum: f64 = 0;
                    const count = self.rowCount(doc);
                    while (left < q.indices.len and right < count) {
                        try execution_mod.charge(1);
                        const index = formats.getU32(bytes, 4 + right * 8);
                        if (q.indices[left] < index) {
                            left += 1;
                        } else if (q.indices[left] > index) {
                            right += 1;
                        } else {
                            const raw_value: f32 = @bitCast(formats.getU32(bytes, 8 + right * 8));
                            const value: f32 = switch (self.datatype) {
                                .float32 => raw_value,
                                .float16 => vectors.storedValue(.float16, raw_value) catch return error.CorruptFile,
                                .uint8 => blk: {
                                    const params = self.postingList(index).params;
                                    break :blk sparseU8Decode(sparseU8Encode(raw_value, params), params);
                                },
                            };
                            sum += @as(f64, value) * q.values[left];
                            left += 1;
                            right += 1;
                        }
                    }
                    return finiteScore(sum);
                },
                .multi_dense => |q| return switch (self.metric) {
                    inline else => |metric| if (self.shared_rows)
                        self.scoreMulti(metric, true, self.rows(), doc, q, execution)
                    else
                        self.scoreMulti(metric, false, {}, doc, q, execution),
                },
                .dense => return error.InvalidVector,
            }
        }
        fn scoreMulti(self: Field, comptime metric: vectors.Metric, comptime shared: bool, original: if (shared) vectors.Reader else void, doc: u32, query: contract.MultiDense, execution: ?*contract.Execution) !f32 {
            if (self.dimensions == 0 or query.rows == 0 or query.values.len != @as(usize, query.rows) * self.dimensions) return error.InvalidVector;
            const original_field: vectors.Reader.Field = if (shared) original.field(self.id).? else undefined;
            const data = self.row(doc);
            const first: u32 = if (shared) formats.getU32(data, 4) else 0;
            var sum: f64 = 0;
            for (0..query.rows) |qr| {
                const values = query.values[qr * self.dimensions ..][0..self.dimensions];
                var query_norm: f64 = 0;
                if (metric == .cosine) {
                    for (values) |v| {
                        const qv: f64 = try vectors.storedValue(self.datatype, v);
                        query_norm += qv * qv;
                    }
                    if (query_norm == 0) return error.InvalidVector;
                }
                var best: f64 = -std.math.inf(f64);
                for (0..self.rowCount(doc)) |dr| {
                    if (execution) |control| try control.evaluate();
                    try execution_mod.charge(self.dimensions);
                    var dot: f64 = 0;
                    var document_norm: f64 = 0;
                    var distance: f64 = 0;
                    var absolute_distance: f64 = 0;
                    for (values, 0..) |query_value, dim| {
                        const value: f64 = if (shared)
                            original.value(original_field, first + @as(u32, @intCast(dr)), dim)
                        else
                            @as(f32, @bitCast(formats.getU32(data, 4 + (dr * self.dimensions + dim) * 4)));
                        const q: f64 = try vectors.storedValue(self.datatype, query_value);
                        if (metric == .dot or metric == .cosine) dot += q * value;
                        if (metric == .cosine) document_norm += value * value;
                        if (metric == .l2) distance += (q - value) * (q - value);
                        if (metric == .manhattan) absolute_distance += @abs(q - value);
                    }
                    best = @max(best, switch (metric) {
                        .dot => dot,
                        .l2 => 1 / (1 + distance),
                        .manhattan => 1 / (1 + absolute_distance),
                        .cosine => blk: {
                            if (document_norm == 0) return error.InvalidVector;
                            break :blk (1 + std.math.clamp(dot / @sqrt(query_norm * document_norm), -1, 1)) / 2;
                        },
                    });
                }
                sum += best;
            }
            return finiteScore(sum);
        }
    };
    pub fn init(image: []const u8) !Reader {
        _ = try formats.verifyHeader(image, magic);
        if (image.len < 16) return error.CorruptFile;
        const end = image.len - 4;
        if (std.hash.crc.@"CRC-32/ISO-HDLC".hash(image[0..end]) != formats.getU32(image, end)) return error.CorruptFile;
        const self = Reader{ .image = image, .docs = formats.getU32(image, 6), .fields = formats.getU16(image, 10) };
        var offset: usize = 12;
        var previous: ?u16 = null;
        for (0..self.fields) |_| {
            if (end - offset < header_len) return error.CorruptFile;
            const fid = formats.getU16(image, offset);
            if (previous != null and previous.? >= fid) return error.CorruptFile;
            previous = fid;
            if ((image[offset + 2] & 127) > @backingInt(Kind.multi_dense) or image[offset + 5] > @backingInt(vectors.Metric.manhattan) or image[offset + 6] > @backingInt(Quantization.rotated4) or image[offset + 7] > @backingInt(Datatype.uint8)) return error.CorruptFile;
            const len = formats.getU64(image, offset + 8);
            if (len > end - offset - header_len) return error.CorruptFile;
            const body = image[offset + header_len ..][0..@intCast(len)];
            const offset_bytes = (@as(usize, self.docs) + 1) * 8;
            if (body.len < offset_bytes) return error.CorruptFile;
            const data_len = formats.getU64(body, @as(usize, self.docs) * 8);
            if (data_len > body.len - offset_bytes or formats.getU64(body, 0) != 0) return error.CorruptFile;
            const column = self.decodeField(offset);
            if (column.shared_rows and column.kind != .multi_dense) return error.CorruptFile;
            if (!column.shared_rows and column.kind == .multi_dense and column.datatype != .float32) return error.CorruptFile;
            if (column.kind == .sparse) {
                if (column.dimensions != 0 or column.metric != .dot or column.quantization != .none) return error.CorruptFile;
            } else if (column.dimensions == 0 or column.dimensions > 4096) return error.CorruptFile;
            if (column.quantization == .rotated4 and column.metric == .manhattan) return error.CorruptFile;
            var prior: u64 = 0;
            var total_values: u64 = 0;
            for (0..self.docs) |doc| {
                try execution_mod.charge(1);
                const next = formats.getU64(body, (doc + 1) * 8);
                if (next < prior or next > data_len) return error.CorruptFile;
                const row = column.data[@intCast(prior)..@intCast(next)];
                prior = next;
                if (row.len == 0) continue;
                switch (column.kind) {
                    .dense => {
                        if (column.quantization == .none or row.len != navigationRowBytes(column.quantization, column.dimensions)) return error.CorruptFile;
                        try validateQuantizedRow(column.quantization, column.dimensions, column.metric, row);
                    },
                    .sparse => {
                        if (row.len < 4) return error.CorruptFile;
                        const count = formats.getU32(row, 0);
                        if (row.len != 4 + @as(usize, count) * 8) return error.CorruptFile;
                        for (0..count) |i| {
                            const index = formats.getU32(row, 4 + i * 8);
                            const value: f32 = @bitCast(formats.getU32(row, 8 + i * 8));
                            if (!std.math.isFinite(value) or (i > 0 and formats.getU32(row, 4 + (i - 1) * 8) >= index)) return error.CorruptFile;
                        }
                        total_values += count;
                    },
                    .multi_dense => {
                        if (row.len < 4) return error.CorruptFile;
                        const count = formats.getU32(row, 0);
                        if (count == 0 or row.len != (if (column.shared_rows) @as(usize, 8) else 4 + @as(usize, count) * column.dimensions * 4)) return error.CorruptFile;
                        if (column.shared_rows) {
                            total_values += count;
                            continue;
                        }
                        for (0..count) |r| {
                            var norm: f64 = 0;
                            for (0..column.dimensions) |dim| {
                                const v: f32 = @bitCast(formats.getU32(row, 4 + (r * column.dimensions + dim) * 4));
                                if (!std.math.isFinite(v)) return error.CorruptFile;
                                norm += @as(f64, v) * v;
                            }
                            if (column.metric == .cosine and norm == 0) return error.CorruptFile;
                        }
                        total_values += count;
                    },
                }
            }
            try fieldValidateExtra(column, total_values);
            offset += header_len + @as(usize, @intCast(len));
        }
        if (offset != end) return error.CorruptFile;
        return self;
    }
    fn decodeField(self: Reader, offset: usize) Field {
        const length: usize = @intCast(formats.getU64(self.image, offset + 8));
        const body = self.image[offset + header_len ..][0..length];
        const offset_bytes = (@as(usize, self.docs) + 1) * 8;
        const data_len: usize = @intCast(formats.getU64(body, @as(usize, self.docs) * 8));
        return .{ .id = formats.getU16(self.image, offset), .kind = @fromBackingInt(@intCast(self.image[offset + 2] & 127)), .dimensions = formats.getU16(self.image, offset + 3), .metric = @fromBackingInt(@intCast(self.image[offset + 5])), .quantization = @fromBackingInt(@intCast(self.image[offset + 6])), .datatype = @fromBackingInt(@intCast(self.image[offset + 7])), .docs = self.docs, .shared_rows = self.image[offset + 2] & 128 != 0, .offsets = body[0..offset_bytes], .data = body[offset_bytes..][0..data_len], .extra = body[offset_bytes + data_len ..] };
    }
    pub fn field(self: Reader, fid: u16) ?Field {
        var offset: usize = 12;
        for (0..self.fields) |_| {
            if (formats.getU16(self.image, offset) == fid) return self.decodeField(offset);
            offset += header_len + @as(usize, @intCast(formats.getU64(self.image, offset + 8)));
        }
        return null;
    }
};
fn finiteScore(value: f64) !f32 {
    const score: f32 = @floatCast(value);
    if (!std.math.isFinite(score)) return error.InvalidScore;
    return score;
}
fn fieldValidateExtra(field: Reader.Field, total: u64) !void {
    switch (field.kind) {
        .dense => if (field.quantization == .product8) try product.validateBook(field.extra, field.dimensions) else if (field.extra.len != 0) return error.CorruptFile,
        .sparse => {
            if (field.extra.len < 4) return error.CorruptFile;
            const terms: usize = formats.getU32(field.extra, 0);
            const entry_bytes = sparseTermEntryBytes(field.datatype);
            const stride = sparsePostingStride(field.datatype);
            const payload_start = 4 + terms * entry_bytes;
            if (payload_start > field.extra.len) return error.CorruptFile;
            var count: u64 = 0;
            var payload_bytes: u64 = 0;
            for (0..terms) |i| {
                const entry = 4 + i * entry_bytes;
                const dimension = formats.getU32(field.extra, entry);
                const start = formats.getU64(field.extra, entry + 4);
                const n = formats.getU32(field.extra, entry + 12);
                const max_pos: f32 = @bitCast(formats.getU32(field.extra, entry + 16));
                if (n == 0 or start != payload_bytes or !std.math.isFinite(max_pos) or max_pos < 0 or (i > 0 and formats.getU32(field.extra, entry - entry_bytes) >= dimension)) return error.CorruptFile;
                count += n;
                const term_payload = sparseTermPayloadBytes(field.datatype, n);
                payload_bytes += term_payload;
                if (payload_bytes > field.extra.len - payload_start) return error.CorruptFile;
                const params: SparseU8Params = if (field.datatype == .uint8) .{
                    .minimum = @bitCast(formats.getU32(field.extra, entry + 20)),
                    .step = @bitCast(formats.getU32(field.extra, entry + 24)),
                } else .{ .minimum = 0, .step = 0 };
                if (field.datatype == .uint8 and (!std.math.isFinite(params.minimum) or !std.math.isFinite(params.step) or params.step < 0)) return error.CorruptFile;
                var previous: ?u32 = null;
                var actual_minimum: f32 = 0;
                var actual_maximum: f32 = 0;
                var actual_max_pos: f32 = 0;
                const blocks_base = payload_start + @as(usize, @intCast(start)) + @as(usize, n) * stride;
                const has_blocks = n > sparse_block_len;
                var block_max_pos: f32 = 0;
                for (0..n) |j| {
                    const p = payload_start + @as(usize, @intCast(start)) + j * stride;
                    const doc = formats.getU32(field.extra, p);
                    const value: f32 = switch (field.datatype) {
                        .float32 => @bitCast(formats.getU32(field.extra, p + 4)),
                        .float16 => @as(f16, @bitCast(formats.getU16(field.extra, p + 4))),
                        .uint8 => sparseU8Decode(field.extra[p + 4], params),
                    };
                    if (doc >= field.docs or !field.present(doc) or !std.math.isFinite(value) or (previous != null and previous.? >= doc)) return error.CorruptFile;
                    previous = doc;
                    if (value > actual_max_pos) actual_max_pos = value;
                    if (value > block_max_pos) block_max_pos = value;
                    const row = field.row(doc);
                    var lo: usize = 0;
                    var hi: usize = formats.getU32(row, 0);
                    while (lo < hi) {
                        const mid = lo + (hi - lo) / 2;
                        if (formats.getU32(row, 4 + mid * 8) < dimension) lo = mid + 1 else hi = mid;
                    }
                    if (lo == formats.getU32(row, 0) or formats.getU32(row, 4 + lo * 8) != dimension) return error.CorruptFile;
                    const original: f32 = @bitCast(formats.getU32(row, 8 + lo * 8));
                    switch (field.datatype) {
                        .float32 => if (formats.getU32(field.extra, p + 4) != @as(u32, @bitCast(original))) return error.CorruptFile,
                        .float16 => {
                            const stored = vectors.storedValue(.float16, original) catch return error.CorruptFile;
                            if (formats.getU16(field.extra, p + 4) != @as(u16, @bitCast(@as(f16, @floatCast(stored))))) return error.CorruptFile;
                        },
                        .uint8 => {
                            if (j == 0) {
                                actual_minimum = original;
                                actual_maximum = original;
                            } else {
                                actual_minimum = @min(actual_minimum, original);
                                actual_maximum = @max(actual_maximum, original);
                            }
                            if (field.extra[p + 4] != sparseU8Encode(original, params)) return error.CorruptFile;
                        },
                    }
                    if (has_blocks and ((j + 1) % sparse_block_len == 0 or j + 1 == n)) {
                        const bi = j / sparse_block_len;
                        const b_doc = formats.getU32(field.extra, blocks_base + bi * 8);
                        const b_max: f32 = @bitCast(formats.getU32(field.extra, blocks_base + bi * 8 + 4));
                        if (b_doc != doc or @as(u32, @bitCast(b_max)) != @as(u32, @bitCast(block_max_pos))) return error.CorruptFile;
                        block_max_pos = 0;
                    }
                }
                if (@as(u32, @bitCast(max_pos)) != @as(u32, @bitCast(actual_max_pos))) return error.CorruptFile;
                if (field.datatype == .uint8) {
                    const expected_step = sparseU8Step(actual_minimum, actual_maximum);
                    if (!std.math.isFinite(expected_step) or @as(u32, @bitCast(params.minimum)) != @as(u32, @bitCast(actual_minimum)) or @as(u32, @bitCast(params.step)) != @as(u32, @bitCast(expected_step))) return error.CorruptFile;
                }
            }
            if (count != total or payload_start + payload_bytes != field.extra.len) return error.CorruptFile;
        },
        .multi_dense => {
            if (field.extra.len < 20) return error.CorruptFile;
            const count: usize = formats.getU32(field.extra, 0);
            if (count != total or 4 + count * 4 + 8 > field.extra.len) return error.CorruptFile;
            var row_index: usize = 0;
            for (0..field.docs) |doc| for (0..field.rowCount(@intCast(doc))) |_| {
                if (formats.getU32(field.extra, 4 + row_index * 4) != doc) return error.CorruptFile;
                row_index += 1;
            };
            const start = 4 + count * 4;
            const len = formats.getU64(field.extra, start);
            if (len > field.extra.len - start - 8) return error.CorruptFile;
            const row_reader = try vectors.Reader.init(field.extra[start + 8 ..][0..@intCast(len)]);
            const vf = row_reader.field(field.id) orelse return error.CorruptFile;
            if (row_reader.num_docs != count or row_reader.num_fields != 1 or vf.dimensions != field.dimensions or vf.metric != field.metric or vf.datatype != field.datatype) return error.CorruptFile;
            row_index = 0;
            for (0..field.docs) |doc| {
                const row = field.row(@intCast(doc));
                if (field.shared_rows and row.len != 0 and formats.getU32(row, 4) != row_index) return error.CorruptFile;
                for (0..field.rowCount(@intCast(doc))) |r| {
                    if (!row_reader.present(vf, @intCast(row_index))) return error.CorruptFile;
                    if (!field.shared_rows) for (0..field.dimensions) |dim| if (@as(u32, @bitCast(row_reader.value(vf, @intCast(row_index), dim))) != formats.getU32(row, 4 + (r * field.dimensions + dim) * 4)) return error.CorruptFile;
                    row_index += 1;
                }
            }
            var graph_start = start + 8 + @as(usize, @intCast(len));
            if (field.quantization != .none) {
                if (field.extra.len - graph_start < 8) return error.CorruptFile;
                const quantized_len = formats.getU64(field.extra, graph_start);
                const stride = navigationRowBytes(field.quantization, field.dimensions);
                if (quantized_len != count * stride + (if (field.quantization == .product8) product.bookBytes(field.dimensions) else @as(usize, 0)) or quantized_len > field.extra.len - graph_start - 8) return error.CorruptFile;
                const data = field.extra[graph_start + 8 ..][0..@intCast(quantized_len)];
                if (field.quantization == .product8) try product.validateBook(data[count * stride ..], field.dimensions);
                for (0..count) |row| {
                    const at = row * stride;
                    try validateQuantizedRow(field.quantization, field.dimensions, field.metric, data[at..][0..stride]);
                }
                graph_start += 8 + @as(usize, @intCast(quantized_len));
            }
            if (field.extra.len - graph_start < 8) return error.CorruptFile;
            const graph_len = formats.getU64(field.extra, graph_start);
            if (graph_len != field.extra.len - graph_start - 8) return error.CorruptFile;
            if (graph_len != 0) {
                const graph = try hnsw_mod.Reader.init(field.extra[graph_start + 8 ..]);
                const Presence = struct {
                    value: Reader.Field,
                    pub fn present(self: @This(), doc: u32) bool {
                        return self.value.present(doc);
                    }
                };
                try graph.validateScoredDomain(field.id, field.dimensions, field.metric, field.docs, Presence{ .value = field });
            }
        },
    }
}

/// Merge emits one field at a time, releasing the field's construction buffers.
pub const StreamWriter = struct {
    sink: *formats.Sink,
    docs: u32,
    remaining: u16,
    previous: ?u16 = null,
    crc: std.hash.crc.@"CRC-32/ISO-HDLC" = .init(),
    failed: bool = false,
    pub fn init(sink: *formats.Sink, docs: u32, fields: u16) !StreamWriter {
        var self = StreamWriter{ .sink = sink, .docs = docs, .remaining = fields };
        var header: [12]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], magic, .little);
        std.mem.writeInt(u16, header[4..6], formats.format_version, .little);
        std.mem.writeInt(u32, header[6..10], docs, .little);
        std.mem.writeInt(u16, header[10..12], fields, .little);
        try self.bytes(&header);
        return self;
    }
    fn bytes(self: *StreamWriter, data: []const u8) !void {
        errdefer self.failed = true;
        try self.sink.bytes(data);
        self.crc.update(data);
    }
    pub fn field(self: *StreamWriter, a: A, column: Column) !void {
        if (self.failed or self.remaining == 0 or (self.previous != null and self.previous.? >= column.field)) return error.InvalidVector;
        errdefer self.failed = true;
        var image: std.ArrayList(u8) = .empty;
        defer image.deinit(a);
        try write(&image, a, self.docs, &.{column});
        try self.bytes(image.items[12 .. image.items.len - 4]);
        self.remaining -= 1;
        self.previous = column.field;
    }
    pub fn finish(self: *StreamWriter) !void {
        if (self.failed or self.remaining != 0) return error.InvalidVector;
        errdefer self.failed = true;
        try self.sink.u32v(self.crc.final());
        self.failed = true;
    }
};

test "sparse posting frames preserve byte addresses unaligned starts and live raw aliases" {
    // 4B terms + 20B entry + 1B unaligned pad + 16B postings = 41B (+2B guards = 43B).
    var backing: [43]u8 align(8) = @splat(0);
    const image = backing[1..42];
    std.mem.writeInt(u32, image[0..4], 1, .little);
    std.mem.writeInt(u32, image[4..8], 7, .little);
    std.mem.writeInt(u64, image[8..16], 1, .little);
    std.mem.writeInt(u32, image[16..20], 2, .little);
    std.mem.writeInt(u32, image[20..24], @bitCast(@as(f32, 1)), .little);
    // A raw Field need not have the reader's canonical aligned payload start.
    std.mem.writeInt(u32, image[25..29], 3, .little);
    std.mem.writeInt(u32, image[29..33], @bitCast(@as(f32, 1)), .little);
    std.mem.writeInt(u32, image[33..37], 9, .little);
    std.mem.writeInt(u32, image[37..41], @bitCast(@as(f32, -2)), .little);
    var field = Reader.Field{ .id = 0, .kind = .sparse, .dimensions = 0, .metric = .dot, .quantization = .none, .datatype = .float32, .docs = 20, .offsets = &.{}, .data = &.{}, .extra = image };
    const list = field.postingList(7);
    const bytes = list.bytes;
    const frames = std.mem.bytesAsSlice([8]u8, bytes);
    try std.testing.expectEqual(@as(usize, 2), frames.len);
    try std.testing.expectEqual(@as(usize, 16), bytes.len);
    try std.testing.expect(bytes.ptr == image.ptr + 25);
    try std.testing.expectEqualSlices(u8, bytes, std.mem.sliceAsBytes(frames));
    for ([_]u32{ 0, 6, 8, 99 }) |dimension| {
        try std.testing.expectEqual(@as(usize, 0), field.postingList(dimension).bytes.len);
    }
    std.mem.writeInt(u32, image[33..37], 14, .little);
    std.mem.writeInt(u32, image[37..41], 0x7fc00000, .little);
    // Shape borrowing does not copy, freeze or infer finite/sorted values.
    try std.testing.expectEqual(@as(u32, 14), std.mem.readInt(u32, frames[1][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x7fc00000), std.mem.readInt(u32, frames[1][4..8], .little));
    std.mem.writeInt(u32, image[16..20], 0, .little);
    try std.testing.expectEqual(@as(usize, 0), field.postingList(7).bytes.len);
    var empty: [4]u8 = @splat(0);
    field.extra = &empty;
    try std.testing.expectEqual(@as(usize, 0), field.postingList(7).bytes.len);
}

test "sparse narrow postings compress weights per datatype and reject altered payloads" {
    const a = std.testing.allocator;
    const rows = [_]?contract.Input{
        .{ .sparse = .{ .indices = &.{ 7, 9 }, .values = &.{ -1.1, 3.25 } } },
        .{ .sparse = .{ .indices = &.{7}, .values = &.{0.1234} } },
        .{ .sparse = .{ .indices = &.{ 7, 9 }, .values = &.{ 2.7, 3.25 } } },
    };
    for ([_]Datatype{ .float16, .uint8 }) |datatype| {
        var image: std.ArrayList(u8) = .empty;
        defer image.deinit(a);
        try write(&image, a, rows.len, &.{.{ .field = 0, .kind = .sparse, .dimensions = 0, .metric = .dot, .datatype = datatype, .rows = .{ .inputs = &rows } }});
        const reader = try Reader.init(image.items);
        const field = reader.field(0).?;
        const varied = field.postingList(7);
        try std.testing.expectEqual(@as(usize, 3), varied.count);
        try std.testing.expectEqual(3 * sparsePostingStride(datatype), varied.bytes.len);
        try std.testing.expectEqual(@as(u32, 0), varied.doc(0));
        try std.testing.expectEqual(@as(u32, 1), varied.doc(1));
        try std.testing.expectEqual(@as(u32, 2), varied.doc(2));
        if (datatype == .float16) {
            for ([_]f32{ -1.1, 0.1234, 2.7 }, 0..) |value, i| try std.testing.expectEqual(try vectors.storedValue(.float16, value), varied.value(i));
        } else {
            const params = SparseU8Params{ .minimum = -1.1, .step = (2.7 - -1.1) / 255.0 };
            for ([_]f32{ -1.1, 0.1234, 2.7 }, 0..) |value, i| try std.testing.expectEqual(sparseU8Decode(sparseU8Encode(value, params), params), varied.value(i));
        }
        const constant = field.postingList(9);
        try std.testing.expectEqual(@as(usize, 2), constant.count);
        try std.testing.expectEqual(@as(f32, 3.25), constant.value(0));
        try std.testing.expectEqual(@as(f32, 3.25), constant.value(1));

        const payload_at: usize = @intFromPtr(varied.bytes.ptr) - @intFromPtr(image.items.ptr);
        image.items[payload_at + 4] ^= 1;
        const checksum = image.items.len - 4;
        std.mem.writeInt(u32, image.items[checksum..][0..4], std.hash.crc.@"CRC-32/ISO-HDLC".hash(image.items[0..checksum]), .little);
        try std.testing.expectError(error.CorruptFile, Reader.init(image.items));
    }
}

test "sparse multivector and scalar8 public retrieval preserves exact original scores across merge" {
    const zs = lib_mod;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var index_fixture = try TestIndex.init();
    defer index_fixture.deinit();
    const path = index_fixture.path();
    var schema = zs.schema.Schema.init(a);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "tag", .type = .string });
    _ = try schema.addField(.{ .name = "sparse", .type = .vector, .vector_kind = .sparse, .metric = .dot, .stored = true });
    _ = try schema.addField(.{ .name = "multi", .type = .vector, .vector_kind = .multi_dense, .dimensions = 2, .metric = .dot, .stored = true, .vector_index = .{ .quantization = .scalar8 } });
    _ = try schema.addField(.{ .name = "quantized", .type = .vector, .dimensions = 2, .metric = .dot, .vector_index = .{ .quantization = .scalar8 } });
    var writer = try zs.IndexWriter.create(a, io, path, &schema);
    defer writer.deinit();
    const sparse_indices = [_][]const u32{ &.{7}, &.{99}, &.{7}, &.{}, &.{7} };
    const sparse_values = [_][]const f32{ &.{-2}, &.{4}, &.{2}, &.{}, &.{-1} };
    const multi_values = [_][]const f32{ &.{ 1.25, 100, 0.5, 20 }, &.{ 2, 0 }, &.{ 0, 3 }, &.{}, &.{ -1, -1 } };
    for (0..5) |doc| {
        const dense = [_]f32{ @as(f32, @floatFromInt(doc)) + 0.25, 100 };
        try writer.addEncodedDocument(.{
            .fields = &.{.{ .field_id = 0, .value = if (doc == 0 or doc == 1 or doc == 3) "keep" else "drop" }},
            .vectors = &.{.{ .field_id = 3, .values = &dense }},
            .sparse_vectors = &.{.{ .field_id = 1, .indices = sparse_indices[doc], .values = sparse_values[doc] }},
            .multi_vectors = if (doc == 3) &.{} else &.{.{ .field_id = 2, .values = multi_values[doc], .rows = @intCast(multi_values[doc].len / 2) }},
        });
        if (doc == 1) try writer.flushSegment();
    }
    try writer.commit();
    var reader = try zs.IndexReader.open(a, io, path);
    defer reader.deinit();
    var storage = std.heap.ArenaAllocator.init(a);
    defer storage.deinit();
    const arena = storage.allocator();
    const sparse: contract.Input = .{ .sparse = .{ .indices = &.{7}, .values = &.{1} } };
    const result = try reader.vectorSearch(arena, 1, sparse, 5, null, .{});
    const expected_scores = [_]f32{ 2, 0, 0, -1, -2 };
    for (result.hits, expected_scores) |hit, score| try std.testing.expectEqual(score, hit.score);
    try std.testing.expectEqual(@as(u64, 3), result.stats.sparse_postings);
    const filter: zs.search.Query = .{ .root = .{ .term = .{ .field = 0, .term = "keep" } } };
    const filtered = try reader.vectorSearch(arena, 1, sparse, 2, filter, .{});
    try std.testing.expectEqual(@as(usize, 2), filtered.hits.len);
    for (filtered.hits) |hit| try std.testing.expectEqual(@as(f32, 0), hit.score);
    const multi: contract.Input = .{ .multi_dense = .{ .values = &.{ 1, 0, 0, 1 }, .rows = 2 } };
    const exact = try reader.vectorSearch(arena, 2, multi, 4, null, .{ .mode = .exact });
    for (exact.hits, [_]f32{ 101.25, 3, 2, -2 }) |hit, score| try std.testing.expectEqual(score, hit.score);
    const approximate = try reader.vectorSearch(arena, 2, multi, 4, null, .{ .mode = .ann });
    try std.testing.expectEqualSlices(zs.search.Hit, exact.hits, approximate.hits);
    try std.testing.expect(approximate.stats.ann_segments > 0);
    const quantized = try reader.vectorSearch(arena, 3, .{ .dense = &.{ 1, 0 } }, 5, null, .{ .mode = .ann });
    for (quantized.hits, [_]f32{ 4.25, 3.25, 2.25, 1.25, 0.25 }) |hit, score| try std.testing.expectEqual(score, hit.score);
    var retained = try reader.vectorValuesOwned(a, .{ .segment_ord = 0, .doc_id = 0 }, 2);
    defer retained.deinit();
    try std.testing.expectEqualSlices(f32, multi_values[0], retained.value.?.multi_dense.values);
    try writer.optimize();
    try writer.commit();
    var merged = try zs.IndexReader.open(a, io, path);
    defer merged.deinit();
    const merged_sparse = try merged.vectorSearch(arena, 1, sparse, 5, null, .{});
    for (merged_sparse.hits, expected_scores) |hit, score| try std.testing.expectEqual(score, hit.score);
    const merged_multi = try merged.vectorSearch(arena, 2, multi, 4, null, .{ .mode = .ann });
    for (merged_multi.hits, [_]f32{ 101.25, 3, 2, -2 }) |hit, score| try std.testing.expectEqual(score, hit.score);
    const merged_quantized = try merged.vectorSearch(arena, 3, .{ .dense = &.{ 1, 0 } }, 5, null, .{ .mode = .ann });
    for (merged_quantized.hits, [_]f32{ 4.25, 3.25, 2.25, 1.25, 0.25 }) |hit, score| try std.testing.expectEqual(score, hit.score);
    try std.testing.expectError(error.InvalidVector, merged.vectorSearch(arena, 1, .{ .sparse = .{ .indices = &.{ 7, 7 }, .values = &.{ 1, 2 } } }, 1, null, .{}));
    try std.testing.expectError(error.QueryTooComplex, merged.vectorSearch(arena, 2, multi, 4, null, .{ .mode = .ann, .max_workspace_bytes = 1 }));
}

test "multivector cosine and l2 sum dense kernels with pairwise distance limits" {
    const a = std.testing.allocator;
    for ([_]vectors.Metric{ .cosine, .l2 }, [_]f32{ 1.5, 1.0 / 2.0 + 1.0 / 6.0 }) |metric, wanted| {
        var image: std.ArrayList(u8) = .empty;
        defer image.deinit(a);
        try write(&image, a, 1, &.{.{ .field = 0, .kind = .multi_dense, .dimensions = 2, .metric = metric, .rows = .{ .inputs = &.{.{ .multi_dense = .{ .values = &.{ 2, 0 }, .rows = 1 } }} } }});
        const reader = try Reader.init(image.items);
        const field = reader.field(0).?;
        const query: contract.Input = .{ .multi_dense = .{ .values = &.{ 1, 0, 0, 1 }, .rows = 2 } };
        var execution = contract.Execution{ .options = .{ .max_distance_evaluations = 2 } };
        try std.testing.expectApproxEqAbs(wanted, try field.scoreControlled(0, query, &execution), 0.000001);
        try std.testing.expectEqual(@as(u64, 2), execution.evaluations);
        execution = .{ .options = .{ .max_distance_evaluations = 1 } };
        try std.testing.expectError(error.QueryTooComplex, field.scoreControlled(0, query, &execution));
    }
}

test "ZS-362 uint8 sparse extreme range f64 step, narrow sparse scoreWithRows parity, and unshared multiRowRange" {
    const a = std.testing.allocator;

    // 1. uint8 sparse values spanning [-2e38, +2e38] (f32 diff overflows) round-trip cleanly without CorruptFile.
    {
        var image: std.ArrayList(u8) = .empty;
        defer image.deinit(a);
        const inputs = [_]?contract.Input{
            .{ .sparse = .{ .indices = &.{1}, .values = &.{-2e38} } },
            .{ .sparse = .{ .indices = &.{1}, .values = &.{2e38} } },
        };
        try write(&image, a, 2, &.{.{
            .field = 0,
            .kind = .sparse,
            .dimensions = 0,
            .metric = .dot,
            .datatype = .uint8,
            .rows = .{ .inputs = &inputs },
        }});
        const reader = try Reader.init(image.items);
        const field = reader.field(0).?;
        try std.testing.expectEqual(@as(usize, 2), field.postingList(1).count);
    }

    // 2. scoreControlled on .float16 and .uint8 sparse matches inverted posting quantization.
    for ([_]Datatype{ .float16, .uint8 }) |dt| {
        var image: std.ArrayList(u8) = .empty;
        defer image.deinit(a);
        const inputs = [_]?contract.Input{
            .{ .sparse = .{ .indices = &.{ 3, 7 }, .values = &.{ 0.3333, 1.7777 } } },
            .{ .sparse = .{ .indices = &.{ 3, 7 }, .values = &.{ 5.125, -2.25 } } },
        };
        try write(&image, a, 2, &.{.{
            .field = 0,
            .kind = .sparse,
            .dimensions = 0,
            .metric = .dot,
            .datatype = dt,
            .rows = .{ .inputs = &inputs },
        }});
        const reader = try Reader.init(image.items);
        const field = reader.field(0).?;
        const q: contract.Input = .{ .sparse = .{ .indices = &.{ 3, 7 }, .values = &.{ 1.0, 2.0 } } };
        const scored = try field.scoreControlled(0, q, null);
        // Compute expected from persisted inverted postings.
        const pl3 = field.postingList(3);
        const pl7 = field.postingList(7);
        const v3: f32 = switch (dt) {
            .float16 => @as(f16, @bitCast(formats.getU16(pl3.bytes, 4))),
            .uint8 => sparseU8Decode(pl3.bytes[4], pl3.params),
            .float32 => unreachable,
        };
        const v7: f32 = switch (dt) {
            .float16 => @as(f16, @bitCast(formats.getU16(pl7.bytes, 4))),
            .uint8 => sparseU8Decode(pl7.bytes[4], pl7.params),
            .float32 => unreachable,
        };
        try std.testing.expectEqual(@as(f32, @floatCast(@as(f64, v3) * 1.0 + @as(f64, v7) * 2.0)), scored);
    }

    // 3. multiRowRange resolves exact row range on unshared (!shared_rows) multi_dense segments.
    {
        var image: std.ArrayList(u8) = .empty;
        defer image.deinit(a);
        const inputs = [_]?contract.Input{
            .{ .multi_dense = .{ .values = &.{ 1.5, 2.5 }, .rows = 1 } },
            .{ .multi_dense = .{ .values = &.{ 3.5, 4.5, 5.5, 6.5 }, .rows = 2 } },
        };
        try write(&image, a, 2, &.{.{
            .field = 0,
            .kind = .multi_dense,
            .dimensions = 2,
            .metric = .dot,
            .rows = .{ .inputs = &inputs },
        }});
        // Rewrite into a valid legacy unshared (!shared_rows) image to test binary-search fallback.
        const shared_r = try Reader.init(image.items);
        const sf = shared_r.field(0).?;
        var unshared_body: std.ArrayList(u8) = .empty;
        defer unshared_body.deinit(a);
        var udata: std.ArrayList(u8) = .empty;
        defer udata.deinit(a);
        try formats.putU64(&unshared_body, a, 0);
        try formats.putU32(&udata, a, 1);
        for ([_]f32{ 1.5, 2.5 }) |v| try formats.putU32(&udata, a, @bitCast(v));
        try formats.putU64(&unshared_body, a, udata.items.len);
        try formats.putU32(&udata, a, 2);
        for ([_]f32{ 3.5, 4.5, 5.5, 6.5 }) |v| try formats.putU32(&udata, a, @bitCast(v));
        try formats.putU64(&unshared_body, a, udata.items.len);
        try unshared_body.appendSlice(a, udata.items);
        try unshared_body.appendSlice(a, sf.extra);
        var uimg: std.ArrayList(u8) = .empty;
        defer uimg.deinit(a);
        try formats.writeHeader(&uimg, a, magic);
        try formats.putU32(&uimg, a, 2);
        try formats.putU16(&uimg, a, 1);
        try formats.putU16(&uimg, a, 0);
        try uimg.append(a, @backingInt(Kind.multi_dense)); // shared_rows bit (128) = 0
        try formats.putU16(&uimg, a, 2);
        try uimg.append(a, @backingInt(vectors.Metric.dot));
        try uimg.append(a, @backingInt(Quantization.none));
        try uimg.append(a, @backingInt(Datatype.float32));
        try formats.putU64(&uimg, a, unshared_body.items.len);
        try uimg.appendSlice(a, unshared_body.items);
        try formats.putU32(&uimg, a, std.hash.crc.@"CRC-32/ISO-HDLC".hash(uimg.items));
        const ur = try Reader.init(uimg.items);
        const uf = ur.field(0).?;
        try std.testing.expect(!uf.shared_rows);
        try std.testing.expectEqual(Reader.Field.MultiRowRange{ .first = 0, .count = 1 }, uf.multiRowRange(0).?);
        try std.testing.expectEqual(Reader.Field.MultiRowRange{ .first = 1, .count = 2 }, uf.multiRowRange(1).?);
    }
}

test "ZS-389 validateScoringQuery datatype check, zero-norm cosine multi_dense rejection, and uint8 scoreControlled clamping" {
    const a = std.testing.allocator;
    // 1. validateScoringQuery enforces non-sparse field datatype (.float16 overflow & .uint8 zero-norm cosine).
    const f16_dense = schema_mod.FieldDef{ .name = "v", .type = .vector, .vector_kind = .dense, .dimensions = 2, .metric = .dot, .vector_datatype = .float16 };
    try std.testing.expectError(error.InvalidVector, validateScoringQuery(.{ .nearest = .{ .dense = &.{ 100000, 1 } } }, f16_dense));
    const u8_multi = schema_mod.FieldDef{ .name = "m", .type = .vector, .vector_kind = .multi_dense, .dimensions = 2, .metric = .cosine, .vector_datatype = .uint8 };
    try std.testing.expectError(error.InvalidVector, validateScoringQuery(.{ .nearest = .{ .multi_dense = .{ .values = &.{ 0.4, 0.4 }, .rows = 1 } } }, u8_multi));

    // 2. scoreInputs rejects zero-norm cosine on both dense and multi_dense.
    var exec = contract.Execution{ .options = .{} };
    try std.testing.expectError(error.InvalidVector, scoreInputs(.cosine, .{ .dense = &.{ 1, 0 } }, .{ .dense = &.{ 0, 0 } }, &exec));
    try std.testing.expectError(error.InvalidVector, scoreInputs(.cosine, .{ .multi_dense = .{ .values = &.{ 1, 0 }, .rows = 1 } }, .{ .multi_dense = .{ .values = &.{ 0, 0 }, .rows = 1 } }, &exec));

    // 3. Direct scoreControlled on .uint8 multi_dense clamps query values AND rejects zero-norm cosine.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    const dot_inputs = [_]?contract.Input{.{ .multi_dense = .{ .values = &.{ 2, 3 }, .rows = 1 } }};
    const cos_inputs = [_]?contract.Input{.{ .multi_dense = .{ .values = &.{ 1, 0 }, .rows = 1 } }};
    try write(&buf, a, 1, &.{
        .{ .field = 0, .kind = .multi_dense, .dimensions = 2, .metric = .dot, .datatype = .uint8, .rows = .{ .inputs = &dot_inputs } },
        .{ .field = 1, .kind = .multi_dense, .dimensions = 2, .metric = .cosine, .datatype = .uint8, .rows = .{ .inputs = &cos_inputs } },
    });
    const reader = try Reader.init(buf.items);
    const f_dot = reader.field(0).?;
    const f_cos = reader.field(1).?;
    // Query [-5.0, 2.9] clamps to [0, 2] under uint8 -> dot([2, 3], [0, 2]) = 6.0 (not -1.3).
    const clamped = try f_dot.scoreControlled(0, .{ .multi_dense = .{ .values = &.{ -5.0, 2.9 }, .rows = 1 } }, null);
    try std.testing.expectEqual(@as(f32, 6.0), clamped);
    // Query [0.4, 0.4] compacts to [0, 0] -> MUST return error.InvalidVector, never 1.0!
    try std.testing.expectError(error.InvalidVector, f_cos.scoreControlled(0, .{ .multi_dense = .{ .values = &.{ 0.4, 0.4 }, .rows = 1 } }, null));
}
