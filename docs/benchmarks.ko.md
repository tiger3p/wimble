# Wimble 벤치마크

[English](benchmarks.md) | **한국어**

영문 위키백과 실기사 127,284건(원문 `1.75 GB`)에서 **Wimble `v0.3.1`**, **Tantivy 0.27.0**, **Apache Lucene 10.5.2**의 단일 샤드 임베디드 색인과 검색 성능을 측정한 기록입니다. 모든 실행은 독립 정확 오라클로 일치 여부를 검증했습니다(`oracle_errors = 0`).

벤치마크 코드는 [`benchmarks/p1_core/`](../benchmarks/p1_core/)와 [`benchmarks/embedded-wiki/`](../benchmarks/embedded-wiki/)에 있으며, CI에서 `zig build check-benchmarks`로 Zig 벤치마크 컴파일 상태를 계속 확인합니다.

## 측정 환경과 조건

- **장비**: Apple M1 (8코어: 성능 4 + 효율 4), 16 GiB RAM, macOS, 로컬 NVMe SSD, 유휴 상태에서 엔진별 순차 인터리빙 실행
- **비교 엔진**:
  - **Wimble `v0.3.1`** (Zig `0.17.1`, `ReleaseFast`)
  - **Tantivy `0.27.0`** (Rust `--release`)
  - **Apache Lucene `10.5.2`** (JDK `-Xms2g -Xmx2g`, `--add-modules jdk.incubator.vector`, 쿼리 캐시 비활성화)
- **동일 데이터와 스키마**: 동일한 127,284건(`1.75 GB` UTF-8 본문), 동일한 ASCII 공백 분할 + 소문자 분석기, 동일한 저장 필드·빈도·위치·숫자 docvalues 구성.
  - 숫자 필드(`text_bytes`, `updated_at`): Wimble은 `fast = true, filter_index = true`(범위 스킵 인덱스 + 컬럼 docvalues; 10진 문자열 역색인은 `indexed = false`), Tantivy는 `INDEXED | FAST`, Lucene은 `LongPoint + NumericDocValuesField`를 사용합니다. 27개 질의가 `text_bytes`만 사용하지만 `updated_at`도 세 엔진 모두 동일하게 색인합니다.
- **실행 조건**:
  - 디스크 크기는 논리 파일 크기가 아닌 실제 할당 블록(`st_blocks * 512`, `du`와 동일) 기준으로 측정합니다.
  - `fetch_top10_source`를 제외한 26개 질의에서는 검증용 Stored Field `doc_id` 읽기를 타이머 밖에서 수행하고, `fetch_top10_source`만 타이머 안에서 상위 10건의 `title`·`body` 원문을 1회씩 복원합니다(세 엔진 모두 UTF-8 재인코딩 없이 길이를 직접 읽음).
  - 3개 엔진 모두 최소 30회(최대 500 ms 또는 5,000회) 워밍업 뒤 100회 본측정을 수행하며, 쿼리 객체와 수집기는 루프 밖에서 생성합니다.
  - Lucene은 `agg_hist_history`에 원시 `long[]` 버킷 배열(범위 밖만 맵 폴백)을, `fuzzy1_histry`에 `MultiTermQuery.CONSTANT_SCORE_BLENDED_REWRITE`를 사용합니다. 자연 멀티세그먼트(`8 segs`)와 `forceMerge(1)`(`1 seg`) 결과를 함께 보고합니다.
  - Tantivy는 `prefix_scien`에 `RangeQuery(["scien", "scieo"))`를 사용하고 `AggregationCollector`를 루프 밖에서 1회 생성합니다.
  - `sort_tb_desc`는 Wimble·Lucene이 2키 정렬(`text_bytes DESC, doc_id ASC`), Tantivy가 Fast Field 1키 정렬(`text_bytes DESC`)입니다.

## 색인과 동적 갱신

`4t_256m`과 `1t_256m` 모두 순방향·역방향 2패스 인터리빙 중앙값입니다.

