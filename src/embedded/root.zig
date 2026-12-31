//! High-level embedded JSON facade over Wimble's pure-Zig core (`@import("wimble")`).
//!
//! Single source of truth shared by both the `wimble` CLI (`src/cli/main.zig`)
//! and the C ABI shared library (`src/c_api/root.zig` / `include/wimble.h`).
//! Keeps `src/core/` 100% untouched, pure Zig, with zero C dependencies.
const std = @import("std");
const wimble = @import("wimble");

const Allocator = std.mem.Allocator;

pub const version = "0.3.1";

pub const EmbeddedError = error{
    InvalidSchema,
    InvalidDocument,
    InvalidQuery,
    UnknownField,
    FieldTypeMismatch,
    IndexNotOpen,
    ReadOnlyIndex,
};

pub const Index = struct {
    gpa: Allocator,
    io: std.Io,
    path: []u8,
    writer_opt: ?wimble.IndexWriter = null,
    reader_opt: ?wimble.IndexReader = null,

    pub fn create(gpa: Allocator, io: std.Io, path: []const u8, schema_json: []const u8) !Index {
        var schema = try parseSchemaJson(gpa, schema_json);
        defer schema.deinit();

        const path_owned = try gpa.dupe(u8, path);
        errdefer gpa.free(path_owned);

        var writer = try wimble.IndexWriter.create(gpa, io, path_owned, &schema);
        errdefer writer.deinit();
        // Publish initial manifest so an immediate `open()` or `search()` on an empty index works.
        try writer.commit();

        return .{
            .gpa = gpa,
            .io = io,
            .path = path_owned,
            .writer_opt = writer,
            .reader_opt = null,
        };
    }

    pub fn open(gpa: Allocator, io: std.Io, path: []const u8) !Index {
        const path_owned = try gpa.dupe(u8, path);
        errdefer gpa.free(path_owned);

        var writer = try wimble.IndexWriter.open(gpa, io, path_owned);
        errdefer writer.deinit();

        return .{
            .gpa = gpa,
            .io = io,
            .path = path_owned,
            .writer_opt = writer,
            .reader_opt = null,
        };
    }

    /// Open a lock-free read-only view without acquiring the exclusive writer lock.
    pub fn openReadOnly(gpa: Allocator, io: std.Io, path: []const u8) !Index {
        const path_owned = try gpa.dupe(u8, path);
        errdefer gpa.free(path_owned);

        var reader = try wimble.IndexReader.open(gpa, io, path_owned);
        errdefer reader.deinit();

        return .{
            .gpa = gpa,
            .io = io,
            .path = path_owned,
            .writer_opt = null,
            .reader_opt = reader,
        };
    }

    pub fn deinit(self: *Index) void {
        if (self.reader_opt) |*r| r.deinit();
        if (self.writer_opt) |*w| w.deinit();
        self.gpa.free(self.path);
        self.* = undefined;
    }

    fn requireWriter(self: *Index) !*wimble.IndexWriter {
        return if (self.writer_opt) |*w| w else error.ReadOnlyIndex;
    }

    fn ensureReader(self: *Index) !*wimble.IndexReader {
        if (self.reader_opt) |*r| {
            _ = try r.refresh();
            return r;
        }
        self.reader_opt = try wimble.IndexReader.open(self.gpa, self.io, self.path);
        return &self.reader_opt.?;
    }

    /// Parse a single JSON object OR a JSON array of objects and add to the writer.
    /// Returns the number of documents added. Caller must call `commit()` to make visible.
    pub fn addJson(self: *Index, doc_json: []const u8) !u64 {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, doc_json, .{}) catch {
            return error.InvalidDocument;
        };

        switch (parsed) {
            .object => |obj| {
                try self.addJsonObject(arena, obj);
                return 1;
            },
            .array => |arr| {
                var added: u64 = 0;
                for (arr.items) |item| {
                    if (item != .object) return error.InvalidDocument;
                    try self.addJsonObject(arena, item.object);
                    added += 1;
                }
                return added;
            },
            else => return error.InvalidDocument,
        }
    }

    /// Atomically delete matching documents by `(key_field, key_value)` and add replacement doc.
    pub fn updateJson(self: *Index, key_field: []const u8, key_value: []const u8, doc_json: []const u8) !u64 {
        const writer = try self.requireWriter();
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, doc_json, .{}) catch {
            return error.InvalidDocument;
        };
        if (parsed != .object) return error.InvalidDocument;
        const doc = try buildTypedDocument(arena, &writer.mn.schema, parsed.object);
        const deleted = try writer.updateDocument(key_field, key_value, doc);
        return @intCast(deleted);
    }

    fn addJsonObject(self: *Index, arena: Allocator, obj: std.json.ObjectMap) !void {
        const writer = try self.requireWriter();
        const doc = try buildTypedDocument(arena, &writer.mn.schema, obj);
        try writer.addDocument(doc);
    }

    pub fn commit(self: *Index) !void {
        const writer = try self.requireWriter();
        try writer.commit();
        if (self.reader_opt) |*r| {
            _ = try r.refresh();
        }
    }

    pub fn rollback(self: *Index) !void {
        const writer = try self.requireWriter();
        try writer.rollback();
    }

    pub fn optimize(self: *Index) !void {
        const writer = try self.requireWriter();
        try writer.optimize();
        if (self.reader_opt) |*r| {
            _ = try r.refresh();
        }
    }

    pub fn deleteTerm(self: *Index, field_name: []const u8, term: []const u8) !u64 {
        const writer = try self.requireWriter();
        const fid = writer.mn.schema.fieldByName(field_name) orelse return error.UnknownField;
        const def = writer.mn.schema.field(fid);
        const deleted = if (def.type == .string)
            try writer.deleteExactTerm(field_name, term)
        else
            try writer.deleteTerm(field_name, term);
        return @intCast(deleted);
    }

    pub fn deleteQuery(self: *Index, query_str: []const u8) !u64 {
        const writer = try self.requireWriter();
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const query = try parseQueryOrAll(arena, &writer.mn.schema, query_str);
        const deleted = try writer.deleteQuery(query);
        return @intCast(deleted);
    }

    pub fn searchJson(self: *Index, req_json: []const u8) ![]u8 {
        const reader = try self.ensureReader();
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const root_val = std.json.parseFromSliceLeaky(std.json.Value, arena, req_json, .{}) catch {
            return error.InvalidQuery;
        };
        if (root_val != .object) return error.InvalidQuery;
        const req = root_val.object;

        const query_str = try optString(req, "query");
        const filter_str = try optString(req, "filter");
        const limit: usize = if (req.get("limit")) |lv| switch (lv) {
            .integer => |n| if (n <= 0) 0 else @intCast(@min(n, 100_000)),
            else => return error.InvalidQuery,
        } else 10;

        const filter_q: ?wimble.Query = if (filter_str) |fs| blk: {
            const trimmed = std.mem.trim(u8, fs, " \t\r\n");
            if (trimmed.len == 0) break :blk null;
            break :blk try wimble.query_parser.parse(arena, &reader.schema, trimmed);
        } else null;

        var total_hits: u64 = 0;
        var hits: []const wimble.Hit = &.{};
        var base_query: ?wimble.Query = null;

        if (req.get("vector")) |vec_val| {
            if (vec_val != .object) return error.InvalidQuery;
            const vobj = vec_val.object;
            const field_name = (try optString(vobj, "field")) orelse return error.InvalidQuery;
            const fid = reader.schema.fieldByName(field_name) orelse return error.UnknownField;
            const fdef = reader.schema.field(fid);
            if (fdef.type != .vector) return error.FieldTypeMismatch;

            const vec_mode = try parseVectorSearchMode(try optString(vobj, "mode"));
            var vec_opts: wimble.vector.SearchOptions = .{ .mode = vec_mode };
            if (vobj.get("ef_search")) |ev| {
                if (ev != .integer or ev.integer <= 0 or ev.integer > 1_000_000) return error.InvalidQuery;
                vec_opts.ef_search = @intCast(ev.integer);
            }
            if (vobj.get("rescore_multiplier")) |rmv| {
                if (rmv != .integer or rmv.integer <= 0 or rmv.integer > 1000) return error.InvalidQuery;
                vec_opts.rescore_multiplier = @intCast(rmv.integer);
            }

            const vec_input: @FieldType(wimble.Value, "vector") = switch (fdef.vector_kind) {
                .sparse => .{ .sparse = try parseSparseVector(arena, vobj) },
                .multi_dense => .{ .multi_dense = try parseMultiDenseVector(arena, fdef.dimensions, vobj.get("values") orelse return error.InvalidQuery) },
                .dense => .{ .dense = try parseDenseVector(arena, vobj.get("values") orelse return error.InvalidQuery) },
            };

            const has_lexical = query_str != null and std.mem.trim(u8, query_str.?, " \t\r\n").len > 0;
            if (has_lexical) {
                const lex_q = try wimble.query_parser.parse(arena, &reader.schema, std.mem.trim(u8, query_str.?, " \t\r\n"));
                base_query = try combineWithFilter(arena, lex_q, filter_q);
                var h_opts: wimble.HybridOptions = .{ .vector_search = vec_opts };
                if (vobj.get("hybrid")) |hv| {
                    if (hv != .object) return error.InvalidQuery;
                    if (hv.object.get("rrf_k")) |rk| h_opts.rrf_k = try jsonNumberF32(rk);
                    if (hv.object.get("lexical_weight")) |lw| h_opts.lexical_weight = try jsonNumberF32(lw);
                    if (hv.object.get("vector_weight")) |vw| h_opts.vector_weight = try jsonNumberF32(vw);
                    if (hv.object.get("lexical_candidates")) |lc| h_opts.lexical_candidates = try jsonPositiveUsize(lc);
                    if (hv.object.get("vector_candidates")) |vc| h_opts.vector_candidates = try jsonPositiveUsize(vc);
                }
                hits = try reader.hybridInput(arena, lex_q, fid, vec_input, limit, filter_q, h_opts);
                total_hits = hits.len;
            } else {
                const res = try reader.vectorSearch(arena, fid, vec_input, limit, filter_q, vec_opts);
                hits = res.hits;
                total_hits = res.hits.len;
            }
        } else {
            const lex_q = try parseQueryOrAll(arena, &reader.schema, query_str orelse "*");
            const effective_q = try combineWithFilter(arena, lex_q, filter_q);
            base_query = effective_q;
            total_hits = try reader.count(arena, effective_q);

            if (req.get("sort")) |sv| {
                if (sv != .object) return error.InvalidQuery;
                const sort_spec = try parseSortSpec(&reader.schema, sv.object);
                hits = try reader.searchSorted(arena, effective_q, sort_spec, limit);
            } else {
                hits = try reader.search(arena, effective_q, limit);
            }
        }

        // Build compact JSON response in a single flat buffer.
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);

        try out.appendSlice(self.gpa, "{\"total_hits\":");
        try out.print(self.gpa, "{d},\"num_docs\":{d},\"num_segments\":{d},\"hits\":[", .{
            total_hits,
            reader.numDocs(),
            reader.numSegments(),
        });

        for (hits, 0..) |hit, i| {
            if (i != 0) try out.append(self.gpa, ',');
            try out.print(self.gpa, "{{\"segment\":{d},\"doc_id\":{d},\"score\":", .{
                hit.segment_ord,
                hit.doc_id,
            });
            try appendFiniteFloat(&out, self.gpa, hit.score);
            try out.appendSlice(self.gpa, ",\"fields\":");
            try appendStoredFieldsJson(&out, self.gpa, arena, reader, hit);
            try out.append(self.gpa, '}');
        }
        try out.append(self.gpa, ']');

        if (req.get("aggs")) |aggs_val| {
            if (aggs_val != .object) return error.InvalidQuery;
            const agg_q = base_query orelse try combineWithFilter(
                arena,
                try parseQueryOrAll(arena, &reader.schema, query_str orelse "*"),
                filter_q,
            );
            try out.appendSlice(self.gpa, ",\"aggregations\":{");
            var it = aggs_val.object.iterator();
            var first_agg = true;
            while (it.next()) |entry| {
                if (!first_agg) try out.append(self.gpa, ',');
                first_agg = false;
                try appendJsonString(&out, self.gpa, entry.key_ptr.*);
                try out.append(self.gpa, ':');
                try appendAggregationJson(&out, self.gpa, reader, agg_q, entry.value_ptr.*);
            }
            try out.append(self.gpa, '}');
        }

        try out.append(self.gpa, '}');
        return out.toOwnedSlice(self.gpa);
    }

    pub fn statsJson(self: *Index) ![]u8 {
        const reader = try self.ensureReader();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);

        try out.appendSlice(self.gpa, "{\"path\":");
        try appendJsonString(&out, self.gpa, self.path);
        try out.print(self.gpa, ",\"num_docs\":{d},\"num_segments\":{d},\"field_count\":{d}}}", .{
            reader.numDocs(),
            reader.numSegments(),
            reader.schema.fields.items.len,
        });
        return out.toOwnedSlice(self.gpa);
    }

    pub fn schemaJson(self: *Index) ![]u8 {
        if (self.writer_opt) |*w| {
            return serializeSchemaJson(self.gpa, &w.mn.schema);
        }
        const reader = try self.ensureReader();
        return serializeSchemaJson(self.gpa, &reader.schema);
    }

    pub fn checkPath(gpa: Allocator, io: std.Io, path: []const u8) !void {
        try wimble.maintenance.checkIndex(gpa, io, path);
    }
};

