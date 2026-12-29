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

It is a **single-shard search library**, not a standalone network server (similar in scope to Lucene or Tantivy). You embed it directly in a Zig application, or compose multiple Wimble shards inside a distributed search server such as Burnish.

---

## Why I built Wimble

While building Burnish, I wanted a single-shard search core where I could reason about everything down to bytes, allocations, and cancellation:

- No JVM heap tuning or GC pauses, and no C/C++ toolchain glue just to embed search in a Zig binary.
- Explicit ownership of every allocation (`std.mem.Allocator`), every I/O handle (`std.Io`), and every immutable snapshot lifetime.
- Native support for things that are awkward to bolt on from the outside: injecting global corpus statistics for distributed BM25, sharing one live-document domain across lexical + vector + external membership filters, and updating columnar fields via COW overlays (`ValueImage` / `PreparedRow`) without re-tokenizing text or rebuilding HNSW graphs.
- A composable multilingual text analysis pipeline where language-specific analyzers can be plugged in cleanly rather than hacked around whitespace tokenization.

Wimble started as that internal kernel and now lives in its own MIT-licensed repository.

---

## What it supports

| Area | Capabilities |
| --- | --- |
| **Field types** | `text`, `string` (keyword), `u64`, `i64`, `f64`, `f32`, `boolean`, `date`, `binary`, `ip`, `point` / `i64_point` / `u64_point`, `geo_point`, `geo_shape`, `json`, `vector` (dense / sparse / multi-dense) |
| **Queries & ranking** | Boolean (`AND`/`OR`/`NOT`), phrase & slop, intervals & spans, prefix, fuzzy, regex DFA, numeric/date/IP/spatial ranges, JSON path queries, Block-Max WAND/BMW pruning, BM25 & custom scorers, highlighting, suggest, GBDT reranking |
| **Vectors & hybrid** | Exact scan, HNSW (FP32 / scalar8 / binary quantization), multi-dense, sparse WAND, RRF & weighted hybrid fusion |
| **Columns & updates** | Fast docvalues, optional `filter_index`, multi-field sort, keyset pagination, copy-on-write `ValueImage` / `PreparedRow` column updates |
| **Aggregations** | Terms, numeric stats, ranges, histogram, date-histogram (IANA timezones), t-digest percentiles, HyperLogLog cardinality, top-hits, composite, pipeline |
| **Multilingual analysis** | Composable `CharFilter → Tokenizer → TokenFilter` pipeline, Unicode tokenization, Snowball stemmers, synonyms, n-gram/edge-n-gram, built-in CJK support, versioned external `Provider` API, C ABI v1 plugin header, opt-in `bmo-ko` integration |

For internal design, segment files, and data flow, see [`ARCHITECTURE.md`](ARCHITECTURE.md).

---

## Limitations (`v0.1.0`)

Before depending on Wimble, keep these boundaries in mind:

- **Pre-1.0 format & API**: On-disk segment layouts and public Zig APIs may change between `0.x` releases.
- **Single-shard only**: Raft consensus, replication, distributed routing, and HTTP/gRPC serving are out of scope by design.
- **Zig version**: Targets **Zig `0.17.1`** ([`mise.toml`](mise.toml)).
- **Large disk-bound scale**: Tested on 850+ unit/contract tests and real Wikipedia/vector corpora, but multi-hundred-million-document disk-bound workloads still need more production mileage.
- **Opt-in `bmo-ko`**: The default `wimble` package is 100% pure Zig with zero C dependencies. Turning on `-Dbmo_ko=true` lazily fetches [`tiger3p/bmo-ko`](https://github.com/tiger3p/bmo-ko) and links its prebuilt `libbmo` shared library (`libc` is only required when you opt in).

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

All examples are compiled and executed in CI:

| Example | What it demonstrates | Run command |
| --- | --- | --- |
| [`examples/quickstart`](examples/quickstart/main.zig) | Minimal index creation, commit, and full-text query | `zig build run-example` (or `cd examples/quickstart && zig build run`) |
| [`examples/vector_hybrid`](examples/vector_hybrid/main.zig) | Dense HNSW k-NN and BM25 + vector RRF hybrid search | `zig build run-example-vector-hybrid` |
| [`examples/filters_and_aggs`](examples/filters_and_aggs/main.zig) | Numeric range filter, descending sort, terms & stats aggregations | `zig build run-example-filters-and-aggs` |
| [`examples/korean_bmo_ko`](examples/korean_bmo_ko/main.zig) | Optional `bmo-ko` Korean morphological analysis & compound-noun search | `zig build run-example-korean-bmo-ko -Dbmo_ko=true` |

---

## Multilingual analysis & `bmo-ko` integration

Wimble is built to support a growing set of language analyzers through two mechanisms:

1. **Built-in pure-Zig analyzers**: Unicode tokenization, Snowball stemmers, synonyms, character/token filters, and built-in CJK analyzers.
2. **External analyzer providers & plugins**: Register any Zig tokenizer via `Schema.registerProvider`, load dynamic plugins using the C ABI v1 header ([`docs/tokenizer-plugins.md`](docs/tokenizer-plugins.md)), or opt in to official lazy integrations like [`bmo-ko`](https://github.com/tiger3p/bmo-ko):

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

## Documentation

- [`ARCHITECTURE.md`](ARCHITECTURE.md) — segment layout, COW column overlays, query/vector execution, and source map
- [`docs/query-syntax.md`](docs/query-syntax.md) — query parser grammar, ranges, fuzzy/regex, and `matchText`
- [`docs/tokenizer-plugins.md`](docs/tokenizer-plugins.md) — C ABI v1 external tokenizer plugin contract
- [`CHANGELOG.md`](CHANGELOG.md) — release history
- [`CONTRIBUTING.md`](CONTRIBUTING.md) · [`SECURITY.md`](SECURITY.md)

### `wimble` vs `wimble_kernel`

- **`wimble`** ([`src/lib.zig`](src/lib.zig)): Standard embedded API (`Schema`, `IndexWriter`, `IndexReader`, `Snapshot`, `query_parser`, `vector`, `aggregation`, `highlight`, `suggest`).
- **`wimble_kernel`** ([`src/kernel.zig`](src/kernel.zig)): Low-level building blocks (`NativeBase`, `TrackedWriter`, `ValueImage`, `PreparedRow`, `PreparedCorpus`, `Frame`, checkpoint export/compaction) exported directly with zero wrapper overhead for search servers built on Wimble.

---

## Building & testing

```sh
zig build                          # Install headers and license notices
zig build test --summary all       # Full pure-Zig test suite + examples
zig build test -Dtest-filter=bm25  # Focused test subset
zig build test-bmo-ko -Dbmo_ko=true
```

---

## License

MIT — see [`LICENSE`](LICENSE).  
Third-party notices are listed in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
