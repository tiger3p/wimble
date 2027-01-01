# Wimble Benchmarks

**English** | [한국어](benchmarks.ko.md)

Single-shard embedded indexing and search benchmarks comparing **Wimble `v0.3.1`**, **Tantivy 0.27.0**, and **Apache Lucene 10.5.2** on 127,284 real English Wikipedia articles (`1.75 GB` raw body text). Every run is verified against an independent exact oracle (`oracle_errors = 0`).

Benchmark harnesses live in [`benchmarks/p1_core/`](../benchmarks/p1_core/) and [`benchmarks/embedded-wiki/`](../benchmarks/embedded-wiki/). CI compiles the Zig benchmark targets on every push via `zig build check-benchmarks`.

## Environment and Setup

- **Machine**: Apple M1 (8 cores: 4P + 4E), 16 GiB RAM, macOS, local NVMe SSD, interleaved sequential runs on an idle machine
- **Engines**:
  - **Wimble `v0.3.1`** (Zig `0.17.1`, `ReleaseFast`)
  - **Tantivy `0.27.0`** (Rust `--release`)
  - **Apache Lucene `10.5.2`** (JDK with `-Xms2g -Xmx2g`, `--add-modules jdk.incubator.vector`, query cache disabled)
- **Shared corpus & schema**: Identical 127,284 articles (`1.75 GB` UTF-8 body), identical ASCII whitespace + lowercase analyzer, identical stored fields, term frequencies, positions, and numeric docvalues.
  - Numeric fields (`text_bytes`, `updated_at`): Wimble uses `fast = true, filter_index = true` (range skip-index + columnar docvalues; decimal-string inverted indexing is `indexed = false`), Tantivy uses `INDEXED | FAST`, and Lucene uses `LongPoint + NumericDocValuesField`. All three index `updated_at` identically even though the 27 queries only filter/aggregate on `text_bytes`.
- **Execution details**:
  - On-disk sizes are measured from actual allocated blocks (`st_blocks * 512`, matching `du`) rather than logical apparent file sizes.
  - For the 26 non-fetch queries, stored-field `doc_id` verification runs outside the timed loop. Only `fetch_top10_source` reads stored `title` and `body` inside the timer (once per hit, direct length access with zero UTF-8 re-encoding in all three engines).
  - All three engines warm up for at least 30 calls (up to 500 ms or 5,000 calls) before timing 100 iterations, with query objects and collectors created outside the loop.
  - Lucene uses a primitive `long[]` bucket array (with map overflow fallback) for `agg_hist_history`, and `MultiTermQuery.CONSTANT_SCORE_BLENDED_REWRITE` for `fuzzy1_histry`. Both natural multi-segment (`8 segs`) and `forceMerge(1)` (`1 seg`) results are reported.
  - Tantivy uses `RangeQuery` (`["scien", "scieo")`) for `prefix_scien` and reuses preconstructed `AggregationCollector` instances.
  - For `sort_tb_desc`, Wimble and Lucene sort by two keys (`text_bytes DESC, doc_id ASC`), while Tantivy's fast-field collector sorts by one key (`text_bytes DESC`).

## Indexing and Dynamic Updates

Both `4t_256m` and `1t_256m` are medians of 2 interleaved passes (forward and reverse engine order).

| Metric | Wimble `v0.3.1` | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| `4t_256m` `commit_ms` / `drained_ms` | 20,216 / 20,216 ms | 18,869 / 23,198 ms | 33,828 / 41,482 ms |
| `4t_256m` CPU time / Peak RSS | 56.2 s / 667 MiB | 102.1 s / 1,469 MiB | 145.8 s / 3,089 MiB |
| `4t_256m` segments / on-disk (`st_blocks`) | 10 / 1,844 MiB | 5 / 1,712 MiB | 8 / 1,685 MiB |
| `4t_256m` live update (1,000 del + 500 add + commit) | 64 ms | 70 ms | 73 ms (`56 ms` 1-seg) |
| `1t_256m` `commit_ms` / `drained_ms` | 30,782 / 30,782 ms | 39,006 / 39,006 ms | 93,847 / 93,847 ms |
| `1t_256m` CPU time / Peak RSS | 29.5 s / 301 MiB | 45.6 s / 1,014 MiB | 99.3 s / 2,204 MiB |
| `1t_256m` segments / on-disk (`st_blocks`) | 7 / 1,842 MiB | 7 / 1,720 MiB | 5 / 1,682 MiB |

