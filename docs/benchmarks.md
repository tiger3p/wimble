# Wimble Benchmarks

**English** | [한국어](benchmarks.ko.md)

Single-shard embedded indexing and search benchmarks comparing **Wimble**, **Tantivy 0.27.0**, and **Apache Lucene 10.5.2** on 127,284 real English Wikipedia articles (`1.75 GB` raw body text). Every run is verified against an independent exact oracle (`oracle_errors = 0`).

Benchmark harnesses live in [`benchmarks/p1_core/`](../benchmarks/p1_core/) and [`benchmarks/embedded-wiki/`](../benchmarks/embedded-wiki/). CI compiles the Zig benchmark targets on every push via `zig build check-benchmarks`.

## Environment and Fairness Rules

- **Machine**: Apple M1 (8 cores: 4P + 4E), 16 GiB RAM, macOS, local NVMe SSD, interleaved sequential runs on an idle machine
- **Engines**:
  - **Wimble** (`main`, Zig `0.17.1`, `ReleaseFast`)
  - **Tantivy `0.27.0`** (Rust `--release`)
  - **Apache Lucene `10.5.2`** (JDK with `-Xms2g -Xmx2g`, `--add-modules jdk.incubator.vector`, query cache disabled)
- **Shared corpus & schema**: Identical 127,284 articles (`1.75 GB` UTF-8 body), identical ASCII whitespace + lowercase analyzer, identical stored fields, term frequencies, positions, and fast/numeric docvalues.
- **Harness parity**:
  - For all 26 non-fetch queries, stored-field `doc_id` extraction runs **outside** the timed loop (verification pass only) so stored-block decompression never distorts pure search, sort, or aggregation latency. Only `fetch_top10_source` reads stored `title` and `body` inside the timer (once per hit).
  - All three engines use the same adaptive warmup (at least 30 calls, continuing up to 500 ms or 5,000 calls) before timing 100 iterations, giving HotSpot C2 JIT enough invocations to settle.
  - Query objects and collectors are constructed outside the timed loop in all three engines.
  - Lucene uses a primitive `long[]` dense bucket array (with map overflow fallback) for `agg_hist_history` instead of boxed `HashMap<Long, Long>`, and `MultiTermQuery.CONSTANT_SCORE_BLENDED_REWRITE` on `FuzzyQuery` to match Wimble and Tantivy's constant-score fuzzy semantics.
  - Tantivy uses `RangeQuery` (`["scien", "scieo")`) for direct SSTable prefix range seeks on `prefix_scien`, and reuses preconstructed `AggregationCollector` instances.
  - Note on `sort_tb_desc`: Wimble and Lucene sort by two keys (`text_bytes DESC, doc_id ASC`), while Tantivy's fast-field collector sorts by one key (`text_bytes DESC`).

## Indexing and Dynamic Updates

`4t_256m` numbers are the median of 2 interleaved passes (forward and reverse engine order); `1t_256m` is 1 sequential pass across all three engines.

| Metric | Wimble (`main`) | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| `4t_256m` `commit_ms` / `drained_ms` | 19,182 / 19,182 ms | 18,132 / 22,370 ms | 34,346 / 41,334 ms |
| `4t_256m` CPU time / Peak RSS | 68.7 s / 679 MiB | 115.6 s / 1,441 MiB | 174.2 s / 3,172 MiB |
| `4t_256m` segments / on-disk size | 10 / 1,844 MiB | 5 / 1,712 MiB | 8 / 1,686 MiB |
| `4t_256m` live update (1,000 del + 500 add + commit) | 52 ms | 69 ms | 72 ms |
| `1t_256m` `commit_ms` / `drained_ms` | 28,901 / 28,901 ms | 37,013 / 37,013 ms | 91,946 / 91,946 ms |
| `1t_256m` CPU time / Peak RSS | 42.6 s / 301 MiB | 59.1 s / 1,098 MiB | 126.8 s / 2,374 MiB |
| `1t_256m` segments / on-disk size | 7 / 1,842 MiB | 7 / 1,720 MiB | 5 / 1,682 MiB |
| `1t_256m` live update (1,000 del + 500 add + commit) | 50 ms | 68 ms | 61 ms |

