//! Low-level Wimble kernel module (`wimble_kernel`).
//!
//! Exposes the internal pure-Zig storage, indexing, query-frame, aggregation,
//! COW value-image, and vector primitives for search platforms and distributed
//! engines (such as Burnish) built directly on top of Wimble without wrapper
//! overhead.
//!
//! For typical embedded search applications, prefer the high-level `wimble`
//! module (`src/lib.zig`).

pub const root = @import("core/root.zig");
pub const hll = @import("core/hll.zig");

pub const aggregation = struct {
    pub const cardinality = @import("core/aggregation/cardinality.zig");
    pub const facet_path = @import("core/aggregation/facet_path.zig");
    pub const histogram = @import("core/aggregation/histogram.zig");
    pub const model = @import("core/aggregation/model.zig");
    pub const numeric = @import("core/aggregation/numeric.zig");
    pub const partial = @import("core/aggregation/partial.zig");
    pub const percentiles = @import("core/aggregation/percentiles.zig");
    pub const pipeline = @import("core/aggregation/pipeline.zig");
    pub const ranges = @import("core/aggregation/ranges.zig");
    pub const tdigest = @import("core/aggregation/tdigest.zig");
    pub const top_hits = @import("core/aggregation/top_hits.zig");
    pub const tree = @import("core/aggregation/tree.zig");
    pub const tuple = @import("core/aggregation/tuple.zig");
};

pub const analysis = struct {
    pub const analyzer = @import("core/analysis/analyzer.zig");
    pub const char_filter = @import("core/analysis/char_filter.zig");
    pub const chinese = @import("core/analysis/chinese.zig");
    pub const indexing = @import("core/analysis/indexing.zig");
    pub const japanese = @import("core/analysis/japanese.zig");
    pub const korean = @import("core/analysis/korean.zig");
    pub const snowball = @import("core/analysis/snowball.zig");
    pub const synonyms = @import("core/analysis/synonyms.zig");
    pub const token_filters = @import("core/analysis/token_filters.zig");
};

pub const index = struct {
    pub const term_order = @import("core/index/term_order.zig");

    pub const catalog = struct {
        pub const directory = @import("core/index/catalog/directory.zig");
        pub const integrity = @import("core/index/catalog/integrity.zig");
        pub const manifest = @import("core/index/catalog/manifest.zig");
        pub const native_schema = @import("core/index/catalog/native_schema.zig");
        pub const segment = @import("core/index/catalog/segment.zig");
    };

    pub const checkpoint = struct {
        pub const compact = @import("core/index/checkpoint/compact.zig");
        pub const @"export" = @import("core/index/checkpoint/export.zig");
        pub const plan = @import("core/index/checkpoint/plan.zig");
    };

    pub const maintenance = struct {
        pub const merge = @import("core/index/maintenance/merge.zig");
    };

    pub const prepare = struct {
        pub const document = @import("core/index/prepare/document.zig");
        pub const term_stats = @import("core/index/prepare/term_stats.zig");
    };

    pub const read = struct {
        pub const native_base = @import("core/index/read/native_base.zig");
        pub const query_snapshot = @import("core/index/read/query_snapshot.zig");
        pub const reader = @import("core/index/read/reader.zig");
        pub const sort_plan = @import("core/index/read/sort_plan.zig");
    };

    pub const write = struct {
        pub const segment_stats = @import("core/index/write/segment_stats.zig");
        pub const tracked = @import("core/index/write/tracked.zig");
        pub const writer = @import("core/index/write/writer.zig");
    };
};

pub const json = struct {
    pub const codec = @import("core/json/codec.zig");
    pub const fields = @import("core/json/fields.zig");
    pub const nested = @import("core/json/nested.zig");
    pub const path = @import("core/json/path.zig");
    pub const source = @import("core/json/source.zig");
    pub const text = @import("core/json/text.zig");
};

pub const model = struct {
    pub const document = @import("core/model/document.zig");
    pub const schema = @import("core/model/schema.zig");
};