pub fn defaultSchemaJson() []const u8 {
    return
        \\{
        \\  "fields": [
        \\    {"name": "id", "type": "string", "indexed": true, "stored": true, "fast": true},
        \\    {"name": "title", "type": "text", "indexed": true, "stored": true, "offsets": true},
        \\    {"name": "body", "type": "text", "indexed": true, "stored": true, "offsets": true},
        \\    {"name": "tags", "type": "string", "indexed": true, "stored": true, "fast": true, "multi_valued": true}
        \\  ]
        \\}
    ;
}

pub fn parseSchemaJson(gpa: Allocator, raw: []const u8) !wimble.Schema {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch {
        return error.InvalidSchema;
    };
    if (parsed != .object) return error.InvalidSchema;
    const fields_val = parsed.object.get("fields") orelse return error.InvalidSchema;
    if (fields_val != .array or fields_val.array.items.len == 0) return error.InvalidSchema;

    var schema = wimble.Schema.init(gpa);
    errdefer schema.deinit();

    for (fields_val.array.items) |item| {
        if (item != .object) return error.InvalidSchema;
        const obj = item.object;
        const name = (try optString(obj, "name")) orelse return error.InvalidSchema;
        if (name.len == 0) return error.InvalidSchema;
        const type_str = (try optString(obj, "type")) orelse return error.InvalidSchema;
        const ftype = parseFieldType(type_str) orelse return error.InvalidSchema;

        var def: wimble.FieldDef = .{
            .name = name,
            .type = ftype,
        };
        if (obj.get("indexed")) |v| def.indexed = try jsonBool(v);
        if (obj.get("stored")) |v| def.stored = try jsonBool(v);
        if (obj.get("positions")) |v| def.positions = try jsonBool(v);
        if (obj.get("offsets")) |v| def.offsets = try jsonBool(v);
        if (obj.get("fast")) |v| def.fast = try jsonBool(v);
        if (obj.get("filter_index")) |v| def.filter_index = try jsonBool(v);
        if (obj.get("multi_valued")) |v| def.multi_valued = try jsonBool(v);
        if (try optString(obj, "analyzer")) |an| def.analyzer = an;
        if (try optString(obj, "query_analyzer")) |qan| def.query_analyzer = qan;

        if (ftype == .vector) {
            if (try optString(obj, "vector_kind")) |vk| {
                def.vector_kind = parseVectorKind(vk) orelse return error.InvalidSchema;
            }
            if (def.vector_kind == .sparse) {
                def.metric = .dot;
                def.vector_index.algorithm = .flat;
            }
            if (obj.get("dimensions")) |dv| {
                if (dv != .integer or dv.integer < 0 or dv.integer > std.math.maxInt(u16)) return error.InvalidSchema;
                def.dimensions = @intCast(dv.integer);
            }
            if ((def.vector_kind == .dense or def.vector_kind == .multi_dense) and def.dimensions == 0) return error.InvalidSchema;
            if (try optString(obj, "metric")) |ms| {
                def.metric = parseMetric(ms) orelse return error.InvalidSchema;
            }
            if (try optString(obj, "vector_datatype")) |dts| {
                def.vector_datatype = parseDatatype(dts) orelse return error.InvalidSchema;
            }
            if (try optString(obj, "algorithm")) |as| {
                def.vector_index.algorithm = parseVectorAlgo(as) orelse return error.InvalidSchema;
            }
            if (try optString(obj, "quantization")) |qs| {
                def.vector_index.quantization = parseQuantization(qs) orelse return error.InvalidSchema;
            }
            if (obj.get("on_disk")) |odv| {
                def.vector_index.on_disk = try jsonBool(odv);
            }
            if (obj.get("m")) |mv| {
                if (mv != .integer or mv.integer < 2 or mv.integer > 64) return error.InvalidSchema;
                def.vector_index.hnsw.m = @intCast(mv.integer);
            }
            if (obj.get("ef_construction")) |efv| {
                if (efv != .integer or efv.integer < 2 or efv.integer > std.math.maxInt(u16)) return error.InvalidSchema;
                def.vector_index.hnsw.ef_construction = @intCast(efv.integer);
            }
            if (obj.get("muvera")) |mv_obj| {
                if (mv_obj != .object) return error.InvalidSchema;
                const m = mv_obj.object;
                if (m.get("num_repetitions")) |rv| {
                    if (rv != .integer or rv.integer < 1 or rv.integer > 64) return error.InvalidSchema;
                    def.vector_index.muvera.num_repetitions = @intCast(rv.integer);
                }
                if (m.get("simhash_projections")) |sv| {
                    if (sv != .integer or sv.integer < 1 or sv.integer > 8) return error.InvalidSchema;
                    def.vector_index.muvera.simhash_projections = @intCast(sv.integer);
                }
                if (m.get("projection_dimensions")) |pv| {
                    if (pv != .integer or pv.integer < 1 or pv.integer > 4096) return error.InvalidSchema;
                    def.vector_index.muvera.projection_dimensions = @intCast(pv.integer);
                }
                if (m.get("rescore_multiplier")) |rmv| {
                    if (rmv != .integer or rmv.integer < 1 or rmv.integer > 255) return error.InvalidSchema;
                    def.vector_index.muvera.rescore_multiplier = @intCast(rmv.integer);
                }
                if (m.get("seed")) |sdv| {
                    if (sdv != .integer or sdv.integer < 0) return error.InvalidSchema;
                    def.vector_index.muvera.seed = @intCast(sdv.integer);
                }
            }
            if (try optString(obj, "sparse_modifier")) |sms| {
                def.sparse_modifier = parseSparseModifier(sms) orelse return error.InvalidSchema;
            }
            try def.vector_index.validate();
        }

        _ = try schema.addField(def);
    }

    return schema;
}

