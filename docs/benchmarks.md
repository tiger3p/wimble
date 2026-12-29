# Wimble Benchmarks

**English** | [한국어](benchmarks.ko.md)

This page records single-shard embedded benchmarks comparing Wimble against Tantivy and Apache Lucene on the same Wikipedia corpus. Every query result is checked against an independent oracle (`oracle_errors = 0`).

The harnesses live in [`benchmarks/p1_core/`](../benchmarks/p1_core/) and [`benchmarks/embedded-wiki/`](../benchmarks/embedded-wiki/), and `zig build check-benchmarks` verifies that all Zig benchmark binaries compile in CI.

## Environment and dataset

- **Machine**: Apple M1 (8 cores: 4 performance + 4 efficiency), 16 GiB RAM, macOS, local NVMe SSD, sequential idle runs
- **Build**: `ReleaseFast`
- **Measured commit**: `ed80cb9d` (taken prior to the Zig `0.17.1` upgrade and standalone `v0.1.0` repository split; `v0.1.0` re-runs will update this table once refreshed)
- **Comparison engines**: Tantivy `0.27.0` (and `0.26.1` for legacy parity), Apache Lucene `10.5.2` (`-Xms2g -Xmx2g`, query cache disabled)
- **Dataset**: 127,284 real Wikipedia articles (`1.75 GB` / `1,746,253,918` bytes raw text, `281,043,447` tokens), identical ASCII whitespace + lowercase analyzer, identical stored fields, frequencies, and positions

## Indexing and dynamic updates

| Workload (`4t_256m` unless noted) | Wimble | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| Parallel index `commit_ms` (4 threads, 256 MiB buffer) | 18,034 ms | 19,360 ms | 34,432 ms |
| CPU time during `4t_256m` run | 62.3 s | 89.8 s | 137.3 s |
| Peak RSS (`1t` / `4t_256m`) | 301 MiB / 679 MiB | 1,028 MiB / 1,351 MiB | 2,415 MiB / 2,984 MiB |
| Final segments after commit | 10 | 5 | 8–9 |
| Final on-disk index size | 1,844 MiB | 1,712 MiB | 1,687 MiB |
| Dynamic update + delete (del 1,000 + add 500 + commit, `1t` / `4t`) | 52 ms / 54 ms | 74 ms / 75 ms | 66 ms |

## Search latency (`p50`, single-shard, all 27 verified queries)

Values are Warm `p50` latencies in microseconds (`us`), lower is better. Wimble numbers are from `1t_256m` (7 segments) / `4t_256m` (10 segments); Tantivy is 5 segments; Lucene is 8 segments.

| Query | Wimble (`1t` / `4t`) | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| `term_low_cryptography` (230 hits) | 4.5 / 5.3 us | 10.4 us | 84.3 us |
| `term_low_anarchism` (215 hits) | 10.1 / 11.9 us | 14.7 us | 154.0 us |
| `term_low_quantum` (1,801 hits) | 14.3 / 16.0 us | 28.9 us | 337.4 us |
| `term_med_science` (13,522 hits) | 29.3 / 31.9 us | 78.2 us | 334.1 us |
| `term_med_university` (34,036 hits) | 54.0 / 57.0 us | 154.5 us | 301.7 us |
| `term_high_history_exact` (36,916 hits) | 61.8 / 63.9 us | 157.8 us | 306.8 us |
| `term_high_history_wand` (Top-10) | 52.7 / 58.3 us | 47.4 us | 348.5 us |
| `term_high_history_top100` | 73.8 / 79.4 us | 187.1 us | 660.6 us |
| `term_high_history_top1000` | 194.7 / 199.0 us | 944.5 us | 460.6 us |
| `fetch_top10_source` (with stored fields) | 96.5 / 93.7 us | 233.0 us | 1,528.4 us |
| `and_united_states` (60,345 hits) | 607.3 / 613.7 us | 778.8 us | 2,227.6 us |
| `and_world_war_century` (10,411 hits) | 636.3 / 647.7 us | 615.8 us | 1,115.8 us |
| `and_us_mil_hist` (7,705 hits) | 741.5 / 744.9 us | 688.2 us | 1,128.3 us |
| `or_quantum_physics_exact` (4,140 hits) | 91.9 / 93.8 us | 46.6 us | 311.1 us |
| `or_4term_exact` (47,312 hits) | 417.4 / 424.5 us | 354.9 us | 933.8 us |
| `or_4term_wand` (Top-10) | 330.5 / 331.7 us | 549.8 us | 406.9 us |
| `and_not_us_football` (52,804 hits) | 1,244.3 / 1,261.3 us | 954.9 us | 2,079.9 us |
| `phrase0_united_states` (57,320 hits) | 4,898.2 / 4,923.7 us | 5,781.1 us | 6,244.1 us |
| `phrase0_world_war` (19,148 hits) | 2,923.1 / 2,933.7 us | 3,139.7 us | 3,474.3 us |
| `phrase0_history_of` (23,533 hits) | 12,931.3 / 13,150.4 us | 11,896.3 us | 16,932.8 us |
| `phrase2_united_states` (57,350 hits) | 4,991.0 / 5,003.8 us | 5,747.7 us | 8,249.5 us |
| `prefix_scien` (27,202 hits) | 517.3 / 560.0 us | 568.6 us | 715.5 us |
| `fuzzy1_histry` (36,925 hits) | 5,089.4 / 5,424.5 us | 6,120.2 us | 2,507.4 us |
| `range_and_term` (17,035 hits) | 1,270.0 / 1,280.8 us | 712.5 us | 824.1 us |
| `sort_tb_desc` (fast field, 36,916 hits) | 451.1 / 451.3 us | 449.5 us | 1,694.0 us |
| `agg_stats_history` (36,916 hits) | 327.9 / 322.6 us | 160.5 us | 309.6 us |
| `agg_hist_history` (36,916 hits, 22 buckets) | 447.0 / 448.2 us | 194.4 us | 1,463.3 us |

