# Wimble Benchmarks

**English** | [한국어](benchmarks.ko.md)

This page records single-shard embedded benchmarks comparing Wimble against Tantivy and Apache Lucene on the Wikipedia article corpus. Every query result is verified against an independent oracle (`oracle_errors = 0`).

The harnesses live in [`benchmarks/p1_core/`](../benchmarks/p1_core/) and [`benchmarks/embedded-wiki/`](../benchmarks/embedded-wiki/), and `zig build check-benchmarks` verifies that all Zig benchmark binaries compile in CI.

## Environment and dataset

- **Machine**: Apple M1 (8 cores: 4 performance + 4 efficiency), 16 GiB RAM, macOS, local NVMe SSD, sequential idle runs
- **Wimble build**: Zig `0.17.1`, `ReleaseFast` (current `main`, measured on 127,274 non-empty Wikipedia articles, `1.75 GB` raw text)
- **Reference engines**: Tantivy `0.27.0` and Apache Lucene `10.5.2` (`-Xms2g -Xmx2g`, query cache disabled), measured on the same M1 host and Wikipedia corpus (127,284 articles, `1.75 GB` raw text, identical ASCII whitespace + lowercase analyzer, identical stored fields, frequencies, and positions)

## Indexing and dynamic updates

| Workload (`4t_256m` unless noted) | Wimble (`main`) | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| Parallel index `commit_ms` (4 threads, 256 MiB buffer) | 26,123 ms *(Note 1)* | 19,360 ms | 34,432 ms |
| Single-thread `commit_ms` (1 thread, 256 MiB buffer) | 29,456 ms | — | — |
| CPU time (`1t` / `4t_256m`) | 32.2 s / 58.0 s | 61.3 s / 89.8 s | 107.6 s / 137.3 s |
| Peak RSS (`1t` / `4t_256m`) | 301 MiB / 616 MiB | 1,028 MiB / 1,351 MiB | 2,415 MiB / 2,984 MiB |
| Final segments after commit (`1t` / `4t`) | 7 / 10 | 10 / 5 | 6 / 8–9 |
| Final on-disk index size (`1t` / `4t`) | 1,842 MiB / 1,848 MiB | 1,712 MiB | 1,687 MiB |
| Dynamic update + delete (del 1,000 + add 500 + commit, `1t` / `4t`) | 49 ms / 55 ms | 74 ms / 75 ms | 66 ms |

*(Note 1: Single-run `4t_256m` wall time on the current Zig `0.17.1` pass was `26.1 s` with `58.0 s` CPU and `616 MiB` RSS; earlier Zig `0.16` `ed80cb9d` median was `18.0 s`.)*

## Search latency (`p50`, single-shard, all 27 verified queries)

Values are Warm `p50` latencies in microseconds (`us`), lower is better. Wimble numbers are from `1t_256m` (7 segments) / `4t_256m` (10 segments); Tantivy is 5 segments; Lucene is 8 segments.

