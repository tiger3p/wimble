//! 스키마: 필드 정의와 문서 모델.

const synonym_rules = @import("../analysis/synonyms.zig");
const analyzer_mod = @import("../analysis/analyzer.zig");
const indexing_mod = @import("../analysis/indexing.zig");
const config_mod = @import("../vector/config.zig");
const json_options_mod = @import("../json/options.zig");
const column_mod = @import("../vector/column.zig");
const char_filter_mod = @import("../analysis/char_filter.zig");

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const FieldType = enum {
    text,
    string,
    u64,
    i64,
    f64,
    vector,
    binary,
    date,
    f32,
    boolean,
    ip,
    point,
    i64_point,
    json,
    geo_point,
    u64_point,
    geo_shape,

    pub fn name(self: FieldType) []const u8 {
        return switch (self) {
            .text => "text",
            .string => "string",
            .u64 => "u64",
            .i64 => "i64",
            .f64 => "f64",
            .vector => "vector",
            .binary => "binary",
            .date => "date",
            .f32 => "f32",
            .boolean => "boolean",
            .ip => "ip",
            .point => "point",
            .i64_point => "i64_point",
            .json => "json",
            .geo_point => "geo_point",
            .u64_point => "u64_point",
            .geo_shape => "geo_shape",
        };
    }

    pub fn isBinaryColumn(self: FieldType) bool {
        return self == .binary or self.isTypedColumn();
    }
    pub fn isTypedColumn(self: FieldType) bool {
        return self == .ip or self == .point or self == .i64_point or self == .json or self == .geo_point or self == .u64_point or self == .geo_shape;
    }
    /// fast field 컬럼으로 저장되는 숫자형.
    pub fn isNumeric(self: FieldType) bool {
        return self == .u64 or self == .i64 or self == .f64 or self == .date or self == .f32 or self == .boolean;
    }
};

pub const FieldDef = struct {
    name: []const u8,
    type: FieldType,
    /// 숫자형(u64/i64/f64)은 항상 fast field 컬럼에 저장되므로 indexed는 무시된다.
    indexed: bool = true,
    stored: bool = true,
    /// 인덱싱 시 용어 위치를 함께 기록 (프레이즈 쿼리용). Lucene과 동일하게 text는 기본 켠다.
    positions: bool = true,
    /// Persist indexing terms, positions and original byte offsets for highlighting.
    offsets: bool = false,
    /// Raw string docvalues (numeric fields always have columns).
    fast: bool = false,
    /// Persist an exact numeric predicate index; docvalues remain the source of truth.
    filter_index: bool = false,
    multi_valued: bool = false,
    position_gap: u32 = 100,
    offset_gap: u32 = 1,
    /// A계층 애널라이저 선택 (text 필드에 적용; string은 항상 keyword).
    analyzer: []const u8 = "default",
    query_analyzer: ?[]const u8 = null,
    /// Exact terms removed after the selected built-in analysis chain.
    stop_words: []const []const u8 = &.{},
    analysis_chain: ?analyzer_mod.Chain = null,
    query_synonyms: []const synonym_rules.TextRule = &.{},
    synonym_keep_original: bool = true,
    index_synonyms: []const synonym_rules.TextRule = &.{},
    index_synonym_keep_original: bool = true,
    index_graph: indexing_mod.Options = .{},
    vector_index: config_mod.Config = .{},
    vector_kind: config_mod.Kind = .dense,
    vector_datatype: config_mod.Datatype = .float32,
    sparse_modifier: config_mod.SparseModifier = .none,
    dimensions: u16 = 0,
    json_options: json_options_mod.Options = .{},
    metric: column_mod.Metric = .cosine,
    pub fn isAnalyzed(self: FieldDef) bool {
        return self.indexed and (self.type == .text or (self.type == .json and self.json_options.analyzed_strings));
    }
    /// Column replacement capability; analyzed JSON needs its posting data rebuilt.
    pub fn hasReplaceableColumn(self: FieldDef) bool {
        return self.type.isBinaryColumn() or self.type.isNumeric() or (self.fast and !self.indexed and (self.type == .text or self.type == .string));
    }
    pub fn canUpdateColumn(self: FieldDef) bool {
        return self.hasReplaceableColumn() and !(self.type == .json and self.json_options.analyzed_strings);
    }
    pub fn isLexical(self: FieldDef) bool {
        return self.isAnalyzed() or (self.indexed and self.type == .string);
    }
};

