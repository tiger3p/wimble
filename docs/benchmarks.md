# Wimble Benchmarks

**English** | [한국어](benchmarks.ko.md)

This page records single-shard embedded benchmarks comparing Wimble against Tantivy and Apache Lucene on the same Wikipedia corpus. Every query result is checked against an independent oracle (`oracle_errors = 0`).

The harnesses live in [`benchmarks/p1_core/`](../benchmarks/p1_core/) and [`benchmarks/embedded-wiki/`](../benchmarks/embedded-wiki/), and `zig build check-benchmarks` verifies that all Zig benchmark binaries compile in CI.

## Environment and dataset

- **Machine**: Apple M1 (8 cores: 4 performance + 4 efficiency), 16 GiB RAM, macOS, local NVMe SSD, sequential idle runs
- **Build**: `ReleaseFast`
- **Measured commit**: `ed80cb9d` (just prior to the Zig `0.17.1` upgrade and standalone `v0.1.0` repository split; `v0.1.0` re-runs will update this table once refreshed)
- **Comparison engines**: Tantivy `0.27.0` (and `0.26.1` for legacy parity), Apache Lucene `10.5.2`
- **Dataset**: 127,284 real Wikipedia articles (949 MiB raw text, ~281M tokens), identical ASCII whitespace + lowercase analyzer, identical stored fields, frequencies, and positions

## Indexing and dynamic updates

| Workload (`4t_256m` unless noted) | Wimble | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| Parallel index `commit_ms` (4 threads, 256 MiB buffer) | 18,304 ms | 19,360 ms | 34,432 ms |
| Final segments after commit | 10 | 5 | 9 |
| Final on-disk index size | 1,844 MiB | 1,712 MiB | 1,738 MiB |
| Dynamic update + delete (`1t` / `4t`) | 53 ms / 57 ms | 74 ms / 75 ms | 69 ms |

## Search latency (`p50`, single-shard)

| Query | Wimble (`1t` / `4t` index) | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| `or_4term_wand` | 338 us / 333 us | 549 us | 453 us |
| `sort_tb_desc` (fast field) | 479 us / 452 us | 449 us | 1,757 us |
| `prefix_scien` | 525 us / 563 us | ~260 us | ~450 us |
| `fuzzy1_histry` | 5,133 us / 5,471 us | ~4,800 us | ~4,100 us |
| `phrase0_united_states` (`1t`) | 4,898 us | ~2,900 us | — |
| `phrase2_united_states` (`1t` / `4t`) | 4,991 us / 5,837 us | ~2,900 us | ~5,200 us |

## Reading these numbers

**Where Wimble holds up well**
- Parallel indexing throughput (`18.3 s`) is close to Tantivy (`19.4 s`) and ahead of Lucene (`34.4 s`).
- Dynamic update + delete latency (`53–57 ms`) is ahead of both Tantivy and Lucene while preserving CRC32 corruption checks.
- Block-Max WAND (`or_4term_wand`, `333 us`) and fast-field sorting (`sort_tb_desc`, `452 us`) perform well with zero JVM overhead and zero C dependencies.

**Where Wimble is currently behind**
- **Phrase queries**: `phrase0` and `phrase2` (`4.90–5.84 ms`) are slower than Tantivy (`~2.9 ms`).
- **Prefix and fuzzy queries**: `prefix_scien` (`~525 us`) and `fuzzy1_histry` (`~5.1 ms`) still trail Tantivy and Lucene.
- **Disk footprint**: On-disk index size (`1,844 MiB`) is about 6–8% larger than Tantivy (`1,712 MiB`) and Lucene (`1,738 MiB`).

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
