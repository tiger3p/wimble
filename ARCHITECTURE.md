# Wimble Architecture

This document outlines how Wimble organizes storage, indexing, copy-on-write column updates, query execution, vector search, and multilingual text analysis inside a single-shard, pure-Zig kernel.

---

## 1. Design Boundaries

Wimble owns **single-shard storage and retrieval**:
- Immutable segment files, atomic manifest commits, and snapshot lifetimes.
- Text analysis, inverted indexes, typed columns, spatial/JSON indexes, dense/sparse vectors, and aggregations.
- Explicit `std.mem.Allocator`, `std.Io`, work-unit budgets, and cooperative cancellation scopes.

Wimble deliberately does **not** own:
- Distributed consensus (Raft), replication, cluster routing, or cross-shard joins.
- Network servers, authentication, or HTTP/JSON gateways.

Higher-level engines (such as Burnish) compose multiple Wimble shards through `wimble_kernel` (`NativeBase`, `TrackedWriter`, `PreparedCorpus`, `ValueImage`, `Frame`) without adding wrapper overhead.

---

## 2. On-Disk Layout & Immutable Segments

An index directory uses immutable segment files referenced by a single atomically-replaced manifest:

```text
<index-root>/
├── meta.json                   # Atomic manifest (format_version, snapshot_id, schema, segments)
├── tmp/                        # Staging directory for atomic file replacement
└── segments/
    ├── <segid>.term            # Term dictionary (sorted FST / block index)
    ├── <segid>.idx             # Inverted postings (block-compressed doc IDs, freqs, block-max impacts)
    ├── <segid>.pos             # Term positions (phrase, slop, interval, span queries)
    ├── <segid>.offsets         # Optional UTF-8 byte offsets (highlighting/snippets)
    ├── <segid>.fieldnorm       # Document field-length norms (BM25)
    ├── <segid>.tstats          # Per-segment term/field statistics
    ├── <segid>.store           # Compressed stored document fields
    ├── <segid>.column          # Fast numeric/boolean/date/typed columns
    ├── <segid>.numlist         # Multi-valued numeric columns
    ├── <segid>.strcol          # Fast string docvalues
    ├── <segid>.bincol          # Binary/spatial/JSON payload columns
    ├── <segid>.presence        # Field-presence bitsets
    ├── <segid>.vector          # Dense/sparse/quantized vector columns
    ├── <segid>.hnsw            # Optional HNSW graph over dense vector fields
    └── <segid>.del.<gen>       # Generation-scoped tombstone bitset (atomic deletes)
```

Because segments and tombstone generations are immutable once written, `IndexReader` and `Snapshot` / `NativeBase` handles can serve concurrent readers without blocking writers or background merges.

---

## 3. Write Path & Copy-on-Write Column Updates

### Standard Indexing (`IndexWriter` / `TrackedWriter`)
1. Incoming documents are validated against the `Schema` and analyzed field-by-field (`src/core/index/prepare/`).
2. Postings, positions, norms, typed columns, and vector buffers accumulate in an in-memory segment builder.
3. On `commit()` (or `TrackedWriter` seal), immutable segment files are flushed, checksummed, synced, and made visible via an atomic rename of `meta.json`.
4. Background or explicit compaction (`src/core/index/maintenance/merge.zig`, `src/core/index/checkpoint/compact.zig`) merges smaller segments, drops tombstones, and materializes column overlays.

### In-Place Column Overlays (`ValueImage` & `PreparedRow`)
Full document replacement is expensive when an application only increments a counter, updates a price, or toggles a boolean on a document that also holds long text or dense embeddings.

For any field where `FieldDef.canUpdateColumn()` holds (numeric types, booleans, dates, binary, spatial, non-analyzed JSON, non-indexed `fast` strings):
1. The caller builds an immutable, schema-validated `PreparedRow` (`src/core/values/prepared_row.zig`).
2. `ValueImage` (`src/core/values/image.zig`) derives a new copy-on-write column overlay over the existing immutable segment without re-tokenizing text, touching HNSW graphs, or creating a new segment.
3. Readers transparently resolve the overlay across range filters, `filter_index` predicates, sorting, scoring expressions, and aggregations; older snapshots continue to see their prior `ValueImage` unchanged.
4. Checkpoints (`src/core/index/checkpoint/export.zig`) export dirty column views cleanly while reusing clean segments untouched.

