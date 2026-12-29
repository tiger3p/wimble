# Changelog

All notable changes to Wimble are documented in this file.

## [0.1.0] - 2026-12-29

Initial public release of **Wimble** as a standalone MIT-licensed Zig package.

### Added
- Pure-Zig, zero-C-dependency embedded search kernel (`wimble` module) and low-level kernel primitives (`wimble_kernel` module).
- Full-text inverted index with Block-Max WAND/BMW pruning, BM25 and custom similarity scorers, query parser, phrase/slop/interval/span/prefix/fuzzy/regex queries, highlighting, suggest, and GBDT reranking.
- Typed fast columns (`u64`, `i64`, `f64`, `f32`, `boolean`, `date`, `binary`, `ip`, `geo_point`, `geo_shape`, `json`) and copy-on-write `ValueImage` / `PreparedRow` in-place column updates.
- Dense (exact, HNSW, FP32/scalar8/binary quantization, multi-dense), sparse WAND, and hybrid RRF/weighted vector search.
- Aggregations: terms, numeric stats, ranges, histogram, date-histogram (IANA timezones), t-digest percentiles, HyperLogLog cardinality, top-hits, composite, and pipeline.
- Composable multilingual text analysis pipeline, versioned external `Provider` API, C ABI v1 tokenizer plugin header (`include/wimble_tokenizer_plugin.h`), and opt-in `bmo-ko` integration (`-Dbmo_ko=true`).