## Reading these numbers

Across the 27 verified queries (at `1t`, 7 segments), Wimble is faster than Tantivy `0.27.0` on **16/27** (with `sort_tb_desc` effectively tied at `451.1` vs `449.5 us`) and faster than Lucene `10.5.2` (8 segments) on **24/27**.

**Where Wimble holds up well**
- Single-term queries across low/medium/high DF (`4.5–62 us`), Top-100/1000 retrieval, and stored-field fetch (`94–97 us`) are 1.4–4.8× faster than Tantivy and 2.3–22× faster than Lucene.
- Parallel indexing (`18.0 s`, `62.3 s` CPU, `679 MiB` RSS), dynamic update + delete (`52–54 ms`), `or_4term_wand` (`331 us`), `prefix_scien` (`517 us`), and `phrase0`/`phrase2` (`united states`, `world war`) are ahead of both Tantivy and Lucene.
- Peak RSS stays 2–3× lower than Tantivy and 4–8× lower than Lucene.

**Where Wimble is currently behind**
- **Numeric fast-field aggregations (`agg_stats`, `agg_hist`)**: `328 us` / `447 us` vs Tantivy `161 us` / `194 us` (2.0–2.3× slower).
- **Numeric range + term conjunction (`range_and_term`)**: `1,270 us` vs Tantivy `713 us` (1.78×) and Lucene `824 us` (1.54×).
- **Fuzzy search (`fuzzy1_histry`)**: Faster than Tantivy (`5,089` vs `6,120 us`), but 2.0× slower than Lucene (`2,507 us`), which intersects a Levenshtein automaton directly with its FST term dictionary.
- **Exact multi-term OR / AND-NOT / stopword phrase**: Tantivy is ahead on `or_quantum_physics_exact` (`46.6` vs `91.9 us`), `and_not_us_football` (`955` vs `1,244 us`), `or_4term_exact` (`355` vs `417 us`), `term_high_history_wand` (`47.4` vs `52.7 us`), and `phrase0_history_of` (`11.9` vs `12.9 ms`).
- **Disk footprint**: On-disk index size (`1,844 MiB`) is 7.7% larger than Tantivy (`1,712 MiB`) and 9.3% larger than Lucene (`1,687 MiB`).

## What is not yet measured here

Because these runs were done on a single 16 GiB laptop, the following regimes are still unmeasured and should not be extrapolated from the table above:

- **1M to 100M documents and disk-bound I/O**: Workloads where the index exceeds host RAM and page-cache misses dominate latency.
- **Linux `cgroup v2` strict memory caps and cold page-cache drops**: All measurements above ran on macOS APFS.
- **Multi-hour continuous mutation and merge stability**: Long-running merge debt and fragmentation over 6–24 hours.

## Reproducing locally

Check that all Zig benchmark binaries compile:

```sh
zig build check-benchmarks
```

See [`benchmarks/embedded-wiki/README.md`](../benchmarks/embedded-wiki/README.md) and [`benchmarks/p1_core/run_p1_2_3.py`](../benchmarks/p1_core/run_p1_2_3.py) for dataset preparation, Tantivy/Lucene setup, and runner options.