pub fn serializeSchemaJson(gpa: Allocator, schema: *const wimble.Schema) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa, "{\"fields\":[");
    for (schema.fields.items, 0..) |f, i| {
        if (i != 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "{\"name\":");
        try appendJsonString(&out, gpa, f.name);
        try out.appendSlice(gpa, ",\"type\":");
        try appendJsonString(&out, gpa, f.type.name());
        try out.print(gpa, ",\"indexed\":{s},\"stored\":{s},\"fast\":{s},\"multi_valued\":{s}", .{
            if (f.indexed) "true" else "false",
            if (f.stored) "true" else "false",
            if (f.fast) "true" else "false",
            if (f.multi_valued) "true" else "false",
        });
        if (f.type == .text) {
            try out.appendSlice(gpa, ",\"analyzer\":");
            try appendJsonString(&out, gpa, f.analyzer);
        } else if (f.type == .vector) {
            try out.print(gpa, ",\"vector_kind\":\"{s}\",\"dimensions\":{d},\"metric\":\"{s}\",\"algorithm\":\"{s}\",\"quantization\":\"{s}\"", .{
                @tagName(f.vector_kind),
                f.dimensions,
                @tagName(f.metric),
                @tagName(f.vector_index.algorithm),
                @tagName(f.vector_index.quantization),
            });
            if (f.vector_datatype != .float32) {
                try out.print(gpa, ",\"vector_datatype\":\"{s}\"", .{@tagName(f.vector_datatype)});
            }
            if (f.vector_index.on_disk) {
                try out.appendSlice(gpa, ",\"on_disk\":true");
            }
            if (f.vector_index.algorithm == .muvera) {
                const mv = f.vector_index.muvera;
                try out.print(
                    gpa,
                    ",\"muvera\":{{\"num_repetitions\":{d},\"simhash_projections\":{d},\"projection_dimensions\":{d},\"rescore_multiplier\":{d},\"seed\":{d}}}",
                    .{ mv.num_repetitions, mv.simhash_projections, mv.projection_dimensions, mv.rescore_multiplier, mv.seed },
                );
            }
        }
        try out.append(gpa, '}');
    }
    try out.appendSlice(gpa, "]}");
    return out.toOwnedSlice(gpa);
}