pub const AnalyzerDefinition = struct {
    name: []const u8,
    chain: analyzer_mod.Chain,
    stop_words: []const []const u8 = &.{},
};

pub const Schema = struct {
    synonym_maps: std.ArrayList(?synonym_rules.Map) = .empty,
    index_synonym_maps: std.ArrayList(?synonym_rules.Map) = .empty,
    analyzers: std.ArrayList(AnalyzerDefinition) = .empty,
    providers: std.ArrayList(analyzer_mod.Provider) = .empty,
    fields: std.ArrayList(FieldDef) = .empty,
    gpa: Allocator,

    pub fn init(gpa: Allocator) Schema {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Schema) void {
        for (self.index_synonym_maps.items) |*entry| if (entry.*) |*map| map.deinit();
        self.index_synonym_maps.deinit(self.gpa);
        for (self.synonym_maps.items) |*entry| if (entry.*) |*map| map.deinit();
        self.synonym_maps.deinit(self.gpa);
        for (self.fields.items) |f| {
            synonym_rules.freeTextRules(self.gpa, f.index_synonyms);
            synonym_rules.freeTextRules(self.gpa, f.query_synonyms);
            f.json_options.deinit(self.gpa);
            self.gpa.free(f.name);
            self.gpa.free(f.analyzer);
            if (f.query_analyzer) |name| self.gpa.free(name);
            for (f.stop_words) |word| self.gpa.free(word);
            self.gpa.free(f.stop_words);
            if (f.analysis_chain) |c| c.deinit(self.gpa);
        }
        self.fields.deinit(self.gpa);
        for (self.analyzers.items) |d| {
            self.gpa.free(d.name);
            d.chain.deinit(self.gpa);
            for (d.stop_words) |w| self.gpa.free(w);
            self.gpa.free(d.stop_words);
        }
        self.analyzers.deinit(self.gpa);
        for (self.providers.items) |provider| {
            provider.releaseFn(provider.factory.ctx);
            self.gpa.free(provider.spec.id);
            if (provider.normalizer) |n| self.gpa.free(n.context);
        }
        self.providers.deinit(self.gpa);
    }

    pub fn registerProvider(self: *Schema, provider: analyzer_mod.Provider) !void {
        if (provider.spec.id.len == 0 or provider.spec.version == 0 or !std.unicode.utf8ValidateSlice(provider.spec.id)) return error.InvalidAnalyzerConfig;
        for (self.providers.items) |existing| if (std.mem.eql(u8, existing.spec.id, provider.spec.id)) return error.DuplicateAnalyzerProvider;
        if (provider.normalizer) |n| {
            if (n.context.len > 1024 * 1024) return error.InvalidAnalyzerConfig;
            if (n.deferred_provider != null) return error.InvalidAnalyzerConfig;
            if ((n.run == null) == (n.bound_run == null)) return error.InvalidAnalyzerConfig;
        }
        var owned = provider;
        owned.spec.id = try self.gpa.dupe(u8, provider.spec.id);
        errdefer self.gpa.free(owned.spec.id);
        if (provider.normalizer) |n| owned.normalizer = try n.clone(self.gpa);
        errdefer if (owned.normalizer) |n| self.gpa.free(n.context);
        try self.providers.append(self.gpa, owned);
        provider.retainFn(provider.factory.ctx);
    }
    fn providerFactory(self: *const Schema, chain: analyzer_mod.Chain) !?analyzer_mod.StreamFactory {
        if (chain.tokenizer != .external) {
            if (chain.external_tokenizer != null) return error.InvalidAnalyzerConfig;
            return null;
        }
        const spec = chain.external_tokenizer orelse return error.InvalidAnalyzerConfig;
        for (self.providers.items) |provider| if (std.mem.eql(u8, provider.spec.id, spec.id)) {
            if (provider.spec.version != spec.version) return error.AnalyzerProviderVersionMismatch;
            return provider.factory;
        };
        return error.MissingAnalyzerProvider;
    }
    /// Missing external normalization fails explicitly rather than silently applying tokenizer defaults.
    pub fn queryNormalizer(self: *const Schema, def: FieldDef) !?analyzer_mod.Normalizer {
        const chain = def.analysis_chain orelse return null;
        if (chain.tokenizer != .external) return null;
        _ = try self.providerFactory(chain);
        const spec = chain.external_tokenizer.?;
        for (self.providers.items) |p| if (std.mem.eql(u8, p.spec.id, spec.id)) {
            return p.normalizer orelse error.MissingAnalyzerNormalizer;
        };
        return error.MissingAnalyzerProvider;
    }
    pub fn normalizeField(self: *const Schema, a: Allocator, def: FieldDef, text: []const u8) ![]u8 {
        const analysis = analyzer_mod;
        const is_non_text = def.type != .text and !(def.type == .json and def.json_options.analyzed_strings);
        const default_filters: []const analysis.FilterKind = if (analysis.usesUnicodeLowercase(def.analyzer, is_non_text, null))
            &.{.unicode_simple_lowercase_16}
        else if (analysis.normalizesLowercase(def.analyzer, is_non_text, null))
            &.{.ascii_lowercase}
        else
            &.{};
        const chain = def.analysis_chain orelse analysis.Chain{ .tokenizer = .keyword, .filters = default_filters };
        return analysis.normalizeWithProvider(a, text, chain, try self.queryNormalizer(def));
    }
    /// The returned immutable plan borrows chain and provider context from this schema.
    /// Request-local stream workers own all mutable state.
    pub fn configureAnalyzer(self: *const Schema, arena: Allocator, def: FieldDef) !analyzer_mod.Analyzer {
        var chain = def.analysis_chain;
        const factory = if (chain) |c| try self.providerFactory(c) else null;
        if (factory != null) {
            chain.?.tokenizer = .keyword;
            chain.?.external_tokenizer = null;
        }
        var analyzer = try analyzer_mod.configured(arena, def.analyzer, def.type == .string, def.stop_words, chain);
        if (factory) |f| analyzer.external_tokenizer = f;
        return analyzer;
    }

    pub fn analyzerDefinition(self: *const Schema, name: []const u8) ?AnalyzerDefinition {
        for (self.analyzers.items) |d| if (std.mem.eql(u8, d.name, name)) return d;
        return null;
    }

    fn validateTokenFilterConfigs(chain: analyzer_mod.Chain) !void {
        if (chain.ngram) |cfg| {
            if (std.mem.indexOfScalar(analyzer_mod.FilterKind, chain.filters, .ngram) == null) return error.InvalidAnalyzerConfig;
            try cfg.validate();
        }
        if (chain.edge_ngram) |cfg| {
            if (std.mem.indexOfScalar(analyzer_mod.FilterKind, chain.filters, .edge_ngram) == null) return error.InvalidAnalyzerConfig;
            try cfg.validate();
        }
        if (chain.word_delimiter) |cfg| {
            if (std.mem.indexOfScalar(analyzer_mod.FilterKind, chain.filters, .word_delimiter) == null) return error.InvalidAnalyzerConfig;
            try cfg.validate();
        }
    }

    /// Definitions are immutable and deeply owned. Built-in names cannot be shadowed.
    pub fn registerAnalyzer(self: *Schema, definition: AnalyzerDefinition) !void {
        if (definition.name.len == 0 or !std.unicode.utf8ValidateSlice(definition.name)) return error.InvalidAnalyzerConfig;
        if (analyzer_mod.isKnownAnalyzer(definition.name) or self.analyzerDefinition(definition.name) != null) return error.DuplicateAnalyzer;
        try char_filter_mod.validate(definition.chain.char_filters);
        try validateTokenFilterConfigs(definition.chain);
        _ = try self.providerFactory(definition.chain);
        if (definition.stop_words.len > 0 and std.mem.indexOfScalar(analyzer_mod.FilterKind, definition.chain.filters, .stop) == null) return error.InvalidAnalyzerConfig;
        for (definition.stop_words) |word| if (word.len == 0 or !std.unicode.utf8ValidateSlice(word)) return error.InvalidAnalyzerConfig;
        const name = try self.gpa.dupe(u8, definition.name);
        errdefer self.gpa.free(name);
        const chain = try definition.chain.clone(self.gpa);
        errdefer chain.deinit(self.gpa);
        const words = try self.gpa.alloc([]const u8, definition.stop_words.len);
        errdefer self.gpa.free(words);
        var copied: usize = 0;
        errdefer for (words[0..copied]) |w| self.gpa.free(w);
        for (definition.stop_words, 0..) |word, i| {
            words[i] = try self.gpa.dupe(u8, word);
            copied += 1;
        }
        try self.analyzers.append(self.gpa, .{ .name = name, .chain = chain, .stop_words = words });
    }

    /// Named fields serialize only the reference; resolved settings are execution caches.
    pub fn fieldDefinition(self: *const Schema, field_def: FieldDef) FieldDef {
        var result = field_def;
        if (self.analyzerDefinition(result.analyzer) != null) {
            result.analysis_chain = null;
            result.stop_words = &.{};
        }
        return result;
    }

    /// 이름/analyzer 문자열 복사 소유. 중복 이름이면 error.DuplicateField.
    pub fn addField(self: *Schema, input: FieldDef) !u16 {
        var def = input;
        try def.index_graph.validate();
        if (def.index_synonyms.len != 0 or def.index_graph.mode == .flatten) {
            if (!def.isLexical() or !def.positions) return error.InvalidSynonymField;
            if (def.index_graph.mode != .flatten) return error.UnsupportedIndexTokenGraph;
        }
        const registered = self.analyzerDefinition(def.analyzer);
        if (registered) |d| {
            if (def.analysis_chain != null or def.stop_words.len != 0) return error.InvalidAnalyzerConfig;
            def.analysis_chain = d.chain;
            def.stop_words = d.stop_words;
        }
        if (self.fieldByName(def.name) != null) return error.DuplicateField;
        if (registered == null and !analyzer_mod.isKnownAnalyzer(def.analyzer)) return error.UnknownAnalyzer;
        if (def.analysis_chain) |c| {
            _ = try self.providerFactory(c);
            try char_filter_mod.validate(c.char_filters);
            try validateTokenFilterConfigs(c);
            if (!def.isAnalyzed() or (registered == null and !std.mem.eql(u8, def.analyzer, "default"))) return error.InvalidAnalyzerConfig;
            if (def.stop_words.len > 0 and std.mem.indexOfScalar(analyzer_mod.FilterKind, c.filters, .stop) == null) return error.InvalidAnalyzerConfig;
        }
        if (def.stop_words.len > 0 and !def.isAnalyzed()) return error.InvalidAnalyzerConfig;
        for (def.stop_words) |word| if (word.len == 0 or !std.unicode.utf8ValidateSlice(word)) return error.InvalidAnalyzerConfig;
        if ((def.type == .point or def.type == .i64_point or def.type == .u64_point) and (def.dimensions == 0 or def.dimensions > 16)) return error.InvalidDimensions;
        if (def.type == .geo_point and def.dimensions != 0 and def.dimensions != 2) return error.InvalidDimensions;
        if (def.filter_index and !def.type.isNumeric()) return error.InvalidFilterIndex;
        if (def.type == .json) try def.json_options.validate();
        if (def.json_options.analyzed_strings and !def.indexed) return error.InvalidJsonConfig;
        if (def.type != .json and !def.json_options.eql(.{})) return error.InvalidJsonConfig;
        if (def.type == .binary and (def.indexed or def.offsets)) return error.InvalidBinaryField;
        if (def.multi_valued and def.type == .vector) return error.UnsupportedMultiValueType;
        if (def.fast and def.type == .vector) return error.InvalidFastField;
        if (def.offsets and (!def.isLexical() or !def.positions)) return error.InvalidOffsetsField;
        if (def.type == .vector) try def.vector_index.validate();
        if (def.vector_index.quantization == .rotated4 and def.metric == .manhattan) return error.InvalidVector;
        if (def.sparse_modifier != .none and (def.type != .vector or def.vector_kind != .sparse)) return error.InvalidSparseModifier;
        if (def.type == .vector) {
            if (def.vector_kind == .sparse) {
                if (def.dimensions != 0 or def.metric != .dot or def.vector_index.quantization != .none or def.vector_index.algorithm == .muvera) return error.InvalidVector;
                def.vector_index.algorithm = .flat;
            } else {
                if (def.dimensions == 0 or def.dimensions > 4096) return error.InvalidDimensions;
                if (def.vector_index.algorithm == .muvera) {
                    if (def.vector_kind != .multi_dense) return error.InvalidVector;
                    if (def.metric != .dot and def.metric != .cosine) return error.InvalidVector;
                }
            }
        } else if (def.vector_kind != .dense or def.vector_index.quantization != .none or def.vector_datatype != .float32 or def.vector_index.algorithm == .muvera or def.vector_index.on_disk) return error.NotVector;

        if (self.fields.items.len >= std.math.maxInt(u16)) return error.TooManyFields;
        if (def.query_analyzer) |name| {
            if (!def.isAnalyzed()) return error.InvalidAnalyzerConfig;
            if (!analyzer_mod.isKnownAnalyzer(name) and self.analyzerDefinition(name) == null) return error.UnknownAnalyzer;
        }
        const json_options = try def.json_options.clone(self.gpa);
        errdefer json_options.deinit(self.gpa);
        const query_name = if (def.query_analyzer) |name| try self.gpa.dupe(u8, name) else null;
        errdefer if (query_name) |name| self.gpa.free(name);
        const owned = try self.gpa.dupe(u8, def.name);
        errdefer self.gpa.free(owned);
        const owned_analyzer = try self.gpa.dupe(u8, def.analyzer);
        errdefer self.gpa.free(owned_analyzer);
        const stops = try self.gpa.alloc([]const u8, def.stop_words.len);
        errdefer self.gpa.free(stops);
        var copied: usize = 0;
        errdefer for (stops[0..copied]) |word| self.gpa.free(word);
        for (def.stop_words, 0..) |word, i| {
            stops[i] = try self.gpa.dupe(u8, word);
            copied += 1;
        }
        var chain = def.analysis_chain;
        if (chain) |*c| c.* = try c.clone(self.gpa);
        errdefer if (chain) |c| c.deinit(self.gpa);
        var map: ?synonym_rules.Map = null;
        errdefer if (map) |*m| m.deinit();
        var index_map: ?synonym_rules.Map = null;
        errdefer if (index_map) |*m| m.deinit();
        if (def.index_synonyms.len > 0) {
            var scratch = std.heap.ArenaAllocator.init(self.gpa);
            defer scratch.deinit();
            const analyzer = try self.configureAnalyzer(scratch.allocator(), def);
            index_map = try synonym_rules.Map.initAnalyzed(self.gpa, &analyzer, def.index_synonyms, .{});
        }
        const index_rules = try synonym_rules.cloneTextRules(self.gpa, def.index_synonyms);
        errdefer synonym_rules.freeTextRules(self.gpa, index_rules);
        if (def.query_synonyms.len > 0) {
            if (!def.isLexical() or !def.positions) return error.InvalidSynonymField;
            var scratch = std.heap.ArenaAllocator.init(self.gpa);
            defer scratch.deinit();
            const query_def = self.queryDefinition(def);
            const analyzer = try self.configureAnalyzer(scratch.allocator(), query_def);
            map = try synonym_rules.Map.initAnalyzed(self.gpa, &analyzer, def.query_synonyms, .{});
        }
        const rules = try synonym_rules.cloneTextRules(self.gpa, def.query_synonyms);
        errdefer synonym_rules.freeTextRules(self.gpa, rules);
        try self.synonym_maps.ensureUnusedCapacity(self.gpa, 1);
        try self.index_synonym_maps.ensureUnusedCapacity(self.gpa, 1);
        const id: u16 = @intCast(self.fields.items.len);
        try self.fields.append(self.gpa, .{
            .name = owned,
            .type = def.type,
            .indexed = def.indexed,
            .stored = def.stored,
            .positions = def.positions,
            .offsets = def.offsets,
            .fast = def.fast,
            .filter_index = def.filter_index,
            .multi_valued = def.multi_valued,
            .position_gap = def.position_gap,
            .offset_gap = def.offset_gap,
            .analyzer = owned_analyzer,
            .query_analyzer = query_name,
            .stop_words = stops,
            .analysis_chain = chain,
            .query_synonyms = rules,
            .synonym_keep_original = def.synonym_keep_original,
            .index_synonyms = index_rules,
            .index_synonym_keep_original = def.index_synonym_keep_original,
            .index_graph = def.index_graph,
            .dimensions = if (def.type == .geo_point) 2 else def.dimensions,
            .json_options = json_options,
            .metric = def.metric,
            .vector_index = def.vector_index,
            .vector_kind = def.vector_kind,
            .vector_datatype = def.vector_datatype,
            .sparse_modifier = def.sparse_modifier,
        });
        self.synonym_maps.appendAssumeCapacity(map);
        self.index_synonym_maps.appendAssumeCapacity(index_map);
        return id;
    }

    /// Borrowed query configuration; indexing always uses field().
    pub fn queryField(self: *const Schema, id: u16) FieldDef {
        return self.queryDefinition(self.field(id));
    }
    fn queryDefinition(self: *const Schema, definition: FieldDef) FieldDef {
        var result = definition;
        if (result.query_analyzer) |name| {
            result.analyzer = name;
            if (self.analyzerDefinition(name)) |registered| {
                result.analysis_chain = registered.chain;
                result.stop_words = registered.stop_words;
            } else {
                result.analysis_chain = null;
                result.stop_words = &.{};
            }
        }
        return result;
    }

    pub fn synonymMap(self: *const Schema, id: u16) ?*const synonym_rules.Map {
        return if (self.synonym_maps.items[id]) |*map| map else null;
    }
    pub fn indexSynonymMap(self: *const Schema, id: u16) ?*const synonym_rules.Map {
        return if (self.index_synonym_maps.items[id]) |*map| map else null;
    }

    pub fn fieldByName(self: *const Schema, name: []const u8) ?u16 {
        for (self.fields.items, 0..) |f, i| {
            if (std.mem.eql(u8, f.name, name)) return @intCast(i);
        }
        return null;
    }

    pub fn field(self: *const Schema, id: u16) FieldDef {
        return self.fields.items[id];
    }

    pub fn numBinaryValues(self: *const Schema) u16 {
        var count: u16 = 0;
        for (self.fields.items) |f| if (f.type.isBinaryColumn()) {
            count += 1;
        };
        return count;
    }
    pub fn numNumericLists(self: *const Schema) u16 {
        var count: u16 = 0;
        for (self.fields.items) |f| if (f.multi_valued and f.type.isNumeric()) {
            count += 1;
        };
        return count;
    }
    pub fn numStringValues(self: *const Schema) u16 {
        var count: u16 = 0;
        for (self.fields.items) |f| if (f.fast and (f.type == .text or f.type == .string)) {
            count += 1;
        };
        return count;
    }
    pub fn hasOffsets(self: *const Schema) bool {
        for (self.fields.items) |f| if (f.offsets) return true;
        return false;
    }
    pub fn numFields(self: *const Schema) u16 {
        return @intCast(self.fields.items.len);
    }

    /// BM25 norm 컬럼을 갖는 필드 (indexed text).
    pub fn hasNorms(self: *const Schema, id: u16) bool {
        const f = self.field(id);
        return f.isAnalyzed();
    }

    /// norm 컬럼 순서상의 인덱스 (field_id 아님).
    pub fn normColumnOf(self: *const Schema, id: u16) ?u16 {
        var col: u16 = 0;
        for (self.fields.items, 0..) |f, i| {
            if (f.isAnalyzed()) {
                if (i == id) return col;
                col += 1;
            }
        }
        return null;
    }

    pub fn numNormFields(self: *const Schema) u16 {
        var n: u16 = 0;
        for (self.fields.items) |f| {
            if (f.isAnalyzed()) n += 1;
        }
        return n;
    }

    pub fn clone(self: *const Schema, gpa: Allocator) !Schema {
        var s = Schema.init(gpa);
        errdefer s.deinit();
        for (self.providers.items) |provider| try s.registerProvider(provider);
        for (self.analyzers.items) |d| try s.registerAnalyzer(d);
        for (self.fields.items) |f| {
            _ = try s.addField(self.fieldDefinition(f));
        }
        return s;
    }
};

