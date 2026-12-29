# Wimble 벤치마크

[English](benchmarks.md) | **한국어**

같은 위키백과 문서 집합에서 Wimble, Tantivy, Apache Lucene의 단일 샤드 임베디드 색인과 검색 성능을 측정한 기록입니다. 모든 질의 결과는 독립 오라클과 대조해 일치 여부를 확인했습니다(`oracle_errors = 0`).

벤치마크 코드는 [`benchmarks/p1_core/`](../benchmarks/p1_core/)와 [`benchmarks/embedded-wiki/`](../benchmarks/embedded-wiki/)에 있으며, CI에서 `zig build check-benchmarks`로 컴파일 상태를 계속 확인합니다.

## 측정 환경과 데이터

- **장비**: Apple M1 (8코어: 성능 4 + 효율 4), 16 GiB RAM, macOS, 로컬 NVMe SSD, 유휴 상태에서 엔진별 순차 실행
- **빌드**: `ReleaseFast`
- **측정 커밋**: `ed80cb9d` (Zig `0.17.1` 전환 및 `v0.1.0` 저장소 분리 직전 기준이며, `v0.1.0` 재측정이 끝나면 이 표를 갱신할 예정입니다)
- **비교 엔진**: Tantivy `0.27.0` (일부 호환 비교 `0.26.1`), Apache Lucene `10.5.2` (`-Xms2g -Xmx2g`, 쿼리 캐시 비활성화)
- **데이터셋**: 영문 위키백과 실기사 127,284건 (원문 `1.75 GB` / `1,746,253,918` bytes, `281,043,447` 토큰), 동일한 ASCII 공백 분할·소문자 분석기, 동일한 저장 필드·빈도·위치 색인 조건

## 색인과 동적 갱신

| 항목 (`4t_256m` 기준) | Wimble | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| 병렬 색인 `commit_ms` (4스레드, 256 MiB 버퍼) | 18,034 ms | 19,360 ms | 34,432 ms |
| `4t_256m` 실행 CPU 시간 | 62.3 s | 89.8 s | 137.3 s |
| Peak RSS (`1t` / `4t_256m`) | 301 MiB / 679 MiB | 1,028 MiB / 1,351 MiB | 2,415 MiB / 2,984 MiB |
| 커밋 후 최종 세그먼트 수 | 10 | 5 | 8~9 |
| 최종 온디스크 인덱스 크기 | 1,844 MiB | 1,712 MiB | 1,687 MiB |
| 동적 수정 + 삭제 (1,000건 삭제 + 500건 추가 + 커밋, `1t` / `4t`) | 52 ms / 54 ms | 74 ms / 75 ms | 66 ms |

## 검색 지연 (`p50`, 단일 샤드, 27개 전체 질의)

단위는 마이크로초(`us`, 낮을수록 빠름)이며 Warm 상태 `p50`입니다. Wimble은 `1t_256m`(7세그먼트) / `4t_256m`(10세그먼트), Tantivy는 5세그먼트, Lucene은 8세그먼트 기준입니다.