fn buildTypedDocument(arena: Allocator, schema: *const wimble.Schema, obj: std.json.ObjectMap) !wimble.TypedDocument {
    var fields: std.ArrayList(wimble.TypedField) = .empty;

    var it = obj.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (val == .null) continue;

        const fid = schema.fieldByName(name) orelse return error.UnknownField;
        const def = schema.field(fid);

        if (def.type == .vector) {
            const vec_input = try parseVectorFieldValue(arena, def, val);
            try fields.append(arena, .{ .field = fid, .value = .{ .vector = vec_input } });
        } else if (def.multi_valued and val == .array) {
            for (val.array.items) |elem| {
                if (elem == .null) continue;
                try fields.append(arena, .{ .field = fid, .value = try parseScalarFieldValue(arena, def, elem) });
            }
        } else {
            try fields.append(arena, .{ .field = fid, .value = try parseScalarFieldValue(arena, def, val) });
        }
    }

    return .{ .fields = try fields.toOwnedSlice(arena) };
}

fn parseScalarFieldValue(arena: Allocator, def: wimble.FieldDef, val: std.json.Value) !wimble.Value {
    return switch (def.type) {
        .text, .string => switch (val) {
            .string => |s| .{ .string = s },
            else => error.FieldTypeMismatch,
        },
        .u64 => switch (val) {
            .integer => |n| if (n < 0) error.InvalidDocument else .{ .u64 = @intCast(n) },
            else => error.FieldTypeMismatch,
        },
        .i64 => switch (val) {
            .integer => |n| .{ .i64 = n },
            else => error.FieldTypeMismatch,
        },
        .date => switch (val) {
            .integer => |n| .{ .date = .{ .unix_micros = n } },
            else => error.FieldTypeMismatch,
        },
        .f64 => .{ .f64 = try jsonNumberF64(val) },
        .f32 => .{ .f32 = try jsonNumberF32(val) },
        .boolean => switch (val) {
            .bool => |b| .{ .boolean = b },
            else => error.FieldTypeMismatch,
        },
        .binary => switch (val) {
            .string => |b64| blk: {
                const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.InvalidDocument;
                const decoded = try arena.alloc(u8, decoded_len);
                std.base64.standard.Decoder.decode(decoded, b64) catch return error.InvalidDocument;
                break :blk .{ .binary = decoded };
            },
            else => error.FieldTypeMismatch,
        },
        .json => blk: {
            const raw = try std.json.Stringify.valueAlloc(arena, val, .{});
            break :blk .{ .json = raw };
        },
        else => error.FieldTypeMismatch,
    };
}

