# Wimble 벤치마크

[English](benchmarks.md) | **한국어**

영문 위키백과 실기사 127,284건(원문 `1.75 GB`)에서 **Wimble**, **Tantivy 0.27.0**, **Apache Lucene 10.5.2**의 단일 샤드 임베디드 색인과 검색 성능을 측정한 기록입니다. 모든 실행은 독립 정확 오라클로 일치 여부를 검증했습니다(`oracle_errors = 0`).

벤치마크 코드는 [`benchmarks/p1_core/`](../benchmarks/p1_core/)와 [`benchmarks/embedded-wiki/`](../benchmarks/embedded-wiki/)에 있으며, CI에서 `zig build check-benchmarks`로 Zig 벤치마크 컴파일 상태를 계속 확인합니다.

## 측정 환경과 공정성 기준

- **장비**: Apple M1 (8코어: 성능 4 + 효율 4), 16 GiB RAM, macOS, 로컬 NVMe SSD, 유휴 상태에서 엔진별 순차 인터리빙 실행
- **비교 엔진**:
  - **Wimble** (`main`, Zig `0.17.1`, `ReleaseFast`)
  - **Tantivy `0.27.0`** (Rust `--release`)
  - **Apache Lucene `10.5.2`** (JDK `-Xms2g -Xmx2g`, `--add-modules jdk.incubator.vector`, 쿼리 캐시 비활성화)
- **동일 데이터와 스키마**: 동일한 127,284건(`1.75 GB` UTF-8 본문), 동일한 ASCII 공백 분할 + 소문자 분석기, 동일한 저장 필드·빈도·위치·숫자 docvalues 구성.
- **하네스 공정성 규칙**:
  - 원문 조회(`fetch_top10_source`)를 제외한 26개 질의에서는 오라클 검증용 Stored Field `doc_id` 읽기를 **타이머 밖(검증 패스 1회)**으로 분리해, 압축 블록 해제 비용이 순수 검색·정렬·집계 지연에 섞이지 않게 했습니다. `fetch_top10_source`만 타이머 안에서 상위 10건의 `title`·`body` 원문을 1회씩 복원합니다.
  - 3개 엔진 모두 동일한 적응형 워밍업(최소 30회, 최대 500 ms 또는 5,000회 도달까지)을 거친 뒤 100회 본측정을 수행해, HotSpot C2 JIT 컴파일이 충분히 완료된 상태에서 측정했습니다.
  - 쿼리 객체와 수집기는 3개 엔진 모두 타이머 루프 밖에서 미리 생성합니다.
  - Lucene의 `agg_hist_history`는 오토박싱 `HashMap<Long, Long>` 대신 원시 `long[]` 밀집 버킷 배열(범위 밖만 맵 폴백)을 사용하고, `FuzzyQuery`도 Wimble·Tantivy와 동일하게 상수 점수(`MultiTermQuery.CONSTANT_SCORE_BLENDED_REWRITE`)를 사용합니다.
  - Tantivy의 `prefix_scien`은 정규식 전체 스캔 대신 SSTable 직접 범위 탐색인 `RangeQuery(["scien", "scieo"))`를 사용하고, `AggregationCollector`를 루프 밖에서 1회 생성해 재사용합니다.
  - `sort_tb_desc` 참고: Wimble과 Lucene은 2키 정렬(`text_bytes DESC, doc_id ASC`), Tantivy는 Fast Field 1키 정렬(`text_bytes DESC`)입니다.

## 색인과 동적 갱신

`4t_256m`은 순방향·역방향 2패스 인터리빙 중앙값이고, `1t_256m`은 3개 엔진 1패스 순차 실행 결과입니다.

