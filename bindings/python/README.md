# Wimble Python Package (`wimble`)

In-process embedded full-text, vector (HNSW / sparse / MUVERA multi-vector), and aggregation search powered by [Wimble](https://github.com/tiger3p/wimble) (pure Zig core, MIT license).

Prebuilt `cp311-abi3` wheels bundle `libwimble` directly (`macOS arm64`, `Linux x86_64`, `Linux arm64`), so no Zig compiler or external runtime library is required.

## Install

```sh
pip install wimble
```

Requires Python `3.11+`.

## Quickstart

```python
import array
import wimble

schema = {
    "fields": [
        {"name": "id", "type": "string", "indexed": True, "stored": True, "fast": True},
        {"name": "title", "type": "text", "stored": True},
        {"name": "category", "type": "string", "fast": True, "stored": True},
        {"name": "price", "type": "u64", "fast": True, "filter_index": True, "stored": True},
        {"name": "embedding", "type": "vector", "dimensions": 4, "metric": "cosine", "algorithm": "hnsw"},
    ]
}

with wimble.Index.create("./my-index", schema) as idx:
    idx.add_many([
        {
            "id": "1",
            "title": "Zig embedded search kernel",
            "category": "search",
            "price": 120,
            "embedding": array.array("f", [0.95, 0.20, 0.05, 0.00]),
        },
        {
            "id": "2",
            "title": "HNSW vector nearest neighbor",
            "category": "vector",
            "price": 260,
            "embedding": array.array("f", [0.88, 0.10, 0.45, 0.05]),
        },
    ])
    idx.commit()

    # Lexical search -> [(segment, doc_id, score, fields), ...]
    hits = idx.search("zig", limit=5)

    # Zero-copy float32 HNSW KNN (accepts NumPy float32 ndarray, array('f'), memoryview, or list)
    nn = idx.knn("embedding", array.array("f", [0.90, 0.15, 0.35, 0.00]), limit=2)

    # Zero-copy 2-D (rows, dim) float32 multi-vector search (ColBERT / MUVERA)
    # Accepts 2-D float32 numpy.ndarray, 2-D memoryview, flat array('f'), or nested list
    # mv = idx.multi_knn("colbert", query_matrix_2d, limit=10)

    # BM25 + HNSW / sparse / multi-vector RRF hybrid search
    hyb = idx.hybrid("zig OR hnsw", "embedding", array.array("f", [0.95, 0.20, 0.05, 0.00]), limit=2)

    # Exact columnar aggregations
    cats = idx.agg_terms("category", filter="price:[100 TO 300]", limit=5)
    stats = idx.agg_stats("price", filter="price:[100 TO 300]")
```

## Lock-free concurrent reads and `PreparedQuery`

For high-throughput or multi-threaded read workloads, open `Writer` and `Reader` separately. `Reader` holds an immutable snapshot and releases the GIL around every search, KNN, hybrid, stored-field, and aggregation call:

```python
with wimble.Reader.open("./my-index") as reader:
    with reader.prepare("zig OR hnsw") as pq:
        # fetch_docs=False returns (segment, doc_id, score) without stored-field reads
        hits = reader.search_prepared(pq, limit=10, fetch_docs=False)
        for seg, doc_id, score in hits:
            fields = reader.doc(seg, doc_id)
```

## Binding architecture

`wimble._native` is a CPython Stable ABI (`cp311-abi3`) C extension calling `include/wimble.h` binary C ABI v1 directly:

- No JSON serialization or parsing on ingest, search, KNN, hybrid, stored-field, or aggregation calls.
- Zero-copy PEP 3118 buffer access (`PyObject_GetBuffer`) for 1-D and 2-D `(rows, dim)` C-contiguous `float32` / `uint32` arrays (`numpy.ndarray`, `array.array('f')`, `memoryview`).
- Per-reader reusable `WimbleWorkspace` freelist so steady-state queries perform zero workspace allocations and run concurrently across Python threads with the GIL released.
- Measured on Apple M1 (`ReleaseFast`, 10,000 docs, 128-dim HNSW): `18,600 docs/s` 4-thread ingest+HNSW+commit, `26.2 us` p50 `search_prepared` (`fetch_docs=False`), `7.1 us` p50 `agg_stats`, `318 us` p50 128-dim HNSW `knn`, and `66,100 QPS` across 4 Python threads.

## Building from source

```sh
zig build c-lib -Doptimize=ReleaseFast -Dstrip=true
python3 bindings/python/build_wheel.py --lib zig-out/lib/libwimble.dylib --out-dir dist/wheels --repair
```