fn parseVectorFieldValue(arena: Allocator, def: wimble.FieldDef, val: std.json.Value) !@FieldType(wimble.Value, "vector") {
    return switch (def.vector_kind) {
        .dense => .{ .dense = try parseDenseVector(arena, val) },
        .sparse => blk: {
            if (val != .object) return error.FieldTypeMismatch;
            break :blk .{ .sparse = try parseSparseVector(arena, val.object) };
        },
        .multi_dense => .{ .multi_dense = try parseMultiDenseVector(arena, def.dimensions, val) },
    };
}

fn parseMultiDenseVector(arena: Allocator, dimensions: u16, val: std.json.Value) !wimble.vector.MultiDense {
    if (dimensions == 0 or val != .array or val.array.items.len == 0 or val.array.items.len > std.math.maxInt(u32)) return error.InvalidDocument;
    const rows = val.array.items.len;
    const total = std.math.mul(usize, rows, dimensions) catch return error.InvalidDocument;
    const out = try arena.alloc(f32, total);
    for (val.array.items, 0..) |row_val, r| {
        if (row_val != .array or row_val.array.items.len != dimensions) return error.InvalidDocument;
        for (row_val.array.items, 0..) |item, d| {
            const f = try jsonNumberF32(item);
            if (!std.math.isFinite(f)) return error.InvalidDocument;
            out[r * dimensions + d] = f;
        }
    }
    return .{ .values = out, .rows = @intCast(rows) };
}

fn parseDenseVector(arena: Allocator, val: std.json.Value) ![]const f32 {
    if (val != .array or val.array.items.len == 0) return error.InvalidDocument;
    const out = try arena.alloc(f32, val.array.items.len);
    for (val.array.items, 0..) |item, i| {
        const f = try jsonNumberF32(item);
        if (!std.math.isFinite(f)) return error.InvalidDocument;
        out[i] = f;
    }
    return out;
}

fn parseSparseVector(arena: Allocator, obj: std.json.ObjectMap) !wimble.vector.Sparse {
    const idx_val = obj.get("indices") orelse return error.InvalidDocument;
    const val_val = obj.get("values") orelse return error.InvalidDocument;
    if (idx_val != .array or val_val != .array) return error.InvalidDocument;
    if (idx_val.array.items.len != val_val.array.items.len) return error.InvalidDocument;

    const n = idx_val.array.items.len;
    const indices = try arena.alloc(u32, n);
    const values = try arena.alloc(f32, n);
    for (idx_val.array.items, val_val.array.items, 0..) |iv, vv, i| {
        if (iv != .integer or iv.integer < 0 or iv.integer > std.math.maxInt(u32)) return error.InvalidDocument;
        const f = try jsonNumberF32(vv);
        if (!std.math.isFinite(f)) return error.InvalidDocument;
        indices[i] = @intCast(iv.integer);
        values[i] = f;
    }
    return .{ .indices = indices, .values = values };
}

fn parseQueryOrAll(arena: Allocator, schema: *const wimble.Schema, raw: []const u8) !wimble.Query {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "*")) {
        return .{ .root = .match_all };
    }
    return wimble.query_parser.parse(arena, schema, trimmed);
}

fn combineWithFilter(arena: Allocator, base: wimble.Query, filter_opt: ?wimble.Query) !wimble.Query {
    const filt = filter_opt orelse return base;
    if (base.root == .match_all) return filt;
    const musts = try arena.alloc(@TypeOf(base.root), 2);
    musts[0] = base.root;
    musts[1] = filt.root;
    return .{ .root = .{ .boolean = .{ .musts = musts, .shoulds = &.{}, .must_nots = &.{} } } };
}

fn parseSortSpec(schema: *const wimble.Schema, obj: std.json.ObjectMap) !wimble.SortSpec {
    const field_name = (try optString(obj, "field")) orelse return error.InvalidQuery;
    const desc = if (obj.get("desc")) |dv| try jsonBool(dv) else false;
    if (std.mem.eql(u8, field_name, "_score")) {
        return .{ .kind = .score, .desc = desc };
    }
    const fid = schema.fieldByName(field_name) orelse return error.UnknownField;
    const def = schema.field(fid);
    if (def.type.isNumeric()) {
        return .{ .kind = .numeric, .field = fid, .desc = desc };
    }
    if (def.type == .string or def.type == .text) {
        return .{ .kind = .string, .field = fid, .desc = desc };
    }
    return error.InvalidQuery;
}