pub const DocField = struct {
    field_id: u16,
    value: []const u8,
};

/// 문서: (field_id, 값) 목록. 값은 addEncodedDocument 호출 동안만 유효 (내부에서 복사함).
pub const VectorField = struct { field_id: u16, values: []const f32 };
pub const SparseVectorField = struct { field_id: u16, indices: []const u32, values: []const f32 };
pub const MultiVectorField = struct { field_id: u16, values: []const f32, rows: u32 };

pub const Document = struct {
    fields: []const DocField = &.{},
    vectors: []const VectorField = &.{},
    sparse_vectors: []const SparseVectorField = &.{},
    multi_vectors: []const MultiVectorField = &.{},
};

test "schema add and lookup" {
    const gpa = std.testing.allocator;
    var s = Schema.init(gpa);
    defer s.deinit();
    const t = try s.addField(.{ .name = "title", .type = .text });
    const b = try s.addField(.{ .name = "body", .type = .text, .positions = true });
    const u = try s.addField(.{ .name = "url", .type = .string, .stored = true, .indexed = true });
    try std.testing.expectEqual(@as(u16, 0), t);
    try std.testing.expectEqual(@as(u16, 1), b);
    try std.testing.expectEqual(@as(u16, 2), u);
    try std.testing.expectEqual(@as(?u16, 1), s.fieldByName("body"));
    try std.testing.expectEqual(@as(?u16, null), s.fieldByName("nope"));
    try std.testing.expect(s.hasNorms(0));
    try std.testing.expect(!s.hasNorms(2));
    try std.testing.expectEqual(@as(u16, 2), s.numNormFields());
    try std.testing.expectEqual(@as(?u16, 1), s.normColumnOf(1));
    try std.testing.expectError(error.DuplicateField, s.addField(.{ .name = "title", .type = .text }));
}

