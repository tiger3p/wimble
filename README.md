<p align="left">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/wimble/wimble-logo-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/brand/wimble/wimble-logo-light.svg">
    <img alt="Wimble" src="assets/brand/wimble/wimble-logo-light.svg" height="44">
  </picture>
</p>

[![CI](https://github.com/tiger3p/wimble/actions/workflows/ci.yml/badge.svg)](https://github.com/tiger3p/wimble/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/zig-0.17.1-f7a41d.svg)](mise.toml)

**English** | [한국어](README.ko.md)

**Wimble** is an embedded full-text, columnar, vector, and multi-vector search engine that runs in-process over a single local directory—with zero external dependencies.

Use it from **Python** (`pip install wimble`), **CLI** (`brew install`), **MCP** (`npx wimble-mcp`), **C ABI**, or **Zig**. It is a **single-shard embedded engine**, not a standalone network server, written in pure Zig with zero C dependencies (and also powers the shard storage and query kernel inside the distributed [Burnish](https://github.com/tiger3p/burnish) server).

---

## Quickstart (Python)

Prebuilt `cp311-abi3` wheels bundle `libwimble` directly (`macOS arm64`, `Linux x86_64`, `Linux arm64`)—no Zig compiler, JVM, or external server required:

```sh
pip install wimble
```

```python
import array
import wimble

schema = {
    "fields": [
        {"name": "id", "type": "string", "indexed": True, "stored": True, "fast": True},
        {"name": "title", "type": "text", "stored": True},
        {"name": "price", "type": "u64", "fast": True, "filter_index": True, "stored": True},
        {"name": "embedding", "type": "vector", "dimensions": 4, "metric": "cosine", "algorithm": "hnsw"},
    ]
}

with wimble.Index.create("./my-index", schema) as idx:
    idx.add_many([
        {"id": "1", "title": "Embedded full-text and vector kernel", "price": 120,
         "embedding": array.array("f", [0.95, 0.20, 0.05, 0.00])},
        {"id": "2", "title": "HNSW nearest neighbor search", "price": 260,
         "embedding": array.array("f", [0.88, 0.10, 0.45, 0.05])},
    ])
    idx.commit()

    # Full-text BM25, zero-copy HNSW KNN, RRF hybrid, and exact aggregations on one snapshot
    qvec = array.array("f", [0.90, 0.15, 0.35, 0.00])  # or numpy float32 ndarray / memoryview
    hits = idx.hybrid("vector OR hnsw", "embedding", qvec, limit=5)
    stats = idx.agg_stats("price", filter="price:[100 TO 300]")
    # Multi-vector (ColBERT / MUVERA) also accepts 2-D (rows, dim) float32 buffers via idx.multi_knn(...)
```

For lock-free multi-threaded `Reader`, `PreparedQuery`, and 2-D multi-vector examples, see [`bindings/python/README.md`](bindings/python/README.md).

---

## Install (all targets)

- **Python (`cp311-abi3` native wheel, zero external deps)**:
  ```sh
  pip install wimble
  ```
- **Homebrew (`macOS arm64` & `Linux x86_64/arm64` — CLI + `libwimble` + headers + MCP)**:
  ```sh
  brew install tiger3p/tap/wimble
  ```
- **Prebuilt tarball installer (SHA-256 verified)**:
  ```sh
  curl -fsSL https://raw.githubusercontent.com/tiger3p/wimble/main/scripts/install.sh | sh
  ```
- **MCP server (Node.js 22+, zero npm dependencies)**:
  ```sh
  npx -y wimble-mcp
  ```
- **Zig package (Zig `0.17.1`, pure Zig, zero C deps)**:
  ```sh
  zig fetch --save git+https://github.com/tiger3p/wimble#v0.3.1
  ```

---

## Why Wimble

Most embedded search libraries focus on full-text only and leave vectors, metadata updates, or memory-bounded storage to separate tools. Wimble combines four capabilities in one predictable kernel:

- **One snapshot for text, vectors, and columns**: BM25 inverted indexes, dense HNSW (`FP32` / `scalar8` / `binary` / `product8` / `rotated4`), sparse WAND, training-free **MUVERA multi-vector (ColBERT)** with tiled SIMD MaxSim rescoring, and columnar aggregations all execute over the same immutable snapshot and live-document filter.
- **Copy-on-write column updates without re-indexing**: Update numeric, keyword, and payload columns via `ValueImage` / `PreparedRow` overlays without re-tokenizing text or rebuilding HNSW graphs.
- **Zero-`mmap` full-segment block paging**: Plaintext directories default to zero-copy `mmap`, while enabling `Directory.paged_blocks` (or opt-in `vector_index.on_disk = true`) streams *every* segment file—text, columns, COW overlays, spatial trees, `.vector`, `.hnsw`, and `.vextra`—through bounded positional block reads. Encrypted storage backends, strict containers, and constrained devices run with `0` bytes of `mmap`, avoiding whole-file anonymous mapping OOMs and `SIGBUS` crashes.
- **Predictable memory and zero runtime overhead**: Pure Zig core with explicit `std.mem.Allocator` and `std.Io` ownership, zero C dependencies by default, and a binary C ABI v1 (`include/wimble.h`) that exposes zero-copy buffers and GIL-free concurrent reads to Python and other languages without JSON on hot paths.

---

## Benchmarks (summary)

### 1. Single-shard full-text indexing and search (vs. Tantivy & Lucene)

127,284 real English Wikipedia articles (`1.75 GB` raw body, Apple M1 16 GiB, `4t_256m`, median of 2 interleaved passes, `oracle_errors = 0`, Wimble `v0.3.1`).

| Metric | Wimble `v0.3.1` (`10 segs`) | Tantivy 0.27.0 (`5 segs`) | Lucene 10.5.2 (`8 segs`) |
| --- | ---: | ---: | ---: |
| Indexing `commit / drained` | 20.2 / 20.2 s | 18.9 / 23.2 s | 33.8 / 41.5 s |
| Indexing Peak RSS (`4t` / `1t`) | 667 / 301 MiB | 1,469 / 1,014 MiB | 3,089 / 2,204 MiB |
| Single term (`science`, 13.5K hits) | 27.6 us | 61.2 us | 83.6 us |
| Phrase (`"united states"`, 57.3K hits) | 4.94 ms | 5.79 ms | 5.88 ms |
| Range + term (`range_and_term`, 17K hits) | 407 us | 718 us | 614 us |
| Fuzzy (`fuzzy1_histry`, 36.9K hits) | 1.42 ms | 6.36 ms | 2.13 ms |
| Numeric `stats` / `histogram` (36.9K hits) | 117 / 145 us | 159 / 194 us | 310 / 358 us |
| Stored fetch (`title` + `body`, Top-10) | 94.4 us | 221.1 us | 1,190 us |

At `4t_256m`, Wimble leads on **19/27** queries vs Tantivy, **25/27** vs natural multi-segment Lucene, and **22/27** vs force-merged 1-segment Lucene. It trails on some OR, 3–4 term AND, and prefix queries (`prefix_scien`, `or_4term_wand`), and its on-disk index (`1,844 MiB`) is 7.7–9.4% larger. Full 27-query tables, setup details, and unmeasured ranges are in [`docs/benchmarks.md`](docs/benchmarks.md).

### 2. Python native bindings & MUVERA multi-vector (`v0.3.1`, Apple M1 `ReleaseFast`)

Capabilities measured in-process over the same core and binary C ABI v1:

| Workload | Measured result | Notes |
| --- | --- | --- |
| **Python `search_prepared`** (`fetch_docs=False`, 10K docs) | `26.2 us` p50 · `66,100 QPS` (4 threads) | Zero-JSON C extension, GIL released |
| **Python `agg_stats` / 128d HNSW `knn`** (10K docs) | `7.1 us` p50 / `318 us` p50 | Zero-copy PEP 3118 `float32` buffer |
| **Python 4-thread ingest + HNSW + commit** (10K × 128d) | `18,600 docs/s` | Native `addDocumentsParallel` |
| **MUVERA ColBERT multi-vector** (5K docs × 32 tokens × 128d) | `2.7–4.4 ms` p50 (`R@10 = 0.94–0.98`, `R@1 = 1.000`) | `4.5 us/doc` 4×4 register-tiled SIMD MaxSim rescoring |

---

## Current boundaries (`v0.3.1`)

Wimble is still early. Please keep these boundaries in mind before adopting it:

- **Pre-1.0 format and API**: On-disk segment layouts and public Zig/C APIs may change across `0.x` releases.
- **Single-shard scope**: Replication, consensus, routing, and network serving are intentionally left to higher layers (such as [Burnish](https://github.com/tiger3p/burnish)).
- **HNSW block paging vs. disk-native graphs**: Zero-`mmap` positional paging removes whole-file mapping requirements across all segment files, while HNSW graph traversal still relies on random reads (OS page cache or user-space block cache) rather than a disk-native graph layout like DiskANN.
- **Multi-vector storage trade-off**: `algorithm = .muvera` stores a fixed-dimensional FDE vector (`2,560d` by default, `10 KiB`/doc in `float32`) alongside original token rows for exact MaxSim rescoring, trading extra index space for fast training-free builds and millisecond ANN search.
- **Large disk-bound scale**: Verified against 870+ tests and Wikipedia/vector corpora (see [`docs/benchmarks.md`](docs/benchmarks.md)), while multi-hundred-million-document disk-bound workloads still need more real-world testing.
- **Build & optional `bmo-ko`**: Built and tested on **Zig `0.17.1`** ([`mise.toml`](mise.toml)). The default package is pure Zig with zero C dependencies; enabling `-Dbmo_ko=true` lazily fetches [`tiger3p/bmo-ko`](https://github.com/tiger3p/bmo-ko) and links its prebuilt `libbmo` (`libc` is only required when opted in).

---

## What it supports

| Area | Capabilities |
| --- | --- |
| **Field types** | `text`, `string` (keyword), `u64`, `i64`, `f64`, `f32`, `boolean`, `date`, `binary`, `ip`, `point` / `i64_point` / `u64_point`, `geo_point`, `geo_shape`, `json`, `vector` (dense / sparse / multi-dense) |
| **Queries and ranking** | Boolean (`AND`/`OR`/`NOT`), phrase and slop, intervals and spans, prefix, fuzzy, regex DFA, numeric/date/IP/spatial ranges, JSON path queries, Block-Max WAND/BMW pruning, BM25 and custom scorers, highlighting, suggest, GBDT reranking |
| **Vectors and hybrid** | Exact scan, HNSW (FP32 / scalar8 / binary / product8 / rotated4 quantization), multi-dense (MUVERA FDE + tiled SIMD MaxSim rescoring), sparse WAND/IDF, `on_disk` zero-`mmap` rescoring, RRF and weighted hybrid fusion |
| **Columns and updates** | Fast docvalues, optional `filter_index`, multi-field sort, keyset pagination, copy-on-write `ValueImage` / `PreparedRow` column updates |
| **Aggregations** | Terms, numeric stats, ranges, histogram, date-histogram (IANA timezones), t-digest percentiles, HyperLogLog cardinality, top-hits, composite, pipeline |
| **Multilingual analysis** | Composable `CharFilter -> Tokenizer -> TokenFilter` pipeline, Unicode tokenization, Snowball stemmers, synonyms, n-gram/edge-n-gram, built-in CJK support, versioned external `Provider` API, C ABI v1 plugin header, opt-in `bmo-ko` integration |

For segment file layouts and internal execution flow, see [`ARCHITECTURE.md`](ARCHITECTURE.md).

---

## Using Wimble from CLI, MCP, C, and Zig

### CLI and MCP

- **CLI (`wimble`)**: Pure-Zig standalone binary (`init`, `add`, `search`, `knn`, `hybrid`, `delete`, `optimize`, `stats`, `schema`, `check`, `version`).
- **MCP (`tools/mcp/`)**: Zero-dependency stdio server (`npx -y wimble-mcp`) exposing local index creation, document ingestion, BM25/KNN/hybrid/multi-vector search, optimization, and integrity checks. See [`tools/mcp/README.md`](tools/mcp/README.md).
- **C ABI v1 (`include/wimble.h`, `libwimble`)**: Lock-free `WimbleReader`, per-thread reusable `WimbleWorkspace`, `WimblePreparedQuery`, and direct binary `WimbleFieldInput` / `const float*` vector calls (`zig build c-lib`).

### Zig (`wimble` and `wimble_kernel`)

Requires **Zig `0.17.1`**. Add the dependency with `zig fetch --save git+https://github.com/tiger3p/wimble#v0.3.1` and wire `wimble` in `build.zig`:

```zig
const wimble = b.dependency("wimble", .{
    .target = target,
    .optimize = optimize,
}).module("wimble");
exe.root_module.addImport("wimble", wimble);
```

BM25 + HNSW hybrid search in Zig (full runnable programs live in [`examples/`](examples/)):

```zig
const title = try schema.addField(.{ .name = "title", .type = .text, .stored = true });
const embedding = try schema.addField(.{
    .name = "embedding",
    .type = .vector,
    .vector_kind = .dense,
    .dimensions = 4,
    .vector_index = .{ .algorithm = .hnsw },
});

// ... index documents with `writer.addDocument(...)` and `writer.commit()` ...

const query_vec = [_]f32{ 0.90, 0.15, 0.35, 0.00 };
const lexical = try wimble.query_parser.parse(arena, &reader.schema, "search OR hnsw");
const hybrid_hits = try reader.hybrid(arena, lexical, embedding, &query_vec, 3, null, .{
    .rrf_k = 60,
    .vector_search = .{ .mode = .automatic },
});
```

- **`wimble`** ([`src/lib.zig`](src/lib.zig)): Standard embedded API (`Schema`, `IndexWriter`, `IndexReader`, `Snapshot`, `query_parser`, `vector`, `aggregation`, `highlight`, `suggest`).
- **`wimble_kernel`** ([`src/kernel.zig`](src/kernel.zig)): Low-level primitives (`NativeBase`, `TrackedWriter`, `ValueImage`, `PreparedRow`, `PreparedCorpus`, `Frame`, checkpoint export and compaction) for servers built on Wimble.

### Runnable Zig examples

All examples are built and run in CI on every commit:

| Example | What it shows | Run command |
| --- | --- | --- |
| [`examples/quickstart`](examples/quickstart/main.zig) | Creating an index, committing, and running a text query | `zig build run-example` |
| [`examples/vector_hybrid`](examples/vector_hybrid/main.zig) | Dense HNSW k-NN and BM25 + vector RRF hybrid search | `zig build run-example-vector-hybrid` |
| [`examples/filters_and_aggs`](examples/filters_and_aggs/main.zig) | Numeric range filter, descending sort, terms and stats aggregations | `zig build run-example-filters-and-aggs` |
| [`examples/korean_bmo_ko`](examples/korean_bmo_ko/main.zig) | Optional `bmo-ko` Korean morphological analysis and compound-noun search | `zig build run-example-korean-bmo-ko -Dbmo_ko=true` |

---

## Multilingual analysis and `bmo-ko`

Wimble supports multiple languages through two layers:

1. **Built-in pure-Zig analyzers**: Unicode tokenization, Snowball stemmers, synonyms, character/token filters, and built-in CJK analyzers.
2. **External analyzer providers and plugins**: Register a Zig analyzer via `Schema.registerProvider`, load a dynamic library through the C ABI v1 header ([`docs/tokenizer-plugins.md`](docs/tokenizer-plugins.md)), or enable the official lazy [`bmo-ko`](https://github.com/tiger3p/bmo-ko) Korean morphological analyzer (`-Dbmo_ko=true`):

```zig
// build.zig
const wimble_dep = b.dependency("wimble", .{
    .target = target,
    .optimize = optimize,
    .bmo_ko = true,
});
exe.root_module.addImport("wimble", wimble_dep.module("wimble"));
exe.root_module.addImport("wimble_bmo_ko", wimble_dep.module("wimble_bmo_ko"));
```

```zig
var ko = try bmo_ko.Engine.init(.{}); // optional: .{ .user_dict_path = "user.tsv" }
defer ko.deinit();

try ko.registerAll(&schema); // bmo-ko, bmo-ko-colloquial, bmo-ko-full, bmo-ko-raw
const body = try schema.addField(bmo_ko.textField("body", .search));

const providers = ko.providers();
var reader = try wimble.IndexReader.openWithProviders(gpa, io, path, &providers);
```

To build `bmo-ko` as a dynamic C ABI v1 plugin (`libwimble_bmo_ko` + `libbmo`):

```sh
zig build bmo-ko-plugin -Dbmo_ko=true
zig build test-bmo-ko -Dbmo_ko=true
```

---

## Documentation and building from source

- [`docs/benchmarks.md`](docs/benchmarks.md) ([한국어](docs/benchmarks.ko.md)): Full 27-query Wikipedia tables, setup details, areas behind, and unmeasured limits
- [`bindings/python/README.md`](bindings/python/README.md) · [`tools/mcp/README.md`](tools/mcp/README.md)
- [`ARCHITECTURE.md`](ARCHITECTURE.md): Segment layout, COW column overlays, zero-`mmap` paging, query/vector execution, and source map
- [`docs/query-syntax.md`](docs/query-syntax.md) · [`docs/tokenizer-plugins.md`](docs/tokenizer-plugins.md)
- [`CHANGELOG.md`](CHANGELOG.md) · [`CONTRIBUTING.md`](CONTRIBUTING.md) · [`SECURITY.md`](SECURITY.md)

```sh
zig build                          # Install CLI, headers, and license notices (pure Zig)
zig build c-lib                    # Build libwimble C ABI v1 shared library
zig build test --summary all       # Pure-Zig test suite and examples
zig build test-embedded            # Pure-Zig embedded JSON facade tests
zig build test-c-api               # Binary C ABI v1 tests
zig build check-benchmarks         # Compile benchmark targets
zig build test -Dtest-filter=bm25  # Focused test subset
zig build test-bmo-ko -Dbmo_ko=true
```

Bug reports, questions, and pull requests are welcome. See [`CONTRIBUTING.md`](CONTRIBUTING.md) to get started.

*Development note: Built with AI coding assistance; design decisions, tests, and benchmarks are reviewed and run by the author.*

---

## License

MIT. See [`LICENSE`](LICENSE) and [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
