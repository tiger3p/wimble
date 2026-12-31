# Changelog

All notable changes to Wimble are documented in this file.

## [0.3.1] - 2026-12-31

### Added
- **Pure-Zig 4×4 register-tiled SIMD MaxSim micro-kernel (`kernel.dotTileFloat`, `PreparedRows.sumMaxRangeWide`, `ZS-509`)**: Unifies `.slice` (`mmap`) and `.file` (`on_disk` / encrypted `paged_blocks`) multi-vector rescoring onto one single-pass tiled SIMD path (`4×4` on `aarch64`, `4×2` on `x86_64`) with precomputed per-row inverse cosine norms, canonical `f64` fallback on extreme overflow/underflow or corrupt `NaN`/`±Inf`, and atomic per-document work-budget charging (falling back to exact per-pair guarding whenever budgets are tight or a parent scope is present). Reduces ColBERT 64×128d MaxSim rescoring cost by ~4.7× (`21 µs → 4.5 µs/doc` on Apple M1), cutting 5,000-doc `R@10 = 0.94–0.98` MUVERA queries to `2.7–4.4 ms`.
- **Per-query `rescore_multiplier` & `ef_search` controls**: Added optional `Options.rescore_multiplier` (`1..1000`, honored by both `chooseMultiDenseSearch` and `collectMultiAnnMuvera`), `wimble_multi_vector_search_ex` in C ABI v1 (preserving `wimble_multi_vector_search` ABI compatibility), `ef_search`/`rescore_multiplier` keyword arguments in Python `Reader`/`Index` `multi_knn` & `knn`, and JSON `vector.ef_search`/`vector.rescore_multiplier` support in `src/embedded/root.zig`.

## [0.3.0] - 2026-12-31

### Added
- **Zero-`mmap` vector paging (`.vector`, `.hnsw`, `.vextra`) and opt-in `vector_index.on_disk`**: Evolved `vectors.Reader`, `hnsw.Reader`, `extra.Reader`, `sparse.Cursor`, `SegmentReader`, `merge_engine`, and `integrity` to stream over `ByteSource`/`BlockReader`. When `Directory.paged_blocks = true` is enabled, every segment file in Wimble—including dense vectors, HNSW graphs, quantized codes (`scalar8`, `binary`, `product8`, `rotated4`), sparse WAND/IDF postings, and `multi_dense` rows—runs with `0` bytes of `mmap` across indexing, search, merge, and integrity checks. Plaintext disk directories retain zero-copy `mmap` by default and can opt into `vector_index.on_disk = true` to keep original vectors unmapped while keeping compact quantized codes and graphs mapped.
- **MUVERA multi-vector indexing (`vector_index.algorithm = .muvera`, `src/core/vector/muvera.zig`)**: Training-free, language-agnostic, deterministic Fixed Dimensional Encoding (SimHash Gaussian partitioning + document bucket centroids with permutation-invariant nearest-Hamming empty-bucket fill + query bucket sums + SIMD AMS Rademacher projection) stored in `.vextra` alongside optional FDE quantization and parallel L0 SIMD HNSW, followed by exact SIMD MaxSim rescoring (`PreparedMultiScorer`) over original token rows. Supports single-query, filtered, compound `ScoringQuery`, and generalized `IndexReader.hybridInput*` (BM25 + dense / sparse / `multi_dense` RRF).
- **Single-pass chunked multi-vector rescoring for paged/`.file` backings (`PreparedRows.sumMaxRangeWide`)**: Reads each candidate document's token chunk once per rescore and updates all query-row maxima in one pass, avoiding `Q`-fold redundant `pread`/decryption syscalls while preserving bit-identical `f64` summation order.
- **Zero-copy 2-D multi-vector C ABI v1 & Python `cp311-abi3` / CLI / MCP support**: Added `WIMBLE_VAL_MULTI_DENSE_F32`, `wimble_multi_vector_search`, `wimble_hybrid_multi_f32`, `wimble_hybrid_sparse_f32`, and stored `multi_dense` decoding in `include/wimble.h` and `src/c_api/root.zig`; zero-copy 2-D `(rows, dim)` C-contiguous `float32` PEP 3118 buffer support (`numpy.ndarray`, `memoryview`, `array('f')`) and `multi_knn` in `bindings/python/`; and `multi_dense`/`muvera`/`on_disk` support across `src/embedded/`, `wimble` CLI, and `wimble-mcp`.

### Fixed
- **`integrity.checkStructure` binary quantization verification for `multi_dense`**: Extended sign-bit integrity verification to cover both per-token `multi_dense` and MUVERA FDE `.binary` quantized rows without dereferencing dense-only handles.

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