| 항목 | Wimble `v0.3.1` | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| `4t_256m` `commit_ms` / `drained_ms` | 20,216 / 20,216 ms | 18,869 / 23,198 ms | 33,828 / 41,482 ms |
| `4t_256m` CPU 시간 / Peak RSS | 56.2 s / 667 MiB | 102.1 s / 1,469 MiB | 145.8 s / 3,089 MiB |
| `4t_256m` 세그먼트 수 / 디스크(`st_blocks`) | 10 / 1,844 MiB | 5 / 1,712 MiB | 8 / 1,685 MiB |
| `4t_256m` 동적 수정 (1,000 삭제 + 500 추가 + 커밋) | 64 ms | 70 ms | 73 ms (`56 ms` 1-seg) |
| `1t_256m` `commit_ms` / `drained_ms` | 30,782 / 30,782 ms | 39,006 / 39,006 ms | 93,847 / 93,847 ms |
| `1t_256m` CPU 시간 / Peak RSS | 29.5 s / 301 MiB | 45.6 s / 1,014 MiB | 99.3 s / 2,204 MiB |
| `1t_256m` 세그먼트 수 / 디스크(`st_blocks`) | 7 / 1,842 MiB | 7 / 1,720 MiB | 5 / 1,682 MiB |

*(Wimble의 `IndexWriter.commit()`은 병합을 동기 완료하므로 `commit_ms`와 `drained_ms`가 같습니다. Tantivy와 Lucene은 `commit()` 반환 후 백그라운드 병합이 이어지며 `drained_ms`에 완료됩니다.)*

## 검색 지연 (`p50`, `4t_256m`, 27개 전체 질의)

단위는 마이크로초(`us`, 낮을수록 빠름)이며 `4t_256m` 2패스 인터리빙 Warm `p50` 중앙값입니다.

| 질의 | Wimble `v0.3.1` (`10 segs`) | Tantivy 0.27.0 (`5 segs`) | Lucene 10.5.2 (`8 segs`) | Lucene 10.5.2 (`1 seg`, forceMerge) |
| --- | ---: | ---: | ---: | ---: |
| `term_low_cryptography` (230건) | 5.5 us | 6.8 us | 18.1 us | 8.6 us |
| `term_low_anarchism` (215건) | 5.8 us | 6.5 us | 16.4 us | 6.3 us |
| `term_low_quantum` (1,801건) | 9.1 us | 14.8 us | 32.8 us | 16.5 us |
| `term_med_science` (13,522건) | 27.6 us | 61.2 us | 83.6 us | 75.6 us |
| `term_med_university` (34,036건) | 59.5 us | 141.4 us | 197.4 us | 187.7 us |
| `term_high_history_exact` (36,916건) | 61.7 us | 151.6 us | 212.2 us | 203.7 us |
| `term_high_history_wand` (Top-10) | 55.5 us | 40.6 us | 57.4 us | 39.0 us |
| `term_high_history_top100` | 77.2 us | 192.4 us | 142.8 us | 107.9 us |
| `term_high_history_top1000` | 198.5 us | 938.1 us | 369.4 us | 348.1 us |
| `and_united_states` (60,345건) | 621.2 us | 735.9 us | 2,164.6 us | 2,066.6 us |
| `and_world_war_century` (10,411건) | 652.0 us | 607.1 us | 935.5 us | 867.8 us |
| `and_us_mil_hist` (7,705건) | 742.1 us | 689.4 us | 1,034.8 us | 903.2 us |
| `or_quantum_physics_exact` (4,140건) | 94.5 us | 43.8 us | 256.6 us | 83.5 us |
| `or_4term_exact` (47,312건) | 426.4 us | 355.0 us | 951.6 us | 666.1 us |
| `or_4term_wand` (Top-10) | 319.1 us | 545.8 us | 251.8 us | 130.2 us |
| `and_not_us_football` (52,804건) | 834.4 us | 924.1 us | 2,243.2 us | 1,992.4 us |
| `phrase0_united_states` (57,320건) | 4,937.5 us | 5,790.6 us | 5,882.6 us | 5,948.9 us |
| `phrase0_world_war` (19,148건) | 2,970.1 us | 3,162.9 us | 3,305.7 us | 3,267.6 us |
| `phrase0_history_of` (23,533건) | 13,160.1 us | 11,612.1 us | 16,828.5 us | 16,774.8 us |
| `phrase2_united_states` (57,350건) | 5,155.4 us | 5,772.9 us | 8,040.6 us | 8,642.9 us |
| `prefix_scien` (27,202건) | 626.8 us | 497.4 us | 469.1 us | 307.1 us |
| `fuzzy1_histry` (36,925건) | 1,416.6 us | 6,356.9 us | 2,125.4 us | 857.2 us |
| `range_and_term` (17,035건) | 407.4 us | 717.7 us | 613.5 us | 568.4 us |
| `sort_tb_desc` (36,916건) | 264.5 us | 244.7 us | 435.0 us | 313.6 us |
| `fetch_top10_source` (저장 `title` + `body`) | 94.4 us | 221.1 us | 1,190.0 us | 1,249.0 us |
| `agg_stats_history` (36,916건) | 116.7 us | 159.2 us | 310.1 us | 281.9 us |
| `agg_hist_history` (36,916건, 22버킷) | 145.0 us | 194.4 us | 357.6 us | 343.2 us |

