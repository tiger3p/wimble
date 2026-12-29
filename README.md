<p align="left">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/wimble/wimble-logo-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/brand/wimble/wimble-logo-light.svg">
    <img alt="Wimble" src="assets/brand/wimble/wimble-logo-light.svg" height="44">
  </picture>
</p>

**English** | [한국어](README.ko.md)

Wimble is an embedded full-text, columnar, and vector search kernel written in pure Zig with zero C dependencies.

---

## Why I built Wimble

When building a distributed search engine (**Burnish**), I wanted a single-shard search core that I could actually reason about all the way down to bytes, allocations, and cancellation:

- No JVM heap tuning or GC pauses, and no C/C++ build glue just to embed search inside a Zig binary.
- Explicit ownership of every allocation (`std.mem.Allocator`), every I/O handle (`std.Io`), and every immutable snapshot lifetime.
- First-class control over things that are painful to bolt onto existing engines from the outside: injecting global corpus statistics for distributed BM25, sharing one live-document domain across lexical + vector + relational membership filters, and updating numeric/columnar fields without re-tokenizing text or rebuilding HNSW graphs.
- Proper Korean/CJK text analysis without treating non-Latin languages as an afterthought.

Wimble started as that internal kernel and now lives in its own MIT-licensed repository so Zig applications or custom search servers can embed it directly.

---

## Design focus

Wimble intentionally stays a **single-shard library**, and puts its energy into doing the core indexing and retrieval mechanics cleanly:

- **Zero-C pure Zig core**: `zig fetch` and `zig build` work out of the box with no `libc`, no OpenSSL, and no external native toolchains.
- **Full-text search**: Inverted index with Block-Max WAND/BMW pruning, BM25 and pluggable similarity scorers, phrase/slop/interval/span/prefix/fuzzy/regex queries, query parser, snippets/highlighting, suggest, and GBDT reranking.
- **Typed columns & COW updates**: Fast columnar storage for integers, floats, booleans, dates, binary, IP, geo-points/geo-shapes (BKD trees), and JSON paths. Updating a column-only field can go through Wimble's copy-on-write `ValueImage` / `PreparedRow` overlay instead of re-indexing the entire document.
- **Dense, sparse & hybrid vectors**: Exact scan, HNSW (FP32 / scalar8 / binary quantization), multi-dense vectors, sparse WAND, and RRF / weighted fusion inside the same snapshot.
- **Aggregations**: Terms, numeric stats, ranges, histogram, date-histogram (with IANA timezones), t-digest percentiles, HyperLogLog cardinality, top-hits, composite, and pipeline aggregations.
- **Korean & multilingual analysis**: Standard Unicode tokenization, Snowball stemmers, synonyms, and built-in pure-Zig Korean (`mecab-ko-zig`), Japanese, and Chinese analyzers. For context-aware Korean analysis, opt in to `bmo-ko` (`-Dbmo_ko=true`) or attach your own tokenizer via [`include/wimble_tokenizer_plugin.h`](include/wimble_tokenizer_plugin.h).

---

## Limitations (`v0.1.0`)

Wimble is young. Before you bet anything critical on it, here is what it does *not* promise yet:

- **Pre-1.0 format & API**: On-disk segment layouts and Zig APIs may still change between `0.x` releases. Do not assume drop-in binary compatibility across upgrades yet.
- **Single-shard only (by design)**: Wimble does not do Raft consensus, replication, distributed routing, or HTTP serving. Those live in higher layers like Burnish.
- **Zig version**: Currently targets **Zig `0.17.1`** ([`mise.toml`](mise.toml)).
- **Large disk-bound scale**: The core passes 850+ unit/contract tests and has been benchmarked on real Wikipedia/vector corpora, but multi-hundred-million-document disk-bound workloads still need more real-world mileage.
- **About `bmo-ko`**: The default `wimble` package is 100% pure Zig with zero C dependencies. Turning on `-Dbmo_ko=true` lazily fetches [`tiger3p/bmo-ko`](https://github.com/tiger3p/bmo-ko) and links its prebuilt `libbmo` shared library (`libc` required only when you opt in).

---

## Getting started

### 1. Add Wimble to your Zig project

Requires **Zig `0.17.1`**.

```sh
zig fetch --save git+https://github.com/tiger3p/wimble#v0.1.0
```

Wire the module in your `build.zig`:

```zig
const wimble = b.dependency("wimble", .{
    .target = target,
    .optimize = optimize,
}).module("wimble");

exe.root_module.addImport("wimble", wimble);
```

### 2. Create an index, write a document, and search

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

    // Write & commit
    {
        var writer = try wimble.IndexWriter.create(gpa, io, path, &schema);
        defer writer.deinit();
        try writer.addEncodedDocument(.{ .fields = &.{
            .{ .field_id = title, .value = "Wimble Kernel" },
            .{ .field_id = body, .value = "Pure Zig full-text and vector search engine" },
        } });
        try writer.commit();
    }

    // Open an immutable reader and run a query
    var reader = try wimble.IndexReader.open(gpa, io, path);
    defer reader.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const query = try wimble.query_parser.parse(arena_state.allocator(), &reader.schema, "zig");
    const hits = try reader.search(arena_state.allocator(), query, 10);
    std.debug.print("matched {d} doc(s)\n", .{hits.len});
}
```

You can try this directly from the repository:

```sh
cd examples/quickstart && zig build run
```

---

## Using Korean morphological analysis (`bmo-ko`)

If you want context-aware Korean morphological analysis (compound noun decomposition, colloquial/typo recovery, custom user dictionaries) via [`bmo-ko`](https://github.com/tiger3p/bmo-ko), opt in with `.bmo_ko = true`:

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

Then register `bmo-ko` on your schema and reader:

```zig
const wimble = @import("wimble");
const bmo_ko = @import("wimble_bmo_ko");

var ko = try bmo_ko.Engine.init(.{}); // optional: .{ .user_dict_path = "user.tsv" }
defer ko.deinit();

var schema = wimble.Schema.init(gpa);
defer schema.deinit();
try ko.registerAll(&schema); // registers bmo-ko, bmo-ko-colloquial, bmo-ko-full, bmo-ko-raw

const body = try schema.addField(bmo_ko.textField("body", .search));

// ... index documents and commit ...

const providers = ko.providers();
var reader = try wimble.IndexReader.openWithProviders(gpa, io, path, &providers);
defer reader.deinit();
```

You can also build `bmo-ko` as a standalone dynamic C ABI v1 plugin (`libwimble_bmo_ko` + `libbmo`) for external hosts:

```sh
zig build bmo-ko-plugin -Dbmo_ko=true
zig build test-bmo-ko -Dbmo_ko=true
```

If you prefer staying **100% pure Zig with zero native libraries**, Wimble also ships `wimble.analysis.korean` (built on vendored pure-Zig `mecab-ko-zig`) and accepts any external dictionary directory at runtime.

---

## `wimble` vs `wimble_kernel`

`build.zig` exports two modules so you can pick the level of control you need:

- **`wimble`** ([`src/lib.zig`](src/lib.zig)): The normal embedded API (`Schema`, `IndexWriter`, `IndexReader`, `Snapshot`, `query_parser`, `vector`, `highlight`, `suggest`). Start here.
- **`wimble_kernel`** ([`src/kernel.zig`](src/kernel.zig)): Low-level building blocks (`NativeBase`, `TrackedWriter`, `ValueImage`, `PreparedRow`, `PreparedCorpus`, `Frame`, aggregation trees, checkpoint export/compaction) exposed directly with zero wrapper overhead for distributed engines built on top of Wimble.

---

## Building & testing locally

```sh
# Install headers and license notices to zig-out/
zig build

# Run the full pure-Zig unit, contract, MeCab-ko, and example test suite
zig build test --summary all

# Run a single test group quickly
zig build test -Dtest-filter="bm25"

# Test the optional bmo-ko Korean integration
zig build test-bmo-ko -Dbmo_ko=true
```

---

## License

MIT — see [`LICENSE`](LICENSE).  
Third-party source and test fixture notices are listed in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