fn appendStoredFieldsJson(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    arena: Allocator,
    reader: *const wimble.IndexReader,
    hit: wimble.Hit,
) !void {
    const stored = try reader.storedFields(arena, hit);
    try out.append(gpa, '{');

    // Group repeated values for multi-valued fields into JSON arrays while keeping
    // scalar fields as plain JSON values.
    var emitted = try arena.alloc(bool, reader.schema.fields.items.len);
    @memset(emitted, false);

    var first = true;
    for (stored) |sf| {
        if (sf.field >= emitted.len or emitted[sf.field]) continue;
        emitted[sf.field] = true;

        const def = reader.schema.field(sf.field);
        if (!first) try out.append(gpa, ',');
        first = false;
        try appendJsonString(out, gpa, def.name);
        try out.append(gpa, ':');

        if (def.multi_valued) {
            try out.append(gpa, '[');
            var first_el = true;
            for (stored) |sf2| {
                if (sf2.field != sf.field) continue;
                if (!first_el) try out.append(gpa, ',');
                first_el = false;
                try appendTypedValueJson(out, gpa, sf2.value);
            }
            try out.append(gpa, ']');
        } else {
            try appendTypedValueJson(out, gpa, sf.value);
        }
    }

    try out.append(gpa, '}');
}

fn appendTypedValueJson(out: *std.ArrayList(u8), gpa: Allocator, value: wimble.Value) !void {
    switch (value) {
        .string => |s| try appendJsonString(out, gpa, s),
        .u64 => |n| try out.print(gpa, "{d}", .{n}),
        .i64 => |n| try out.print(gpa, "{d}", .{n}),
        .date => |d| try out.print(gpa, "{d}", .{d.unix_micros}),
        .f64 => |f| try appendFiniteFloat(out, gpa, f),
        .f32 => |f| try appendFiniteFloat(out, gpa, f),
        .boolean => |b| try out.appendSlice(gpa, if (b) "true" else "false"),
        .json => |raw| try out.appendSlice(gpa, raw),
        .binary => |bytes| {
            const enc_len = std.base64.standard.Encoder.calcSize(bytes.len);
            const buf = try gpa.alloc(u8, enc_len);
            defer gpa.free(buf);
            _ = std.base64.standard.Encoder.encode(buf, bytes);
            try appendJsonString(out, gpa, buf);
        },
        .vector => |v| switch (v) {
            .dense => |slice| {
                try out.append(gpa, '[');
                for (slice, 0..) |f, i| {
                    if (i != 0) try out.append(gpa, ',');
                    try appendFiniteFloat(out, gpa, f);
                }
                try out.append(gpa, ']');
            },
            .sparse => |sp| {
                try out.appendSlice(gpa, "{\"indices\":[");
                for (sp.indices, 0..) |idx, i| {
                    if (i != 0) try out.append(gpa, ',');
                    try out.print(gpa, "{d}", .{idx});
                }
                try out.appendSlice(gpa, "],\"values\":[");
                for (sp.values, 0..) |f, i| {
                    if (i != 0) try out.append(gpa, ',');
                    try appendFiniteFloat(out, gpa, f);
                }
                try out.appendSlice(gpa, "]}");
            },
            .multi_dense => |md| {
                if (md.rows == 0 or md.values.len % md.rows != 0) {
                    try out.appendSlice(gpa, "[]");
                } else {
                    const dim = md.values.len / md.rows;
                    try out.append(gpa, '[');
                    for (0..md.rows) |r| {
                        if (r != 0) try out.append(gpa, ',');
                        try out.append(gpa, '[');
                        for (0..dim) |d| {
                            if (d != 0) try out.append(gpa, ',');
                            try appendFiniteFloat(out, gpa, md.values[r * dim + d]);
                        }
                        try out.append(gpa, ']');
                    }
                    try out.append(gpa, ']');
                }
            },
        },
        else => try out.appendSlice(gpa, "null"),
    }
}

fn appendAggregationJson(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    reader: *const wimble.IndexReader,
    query: wimble.Query,
    spec_val: std.json.Value,
) !void {
    if (spec_val != .object) return error.InvalidQuery;
    if (spec_val.object.get("terms")) |tv| {
        if (tv != .object) return error.InvalidQuery;
        const field_name = (try optString(tv.object, "field")) orelse return error.InvalidQuery;
        const fid = reader.schema.fieldByName(field_name) orelse return error.UnknownField;
        const limit: usize = if (tv.object.get("limit")) |lv| try jsonPositiveUsize(lv) else 10;
        var res = try reader.aggregateTerms(gpa, query, fid, .{ .limit = limit });
        defer res.deinit();
        try out.appendSlice(gpa, "{\"buckets\":[");
        for (res.buckets, 0..) |b, i| {
            if (i != 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, "{\"key\":");
            try appendJsonString(out, gpa, b.key);
            try out.print(gpa, ",\"count\":{d}}}", .{b.count});
        }
        try out.appendSlice(gpa, "]}");
    } else if (spec_val.object.get("stats")) |sv| {
        if (sv != .object) return error.InvalidQuery;
        const field_name = (try optString(sv.object, "field")) orelse return error.InvalidQuery;
        const fid = reader.schema.fieldByName(field_name) orelse return error.UnknownField;
        const def = reader.schema.field(fid);
        const st = try reader.aggregateStats(gpa, query, fid, .{});
        try out.print(gpa, "{{\"count\":{d},\"min\":", .{st.count});
        try appendDecodedNumericOpt(out, gpa, def.type, st.min_encoded);
        try out.appendSlice(gpa, ",\"max\":");
        try appendDecodedNumericOpt(out, gpa, def.type, st.max_encoded);
        try out.appendSlice(gpa, ",\"sum\":");
        switch (st.sum) {
            .unsigned => |u| try out.print(gpa, "{d}", .{u}),
            .signed => |s| try out.print(gpa, "{d}", .{s}),
            .float => |f| try appendFiniteFloat(out, gpa, f),
        }
        try out.appendSlice(gpa, ",\"avg\":");
        if (st.average) |avg| try appendFiniteFloat(out, gpa, avg) else try out.appendSlice(gpa, "null");
        try out.append(gpa, '}');
    } else {
        return error.InvalidQuery;
    }
}

