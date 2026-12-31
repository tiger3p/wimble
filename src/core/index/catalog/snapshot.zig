//! Canonical schema and segment identity for prepared work and continuation cursors.
const schema_mod = @import("../../model/schema.zig");
const segment_mod = @import("segment.zig");
const synonyms_mod = @import("../../analysis/synonyms.zig");

const std = @import("std");
const Hash = std.crypto.hash.sha2.Sha256;

fn number(h: *Hash, n: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, n, .little);
    h.update(&bytes);
}
fn text(h: *Hash, value: []const u8) void {
    number(h, value.len);
    h.update(value);
}
fn boolean(h: *Hash, value: bool) void {
    number(h, @intFromBool(value));
}
fn optionalText(h: *Hash, value: ?[]const u8) void {
    boolean(h, value != null);
    if (value) |present| text(h, present);
}
fn analyzerChain(h: *Hash, chain: @import("../../analysis/analyzer.zig").Chain) void {
    number(h, @backingInt(chain.tokenizer));
    number(h, chain.filters.len);
    for (chain.filters) |filter| number(h, @backingInt(filter));
    number(h, chain.char_filters.len);
    for (chain.char_filters) |filter| {
        number(h, @backingInt(filter.kind));
        number(h, filter.escaped_tags.len);
        for (filter.escaped_tags) |tag| text(h, tag);
        number(h, filter.max_output_bytes);
        number(h, filter.max_work);
        number(h, filter.mappings.len);
        for (filter.mappings) |rule| {
            text(h, rule.from);
            text(h, rule.to);
        }
    }
    boolean(h, chain.external_tokenizer != null);
    if (chain.external_tokenizer) |spec| {
        text(h, spec.id);
        number(h, spec.version);
    }
    // Only hash parameterized token-filter configs when those new filter kinds
    // are configured so pre-ZS-323 manifests retain identical SHA-256 snapshot_ids.
    const tf = @import("../../analysis/token_filters.zig");
    const has_ngram = chain.ngram != null or std.mem.indexOfScalar(@import("../../analysis/analyzer.zig").FilterKind, chain.filters, .ngram) != null;
    if (has_ngram) {
        const cfg = chain.ngram orelse tf.NgramConfig.default_ngram;
        number(h, 0x4E47524D);
        number(h, cfg.min_gram);
        number(h, cfg.max_gram);
        boolean(h, cfg.preserve_original);
        number(h, cfg.max_tokens_per_token);
    }
    const has_edge = chain.edge_ngram != null or std.mem.indexOfScalar(@import("../../analysis/analyzer.zig").FilterKind, chain.filters, .edge_ngram) != null;
    if (has_edge) {
        const cfg = chain.edge_ngram orelse tf.NgramConfig.default_edge_ngram;
        number(h, 0x454E4752);
        number(h, cfg.min_gram);
        number(h, cfg.max_gram);
        boolean(h, cfg.preserve_original);
        number(h, cfg.max_tokens_per_token);
    }
    const has_wd = chain.word_delimiter != null or std.mem.indexOfScalar(@import("../../analysis/analyzer.zig").FilterKind, chain.filters, .word_delimiter) != null;
    if (has_wd) {
        const cfg = chain.word_delimiter orelse tf.WordDelimiterConfig.default;
        number(h, 0x5744454C);
        boolean(h, cfg.generate_word_parts);
        boolean(h, cfg.generate_number_parts);
        boolean(h, cfg.catenate_words);
        boolean(h, cfg.catenate_numbers);
        boolean(h, cfg.catenate_all);
        boolean(h, cfg.split_on_case_change);
        boolean(h, cfg.split_on_numerics);
        boolean(h, cfg.stem_english_possessive);
        boolean(h, cfg.preserve_original);
        number(h, cfg.max_tokens_per_token);
    }
}
fn analyzer(h: *Hash, f: schema_mod.FieldDef) void {
    text(h, f.analyzer);
    number(h, f.stop_words.len);
    for (f.stop_words) |word| text(h, word);
    boolean(h, f.analysis_chain != null);
    if (f.analysis_chain) |chain| analyzerChain(h, chain);
}
fn synonymRules(h: *Hash, rules: []const synonyms_mod.TextRule) void {
    number(h, rules.len);
    for (rules) |rule| {
        text(h, rule.input);
        text(h, rule.output);
    }
}
fn field(h: *Hash, schema: *const schema_mod.Schema, f: schema_mod.FieldDef, id: u16) void {
    text(h, f.name);
    number(h, @backingInt(f.type));
    boolean(h, f.indexed);
    boolean(h, f.stored);
    boolean(h, f.positions);
    boolean(h, f.offsets);
    boolean(h, f.fast);
    boolean(h, f.filter_index);
    boolean(h, f.multi_valued);
    number(h, f.position_gap);
    number(h, f.offset_gap);

    analyzer(h, f);
    optionalText(h, f.query_analyzer);
    analyzer(h, schema.queryField(id));
    synonymRules(h, f.query_synonyms);
    boolean(h, f.synonym_keep_original);
    synonymRules(h, f.index_synonyms);
    boolean(h, f.index_synonym_keep_original);
    number(h, @backingInt(f.index_graph.mode));
    number(h, f.index_graph.max_tokens);
    number(h, f.index_graph.max_bytes);
    number(h, f.index_graph.max_work);

    number(h, @backingInt(f.vector_index.algorithm));
    number(h, @backingInt(f.vector_index.quantization));
    number(h, f.vector_index.hnsw.m);
    number(h, f.vector_index.hnsw.ef_construction);
    number(h, f.vector_index.hnsw.visit_limit);
    number(h, f.vector_index.hnsw.seed);
    if (f.vector_index.on_disk) boolean(h, true);
    if (f.vector_index.algorithm == .muvera) {
        number(h, f.vector_index.muvera.num_repetitions);
        number(h, f.vector_index.muvera.simhash_projections);
        number(h, f.vector_index.muvera.projection_dimensions);
        number(h, f.vector_index.muvera.rescore_multiplier);
        number(h, f.vector_index.muvera.seed);
    }
    number(h, @backingInt(f.vector_kind));
    number(h, @backingInt(f.vector_datatype));
    number(h, @backingInt(f.sparse_modifier));
    number(h, f.dimensions);
    number(h, @backingInt(f.metric));

    boolean(h, f.json_options.analyzed_strings);
    number(h, f.json_options.indexed_paths.len);
    for (f.json_options.indexed_paths) |path| {
        number(h, path.len);
        for (path) |part| text(h, part);
    }
    boolean(h, f.json_options.expand_dots);
    number(h, f.json_options.max_depth);
    number(h, f.json_options.max_nodes);
    number(h, f.json_options.max_values);
    number(h, f.json_options.max_bytes);
}
fn segment(h: *Hash, s: segment_mod.SegmentMeta) void {
    h.update(&s.id);
    number(h, s.num_docs);
    number(h, s.deleted);
    number(h, s.del_gen);
    number(h, s.del_stamp);

    number(h, s.column_view_stamp);
    number(h, s.column_views.len);
    for (s.column_views) |view| {
        number(h, view.field);
        number(h, view.base);
        number(h, view.delta);
    }
    number(h, s.updated_fields.len);
    for (s.updated_fields) |field_id| number(h, field_id);

    boolean(h, s.has_vector_graph);
    boolean(h, s.has_offsets);
    boolean(h, s.has_string_values);
    boolean(h, s.has_numeric_lists);
    number(h, s.total_tokens.len);
    for (s.total_tokens) |value| number(h, value);
    number(h, s.doc_counts.len);
    for (s.doc_counts) |value| number(h, value);
}