test "vector datatype belongs to dense multi dense and sparse fields" {
    const a = std.testing.allocator;
    var s = Schema.init(a);
    defer s.deinit();
    const dense = try s.addField(.{ .name = "dense", .type = .vector, .dimensions = 4, .vector_datatype = .float16 });
    const multi = try s.addField(.{ .name = "multi", .type = .vector, .vector_kind = .multi_dense, .dimensions = 4, .vector_datatype = .float16 });
    const bytes = try s.addField(.{ .name = "bytes", .type = .vector, .dimensions = 4, .vector_datatype = .uint8 });
    const sparse_half = try s.addField(.{ .name = "sparse-half", .type = .vector, .vector_kind = .sparse, .metric = .dot, .vector_datatype = .float16 });
    const sparse_bytes = try s.addField(.{ .name = "sparse-bytes", .type = .vector, .vector_kind = .sparse, .metric = .dot, .vector_datatype = .uint8 });
    try std.testing.expectEqual(config_mod.Datatype.float16, s.field(dense).vector_datatype);
    try std.testing.expectEqual(config_mod.Datatype.float16, s.field(multi).vector_datatype);
    try std.testing.expectEqual(config_mod.Datatype.uint8, s.field(bytes).vector_datatype);
    try std.testing.expectEqual(config_mod.Datatype.float16, s.field(sparse_half).vector_datatype);
    try std.testing.expectEqual(config_mod.Datatype.uint8, s.field(sparse_bytes).vector_datatype);
    try std.testing.expectError(error.NotVector, s.addField(.{ .name = "text", .type = .text, .vector_datatype = .float16 }));
}
