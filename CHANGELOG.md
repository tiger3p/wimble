# Changelog

All notable changes to Wimble are documented in this file.

## [0.2.1] - 2026-12-30

### Added
- **Complete zero-`mmap` column, overlay, and filter-index paging (`Directory.paged_blocks`)**: Extended `BlockReader` / `ByteSource` positional streaming across `.column`, `.numlist`, `.bincol` (including embedded `WMP1` spatial KD-trees and `ZGS1` GeoShapes), `.strcol`, copy-on-write column delta/replacement overlays (`cv.<fid>.<stamp>`), and payload filter indexes (`fi.<fid>`, `cv.<fid>.<stamp>.fi`), with exact `SegmentReader.openHeapBound` accounting under `paged_blocks`. Every non-vector disk file in Wimble now opens, queries, sorts, aggregates, exports COW checkpoints, and merges with `0` bytes of `mmap` when `Directory.paged_blocks` is enabled.

### Changed
- **Hot-path `comptime` specialization and hardware CRC-32**: `MappedCursor` (`readValues`, `refineDocs`, `refineMask`) and spatial KD-tree traversal (`visitDocs`, `visit`, `countNode`, `validateNode`) specialize at comptime on `is_paged` and hoist scratch buffers out of recursive frames, while `ByteSource.crc32Range` and `token_offsets.Reader` use hardware-accelerated `checksum.Crc32` (ARMv8 CRC / x86 PCLMUL). Plaintext zero-copy `mmap` / `.ram` execution keeps zero stack-frame or branch regression.

### Fixed
- **`Value.fromStored` error normalization**: Malformed `.geo_point` and `.point`/`.i64_point`/`.u64_point` inputs now return domain errors (`error.InvalidGeo`, `error.InvalidPoint`) instead of raw `std.json` parser tags, while preserving `error.OutOfMemory`.

## [0.2.0] - 2026-12-30

### Added
- **Block-paged `Directory.paged_blocks` support across text segments**: Extended `BlockReader` / `ByteSource` beyond `.store` to `.term` (FST term dictionary), `.idx` (inverted postings), `.pos` (positions), and `.offsets` (token offsets), plus small-file direct reads for `.tstats`, `.presence`, and `.fieldnorm` during open and merge. Plaintext disk and `.ram` directories keep zero-copy `mmap` slices with zero hot-path overhead, while custom encrypted `std.Io` backends no longer require whole-file anonymous mappings for text search, phrases, prefix/fuzzy queries, highlights, or segment merges.

### Changed
- CI runs Linux checks on every push/PR and schedules `macos-latest` on release tags and manual dispatch.

## [0.1.0] - 2026-12-29

Initial public release of **Wimble** as a standalone MIT-licensed Zig package.

### Added
- Pure-Zig, zero-C-dependency embedded search kernel (`wimble` module) and low-level kernel primitives (`wimble_kernel` module).
- Full-text inverted index with Block-Max WAND/BMW pruning, BM25 and custom similarity scorers, query parser, phrase/slop/interval/span/prefix/fuzzy/regex queries, highlighting, suggest, and GBDT reranking.
- Typed fast columns (`u64`, `i64`, `f64`, `f32`, `boolean`, `date`, `binary`, `ip`, `geo_point`, `geo_shape`, `json`) and copy-on-write `ValueImage` / `PreparedRow` in-place column updates.
- Dense (exact, HNSW, FP32/scalar8/binary quantization, multi-dense), sparse WAND, and hybrid RRF/weighted vector search.
- Aggregations: terms, numeric stats, ranges, histogram, date-histogram (IANA timezones), t-digest percentiles, HyperLogLog cardinality, top-hits, composite, and pipeline.
- Composable multilingual text analysis pipeline, versioned external `Provider` API, C ABI v1 tokenizer plugin header (`include/wimble_tokenizer_plugin.h`), and opt-in `bmo-ko` integration (`-Dbmo_ko=true`).