/// This versioned domain is the only schema-plus-segment identity. Changing its
/// canonical transcript intentionally makes older cursors and prepared work stale.
pub fn snapshot(schema: *const schema_mod.Schema, segments: []const segment_mod.SegmentMeta) [32]u8 {
    var h = Hash.init(.{});
    h.update("wimble-index-snapshot-v1");
    text(&h, "schema-v1");
    number(&h, schema.fields.items.len);
    for (schema.fields.items, 0..) |f, id| field(&h, schema, f, @intCast(id));
    if (schema.analyzers.items.len != 0) {
        text(&h, "analyzers-v1");
        number(&h, schema.analyzers.items.len);
        for (schema.analyzers.items) |def| {
            text(&h, def.name);
            number(&h, def.stop_words.len);
            for (def.stop_words) |word| text(&h, word);
            analyzerChain(&h, def.chain);
        }
    }
    text(&h, "segments-v1");
    number(&h, segments.len);
    for (segments) |s| segment(&h, s);
    var result: [32]u8 = undefined;
    h.final(&result);
    return result;
}

test "snapshot distinguishes vector decoding and sparse scoring semantics" {
    const a = std.testing.allocator;
    var float32_schema = schema_mod.Schema.init(a);
    defer float32_schema.deinit();
    _ = try float32_schema.addField(.{ .name = "v", .type = .vector, .dimensions = 4 });
    var float16_schema = schema_mod.Schema.init(a);
    defer float16_schema.deinit();
    _ = try float16_schema.addField(.{ .name = "v", .type = .vector, .dimensions = 4, .vector_datatype = .float16 });
    try std.testing.expect(!std.mem.eql(u8, &snapshot(&float32_schema, &.{}), &snapshot(&float16_schema, &.{})));

    var plain_sparse = schema_mod.Schema.init(a);
    defer plain_sparse.deinit();
    _ = try plain_sparse.addField(.{ .name = "s", .type = .vector, .vector_kind = .sparse, .metric = .dot });
    var idf_sparse = schema_mod.Schema.init(a);
    defer idf_sparse.deinit();
    _ = try idf_sparse.addField(.{ .name = "s", .type = .vector, .vector_kind = .sparse, .metric = .dot, .sparse_modifier = .idf });
    try std.testing.expect(!std.mem.eql(u8, &snapshot(&plain_sparse, &.{}), &snapshot(&idf_sparse, &.{})));
}

test "snapshot includes segment decode capabilities" {
    var schema = schema_mod.Schema.init(std.testing.allocator);
    defer schema.deinit();
    _ = try schema.addField(.{ .name = "body", .type = .text });
    var totals = [_]u64{1};
    var counts = [_]u32{1};
    const base = segment_mod.SegmentMeta{ .id = "0123456789abcdef".*, .num_docs = 1, .total_tokens = &totals, .doc_counts = &counts };
    var changed = base;
    changed.has_offsets = true;
    try std.testing.expect(!std.mem.eql(u8, &snapshot(&schema, &.{base}), &snapshot(&schema, &.{changed})));
}