---

## 4. Query & Retrieval Pipeline

```text
Query text / AST
   │
   ▼
Parser & Lowering (src/core/query/parser.zig, prepare/)
   │  • Runs field analyzers, synonym expansion, token-graph lowering
   │  • Binds local or external global statistics (PreparedCorpus)
   │  • Optionally binds external membership masks (PreparedMembership)
   ▼
PreparedQuery (immutable, snapshot-pinned, reusable across threads)
   │
   ▼
Execution & Collection (src/core/query/execute/, collect/, frame/)
   │  • Block-Max WAND / BMW pruning when exact_count is not required
   │  • Exact block/bitset cursors for filters, numeric/spatial ranges, JSON paths
   │  • Dense (exact / HNSW / scalar8 / binary), Sparse WAND, or RRF/weighted hybrid
   │  • Single-pass Top-K heap, keyset pagination, and aggregation tree collectors
   ▼
Hits + Aggregates + Optional Highlights / Explanations
```

Every execution path enters a scoped budget (`src/core/runtime/execution.zig`, `memory.zig`) that tracks work units, scratch memory ceilings, and atomic cancellation flags.

---

## 5. Multilingual Analysis Pipeline

Text analysis (`src/core/analysis/`) uses a composable, allocator-explicit streaming pipeline:

```text
UTF-8 Input ─▶ CharFilters ─▶ Tokenizer / External Provider ─▶ TokenFilters ─▶ index_graph (reject | flatten)
```

- **Built-in analyzers**: Unicode/standard tokenization, Snowball stemmers, character/HTML/capture filters, n-gram/edge-n-gram/word-delimiter/synonym filters, and built-in CJK support.
- **Pluggable Providers (`Schema.registerProvider`)**: Custom or language-specific morphological analyzers register under a versioned `(id, version)` pair (`ProviderSpec`). `ProviderGuard` enforces strict UTF-8, offset, position-increment, and token-count invariants on every emitted token.
- **External C ABI v1 (`include/wimble_tokenizer_plugin.h`)**: Allows host servers or non-Zig libraries to load dynamic tokenizer plugins without introducing C dependencies into `src/core/`.
- **Optional Integrations (`src/integrations/`)**: Opt-in packages declared with `.lazy = true` in `build.zig.zon` (such as `bmo-ko` under `-Dbmo_ko=true`) keep the default `wimble` build 100% pure Zig.

---

## 6. Source Directory Map

```text
src/
├── lib.zig                 High-level embedded API (`wimble` module)
├── kernel.zig              Low-level namespace re-export (`wimble_kernel` module)
├── core/                   100% pure-Zig kernel (zero C dependencies)
│   ├── model/              Schema, FieldDef, typed Document/Value
│   ├── analysis/           Char filters, tokenizers, token filters, multilingual analyzers
│   ├── storage/            Postings, term dict, docstore, columns, norms, LZ4, varint, checksums
│   ├── values/             Fast columns, PreparedRow, COW ValueImage & LiveImage
│   ├── index/              Directory, manifest, segment reader/writer, TrackedWriter, merge, checkpoint
│   ├── query/              Parser, AST, lowering, WAND/boolean executors, collectors, frame API, GBDT
│   ├── vector/             Dense/sparse/multi-dense columns, HNSW, scalar8/binary quantization, IDF
│   ├── spatial/            Geo-points, geo-shapes, BKD spatial trees
│   ├── json/               JSON path indexing, projection, nested queries
│   ├── aggregation/        Terms, stats, histogram, date-histogram, percentiles, HLL, top-hits, tree
│   ├── text/               Regex DFA, UAX #29 sentence break, snippet highlighting
│   ├── time/               Date/time parsing and IANA timezone loader
│   ├── script/             Expression bindings and evaluator
│   └── runtime/            Execution/cancellation scopes and memory budgets
├── integrations/           Opt-in lazy integrations (e.g. `bmo_ko` under `-Dbmo_ko=true`)
└── vendor/                 Vendored pure-Zig code with preserved third-party notices
```