| 항목 | Wimble (`main`) | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| `4t_256m` `commit_ms` / `drained_ms` | 19,182 / 19,182 ms | 18,132 / 22,370 ms | 34,346 / 41,334 ms |
| `4t_256m` CPU 시간 / Peak RSS | 68.7 s / 679 MiB | 115.6 s / 1,441 MiB | 174.2 s / 3,172 MiB |
| `4t_256m` 세그먼트 수 / 디스크 크기 | 10 / 1,844 MiB | 5 / 1,712 MiB | 8 / 1,686 MiB |
| `4t_256m` 동적 수정 (1,000 삭제 + 500 추가 + 커밋) | 52 ms | 69 ms | 72 ms |
| `1t_256m` `commit_ms` / `drained_ms` | 28,901 / 28,901 ms | 37,013 / 37,013 ms | 91,946 / 91,946 ms |
| `1t_256m` CPU 시간 / Peak RSS | 42.6 s / 301 MiB | 59.1 s / 1,098 MiB | 126.8 s / 2,374 MiB |
| `1t_256m` 세그먼트 수 / 디스크 크기 | 7 / 1,842 MiB | 7 / 1,720 MiB | 5 / 1,682 MiB |
| `1t_256m` 동적 수정 (1,000 삭제 + 500 추가 + 커밋) | 50 ms | 68 ms | 61 ms |

*(Wimble의 `IndexWriter.commit()`은 병합을 동기 완료하므로 `commit_ms`와 `drained_ms`가 같습니다. Tantivy와 Lucene은 `commit()` 반환 후 백그라운드 병합이 이어지며 `drained_ms`에 완료됩니다.)*

## 검색 지연 (`p50`, `4t_256m`, 27개 전체 질의)

단위는 마이크로초(`us`, 낮을수록 빠름)이며 `4t_256m` 2패스 인터리빙 Warm `p50` 중앙값입니다(`Wimble` 10세그먼트, `Tantivy` 5세그먼트, `Lucene` 8세그먼트).

| 질의 | Wimble (`10 segs`) | Tantivy 0.27.0 (`5 segs`) | Lucene 10.5.2 (`8 segs`) |
| --- | ---: | ---: | ---: |
| `term_low_cryptography` (230건) | 5.2 us | 6.8 us | 18.2 us |
| `term_low_anarchism` (215건) | 5.5 us | 6.5 us | 17.1 us |
| `term_low_quantum` (1,801건) | 8.6 us | 14.4 us | 31.9 us |
| `term_med_science` (13,522건) | 26.4 us | 61.2 us | 80.2 us |
| `term_med_university` (34,036건) | 57.1 us | 140.4 us | 190.6 us |
| `term_high_history_exact` (36,916건) | 59.8 us | 157.0 us | 201.8 us |
| `term_high_history_wand` (Top-10) | 50.0 us | 43.1 us | 70.2 us |
| `term_high_history_top100` | 71.7 us | 191.4 us | 161.7 us |
| `term_high_history_top1000` | 190.8 us | 950.9 us | 369.6 us |
| `and_united_states` (60,345건) | 617.0 us | 738.8 us | 1,933.8 us |
| `and_world_war_century` (10,411건) | 645.1 us | 620.2 us | 842.0 us |
| `and_us_mil_hist` (7,705건) | 736.4 us | 675.0 us | 866.8 us |
| `or_quantum_physics_exact` (4,140건) | 94.0 us | 44.3 us | 246.9 us |
| `or_4term_exact` (47,312건) | 415.9 us | 348.8 us | 871.8 us |
| `or_4term_wand` (Top-10) | 316.2 us | 546.7 us | 247.5 us |
| `and_not_us_football` (52,804건) | 797.8 us | 921.4 us | 2,011.7 us |
| `phrase0_united_states` (57,320건) | 4,964.1 us | 5,766.9 us | 6,285.6 us |
| `phrase0_world_war` (19,148건) | 2,965.4 us | 3,145.1 us | 3,432.1 us |
| `phrase0_history_of` (23,533건) | 13,046.6 us | 11,585.5 us | 16,725.4 us |
| `phrase2_united_states` (57,350건) | 5,061.0 us | 5,730.4 us | 8,076.9 us |
| `prefix_scien` (27,202건) | 563.4 us | 505.5 us | 449.8 us |
| `fuzzy1_histry` (36,925건) | 1,315.0 us | 6,203.2 us | 2,228.1 us |
| `range_and_term` (17,047건) | 397.6 us | 706.5 us | 656.1 us |
| `sort_tb_desc` (36,916건) | 250.4 us | 245.2 us | 439.8 us |
| `fetch_top10_source` (저장 `title` + `body`) | 90.7 us | 217.7 us | 1,461.8 us |
| `agg_stats_history` (36,916건) | 111.5 us | 158.9 us | 320.1 us |
| `agg_hist_history` (36,916건, 22버킷) | 139.1 us | 194.5 us | 356.6 us |