*(Wimble's `IndexWriter.commit()` drains merges synchronously, so `commit_ms` and `drained_ms` are identical. Tantivy and Lucene return from `commit()` while background merges continue and finish at `drained_ms`.)*

## Search Latency (`p50`, `4t_256m`, all 27 queries)

Warm `p50` latencies in microseconds (`us`, lower is better), median of 2 interleaved passes at `4t_256m` (`Wimble`: 10 segments, `Tantivy`: 5 segments, `Lucene`: 8 segments).

| Query | Wimble (`10 segs`) | Tantivy 0.27.0 (`5 segs`) | Lucene 10.5.2 (`8 segs`) |
| --- | ---: | ---: | ---: |
| `term_low_cryptography` (230 hits) | 5.2 us | 6.8 us | 18.2 us |
| `term_low_anarchism` (215 hits) | 5.5 us | 6.5 us | 17.1 us |
| `term_low_quantum` (1,801 hits) | 8.6 us | 14.4 us | 31.9 us |
| `term_med_science` (13,522 hits) | 26.4 us | 61.2 us | 80.2 us |
| `term_med_university` (34,036 hits) | 57.1 us | 140.4 us | 190.6 us |
| `term_high_history_exact` (36,916 hits) | 59.8 us | 157.0 us | 201.8 us |
| `term_high_history_wand` (Top-10) | 50.0 us | 43.1 us | 70.2 us |
| `term_high_history_top100` | 71.7 us | 191.4 us | 161.7 us |
| `term_high_history_top1000` | 190.8 us | 950.9 us | 369.6 us |
| `and_united_states` (60,345 hits) | 617.0 us | 738.8 us | 1,933.8 us |
| `and_world_war_century` (10,411 hits) | 645.1 us | 620.2 us | 842.0 us |
| `and_us_mil_hist` (7,705 hits) | 736.4 us | 675.0 us | 866.8 us |
| `or_quantum_physics_exact` (4,140 hits) | 94.0 us | 44.3 us | 246.9 us |
| `or_4term_exact` (47,312 hits) | 415.9 us | 348.8 us | 871.8 us |
| `or_4term_wand` (Top-10) | 316.2 us | 546.7 us | 247.5 us |
| `and_not_us_football` (52,804 hits) | 797.8 us | 921.4 us | 2,011.7 us |
| `phrase0_united_states` (57,320 hits) | 4,964.1 us | 5,766.9 us | 6,285.6 us |
| `phrase0_world_war` (19,148 hits) | 2,965.4 us | 3,145.1 us | 3,432.1 us |
| `phrase0_history_of` (23,533 hits) | 13,046.6 us | 11,585.5 us | 16,725.4 us |
| `phrase2_united_states` (57,350 hits) | 5,061.0 us | 5,730.4 us | 8,076.9 us |
| `prefix_scien` (27,202 hits) | 563.4 us | 505.5 us | 449.8 us |
| `fuzzy1_histry` (36,925 hits) | 1,315.0 us | 6,203.2 us | 2,228.1 us |
| `range_and_term` (17,047 hits) | 397.6 us | 706.5 us | 656.1 us |
| `sort_tb_desc` (36,916 hits) | 250.4 us | 245.2 us | 439.8 us |
| `fetch_top10_source` (stored `title` + `body`) | 90.7 us | 217.7 us | 1,461.8 us |
| `agg_stats_history` (36,916 hits) | 111.5 us | 158.9 us | 320.1 us |
| `agg_hist_history` (36,916 hits, 22 buckets) | 139.1 us | 194.5 us | 356.6 us |

At `1t_256m` (`Wimble`: 7 segments, `Tantivy`: 7 segments, `Lucene`: 5 segments), Wimble is ahead on **21/27** vs Tantivy (`prefix_scien` `530.3` vs `536.5 us`, `sort_tb_desc` `248.2` vs `252.2 us`) and **25/27** vs Lucene (`or_4term_wand` `214.5` vs `313.1 us`, `prefix_scien` `435.5` vs `530.3 us`).

## Summary

At matched `4t_256m`, Wimble leads Tantivy `0.27.0` on **19/27** queries and Lucene `10.5.2` on **25/27** queries (at matched `1t_256m`: **21/27** vs Tantivy, **25/27** vs Lucene).

**Where Wimble does well**
- **Memory and CPU efficiency**: Peak RSS during indexing (`301–679 MiB`) is roughly 2–3.6× lower than Tantivy (`1,098–1,441 MiB`) and 4.7–7.9× lower than Lucene (`2,374–3,172 MiB`), with lower total CPU time and fast live updates (`50–52 ms`).
- **Single-term, Top-K, stored fetch, fuzzy, range+term, and numeric aggregations**: Ahead of both engines on low/med/high single-term queries (`5.2–59.8 us`), Top-100/1000 (`71.7 / 190.8 us`), stored-field retrieval (`90.7 us`), UTF-8 byte-DFA fuzzy (`1,315 us`), constant-score range conjunction (`397.6 us`), stats (`111.5 us`), and histogram (`139.1 us`).

**Where Wimble trails**
- **vs Lucene (`4t_256m`, 2/27 behind)**: `or_4term_wand` (`316.2` vs `247.5 us`) and `prefix_scien` (`563.4` vs `449.8 us`).
- **vs Tantivy (`4t_256m`, 8/27 behind)**: `or_quantum_physics_exact` (`94.0` vs `44.3 us`), `or_4term_exact` (`415.9` vs `348.8 us`), `term_high_history_wand` (`50.0` vs `43.1 us`), `and_world_war_century` (`645.1` vs `620.2 us`), `and_us_mil_hist` (`736.4` vs `675.0 us`), `phrase0_history_of` (`13.0` vs `11.6 ms`), `prefix_scien` (`563.4` vs `505.5 us`), and `sort_tb_desc` (`250.4` vs `245.2 us`, 2-key vs 1-key).
- **On-disk footprint**: Final index size (`1,842–1,844 MiB`) is 7.7% larger than Tantivy (`1,712 MiB`) and 9.4% larger than Lucene (`1,686 MiB`).
- **Parallel commit wall time (before merge drain)**: At `4t_256m`, Tantivy returns from `commit()` slightly earlier (`18.1 s` vs Wimble `19.2 s`) while finishing background merges at `22.4 s`.

## Not Yet Measured Here

Because all runs above are on a single 16 GiB macOS laptop, these results do not cover:

- **1M–100M+ documents where index size exceeds host RAM** and disk I/O dominates latency
- **Linux `cgroup v2` memory limits and cold page cache** (all numbers above are macOS APFS)
- **Long-running sustained mutation and compaction stability** over 6–24+ hours

## Reproducing Locally

Compile-check the Zig benchmark binaries:

```sh
zig build check-benchmarks
```

See [`benchmarks/embedded-wiki/README.md`](../benchmarks/embedded-wiki/README.md) and [`benchmarks/p1_core/run_p1_2_3.py`](../benchmarks/p1_core/run_p1_2_3.py) for dataset preparation, Tantivy/Lucene builds, and run scripts.