## 결과 요약

동일 `4t_256m` 조건에서 Wimble `v0.3.1`은 Tantivy `0.27.0`(`5 segs`) 대비 **19/27**, Lucene `10.5.2`(`8 segs`) 대비 **25/27**, 1세그먼트로 강제 병합한 Lucene(`1 seg`) 대비 **22/27**에서 앞섰습니다.

**강점이 나타난 구간**
- **메모리와 CPU 효율**: 색인 Peak RSS(`301–667 MiB`)가 Tantivy(`1,014–1,469 MiB`) 대비 약 2.2~3.4배, Lucene(`2,204–3,089 MiB`) 대비 약 4.6~7.3배 낮으며 전체 CPU 사용량(`29.5–56.2 s`)도 적게 유지됩니다.
- **단일어·Top-K·원문 조회·범위 교집합·숫자 집계**: 저·중·고빈도 단일어(`5.5–61.7 us`), Top-100/1000(`77.2 / 198.5 us`), 저장 원문 조회(`94.4 us`), 범위+단어 교집합(`407.4 us`), stats(`116.7 us`), histogram(`145.0 us`)에서 두 자연 멀티세그먼트 엔진을 앞섰습니다.

**아직 뒤처지는 구간**
- **Lucene 대비 (`8 segs`, 2/27 뒤처짐)**: `or_4term_wand`(`319.1` vs `251.8 us`), `prefix_scien`(`626.8` vs `469.1 us`). 1세그먼트 강제 병합 Lucene 대비(`5/27` 뒤처짐)로는 `term_high_history_wand`(`39.0` vs `55.5 us`), `or_quantum_physics_exact`(`83.5` vs `94.5 us`), `fuzzy1_histry`(`857.2` vs `1,416.6 us`)도 Lucene이 빠릅니다.
- **Tantivy 대비 (`5 segs`, 8/27 뒤처짐)**: `term_high_history_wand`(`55.5` vs `40.6 us`), `and_world_war_century`(`652.0` vs `607.1 us`), `and_us_mil_hist`(`742.1` vs `689.4 us`), `or_quantum_physics_exact`(`94.5` vs `43.8 us`), `or_4term_exact`(`426.4` vs `355.0 us`), `phrase0_history_of`(`13.2` vs `11.6 ms`), `prefix_scien`(`626.8` vs `497.4 us`), `sort_tb_desc`(`264.5` vs `244.7 us`, 2키 vs 1키).
- **디스크 사용량**: 최종 인덱스 크기(`1,842–1,844 MiB`)가 Tantivy(`1,712 MiB`)보다 7.7%, Lucene(`1,685 MiB`)보다 9.4% 큽니다.
- **병렬 커밋 월타임(병합 드레인 전)**: `4t_256m`에서 `commit()` 반환 자체는 Tantivy(`18.9 s`)가 Wimble(`20.2 s`)보다 빠르며, 백그라운드 병합까지 마치는 `drained_ms`는 Tantivy `23.2 s`, Wimble `20.2 s`입니다.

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
