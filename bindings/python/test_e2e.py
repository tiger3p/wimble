#!/usr/bin/env python3
"""End-to-end tests for the zero-overhead CPython `cp311-abi3` `wimble` package."""

from __future__ import annotations

import array
from concurrent.futures import ThreadPoolExecutor
import tempfile
from pathlib import Path

import wimble


def main() -> None:
    assert wimble.abi_version() == 1, wimble.abi_version()
    assert wimble.version() == "0.3.1", wimble.version()

    with tempfile.TemporaryDirectory(prefix="wimble-py-e2e-") as tmp:
        idx_dir = Path(tmp) / "idx"
        schema = {
            "fields": [
                {"name": "id", "type": "string", "indexed": True, "stored": True, "fast": True},
                {"name": "title", "type": "text", "stored": True},
                {"name": "ko_body", "type": "text", "analyzer": "default", "stored": True},
                {"name": "category", "type": "string", "fast": True, "stored": True},
                {"name": "price", "type": "u64", "fast": True, "filter_index": True, "stored": True},
                {"name": "tags", "type": "string", "indexed": True, "stored": True, "fast": True, "multi_valued": True},
                {"name": "embedding", "type": "vector", "dimensions": 4, "metric": "cosine", "algorithm": "hnsw"},
                {"name": "sparse_vec", "type": "vector", "vector_kind": "sparse"},
                {
                    "name": "colbert",
                    "type": "vector",
                    "vector_kind": "multi_dense",
                    "dimensions": 4,
                    "metric": "cosine",
                    "algorithm": "muvera",
                    "quantization": "scalar8",
                    "on_disk": True,
                    "muvera": {
                        "num_repetitions": 6,
                        "simhash_projections": 3,
                        "projection_dimensions": 4,
                        "rescore_multiplier": 4,
                    },
                },
            ]
        }

        mv1_flat = array.array("f", [0.95, 0.20, 0.05, 0.00, 0.85, 0.30, 0.10, 0.05])
        mv1_2d = memoryview(mv1_flat).cast("B").cast("f", shape=(2, 4))
        mv2_flat = array.array("f", [0.15, 0.90, 0.35, 0.00, 0.10, 0.80, 0.50, 0.10])
        mv2_2d = memoryview(mv2_flat).cast("B").cast("f", shape=(2, 4))

        with wimble.Index.create(idx_dir, schema) as idx:
            added = idx.add_many(
                [
                    {
                        "id": "1",
                        "title": "Zig embedded search kernel",
                        "ko_body": "서울특별시 분산 검색 엔진",
                        "category": "search",
                        "price": 120,
                        "tags": ["zig", "bm25"],
                        # Zero-copy float32 array buffer!
                        "embedding": array.array("f", [0.95, 0.20, 0.05, 0.00]),
                        "sparse_vec": {
                            "indices": array.array("I", [1, 7]),
                            "values": array.array("f", [1.5, 0.8]),
                        },
                        # Zero-copy 2-D (rows, dim) float32 PEP 3118 memoryview!
                        "colbert": mv1_2d,
                    },
                    {
                        "id": "2",
                        "title": "HNSW approximate nearest neighbor",
                        "ko_body": "벡터 근사 최근접 이웃 탐색",
                        "category": "vector",
                        "price": 260,
                        "tags": ["hnsw", "ann"],
                        "embedding": [0.88, 0.10, 0.45, 0.05],
                        "sparse_vec": {"indices": [7, 12], "values": [2.0, 0.5]},
                        "colbert": mv2_2d,
                    },
                    {
                        "id": "3",
                        "title": "Columnar aggregations and sorting",
                        "ko_body": "컬럼 집계와 범위 필터",
                        "category": "search",
                        "price": 410,
                        "tags": ["aggs"],
                        "embedding": [0.10, 0.95, 0.05, 0.00],
                        "sparse_vec": {"indices": [20], "values": [1.0]},
                        "colbert": [[0.0, 0.05, 0.98, 0.02], [0.05, 0.0, 0.92, 0.25]],
                    },
                ],
                threads=2,
            )
            assert added == 3, added
            idx.commit()

            # Lexical + built-in Korean analyzer
            ko = idx.search("ko_body:검색", limit=5)
            assert len(ko) == 1 and ko[0][3]["id"] == "1", ko
            assert ko[0][3]["tags"] == ["zig", "bm25"], ko

            # fetch_docs=False hot path returns (segment, doc_id, score) + on-demand doc()
            fast_hits = idx.search("zig", limit=5, fetch_docs=False)
            assert len(fast_hits) == 1 and len(fast_hits[0]) == 3, fast_hits
            seg, doc_id, _score = fast_hits[0]
            assert idx.doc(seg, doc_id)["id"] == "1"

            # Filter + descending numeric sort + terms & numeric stats aggs
            sorted_hits = idx.search("*", filter="price:[100 TO 300]", sort="price:desc", limit=5)
            assert len(sorted_hits) == 2 and sorted_hits[0][3]["id"] == "2", sorted_hits
            assert idx.count("*", filter="price:[100 TO 300]") == 2

            cats = dict(idx.agg_terms("category", filter="price:[100 TO 300]", limit=5))
            assert cats == {"search": 1, "vector": 1}, cats
            stats = idx.agg_stats("price", filter="price:[100 TO 300]")
            assert stats["count"] == 2 and stats["sum"] == 380 and stats["min"] == 120 and stats["max"] == 260, stats

            # Zero-copy float32 dense HNSW KNN
            qvec = array.array("f", [0.90, 0.15, 0.35, 0.00])
            knn = idx.knn("embedding", qvec, limit=2)
            assert len(knn) == 2 and knn[0][3]["id"] == "2", knn

            # Zero-copy sparse vector search
            sp = idx.knn("sparse_vec", {"indices": array.array("I", [7]), "values": array.array("f", [1.0])}, limit=2)
            assert len(sp) == 2 and sp[0][3]["id"] == "2", sp

            # Hybrid BM25 + HNSW RRF
            hyb = idx.hybrid("zig OR hnsw", "embedding", array.array("f", [0.95, 0.20, 0.05, 0.00]), limit=2, rrf_k=60.0)
            assert len(hyb) == 2 and hyb[0][3]["id"] == "1", hyb

            # Zero-copy 2-D float32 multi-vector MUVERA search + stored 2-D decoding + hybrid multi-vector RRF!
            q_mv_flat = array.array("f", [0.14, 0.92, 0.34, 0.00, 0.11, 0.82, 0.48, 0.08])
            q_mv_2d = memoryview(q_mv_flat).cast("B").cast("f", shape=(2, 4))
            mv_hits = idx.multi_knn("colbert", q_mv_2d, limit=2, mode="ann")
            assert len(mv_hits) == 2 and mv_hits[0][3]["id"] == "2", mv_hits
            assert len(mv_hits[0][3]["colbert"]) == 2 and len(mv_hits[0][3]["colbert"][0]) == 4, mv_hits[0][3]["colbert"]

            mv_hits_ex = idx.multi_knn("colbert", mv1_2d, limit=2, mode="ann", ef_search=64, rescore_multiplier=16)
            assert len(mv_hits_ex) == 2 and mv_hits_ex[0][3]["id"] == "1", mv_hits_ex

            mv_hyb = idx.hybrid("zig", "colbert", mv1_2d, limit=2, mode="ann")
            assert len(mv_hyb) == 2 and mv_hyb[0][3]["id"] == "1", mv_hyb

            sp_hyb = idx.hybrid("zig OR hnsw", "sparse_vec", {"indices": array.array("I", [7]), "values": array.array("f", [1.0])}, limit=2)
            assert len(sp_hyb) == 2, sp_hyb

            # Lock-free multi-threaded concurrent search with PreparedQuery (GIL released!)
            with wimble.Reader.open(idx_dir) as reader:
                with reader.prepare("zig OR hnsw") as pq:
                    def worker(n: int) -> int:
                        total = 0
                        for _ in range(n):
                            hits = reader.search_prepared(pq, limit=5, fetch_docs=False)
                            total += len(hits)
                        return total

                    with ThreadPoolExecutor(max_workers=4) as pool:
                        counts = list(pool.map(worker, [50, 50, 50, 50]))
                    assert counts == [100, 100, 100, 100], counts

                    # Update + delete + optimize + verify PreparedQuery invalidation on refresh
                    idx.update(
                        "id",
                        "3",
                        {
                            "id": "3",
                            "title": "Updated columnar aggregations",
                            "ko_body": "갱신된 컬럼 집계",
                            "category": "analytics",
                            "price": 450,
                            "tags": ["aggs", "updated"],
                            "embedding": [0.10, 0.95, 0.05, 0.00],
                            "sparse_vec": {"indices": [20], "values": [1.0]},
                            "colbert": [[0.0, 0.05, 0.98, 0.02], [0.05, 0.0, 0.92, 0.25]],
                        },
                    )
                    assert idx.delete("id", "2") == 1
                    idx.commit()
                    assert reader.refresh() is True
                    try:
                        reader.search_prepared(pq, limit=5)
                        raise AssertionError("expected ValueError for stale PreparedQuery after refresh")
                    except ValueError:
                        pass

            idx.optimize()
            st = idx.stats()
            assert st["num_docs"] == 2 and st["num_segments"] == 1, st

        wimble.check(idx_dir)
        with wimble.Index.open(idx_dir) as reopened:
            res = reopened.search("updated", limit=5)
            assert len(res) == 1 and res[0][3]["id"] == "3", res
            sc = reopened.schema()
            assert len(sc["fields"]) == 9, sc
            colbert_f = next(f for f in sc["fields"] if f["name"] == "colbert")
            assert colbert_f["algorithm"] == "muvera" and colbert_f["on_disk"] is True, colbert_f

            # Unknown field must raise typed WimbleError
            try:
                reopened.add({"nonexistent": "x"})
                raise AssertionError("expected WimbleError")
            except wimble.WimbleError as err:
                assert err.status == wimble.Status.UNKNOWN_FIELD, err

    print(
        "PASS: wimble cp311-abi3 native Python E2E verified "
        "(zero-copy f32/u32 buffers, PreparedQuery, 4-thread GIL-free search, Korean, HNSW, sparse, hybrid, aggs, check)"
    )


if __name__ == "__main__":
    main()