*(Wimble's `IndexWriter.commit()` drains merges synchronously, so `commit_ms` and `drained_ms` are identical. Tantivy and Lucene return from `commit()` while background merges continue and finish at `drained_ms`.)*

## Search Latency (`p50`, `4t_256m`, all 27 queries)

Warm `p50` latencies in microseconds (`us`, lower is better), median of 2 interleaved passes at `4t_256m`.

| Query | Wimble `v0.3.1` (`10 segs`) | Tantivy 0.27.0 (`5 segs`) | Lucene 10.5.2 (`8 segs`) | Lucene 10.5.2 (`1 seg`, forceMerge) |
| --- | ---: | ---: | ---: | ---: |
| `term_low_cryptography` (230 hits) | 5.5 us | 6.8 us | 18.1 us | 8.6 us |
| `term_low_anarchism` (215 hits) | 5.8 us | 6.5 us | 16.4 us | 6.3 us |
| `term_low_quantum` (1,801 hits) | 9.1 us | 14.8 us | 32.8 us | 16.5 us |
| `term_med_science` (13,522 hits) | 27.6 us | 61.2 us | 83.6 us | 75.6 us |
| `term_med_university` (34,036 hits) | 59.5 us | 141.4 us | 197.4 us | 187.7 us |
| `term_high_history_exact` (36,916 hits) | 61.7 us | 151.6 us | 212.2 us | 203.7 us |
| `term_high_history_wand` (Top-10) | 55.5 us | 40.6 us | 57.4 us | 39.0 us |
| `term_high_history_top100` | 77.2 us | 192.4 us | 142.8 us | 107.9 us |
| `term_high_history_top1000` | 198.5 us | 938.1 us | 369.4 us | 348.1 us |
| `and_united_states` (60,345 hits) | 621.2 us | 735.9 us | 2,164.6 us | 2,066.6 us |
| `and_world_war_century` (10,411 hits) | 652.0 us | 607.1 us | 935.5 us | 867.8 us |
| `and_us_mil_hist` (7,705 hits) | 742.1 us | 689.4 us | 1,034.8 us | 903.2 us |
| `or_quantum_physics_exact` (4,140 hits) | 94.5 us | 43.8 us | 256.6 us | 83.5 us |
| `or_4term_exact` (47,312 hits) | 426.4 us | 355.0 us | 951.6 us | 666.1 us |
| `or_4term_wand` (Top-10) | 319.1 us | 545.8 us | 251.8 us | 130.2 us |
| `and_not_us_football` (52,804 hits) | 834.4 us | 924.1 us | 2,243.2 us | 1,992.4 us |
| `phrase0_united_states` (57,320 hits) | 4,937.5 us | 5,790.6 us | 5,882.6 us | 5,948.9 us |
| `phrase0_world_war` (19,148 hits) | 2,970.1 us | 3,162.9 us | 3,305.7 us | 3,267.6 us |
| `phrase0_history_of` (23,533 hits) | 13,160.1 us | 11,612.1 us | 16,828.5 us | 16,774.8 us |
| `phrase2_united_states` (57,350 hits) | 5,155.4 us | 5,772.9 us | 8,040.6 us | 8,642.9 us |
| `prefix_scien` (27,202 hits) | 626.8 us | 497.4 us | 469.1 us | 307.1 us |
| `fuzzy1_histry` (36,925 hits) | 1,416.6 us | 6,356.9 us | 2,125.4 us | 857.2 us |
| `range_and_term` (17,035 hits) | 407.4 us | 717.7 us | 613.5 us | 568.4 us |
| `sort_tb_desc` (36,916 hits) | 264.5 us | 244.7 us | 435.0 us | 313.6 us |
| `fetch_top10_source` (stored `title` + `body`) | 94.4 us | 221.1 us | 1,190.0 us | 1,249.0 us |
| `agg_stats_history` (36,916 hits) | 116.7 us | 159.2 us | 310.1 us | 281.9 us |
| `agg_hist_history` (36,916 hits, 22 buckets) | 145.0 us | 194.4 us | 357.6 us | 343.2 us |

## Summary

At matched `4t_256m`, Wimble `v0.3.1` leads Tantivy `0.27.0` (`5 segs`) on **19/27** queries, Lucene `10.5.2` (`8 segs`) on **25/27** queries, and force-merged Lucene `10.5.2` (`1 seg`) on **22/27** queries.

**Where Wimble does well**
- **Memory and CPU efficiency**: Peak RSS during indexing (`301–667 MiB`) is roughly 2.2–3.4× lower than Tantivy (`1,014–1,469 MiB`) and 4.6–7.3× lower than Lucene (`2,204–3,089 MiB`), with lower total CPU time (`29.5–56.2 s`).
- **Single-term, Top-K, stored fetch, range+term, and numeric aggregations**: Ahead of both natural multi-segment engines on low/med/high single-term queries (`5.5–61.7 us`), Top-100/1000 (`77.2 / 198.5 us`), stored-field retrieval (`94.4 us`), constant-score range conjunction (`407.4 us`), stats (`116.7 us`), and histogram (`145.0 us`).

**Where Wimble trails**
- **vs Lucene (`8 segs`, 2/27 behind)**: `or_4term_wand` (`319.1` vs `251.8 us`) and `prefix_scien` (`626.8` vs `469.1 us`). Against force-merged 1-segment Lucene (`5/27` behind), Lucene also leads on `term_high_history_wand` (`39.0` vs `55.5 us`), `or_quantum_physics_exact` (`83.5` vs `94.5 us`), and `fuzzy1_histry` (`857.2` vs `1,416.6 us`).
- **vs Tantivy (`5 segs`, 8/27 behind)**: `term_high_history_wand` (`55.5` vs `40.6 us`), `and_world_war_century` (`652.0` vs `607.1 us`), `and_us_mil_hist` (`742.1` vs `689.4 us`), `or_quantum_physics_exact` (`94.5` vs `43.8 us`), `or_4term_exact` (`426.4` vs `355.0 us`), `phrase0_history_of` (`13.2` vs `11.6 ms`), `prefix_scien` (`626.8` vs `497.4 us`), and `sort_tb_desc` (`264.5` vs `244.7 us`, 2-key vs 1-key).
- **On-disk footprint**: Final index size (`1,842–1,844 MiB`) is 7.7% larger than Tantivy (`1,712 MiB`) and 9.4% larger than Lucene (`1,685 MiB`).
- **Parallel commit wall time (before merge drain)**: At `4t_256m`, Tantivy returns from `commit()` slightly earlier (`18.9 s` vs Wimble `20.2 s`) while finishing background merges at `23.2 s`.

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
