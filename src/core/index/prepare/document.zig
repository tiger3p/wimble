//! Validated, call-scoped document values. Input text stays borrowed; decoded
//! values, JSON source coordinates and stable field lookup belong to this arena.
const public = @import("../../model/document.zig");
const std = @import("std");
const schema_mod = @import("../../model/schema.zig");
const typed = @import("../../values/typed.zig");
const vector = @import("../../vector/search.zig");
const vector_values = @import("../../vector/extra.zig");
const terms = @import("../../storage/terms.zig");
const execution = @import("../../runtime/execution.zig");
const json_fields = @import("../../json/fields.zig");
const json_text = @import("../../json/text.zig");
const analysis = @import("../../analysis/analyzer.zig");

/// Only long fields whose validation already consumed the linear analyzer have
/// an entry. The document owns the token text even when a filter reuses a buffer.
const CheckedField = struct {
    input_index: usize,
    tokens: []const analysis.Token,
    ending: analysis.EndState,

    pub const Cursor = struct {
        remaining: []const analysis.Token,
        ending: analysis.EndState,

        pub fn stream(self: *Cursor) analysis.TokenStream {
            return .{ .ctx = self, .nextFn = next, .endFn = end };
        }
        fn next(ctx: *anyopaque, output: *analysis.TokenStream) bool {
            const self: *Cursor = @ptrCast(@alignCast(ctx));
            if (self.remaining.len == 0) return false;
            output.token = self.remaining[0];
            self.remaining = self.remaining[1..];
            return true;
        }
        fn end(ctx: *anyopaque) analysis.StreamEndError!analysis.EndState {
            const self: *Cursor = @ptrCast(@alignCast(ctx));
            return self.ending;
        }
    };
    pub fn cursor(self: CheckedField) Cursor {
        return .{ .remaining = self.tokens, .ending = self.ending };
    }
};

fn checkLongField(gpa: std.mem.Allocator, storage: std.mem.Allocator, schema: *const schema_mod.Schema, def: schema_mod.FieldDef, value: []const u8, index: usize, checked: ?*std.ArrayList(CheckedField)) !void {
    if (def.type == .text and def.analysis_chain == null and def.stop_words.len == 0 and
        std.mem.eql(u8, def.analyzer, "whitespace") and execution.borrowCurrent() == null)
    {
        if (!analysis.DirectWhitespaceStream.termsFit(value, terms.max_term_len)) return error.TermTooLong;
        return;
    }
    // Graph analysis constructs its own stream under its graph memory limit.
    const retain = checked != null and def.index_graph.mode == .reject;
    var work = std.heap.ArenaAllocator.init(gpa);
    defer work.deinit();
    const scratch = work.allocator();
    const analyzer = try schema.configureAnalyzer(scratch, def);
    var stream = try analyzer.tokenStream(scratch, value);
    var tokens: std.ArrayList(analysis.Token) = .empty;
    while (stream.next()) {
        var token = stream.token;
        if (token.text.len > terms.max_term_len) return error.TermTooLong;
        try execution.charge(token.text.len + 1);
        if (retain) {
            token.text = try storage.dupe(u8, token.text);
            try tokens.append(scratch, token);
        }
    }
    const ending = try stream.end();
    if (retain) try checked.?.append(storage, .{ .input_index = index, .tokens = try storage.dupe(analysis.Token, tokens.items), .ending = ending });
}

const Value = union(enum) {
    bytes: []const u8,
    json: json_text.Document,
    numeric: u64,
    vector: vector.Input,
    pub fn columnBytes(self: *const Value) []const u8 {
        return switch (self.*) {
            .bytes => |bytes| bytes,
            .json => |json| json.encoded,
            else => unreachable,
        };
    }
};
const Entry = struct { field: u16, value: Value };
const Range = struct { first: usize = 0, count: usize = 0 };