fn appendDecodedNumericOpt(out: *std.ArrayList(u8), gpa: Allocator, kind: wimble.FieldType, encoded_opt: ?u64) !void {
    const enc = encoded_opt orelse {
        try out.appendSlice(gpa, "null");
        return;
    };
    switch (kind) {
        .u64, .boolean => try out.print(gpa, "{d}", .{enc}),
        .i64, .date => {
            const signed_val: i64 = @bitCast(enc ^ (@as(u64, 1) << 63));
            try out.print(gpa, "{d}", .{signed_val});
        },
        .f64, .f32 => {
            const sign = @as(u64, 1) << 63;
            const num: f64 = @bitCast(if (enc & sign != 0) enc ^ sign else ~enc);
            try appendFiniteFloat(out, gpa, num);
        },
        else => try out.appendSlice(gpa, "null"),
    }
}

fn appendFiniteFloat(out: *std.ArrayList(u8), gpa: Allocator, value: anytype) !void {
    const f: f64 = @floatCast(value);
    if (!std.math.isFinite(f)) {
        try out.appendSlice(gpa, "null");
        return;
    }
    try out.print(gpa, "{d}", .{f});
}

fn appendJsonString(out: *std.ArrayList(u8), gpa: Allocator, s: []const u8) !void {
    try out.append(gpa, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try out.print(gpa, "\\u{x:0>4}", .{ch}),
            else => try out.append(gpa, ch),
        }
    }
    try out.append(gpa, '"');
}

fn optString(obj: std.json.ObjectMap, key: []const u8) !?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        .null => null,
        else => error.InvalidQuery,
    };
}

fn jsonBool(v: std.json.Value) !bool {
    return switch (v) {
        .bool => |b| b,
        else => error.InvalidSchema,
    };
}

fn jsonPositiveUsize(v: std.json.Value) !usize {
    return switch (v) {
        .integer => |n| if (n <= 0) error.InvalidQuery else @intCast(n),
        else => error.InvalidQuery,
    };
}

fn jsonNumberF64(v: std.json.Value) !f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => error.FieldTypeMismatch,
    };
}

fn jsonNumberF32(v: std.json.Value) !f32 {
    const f = try jsonNumberF64(v);
    if (!std.math.isFinite(f)) return error.InvalidDocument;
    return @floatCast(f);
}

fn parseFieldType(s: []const u8) ?wimble.FieldType {
    return std.meta.stringToEnum(wimble.FieldType, s);
}

fn parseVectorKind(s: []const u8) ?wimble.vector.config.Kind {
    if (std.mem.eql(u8, s, "dense")) return .dense;
    if (std.mem.eql(u8, s, "sparse")) return .sparse;
    if (std.mem.eql(u8, s, "multi_dense")) return .multi_dense;
    return null;
}

fn parseMetric(s: []const u8) ?@TypeOf((wimble.FieldDef{ .name = "", .type = .vector }).metric) {
    if (std.mem.eql(u8, s, "cosine")) return .cosine;
    if (std.mem.eql(u8, s, "dot")) return .dot;
    if (std.mem.eql(u8, s, "l2")) return .l2;
    if (std.mem.eql(u8, s, "manhattan")) return .manhattan;
    return null;
}

fn parseVectorAlgo(s: []const u8) ?wimble.vector.config.Algorithm {
    if (std.mem.eql(u8, s, "hnsw")) return .hnsw;
    if (std.mem.eql(u8, s, "flat")) return .flat;
    if (std.mem.eql(u8, s, "muvera")) return .muvera;
    return null;
}

fn parseQuantization(s: []const u8) ?wimble.vector.config.Quantization {
    if (std.mem.eql(u8, s, "none")) return .none;
    if (std.mem.eql(u8, s, "scalar8")) return .scalar8;
    if (std.mem.eql(u8, s, "binary")) return .binary;
    if (std.mem.eql(u8, s, "product8")) return .product8;
    if (std.mem.eql(u8, s, "rotated4")) return .rotated4;
    return null;
}

fn parseSparseModifier(s: []const u8) ?wimble.vector.config.SparseModifier {
    if (std.mem.eql(u8, s, "none")) return .none;
    if (std.mem.eql(u8, s, "idf")) return .idf;
    return null;
}

fn parseDatatype(s: []const u8) ?wimble.vector.config.Datatype {
    if (std.mem.eql(u8, s, "float32")) return .float32;
    if (std.mem.eql(u8, s, "float16")) return .float16;
    if (std.mem.eql(u8, s, "uint8")) return .uint8;
    return null;
}

fn parseVectorSearchMode(opt: ?[]const u8) !wimble.vector.SearchMode {
    const s = opt orelse return .automatic;
    if (std.mem.eql(u8, s, "exact")) return .exact;
    if (std.mem.eql(u8, s, "automatic")) return .automatic;
    if (std.mem.eql(u8, s, "ann")) return .ann;
    return error.InvalidQuery;
}

