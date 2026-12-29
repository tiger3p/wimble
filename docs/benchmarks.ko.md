# Wimble 벤치마크

[English](benchmarks.md) | **한국어**

위키백과 실기사 집합에서 Wimble, Tantivy, Apache Lucene의 단일 샤드 임베디드 색인과 검색 성능을 측정한 기록입니다. 모든 질의 결과는 독립 오라클과 대조해 일치 여부를 확인했습니다(`oracle_errors = 0`).

벤치마크 코드는 [`benchmarks/p1_core/`](../benchmarks/p1_core/)와 [`benchmarks/embedded-wiki/`](../benchmarks/embedded-wiki/)에 있으며, CI에서 `zig build check-benchmarks`로 컴파일 상태를 계속 확인합니다.

## 측정 환경과 데이터

- **장비**: Apple M1 (8코어: 성능 4 + 효율 4), 16 GiB RAM, macOS, 로컬 NVMe SSD, 유휴 상태에서 엔진별 순차 실행
- **Wimble 빌드**: Zig `0.17.1`, `ReleaseFast` (현재 `main` 기준, 본문 포함 영문 위키 실기사 127,274건, 원문 `1.75 GB`)
- **비교 엔진**: Tantivy `0.27.0`, Apache Lucene `10.5.2` (`-Xms2g -Xmx2g`, 쿼리 캐시 비활성화), 같은 M1 장비와 위키 코퍼스(127,284건, 원문 `1.75 GB`, 동일한 ASCII 공백 분할·소문자 분석기, 동일한 저장 필드·빈도·위치 색인 조건)

## 색인과 동적 갱신

| 항목 (`4t_256m` 기준) | Wimble (`main`) | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| 병렬 색인 `commit_ms` (4스레드, 256 MiB 버퍼) | 26,123 ms *(주1)* | 19,360 ms | 34,432 ms |
| 단일 스레드 `commit_ms` (1스레드, 256 MiB 버퍼) | 29,456 ms | - | - |
| 실행 CPU 시간 (`1t` / `4t_256m`) | 32.2 s / 58.0 s | 61.3 s / 89.8 s | 107.6 s / 137.3 s |
| Peak RSS (`1t` / `4t_256m`) | 301 MiB / 616 MiB | 1,028 MiB / 1,351 MiB | 2,415 MiB / 2,984 MiB |
| 커밋 후 최종 세그먼트 수 (`1t` / `4t`) | 7 / 10 | 10 / 5 | 6 / 8~9 |
| 최종 온디스크 인덱스 크기 (`1t` / `4t`) | 1,842 MiB / 1,848 MiB | 1,712 MiB | 1,687 MiB |
| 동적 수정 + 삭제 (1,000건 삭제 + 500건 추가 + 커밋, `1t` / `4t`) | 49 ms / 55 ms | 74 ms / 75 ms | 66 ms |

*(주1: Zig `0.17.1` 단일 `4t_256m` 실행에서는 월타임 `26.1 s`, CPU `58.0 s`, RSS `616 MiB`가 나왔으며, 이전 Zig `0.16` `ed80cb9d` 중앙값은 `18.0 s`였습니다.)*

## 검색 지연 (`p50`, 단일 샤드, 27개 전체 질의)

단위는 마이크로초(`us`, 낮을수록 빠름)이며 Warm 상태 `p50`입니다. Wimble은 `1t_256m`(7세그먼트) / `4t_256m`(10세그먼트), Tantivy는 5세그먼트, Lucene은 8세그먼트 기준입니다.