pub const Prepared = struct {
    pub const CheckedCursor = CheckedField.Cursor;
    arena: std.heap.ArenaAllocator,
    owns_arena: bool = true,
    checked_fields: []const CheckedField,
    document: schema_mod.Document,
    entries: []const Entry,
    order: []const usize,
    ranges: []const Range,

    pub fn init(gpa: std.mem.Allocator, schema: *const schema_mod.Schema, doc: schema_mod.Document) !Prepared {
        return initInput(false, .index, null, gpa, schema, doc);
    }

    pub fn initTyped(gpa: std.mem.Allocator, schema: *const schema_mod.Schema, doc: public.Document) !Prepared {
        return initInput(true, .index, null, gpa, schema, doc);
    }

    /// Borrow a caller-owned reusable arena for already-boundary-validated
    /// typed documents (skips redundant UTF-8 scan and pre-tokenization;
    /// `FieldMem.add` still enforces term-length bounds during single-pass inversion).
    pub fn initTrustedInArena(reusable: *std.heap.ArenaAllocator, gpa: std.mem.Allocator, schema: *const schema_mod.Schema, doc: public.Document) !Prepared {
        return initInput(true, .trusted, reusable, gpa, schema, doc);
    }

    pub fn fromAnalyzed(gpa: std.mem.Allocator, schema: *const schema_mod.Schema, doc: public.Document) !Prepared {
        return initInput(true, .replay, null, gpa, schema, doc);
    }
    /// An unpublished analysis sink checks every emitted term before accepting
    /// it. A failing token discards the entire in-memory analysis.
    pub fn forAnalysis(gpa: std.mem.Allocator, schema: *const schema_mod.Schema, doc: anytype) !Prepared {
        return initInput(@TypeOf(doc) == public.Document, .analysis, null, gpa, schema, doc);
    }

    pub fn validate(gpa: std.mem.Allocator, schema: *const schema_mod.Schema, doc: anytype) !void {
        var prepared = try initInput(@TypeOf(doc) == public.Document, .validate, null, gpa, schema, doc);
        defer prepared.deinit();
    }

    fn initInput(comptime is_typed: bool, comptime mode: enum { index, validate, analysis, replay, trusted }, borrowed_arena: ?*std.heap.ArenaAllocator, gpa: std.mem.Allocator, schema: *const schema_mod.Schema, source_doc: anytype) !Prepared {
        var storage = if (borrowed_arena) |ba| blk: {
            _ = ba.reset(.retain_capacity);
            const moved = ba.*;
            // Move slab ownership out of `ba` so auto-flush (`resetMemtable`)
            // cannot alias or double-free slabs while `Prepared` is live.
            ba.* = std.heap.ArenaAllocator.init(ba.child_allocator);
            break :blk moved;
        } else std.heap.ArenaAllocator.init(gpa);
        errdefer {
            if (borrowed_arena) |ba| {
                if (storage.queryCapacity() > 1024 * 1024) _ = storage.reset(.free_all);
                ba.deinit();
                ba.* = storage;
            } else {
                storage.deinit();
            }
        }
        const a = storage.allocator();
        var total = source_doc.fields.len;
        if (!is_typed) for ([_]usize{ source_doc.vectors.len, source_doc.sparse_vectors.len, source_doc.multi_vectors.len }) |n| {
            total = std.math.add(usize, total, n) catch return error.OutOfMemory;
        };
        // Typed values and the textual views used by the common append path
        // share one allocation and one call-scoped lifetime.
        var typed_storage = if (is_typed) try std.MultiArrayList(struct {
            entry: Entry,
            source: schema_mod.DocField,
        }).initCapacity(a, total) else {};
        if (is_typed) typed_storage.len = total;
        const entries = if (is_typed) typed_storage.items(.entry) else try a.alloc(Entry, total);
        const ranges = try a.alloc(Range, schema.numFields());
        const doc: schema_mod.Document = if (is_typed) .{ .fields = typed_storage.items(.source) } else source_doc;
        @memset(ranges, .{});
        var checked: std.ArrayList(CheckedField) = .empty;
        var at: usize = 0;
        for (source_doc.fields, 0..) |source, input_index| {
            const fid = if (is_typed) source.field else source.field_id;
            if (fid >= ranges.len) return error.UnknownField;
            const field_def = schema.field(fid);
            if (is_typed) try source.value.validateType(field_def);
            const text = if (is_typed) switch (source.value) {
                .string, .binary, .json => |v| v,
                else => "",
            } else source.value;
            const f = schema_mod.DocField{ .field_id = fid, .value = text };
            const def = field_def;
            if (ranges[f.field_id].count != 0 and !def.multi_valued) return error.DuplicateDocumentField;
            ranges[f.field_id].count += 1;
            if (f.value.len > std.math.maxInt(u32)) return error.FieldTooLong;
            if (mode != .trusted and (def.indexed or def.fast) and (def.type == .text or def.type == .string)) {
                if (!std.unicode.utf8ValidateSlice(f.value)) return error.InvalidUtf8;
                // Graph rewrites may remove a source token. Preserve the
                // pre-graph term limit even when the final graph omits it.
                const check_linear = mode == .index or mode == .validate or (mode == .analysis and def.index_graph.mode == .flatten);
                if (check_linear and def.indexed and f.value.len > terms.max_term_len) {
                    try checkLongField(gpa, a, schema, def, f.value, input_index, if (mode == .index) &checked else null);
                }
            }
            const value: Value = if (is_typed and def.type.isNumeric())
                .{ .numeric = try source.value.numeric() }
            else if (is_typed and def.type == .vector) blk: {
                try vector_values.validateStored(source.value.vector, def.vector_kind, def.dimensions, def.metric, def.vector_datatype);
                break :blk .{ .vector = source.value.vector };
            } else if (def.type == .json and def.stored and !def.json_options.analyzed_strings)
                .{ .bytes = try json_fields.encodeStored(a, def.json_options, f.value) }
            else if (is_typed and def.type.isTypedColumn() and !(def.type == .json and def.indexed and def.json_options.analyzed_strings))
                .{ .bytes = try source.value.column(a, def) }
            else if (def.type.isNumeric())
                .{ .numeric = try typed.parseNumeric(def.type, f.value) }
            else if (def.type == .json and def.indexed and def.json_options.analyzed_strings)
                .{ .json = try json_text.prepare(a, def.json_options, f.value) }
            else if (def.type.isTypedColumn())
                .{ .bytes = try typed.encode(a, def, f.value) }
            else if (def.type == .vector) blk: {
                const parsed = try vector_values.parseJson(a, f.value, def.vector_kind, def.dimensions, def.metric);
                try vector_values.validateStored(parsed, def.vector_kind, def.dimensions, def.metric, def.vector_datatype);
                break :blk .{ .vector = parsed };
            } else
                .{ .bytes = f.value };
            if (is_typed) {
                const stored = if (def.stored) try source.value.stored(a) else text;
                if (stored.len > std.math.maxInt(u32)) return error.FieldTooLong;
                @constCast(doc.fields)[input_index] = .{ .field_id = fid, .value = stored };
            }
            entries[at] =
                .{ .field = f.field_id, .value = value };
            at += 1;
        }
        for (doc.vectors) |v| {
            const input: vector.Input = .{ .dense = v.values };
            try validateVector(schema, ranges, v.field_id, input);
            entries[at] = .{ .field = v.field_id, .value = .{ .vector = input } };
            at += 1;
        }
        for (doc.sparse_vectors) |v| {
            const input: vector.Input = .{ .sparse = .{ .indices = v.indices, .values = v.values } };
            try validateVector(schema, ranges, v.field_id, input);
            entries[at] = .{ .field = v.field_id, .value = .{ .vector = input } };
            at += 1;
        }
        for (doc.multi_vectors) |v| {
            const input: vector.Input = .{ .multi_dense = .{ .values = v.values, .rows = v.rows } };
            try validateVector(schema, ranges, v.field_id, input);
            entries[at] = .{ .field = v.field_id, .value = .{ .vector = input } };
            at += 1;
        }
        // Stable counting layout: one schema pass and one input pass, without
        // per-field lists or sorting. Reverse filling preserves input order.
        const order = try a.alloc(usize, total);
        var first: usize = 0;
        for (ranges) |*range| {
            range.first = first;
            first += range.count;
        }
        var remaining = entries.len;
        while (remaining != 0) {
            remaining -= 1;
            const range = &ranges[entries[remaining].field];
            range.count -= 1;
            order[range.first + range.count] = remaining;
        }
        for (ranges, 0..) |*range, i| {
            range.count = (if (i + 1 < ranges.len) ranges[i + 1].first else total) - range.first;
        }
        return .{ .arena = storage, .owns_arena = borrowed_arena == null, .checked_fields = checked.items, .document = doc, .entries = entries, .order = order, .ranges = ranges };
    }

    fn validateVector(schema: *const schema_mod.Schema, ranges: []Range, fid: u16, input: vector.Input) !void {
        if (fid >= ranges.len) return error.UnknownField;
        if (ranges[fid].count != 0) return error.DuplicateDocumentField;
        ranges[fid].count = 1;
        const def = schema.field(fid);
        if (def.type != .vector) return error.NotVector;
        try vector_values.validateStored(input, def.vector_kind, def.dimensions, def.metric, def.vector_datatype);
    }

    /// Canonical stored representation shared by native append and size planning.
    pub fn storedFields(self: *const Prepared, schema: *const schema_mod.Schema, scratch: std.mem.Allocator) ![]const @import("../../storage/docstore.zig").StoredField {
        const stored_fields_codec = @import("../../storage/docstore.zig");
        const doc = self.document;
        // 저장 필드 직렬화
        var stored_fields: std.ArrayList(stored_fields_codec.StoredField) = .empty;
        for (doc.fields) |f| {
            const def = schema.field(f.field_id);
            if (def.stored) try stored_fields.append(scratch, .{ .field_id = f.field_id, .value = f.value });
        }
        for (doc.vectors) |v| {
            if (schema.field(v.field_id).stored) try stored_fields.append(scratch, .{
                .field_id = v.field_id,
                .value = try std.json.Stringify.valueAlloc(scratch, v.values, .{}),
            });
        }
        for (doc.sparse_vectors) |v| if (schema.field(v.field_id).stored) {
            try stored_fields.append(scratch, .{ .field_id = v.field_id, .value = try std.json.Stringify.valueAlloc(scratch, vector.Sparse{ .indices = v.indices, .values = v.values }, .{}) });
        };
        for (doc.multi_vectors) |v| if (schema.field(v.field_id).stored) {
            const dimensions = schema.field(v.field_id).dimensions;
            const rows = try scratch.alloc([]const f32, v.rows);
            for (rows, 0..) |*row, i| row.* = v.values[i * dimensions ..][0..dimensions];
            try stored_fields.append(scratch, .{ .field_id = v.field_id, .value = try std.json.Stringify.valueAlloc(scratch, rows, .{}) });
        };
        return stored_fields.items;
    }

    pub fn deinit(self: *Prepared) void {
        if (self.owns_arena) self.arena.deinit();
        self.* = undefined;
    }

    pub fn releaseInto(self: *Prepared, borrowed: *std.heap.ArenaAllocator) void {
        std.debug.assert(!self.owns_arena);
        if (self.arena.queryCapacity() > 1024 * 1024) _ = self.arena.reset(.free_all);
        borrowed.deinit();
        borrowed.* = self.arena;
        self.arena = undefined;
    }

    pub const Iterator = struct {
        entries: []const Entry,
        indices: []const usize,
        at: usize = 0,
        pub fn next(self: *Iterator) ?*const Value {
            if (self.at == self.indices.len) return null;
            const index = self.indices[self.at];
            self.at += 1;
            return &self.entries[index].value;
        }
    };

    pub fn field(self: *const Prepared, fid: usize) Iterator {
        const range = self.ranges[fid];
        return .{ .entries = self.entries, .indices = self.order[range.first..][0..range.count] };
    }

    /// Preserve the existing last matching textual vector input selection.
    pub fn vectorInput(self: *const Prepared, fid: usize) ?vector.Input {
        const range = self.ranges[fid];
        if (range.count == 0) return null;
        return self.entries[self.order[range.first + range.count - 1]].value.vector;
    }
};