pub const query = struct {
    pub const collection = @import("core/query/collection.zig");
    pub const corpus = @import("core/query/corpus.zig");
    pub const intervals = @import("core/query/intervals.zig");
    pub const membership = @import("core/query/membership.zig");
    pub const model = @import("core/query/model.zig");
    pub const multiterm = @import("core/query/multiterm.zig");
    pub const paging = @import("core/query/paging.zig");
    pub const parser = @import("core/query/parser.zig");
    pub const positions = @import("core/query/positions.zig");
    pub const spans = @import("core/query/spans.zig");
    pub const statistics = @import("core/query/statistics.zig");
    pub const suggest = @import("core/query/suggest.zig");

    pub const frame = struct {
        pub const aggregate = @import("core/query/frame/aggregate.zig");
        pub const api = @import("core/query/frame/api.zig");
        pub const hll = @import("core/query/frame/hll.zig");
        pub const model = @import("core/query/frame/model.zig");
        pub const rows = @import("core/query/frame/rows.zig");
        pub const tie = @import("core/query/frame/tie.zig");
        pub const vector = @import("core/query/frame/vector.zig");
    };

    pub const inspect = struct {
        pub const explanation = @import("core/query/inspect/explanation.zig");
    };

    pub const prepare = struct {
        pub const budget = @import("core/query/prepare/budget.zig");
        pub const term_selection = @import("core/query/prepare/term_selection.zig");
        pub const token_graph = @import("core/query/prepare/token_graph.zig");
        pub const value_binding = @import("core/query/prepare/value_binding.zig");
    };

    pub const ranking = struct {
        pub const fusion = @import("core/query/ranking/fusion.zig");
        pub const gbdt = @import("core/query/ranking/gbdt.zig");
    };

    pub const score = struct {
        pub const passage = @import("core/query/score/passage.zig");
        pub const similarity = @import("core/query/score/similarity.zig");
    };
};

pub const runtime = struct {
    pub const execution = @import("core/runtime/execution.zig");
    pub const memory = @import("core/runtime/memory.zig");
};

pub const script = struct {
    pub const bindings = @import("core/script/bindings.zig");
    pub const program = @import("core/script/program.zig");
};

pub const spatial = struct {
    pub const geo = @import("core/spatial/geo.zig");
    pub const math = @import("core/spatial/math.zig");
    pub const shape = @import("core/spatial/shape.zig");
    pub const source = @import("core/spatial/source.zig");
    pub const tree = @import("core/spatial/tree.zig");
};

pub const storage = struct {
    pub const checksum = @import("core/storage/checksum.zig");
    pub const formats = @import("core/storage/formats.zig");
    pub const lz4 = @import("core/storage/lz4.zig");
    pub const postings = @import("core/storage/postings.zig");
    pub const term_stats = @import("core/storage/term_stats.zig");
    pub const terms = @import("core/storage/terms.zig");
    pub const token_offsets = @import("core/storage/token_offsets.zig");
    pub const varint = @import("core/storage/varint.zig");
};

pub const testing = struct {
    pub const korean = @import("core/testing/korean.zig");
};

pub const text = struct {
    pub const regex = @import("core/text/regex.zig");
    pub const regex_capture = @import("core/text/regex_capture.zig");
    pub const sentence_break = @import("core/text/sentence_break.zig");
    pub const snippet = @import("core/text/snippet.zig");
};

pub const time = struct {
    pub const datetime = @import("core/time/datetime.zig");
    pub const timezone = @import("core/time/timezone.zig");
};

pub const values = struct {
    pub const binary = @import("core/values/binary.zig");
    pub const float = @import("core/values/float.zig");
    pub const image = @import("core/values/image.zig");
    pub const local = @import("core/values/local.zig");
    pub const numeric = @import("core/values/numeric.zig");
    pub const prepared_row = @import("core/values/prepared_row.zig");
    pub const presence = @import("core/values/presence.zig");
    pub const selection = @import("core/values/selection.zig");
    pub const source = @import("core/values/source.zig");
    pub const strings = @import("core/values/strings.zig");
    pub const typed = @import("core/values/typed.zig");
};

pub const vector = struct {
    pub const column = @import("core/vector/column.zig");
    pub const config = @import("core/vector/config.zig");
    pub const extra = @import("core/vector/extra.zig");
    pub const hnsw = @import("core/vector/hnsw.zig");
    pub const idf = @import("core/vector/idf.zig");
    pub const index = @import("core/vector/index.zig");
    pub const matrix = @import("core/vector/matrix.zig");
    pub const prepared_sparse = @import("core/vector/prepared_sparse.zig");
    pub const search = @import("core/vector/search.zig");
};

test "wimble_kernel exports all namespaces" {
    _ = root;
    _ = hll;
    _ = aggregation.tree;
    _ = analysis.analyzer;
    _ = index.read.native_base;
    _ = json.codec;
    _ = model.schema;
    _ = query.frame.api;
    _ = query.score.similarity;
    _ = runtime.execution;
    _ = script.program;
    _ = spatial.geo;
    _ = storage.checksum;
    _ = testing.korean;
    _ = text.snippet;
    _ = time.timezone;
    _ = values.prepared_row;
    _ = vector.prepared_sparse;
}