| 질의 | Wimble (`1t` / `4t`) | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| `term_low_cryptography` (230건) | 4.9 / 5.9 us | 10.4 us | 84.3 us |
| `term_low_anarchism` (215건) | 9.3 / 15.3 us | 14.7 us | 154.0 us |
| `term_low_quantum` (1,801건) | 14.7 / 16.9 us | 28.9 us | 337.4 us |
| `term_med_science` (13,522건) | 29.9 / 34.2 us | 78.2 us | 334.1 us |
| `term_med_university` (34,036건) | 54.6 / 60.4 us | 154.5 us | 301.7 us |
| `term_high_history_exact` (36,916건) | 62.7 / 69.1 us | 157.8 us | 306.8 us |
| `term_high_history_wand` (Top-10) | 53.2 / 57.7 us | 47.4 us | 348.5 us |
| `term_high_history_top100` | 74.2 / 82.5 us | 187.1 us | 660.6 us |
| `term_high_history_top1000` | 201.2 / 213.2 us | 944.5 us | 460.6 us |
| `fetch_top10_source` (저장 원문 포함) | 92.1 / 94.1 us | 233.0 us | 1,528.4 us |
| `and_united_states` (60,345건) | 612.6 / 634.8 us | 778.8 us | 2,227.6 us |
| `and_world_war_century` (10,411건) | 667.6 / 672.4 us | 615.8 us | 1,115.8 us |
| `and_us_mil_hist` (7,705건) | 738.0 / 754.3 us | 688.2 us | 1,128.3 us |
| `or_quantum_physics_exact` (4,140건) | 89.5 / 93.3 us | 46.6 us | 311.1 us |
| `or_4term_exact` (47,312건) | 412.3 / 424.0 us | 354.9 us | 933.8 us |
| `or_4term_wand` (Top-10) | 326.0 / 322.5 us | 549.8 us | 406.9 us |
| `and_not_us_football` (52,804건) | 797.9 / 852.3 us | 954.9 us | 2,079.9 us |
| `phrase0_united_states` (57,320건) | 4,904.9 / 4,910.4 us | 5,781.1 us | 6,244.1 us |
| `phrase0_world_war` (19,148건) | 2,932.9 / 2,935.8 us | 3,139.7 us | 3,474.3 us |
| `phrase0_history_of` (23,533건) | 12,989.8 / 13,042.1 us | 11,896.3 us | 16,932.8 us |
| `phrase2_united_states` (57,350건) | 4,964.7 / 5,015.3 us | 5,747.7 us | 8,249.5 us |
| `prefix_scien` (27,202건) | 516.0 / 572.4 us | 568.6 us | 715.5 us |
| `fuzzy1_histry` (36,925건) | 1,227.3 / 1,348.9 us | 6,120.2 us | 2,507.4 us |
| `range_and_term` (17,047건) | 396.8 / 398.3 us | 712.5 us | 824.1 us |
| `sort_tb_desc` (fast field, 36,916건) | 443.4 / 430.3 us | 449.5 us | 1,694.0 us |
| `agg_stats_history` (36,916건) | 113.0 / 114.3 us | 160.5 us | 309.6 us |
| `agg_hist_history` (36,916건, 22버킷) | 140.3 / 141.6 us | 194.4 us | 1,463.3 us |

## 결과 요약

검증된 27개 질의(`1t`, 7세그먼트 기준) 중 Wimble은 Tantivy `0.27.0` 대비 **21/27**, Lucene `10.5.2`(8세그먼트) 대비 **27/27**에서 앞섰습니다.

**강점이 나타난 구간**
- 저·중·고빈도 단일어(`4.9~63 us`), Top-100/1000 검색, 원문 Fetch(`92~94 us`)는 Tantivy보다 1.6~4.7배, Lucene보다 2.3~23배 빠릅니다.
- 배치 컬럼 읽기·집계(`agg_stats` `113 us`, `agg_hist` `140 us`, `sort_tb_desc` `430~443 us`), 상수 점수 교집합 필터링(`range_and_term` `397 us`), 블록 제외(`and_not_us_football` `798 us`), UTF-8 바이트 DFA 퍼지 교차(`fuzzy1_histry` `1,227 us`) 모두 두 엔진을 앞섰습니다.
- 동적 수정+삭제(`49~55 ms`)와 Peak RSS(`301~616 MiB`, Tantivy 대비 2~3배, Lucene 대비 5~8배 절감)도 낮게 유지됩니다.

**아직 뒤처지는 구간**
- **일부 다중어 정확 OR·3~4단어 AND·불용어 구문**: `or_quantum_physics_exact`(`46.6` vs `89.5 us`), `or_4term_exact`(`355` vs `412 us`), `term_high_history_wand`(`47.4` vs `53.2 us`), `and_world_war_century`(`616` vs `668 us`), `and_us_mil_hist`(`688` vs `738 us`), `phrase0_history_of`(`11.9` vs `13.0 ms`)는 Tantivy가 빠릅니다.
- **디스크 사용량**: 최종 인덱스 크기(`1,842~1,848 MiB`)가 Tantivy(`1,712 MiB`)보다 7.6%, Lucene(`1,687 MiB`)보다 9.2% 큽니다.
- **병렬 커밋 월타임**: Zig `0.17.1` 단일 `4t_256m` 측정에서 커밋 월타임은 Tantivy(`19.4 s`)가 Wimble(`26.1 s`)보다 빨랐고, 대신 CPU 시간(`58.0` vs `89.8 s`)과 RSS(`616` vs `1,351 MiB`)는 Wimble이 적게 썼습니다.

## 아직 측정하지 못한 범위

16 GiB RAM 단일 노트북 환경에서 잰 수치이므로, 아래 구간은 이 표만으로 일반화할 수 없습니다.

- **100만~1억 건 규모와 디스크 I/O 구간**: 인덱스 크기가 호스트 RAM을 넘어 페이지 캐시 미스가 지배하는 조건
- **Linux `cgroup v2` 메모리 상한과 Cold Cache**: 위 측정은 모두 macOS APFS 기준입니다.
- **장시간 연속 변경과 병합 안정성**: 6~24시간 이상 연속 쓰기와 병합이 쌓일 때의 지연 변화

## 로컬 재현

Zig 벤치마크 바이너리 컴파일 확인:

```sh
zig build check-benchmarks
```

데이터셋 준비, Tantivy/Lucene 빌드, 실행 옵션은 [`benchmarks/embedded-wiki/README.md`](../benchmarks/embedded-wiki/README.md)와 [`benchmarks/p1_core/run_p1_2_3.py`](../benchmarks/p1_core/run_p1_2_3.py)를 참고하세요.