test "embedded Index full lifecycle: lexical, vector knn, hybrid, sort, aggs, delete, optimize, check" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir_abs);
    const idx_path = try std.fs.path.join(a, &.{ dir_abs, "idx" });
    defer a.free(idx_path);

    const schema_json =
        \\{
        \\  "fields": [
        \\    {"name": "id", "type": "string", "indexed": true, "stored": true, "fast": true},
        \\    {"name": "title", "type": "text", "stored": true},
        \\    {"name": "category", "type": "string", "fast": true, "stored": true},
        \\    {"name": "price", "type": "u64", "fast": true, "filter_index": true, "stored": true},
        \\    {"name": "embedding", "type": "vector", "dimensions": 4, "metric": "cosine", "algorithm": "hnsw"}
        \\  ]
        \\}
    ;

    {
        var idx = try Index.create(a, io, idx_path, schema_json);
        defer idx.deinit();

        const added = try idx.addJson(
            \\[
            \\  {"id": "d1", "title": "Zig systems search kernel", "category": "search", "price": 100, "embedding": [0.95, 0.20, 0.05, 0.00]},
            \\  {"id": "d2", "title": "HNSW approximate nearest neighbor", "category": "vector", "price": 250, "embedding": [0.88, 0.10, 0.45, 0.05]},
            \\  {"id": "d3", "title": "Distributed Raft consensus log", "category": "storage", "price": 400, "embedding": [0.15, 0.92, 0.10, 0.05]}
            \\]
        );
        try std.testing.expectEqual(@as(u64, 3), added);
        try idx.commit();

        // Lexical + range filter + sort + aggs
        const lex_res = try idx.searchJson(
            \\{"query": "*", "filter": "price:[100 TO 300]", "sort": {"field": "price", "desc": true}, "limit": 5, "aggs": {"cats": {"terms": {"field": "category", "limit": 5}}, "prices": {"stats": {"field": "price"}}}}
        );
        defer a.free(lex_res);
        try std.testing.expect(std.mem.indexOf(u8, lex_res, "\"total_hits\":2") != null);
        try std.testing.expect(std.mem.indexOf(u8, lex_res, "\"id\":\"d2\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, lex_res, "\"sum\":350") != null);

        // Pure KNN
        const knn_res = try idx.searchJson(
            \\{"vector": {"field": "embedding", "values": [0.90, 0.15, 0.35, 0.00]}, "limit": 2}
        );
        defer a.free(knn_res);
        try std.testing.expect(std.mem.indexOf(u8, knn_res, "\"hits\":[") != null);
        try std.testing.expect(std.mem.indexOf(u8, knn_res, "\"id\":\"d2\"") != null);

        // Hybrid BM25 + HNSW
        const hyb_res = try idx.searchJson(
            \\{"query": "search OR hnsw", "vector": {"field": "embedding", "values": [0.90, 0.15, 0.35, 0.00], "hybrid": {"rrf_k": 60}}, "limit": 2}
        );
        defer a.free(hyb_res);
        try std.testing.expect(std.mem.indexOf(u8, hyb_res, "\"id\":\"d1\"") != null);

        // Delete & optimize
        const del = try idx.deleteTerm("id", "d3");
        try std.testing.expectEqual(@as(u64, 1), del);
        try idx.commit();
        try idx.optimize();

        const stats = try idx.statsJson();
        defer a.free(stats);
        try std.testing.expect(std.mem.indexOf(u8, stats, "\"num_docs\":2") != null);
    }

    // Reopen existing index & verify integrity check
    try Index.checkPath(a, io, idx_path);
    var reopened = try Index.open(a, io, idx_path);
    defer reopened.deinit();
    const schema_out = try reopened.schemaJson();
    defer a.free(schema_out);
    try std.testing.expect(std.mem.indexOf(u8, schema_out, "\"embedding\"") != null);
}

test "embedded Index multi_dense MUVERA + on_disk schema, ingest, knn, hybrid, stored roundtrip, and check" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir_abs);
    const idx_path = try std.fs.path.join(a, &.{ dir_abs, "idx_muvera" });
    defer a.free(idx_path);

    const schema_json =
        \\{
        \\  "fields": [
        \\    {"name": "id", "type": "string", "indexed": true, "stored": true, "fast": true},
        \\    {"name": "title", "type": "text", "stored": true},
        \\    {"name": "colbert", "type": "vector", "vector_kind": "multi_dense", "dimensions": 3, "metric": "cosine", "algorithm": "muvera", "quantization": "scalar8", "on_disk": true, "muvera": {"num_repetitions": 4, "simhash_projections": 2, "projection_dimensions": 3, "rescore_multiplier": 4}}
        \\  ]
        \\}
    ;

    var idx = try Index.create(a, io, idx_path, schema_json);
    defer idx.deinit();

    const added = try idx.addJson(
        \\[
        \\  {"id": "m1", "title": "ColBERT late interaction search", "colbert": [[0.95, 0.05, 0.0], [0.85, 0.15, 0.1]]},
        \\  {"id": "m2", "title": "MUVERA fixed dimensional encoding", "colbert": [[0.05, 0.95, 0.05], [0.1, 0.85, 0.25]]}
        \\]
    );
    try std.testing.expectEqual(@as(u64, 2), added);
    try idx.commit();

    const mv_res = try idx.searchJson(
        \\{"vector": {"field": "colbert", "values": [[0.05, 0.98, 0.05], [0.1, 0.88, 0.2]], "mode": "ann"}, "limit": 2}
    );
    defer a.free(mv_res);
    try std.testing.expect(std.mem.indexOf(u8, mv_res, "\"id\":\"m2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mv_res, "\"colbert\":[[") != null);

    const hyb_res = try idx.searchJson(
        \\{"query": "colbert", "vector": {"field": "colbert", "values": [[0.95, 0.05, 0.0], [0.85, 0.15, 0.1]], "mode": "ann", "hybrid": {"rrf_k": 60}}, "limit": 2}
    );
    defer a.free(hyb_res);
    try std.testing.expect(std.mem.indexOf(u8, hyb_res, "\"id\":\"m1\"") != null);

    const s_json = try idx.schemaJson();
    defer a.free(s_json);
    try std.testing.expect(std.mem.indexOf(u8, s_json, "\"algorithm\":\"muvera\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, s_json, "\"on_disk\":true") != null);
    try Index.checkPath(a, io, idx_path);
}