같은 조건의 `1t_256m`(`Wimble` 7세그먼트, `Tantivy` 7세그먼트, `Lucene` 5세그먼트)에서는 Wimble이 Tantivy 대비 **21/27**(`prefix_scien` `530.3` vs `536.5 us`, `sort_tb_desc` `248.2` vs `252.2 us`), Lucene 대비 **25/27**(`or_4term_wand` `214.5` vs `313.1 us`, `prefix_scien` `435.5` vs `530.3 us`)에서 앞섰습니다.

## 결과 요약

동일 `4t_256m` 조건에서 Wimble은 Tantivy `0.27.0` 대비 **19/27**, Lucene `10.5.2` 대비 **25/27**에서 앞섰습니다(`1t_256m` 기준 Tantivy **21/27**, Lucene **25/27**).

**강점이 나타난 구간**
- **메모리와 CPU 효율**: 색인 Peak RSS(`301–679 MiB`)가 Tantivy(`1,098–1,441 MiB`) 대비 약 2~3.6배, Lucene(`2,374–3,172 MiB`) 대비 약 4.7~7.9배 낮으며, 전체 CPU 사용량과 동적 수정(`50–52 ms`)도 적게 유지됩니다.
- **단일어·Top-K·원문 조회·퍼지·범위 교집합·숫자 집계**: 저·중·고빈도 단일어(`5.2–59.8 us`), Top-100/1000(`71.7 / 190.8 us`), 저장 원문 조회(`90.7 us`), UTF-8 DFA 퍼지(`1,315 us`), 범위+단어 교집합(`397.6 us`), stats(`111.5 us`), histogram(`139.1 us`)에서 두 엔진을 앞섰습니다.

**아직 뒤처지는 구간**
- **Lucene 대비 (`4t_256m`, 2/27 뒤처짐)**: `or_4term_wand`(`316.2` vs `247.5 us`), `prefix_scien`(`563.4` vs `449.8 us`).
- **Tantivy 대비 (`4t_256m`, 8/27 뒤처짐)**: `or_quantum_physics_exact`(`94.0` vs `44.3 us`), `or_4term_exact`(`415.9` vs `348.8 us`), `term_high_history_wand`(`50.0` vs `43.1 us`), `and_world_war_century`(`645.1` vs `620.2 us`), `and_us_mil_hist`(`736.4` vs `675.0 us`), `phrase0_history_of`(`13.0` vs `11.6 ms`), `prefix_scien`(`563.4` vs `505.5 us`), `sort_tb_desc`(`250.4` vs `245.2 us`, 2키 vs 1키).
- **디스크 사용량**: 최종 인덱스 크기(`1,842–1,844 MiB`)가 Tantivy(`1,712 MiB`)보다 7.7%, Lucene(`1,686 MiB`)보다 9.4% 큽니다.
- **병렬 커밋 월타임(병합 드레인 전)**: `4t_256m`에서 `commit()` 반환 자체는 Tantivy(`18.1 s`)가 Wimble(`19.2 s`)보다 약 1초 빠르며, 백그라운드 병합까지 마치는 `drained_ms`는 Tantivy `22.4 s`, Wimble `19.2 s`입니다.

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
