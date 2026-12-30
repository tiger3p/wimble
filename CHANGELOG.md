# Changelog

All notable changes to Wimble are documented in this file.

## [0.2.2] - 2026-12-30

### Added
- **Zero-copy binary C ABI v1 (`include/wimble.h`, `src/c_api/root.zig`, `zig build c-lib`)**: Lock-free concurrent `WimbleReader`, reusable per-thread `WimbleWorkspace` (with separate `stored_arena` so stored-field reads never invalidate hit slices), `WimblePreparedQuery`, direct binary `WimbleFieldInput`/`WimbleDocInput` ingest (including multi-threaded `addDocumentsParallel`), direct `const float*` / `const uint32_t*` dense/sparse/hybrid vector search, and exact binary aggregations (`wimble_agg_terms`, `wimble_agg_stats`). Keeps `src/core/` 100% pure Zig with zero C dependencies.
- **Native CPython Stable ABI (`cp311-abi3`) Python package (`pip install wimble`, `bindings/python/`)**: Direct C11 extension over `include/wimble.h` with zero JSON on hot paths, zero-copy PEP 3118 buffer access (`numpy.ndarray`, `array('f')`, `memoryview`), GIL release around every query/KNN/hybrid/batch-ingest/commit/optimize call, pre-interned field-name cache, per-reader workspace freelist, and snapshot generation guards for `PreparedQuery`.
- **Pure-Zig standalone CLI (`wimble`, `src/cli/main.zig`) and zero-dependency MCP server (`npx -y wimble-mcp`, `tools/mcp/`)**: Supports `init`, `add`, `search`, `knn`, `hybrid`, `delete`, `optimize`, `stats`, `schema`, `check`, and `version`, with lock-free read-only opening (`Index.openReadOnly`) for concurrent read commands.
- **One-command distribution pipeline**: Prebuilt 3-platform release tarballs (`darwin-arm64`, `linux-x86_64`, `linux-arm64`), fail-closed SHA-256 `scripts/install.sh`, Homebrew formula renderer (`scripts/render-homebrew-formula.sh`, `brew install tiger3p/tap/wimble`), PyPI OIDC wheel/sdist publishing, and npm provenance publishing (`.github/workflows/release.yml`).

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
