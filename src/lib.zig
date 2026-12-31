//! Pure-Zig embedded search, indexing, and vector kernel.
//! Zero C dependencies; explicit Allocator, Io, and immutable snapshot lifetimes.
const engine = @import("core/root.zig");
const document = @import("core/model/document.zig");

pub const Schema = engine.schema.Schema;
pub const FieldDef = engine.schema.FieldDef;
pub const FieldType = engine.schema.FieldType;
pub const Document = engine.schema.Document;
pub const DocField = engine.schema.DocField;
pub const TypedDocument = document.Document;
pub const TypedField = document.Field;
pub const Value = document.Value;
pub const Date = document.Date;
pub const Geometry = engine.geo_shape.Shape;

pub const IndexWriter = engine.IndexWriter;
pub const IndexReader = engine.IndexReader;
pub const Snapshot = engine.Snapshot;
pub const TrackedWriter = engine.TrackedWriter;
pub const NativeBase = engine.NativeBase;
pub const NativeSchema = engine.NativeSchema;
pub const SegmentStats = engine.SegmentStats;
pub const DocumentStats = engine.DocumentStats;
pub const PreparedQuery = engine.PreparedQuery;
pub const PreparedMembership = engine.PreparedMembership;
pub const OwnedDomain = engine.OwnedDomain;
pub const PreparedCorpus = engine.PreparedCorpus;
pub const PreparedSparseQuery = engine.PreparedSparseQuery;

pub const Query = engine.search.Query;
pub const Hit = engine.search.Hit;
pub const SortSpec = engine.search.SortSpec;
pub const HybridOptions = engine.search.HybridOptions;
pub const query_parser = engine.query_parser;
pub const collection = engine.collection;
pub const suggest = engine.suggest;
pub const gbdt = engine.gbdt;
pub const highlight = struct {
    pub const Options = engine.highlight.Options;
    pub const Range = engine.highlight.Range;
    pub const Passage = engine.highlight.Passage;
    pub const Result = engine.highlight.Result;
};
pub const aggregation = struct {
    pub const terms = engine.aggregation;
    pub const stats = engine.numeric_stats;
    pub const ranges = engine.range_aggregation;
    pub const histogram = engine.histogram;
    pub const terms_stats = engine.terms_stats;
    pub const tree = engine.aggregation_tree;
    pub const cardinality = engine.cardinality;
    pub const percentiles = engine.percentiles;
    pub const top_hits = engine.top_hits;
    pub const pipeline = engine.pipeline;
};
pub const analysis = struct {
    pub const Analyzer = engine.analysis.Analyzer;
    pub const AnalysisError = engine.analysis.AnalysisError;
    pub const StreamEndError = engine.analysis.StreamEndError;
    pub const Token = engine.analysis.Token;
    pub const EndState = engine.analysis.EndState;
    pub const TokenStream = engine.analysis.TokenStream;
    pub const StreamFactory = engine.analysis.StreamFactory;
    pub const Provider = engine.analysis.Provider;
    pub const ProviderSpec = engine.analysis.ProviderSpec;
    pub const Normalizer = engine.analysis.Normalizer;
    pub const Chain = engine.analysis.Chain;
    pub const snowball = engine.snowball;
    pub const korean = engine.korean;
    pub const japanese = engine.japanese;
    pub const chinese = engine.chinese;
    pub const synonyms = engine.synonyms;
    pub const char_filter = engine.char_filter;
    pub const token_filters = engine.token_filters;
    pub const indexing = engine.index_analysis;
};
pub const vector = struct {
    pub const Sparse = engine.vector_search.Sparse;
    pub const MultiDense = engine.vector_search.MultiDense;
    pub const SearchMode = engine.vector_search.Mode;
    pub const SearchOptions = engine.vector_search.Options;
    pub const SearchStats = engine.vector_search.Stats;
    pub const config = struct {
        pub const Kind = engine.vector_config.Kind;
        pub const Algorithm = engine.vector_config.Algorithm;
        pub const Quantization = engine.vector_config.Quantization;
        pub const Datatype = engine.vector_config.Datatype;
        pub const SparseModifier = engine.vector_config.SparseModifier;
        pub const Hnsw = engine.vector_config.Hnsw;
        pub const Muvera = engine.vector_config.Muvera;
        pub const Config = engine.vector_config.Config;
    };
};
pub const maintenance = struct {
    pub const checkIndex = engine.integrity.checkIndex;
    pub const checkIndexWithProviders = engine.integrity.checkIndexWithProviders;
};

test {
    _ = engine;
}