| 질의 | Wimble (`1t` / `4t`) | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| `term_low_cryptography` (230건) | 4.5 / 5.3 us | 10.4 us | 84.3 us |
| `term_low_anarchism` (215건) | 10.1 / 11.9 us | 14.7 us | 154.0 us |
| `term_low_quantum` (1,801건) | 14.3 / 16.0 us | 28.9 us | 337.4 us |
| `term_med_science` (13,522건) | 29.3 / 31.9 us | 78.2 us | 334.1 us |
| `term_med_university` (34,036건) | 54.0 / 57.0 us | 154.5 us | 301.7 us |
| `term_high_history_exact` (36,916건) | 61.8 / 63.9 us | 157.8 us | 306.8 us |
| `term_high_history_wand` (Top-10) | 52.7 / 58.3 us | 47.4 us | 348.5 us |
| `term_high_history_top100` | 73.8 / 79.4 us | 187.1 us | 660.6 us |
| `term_high_history_top1000` | 194.7 / 199.0 us | 944.5 us | 460.6 us |
| `fetch_top10_source` (저장 원문 포함) | 96.5 / 93.7 us | 233.0 us | 1,528.4 us |
| `and_united_states` (60,345건) | 607.3 / 613.7 us | 778.8 us | 2,227.6 us |
| `and_world_war_century` (10,411건) | 636.3 / 647.7 us | 615.8 us | 1,115.8 us |
| `and_us_mil_hist` (7,705건) | 741.5 / 744.9 us | 688.2 us | 1,128.3 us |
| `or_quantum_physics_exact` (4,140건) | 91.9 / 93.8 us | 46.6 us | 311.1 us |
| `or_4term_exact` (47,312건) | 417.4 / 424.5 us | 354.9 us | 933.8 us |
| `or_4term_wand` (Top-10) | 330.5 / 331.7 us | 549.8 us | 406.9 us |
| `and_not_us_football` (52,804건) | 1,244.3 / 1,261.3 us | 954.9 us | 2,079.9 us |
| `phrase0_united_states` (57,320건) | 4,898.2 / 4,923.7 us | 5,781.1 us | 6,244.1 us |
| `phrase0_world_war` (19,148건) | 2,923.1 / 2,933.7 us | 3,139.7 us | 3,474.3 us |
| `phrase0_history_of` (23,533건) | 12,931.3 / 13,150.4 us | 11,896.3 us | 16,932.8 us |
| `phrase2_united_states` (57,350건) | 4,991.0 / 5,003.8 us | 5,747.7 us | 8,249.5 us |
| `prefix_scien` (27,202건) | 517.3 / 560.0 us | 568.6 us | 715.5 us |
| `fuzzy1_histry` (36,925건) | 5,089.4 / 5,424.5 us | 6,120.2 us | 2,507.4 us |
| `range_and_term` (17,035건) | 1,270.0 / 1,280.8 us | 712.5 us | 824.1 us |
| `sort_tb_desc` (fast field, 36,916건) | 451.1 / 451.3 us | 449.5 us | 1,694.0 us |
| `agg_stats_history` (36,916건) | 327.9 / 322.6 us | 160.5 us | 309.6 us |
| `agg_hist_history` (36,916건, 22버킷) | 447.0 / 448.2 us | 194.4 us | 1,463.3 us |

## 결과 요약

검증된 27개 질의(`1t`, 7세그먼트 기준) 중 Wimble은 Tantivy `0.27.0` 대비 **16/27**에서 앞섰고(`sort_tb_desc`는 `451.1` vs `449.5 us`로 동급), Lucene `10.5.2`(8세그먼트) 대비 **24/27**에서 앞섰습니다.

**강점이 나타난 구간**
- 저·중·고빈도 단일어(`4.5~62 us`), Top-100/1000 검색, 원문 Fetch(`94~97 us`)는 Tantivy보다 1.4~4.8배, Lucene보다 2.3~22배 빠릅니다.
- 4스레드 병렬 색인(`18.0 s`, CPU `62.3 s`, RSS `679 MiB`), 동적 수정+삭제(`52~54 ms`), `or_4term_wand`(`331 us`), `prefix_scien`(`517 us`), 구문 검색(`phrase0`/`phrase2` `united states`, `world war`) 모두 두 엔진을 앞섰습니다.
- Peak RSS는 Tantivy 대비 2~3배, Lucene 대비 4~8배 적습니다.

**아직 뒤처지는 구간**
- **숫자 fast-field 집계 (`agg_stats`, `agg_hist`)**: `328 us` / `447 us`로 Tantivy(`161 us` / `194 us`)보다 2.0~2.3배 느립니다.
- **숫자 범위 + 단어 결합 (`range_and_term`)**: `1,270 us`로 Tantivy(`713 us`, 1.78배)와 Lucene(`824 us`, 1.54배)보다 느립니다.
- **퍼지 검색 (`fuzzy1_histry`)**: Tantivy(`6,120 us`)보다는 빠르지만(`5,089 us`), Levenshtein 오토마타를 FST 용어 사전에 직접 교차하는 Lucene(`2,507 us`)보다 약 2배 느립니다.
- **일부 다중어 정확 OR / AND-NOT / 불용어 구문**: `or_quantum_physics_exact`(`91.9` vs `46.6 us`), `and_not_us_football`(`1,244` vs `955 us`), `or_4term_exact`(`417` vs `355 us`), `term_high_history_wand`(`52.7` vs `47.4 us`), `phrase0_history_of`(`12.9` vs `11.9 ms`)는 Tantivy가 빠릅니다.
- **디스크 사용량**: 최종 인덱스 크기(`1,844 MiB`)가 Tantivy(`1,712 MiB`)보다 7.7%, Lucene(`1,687 MiB`)보다 9.3% 큽니다.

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