| Query | Wimble (`1t` / `4t`) | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| `term_low_cryptography` (230 hits) | 4.9 / 5.9 us | 10.4 us | 84.3 us |
| `term_low_anarchism` (215 hits) | 9.3 / 15.3 us | 14.7 us | 154.0 us |
| `term_low_quantum` (1,801 hits) | 14.7 / 16.9 us | 28.9 us | 337.4 us |
| `term_med_science` (13,522 hits) | 29.9 / 34.2 us | 78.2 us | 334.1 us |
| `term_med_university` (34,036 hits) | 54.6 / 60.4 us | 154.5 us | 301.7 us |
| `term_high_history_exact` (36,916 hits) | 62.7 / 69.1 us | 157.8 us | 306.8 us |
| `term_high_history_wand` (Top-10) | 53.2 / 57.7 us | 47.4 us | 348.5 us |
| `term_high_history_top100` | 74.2 / 82.5 us | 187.1 us | 660.6 us |
| `term_high_history_top1000` | 201.2 / 213.2 us | 944.5 us | 460.6 us |
| `fetch_top10_source` (with stored fields) | 92.1 / 94.1 us | 233.0 us | 1,528.4 us |
| `and_united_states` (60,345 hits) | 612.6 / 634.8 us | 778.8 us | 2,227.6 us |
| `and_world_war_century` (10,411 hits) | 667.6 / 672.4 us | 615.8 us | 1,115.8 us |
| `and_us_mil_hist` (7,705 hits) | 738.0 / 754.3 us | 688.2 us | 1,128.3 us |
| `or_quantum_physics_exact` (4,140 hits) | 89.5 / 93.3 us | 46.6 us | 311.1 us |
| `or_4term_exact` (47,312 hits) | 412.3 / 424.0 us | 354.9 us | 933.8 us |
| `or_4term_wand` (Top-10) | 326.0 / 322.5 us | 549.8 us | 406.9 us |
| `and_not_us_football` (52,804 hits) | 797.9 / 852.3 us | 954.9 us | 2,079.9 us |
| `phrase0_united_states` (57,320 hits) | 4,904.9 / 4,910.4 us | 5,781.1 us | 6,244.1 us |
| `phrase0_world_war` (19,148 hits) | 2,932.9 / 2,935.8 us | 3,139.7 us | 3,474.3 us |
| `phrase0_history_of` (23,533 hits) | 12,989.8 / 13,042.1 us | 11,896.3 us | 16,932.8 us |
| `phrase2_united_states` (57,350 hits) | 4,964.7 / 5,015.3 us | 5,747.7 us | 8,249.5 us |
| `prefix_scien` (27,202 hits) | 516.0 / 572.4 us | 568.6 us | 715.5 us |
| `fuzzy1_histry` (36,925 hits) | 1,227.3 / 1,348.9 us | 6,120.2 us | 2,507.4 us |
| `range_and_term` (17,047 hits) | 396.8 / 398.3 us | 712.5 us | 824.1 us |
| `sort_tb_desc` (fast field, 36,916 hits) | 443.4 / 430.3 us | 449.5 us | 1,694.0 us |
| `agg_stats_history` (36,916 hits) | 113.0 / 114.3 us | 160.5 us | 309.6 us |
| `agg_hist_history` (36,916 hits, 22 buckets) | 140.3 / 141.6 us | 194.4 us | 1,463.3 us |

## Reading these numbers

Across the 27 verified queries (at `1t`, 7 segments), Wimble is ahead of Tantivy `0.27.0` on **21/27** and ahead of Lucene `10.5.2` (8 segments) on **27/27**.

**Where Wimble holds up well**
- Single-term queries across low/medium/high DF (`4.9–63 us`), Top-100/1000 retrieval, and stored-field fetch (`92–94 us`) are 1.6–4.7× faster than Tantivy and 2.3–23× faster than Lucene.
- Batched column reads and aggregations (`agg_stats` `113 us`, `agg_hist` `140 us`, `sort_tb_desc` `430–443 us`), constant-score conjunction filtering (`range_and_term` `397 us`), block exclusion (`and_not_us_football` `798 us`), and UTF-8 byte-DFA fuzzy intersection (`fuzzy1_histry` `1,227 us`) are all ahead of both Tantivy and Lucene.
- Dynamic update + delete (`49–55 ms`) and Peak RSS (`301–616 MiB`, 2–3× lower than Tantivy and 5–8× lower than Lucene) remain low with zero C dependencies.

**Where Wimble is currently behind**
- **Exact multi-term OR and two 3–4 term AND queries**: Tantivy is ahead on `or_quantum_physics_exact` (`46.6` vs `89.5 us`), `or_4term_exact` (`355` vs `412 us`), `term_high_history_wand` (`47.4` vs `53.2 us`), `and_world_war_century` (`616` vs `668 us`), `and_us_mil_hist` (`688` vs `738 us`), and `phrase0_history_of` (`11.9` vs `13.0 ms`).
- **Disk footprint**: On-disk index size (`1,842–1,848 MiB`) is 7.6% larger than Tantivy (`1,712 MiB`) and 9.2% larger than Lucene (`1,687 MiB`).
- **Parallel commit wall time**: In the single `4t_256m` pass on Zig `0.17.1`, Tantivy finished commit faster (`19.4 s` vs `26.1 s`), while Wimble used less CPU (`58.0 s` vs `89.8 s`) and less than half the RSS (`616` vs `1,351 MiB`).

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
