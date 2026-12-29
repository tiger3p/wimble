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

Wimble is an embedded full-text, columnar, and vector search library written in pure Zig with zero C dependencies.

It is a **single-shard library**, not a standalone network server. You can link it directly into a Zig program, or use it as the storage and query core inside a distributed server like [Burnish](https://github.com/tiger3p/burnish).

---

## Why Wimble exists

Wimble grew out of building Burnish. I wanted a single-shard search core where memory, I/O, and cancellation stayed visible and predictable:

- A pure-Zig library that drops into a Zig binary without a separate runtime or C/C++ build glue.
- Explicit ownership of every allocation (`std.mem.Allocator`), I/O handle (`std.Io`), and immutable snapshot.
- Core hooks that are hard to bolt on from outside: injecting global corpus statistics for distributed BM25, sharing one live-document view across text, vector, and external membership filters, and updating columnar fields through copy-on-write overlays (`ValueImage` / `PreparedRow`) without re-tokenizing text or rebuilding HNSW graphs.
- A composable multilingual text analysis pipeline where language analyzers can be added or swapped cleanly.

That single-shard kernel now lives here under the MIT license so anyone building with Zig can use or read it on its own.

---

## What it supports

| Area | Capabilities |
| --- | --- |
| **Field types** | `text`, `string` (keyword), `u64`, `i64`, `f64`, `f32`, `boolean`, `date`, `binary`, `ip`, `point` / `i64_point` / `u64_point`, `geo_point`, `geo_shape`, `json`, `vector` (dense / sparse / multi-dense) |
| **Queries and ranking** | Boolean (`AND`/`OR`/`NOT`), phrase and slop, intervals and spans, prefix, fuzzy, regex DFA, numeric/date/IP/spatial ranges, JSON path queries, Block-Max WAND/BMW pruning, BM25 and custom scorers, highlighting, suggest, GBDT reranking |
| **Vectors and hybrid** | Exact scan, HNSW (FP32 / scalar8 / binary quantization), multi-dense, sparse WAND, RRF and weighted hybrid fusion |
| **Columns and updates** | Fast docvalues, optional `filter_index`, multi-field sort, keyset pagination, copy-on-write `ValueImage` / `PreparedRow` column updates |
| **Aggregations** | Terms, numeric stats, ranges, histogram, date-histogram (IANA timezones), t-digest percentiles, HyperLogLog cardinality, top-hits, composite, pipeline |
| **Multilingual analysis** | Composable `CharFilter -> Tokenizer -> TokenFilter` pipeline, Unicode tokenization, Snowball stemmers, synonyms, n-gram/edge-n-gram, built-in CJK support, versioned external `Provider` API, C ABI v1 plugin header, opt-in `bmo-ko` integration |

For segment file layouts and internal execution flow, see [`ARCHITECTURE.md`](ARCHITECTURE.md).

---

## Current boundaries (`v0.1.0`)

Wimble is still early. Please keep these boundaries in mind before adopting it:

- **Pre-1.0 format and API**: On-disk segment layouts and public Zig APIs may change across `0.x` releases.
- **Single-shard scope**: Replication, consensus, routing, and network serving are intentionally left to higher layers.
- **Zig version**: Built and tested on **Zig `0.17.1`** ([`mise.toml`](mise.toml)).
- **Large disk-bound scale**: Verified against 850+ tests and Wikipedia/vector corpora (see [`docs/benchmarks.md`](docs/benchmarks.md)), while multi-hundred-million-document disk-bound workloads still need more real-world testing.
- **Optional `bmo-ko`**: The default package is pure Zig with zero C dependencies. Enabling `-Dbmo_ko=true` lazily fetches [`tiger3p/bmo-ko`](https://github.com/tiger3p/bmo-ko) and links its prebuilt `libbmo` library (`libc` is only required when opted in).

---

## Getting started

### 1. Add Wimble to your Zig project

Requires **Zig `0.17.1`**.

```sh
zig fetch --save git+https://github.com/tiger3p/wimble#v0.1.0
```

Wire the module in `build.zig`:

```zig
const wimble = b.dependency("wimble", .{
    .target = target,
    .optimize = optimize,
}).module("wimble");

exe.root_module.addImport("wimble", wimble);
```

### 2. Index and search

```zig
const std = @import("std");
const wimble = @import("wimble");

pub fn main() !void {
    var gpa_state = std.heap.DebugAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const path = "/tmp/wimble-quickstart";
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, path) catch {};

    var schema = wimble.Schema.init(gpa);
    defer schema.deinit();
    const title = try schema.addField(.{ .name = "title", .type = .text, .stored = true });
    const body = try schema.addField(.{ .name = "body", .type = .text, .stored = true });

    {
        var writer = try wimble.IndexWriter.create(gpa, io, path, &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = title, .value = "Wimble Kernel" },
            .{ .field_id = body, .value = "Pure Zig full-text and vector search engine" },
        } });
        try writer.commit();
    }

    var reader = try wimble.IndexReader.open(gpa, io, path);
    defer reader.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const query = try wimble.query_parser.parse(arena_state.allocator(), &reader.schema, "zig");
    const hits = try reader.search(arena_state.allocator(), query, 10);
    std.debug.print("matched {d} doc(s)\n", .{hits.len});
}
```

---

## Runnable examples

All examples are built and run in CI on every commit:

| Example | What it shows | Run command |
| --- | --- | --- |
| [`examples/quickstart`](examples/quickstart/main.zig) | Creating an index, committing, and running a text query | `zig build run-example` (or `cd examples/quickstart && zig build run`) |
| [`examples/vector_hybrid`](examples/vector_hybrid/main.zig) | Dense HNSW k-NN and BM25 + vector RRF hybrid search | `zig build run-example-vector-hybrid` |
| [`examples/filters_and_aggs`](examples/filters_and_aggs/main.zig) | Numeric range filter, descending sort, terms and stats aggregations | `zig build run-example-filters-and-aggs` |
| [`examples/korean_bmo_ko`](examples/korean_bmo_ko/main.zig) | Optional `bmo-ko` Korean morphological analysis and compound-noun search | `zig build run-example-korean-bmo-ko -Dbmo_ko=true` |

---

## Multilingual analysis and `bmo-ko`

Wimble supports multiple languages through two layers:

1. **Built-in pure-Zig analyzers**: Unicode tokenization, Snowball stemmers, synonyms, character/token filters, and built-in CJK analyzers.
2. **External analyzer providers and plugins**: Register a Zig analyzer via `Schema.registerProvider`, load a dynamic library through the C ABI v1 header ([`docs/tokenizer-plugins.md`](docs/tokenizer-plugins.md)), or enable an official lazy integration such as [`bmo-ko`](https://github.com/tiger3p/bmo-ko):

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

// Reopen an existing index with providers attached:
const providers = ko.providers();
var reader = try wimble.IndexReader.openWithProviders(gpa, io, path, &providers);
```

To build `bmo-ko` as a dynamic C ABI v1 plugin (`libwimble_bmo_ko` + `libbmo`):

```sh
zig build bmo-ko-plugin -Dbmo_ko=true
zig build test-bmo-ko -Dbmo_ko=true
```

---

## Documentation and benchmarks

- [`docs/benchmarks.md`](docs/benchmarks.md) ([한국어](docs/benchmarks.ko.md)): Single-shard Wikipedia indexing, search latency, areas where Wimble is behind, and unmeasured limits
- [`benchmarks/`](benchmarks/): Reproducible P1 core and embedded Wikipedia harnesses
- [`ARCHITECTURE.md`](ARCHITECTURE.md): Segment layout, COW column overlays, query/vector execution, and source map
- [`docs/query-syntax.md`](docs/query-syntax.md): Query parser grammar, ranges, fuzzy/regex, and `matchText`
- [`docs/tokenizer-plugins.md`](docs/tokenizer-plugins.md): C ABI v1 external tokenizer plugin contract
- [`CHANGELOG.md`](CHANGELOG.md) · [`CONTRIBUTING.md`](CONTRIBUTING.md) · [`SECURITY.md`](SECURITY.md)

### `wimble` vs `wimble_kernel`

- **`wimble`** ([`src/lib.zig`](src/lib.zig)): Standard embedded API (`Schema`, `IndexWriter`, `IndexReader`, `Snapshot`, `query_parser`, `vector`, `aggregation`, `highlight`, `suggest`).
- **`wimble_kernel`** ([`src/kernel.zig`](src/kernel.zig)): Low-level primitives (`NativeBase`, `TrackedWriter`, `ValueImage`, `PreparedRow`, `PreparedCorpus`, `Frame`, checkpoint export and compaction) for servers built on Wimble.

---

## Building and testing

```sh
zig build                          # Install headers and license notices
zig build test --summary all       # Pure-Zig test suite and examples
zig build check-benchmarks         # Compile benchmark targets
zig build test -Dtest-filter=bm25  # Focused test subset
zig build test-bmo-ko -Dbmo_ko=true
```

Bug reports, questions, and pull requests are welcome. See [`CONTRIBUTING.md`](CONTRIBUTING.md) to get started.

*Development note: Built with AI coding assistance; design decisions, tests, and benchmarks are reviewed and run by the author.*

---

## License

MIT. See [`LICENSE`](LICENSE) and [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
