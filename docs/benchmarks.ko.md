# Wimble 벤치마크

[English](benchmarks.md) | **한국어**

같은 위키백과 문서 집합에서 Wimble, Tantivy, Apache Lucene의 단일 샤드 임베디드 색인과 검색 성능을 측정한 기록입니다. 모든 질의 결과는 독립 오라클과 대조해 일치 여부를 확인했습니다(`oracle_errors = 0`).

벤치마크 코드는 [`benchmarks/p1_core/`](../benchmarks/p1_core/)와 [`benchmarks/embedded-wiki/`](../benchmarks/embedded-wiki/)에 있으며, CI에서 `zig build check-benchmarks`로 컴파일 상태를 계속 확인합니다.

## 측정 환경과 데이터

- **장비**: Apple M1 (8코어: 성능 4 + 효율 4), 16 GiB RAM, macOS, 로컬 NVMe SSD, 유휴 상태에서 엔진별 순차 실행
- **빌드**: `ReleaseFast`
- **측정 커밋**: `ed80cb9d` (Zig `0.17.1` 전환 및 `v0.1.0` 저장소 분리 직전 기준이며, `v0.1.0` 재측정이 끝나면 이 표를 갱신할 예정입니다)
- **비교 엔진**: Tantivy `0.27.0` (일부 호환 비교 `0.26.1`), Apache Lucene `10.5.2`
- **데이터셋**: 영문 위키백과 실기사 127,284건 (원문 949 MiB, 약 2억 8천만 토큰), 동일한 ASCII 공백 분할·소문자 분석기, 동일한 저장 필드·빈도·위치 색인 조건

## 색인과 동적 갱신

| 항목 (`4t_256m` 기준) | Wimble | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| 병렬 색인 `commit_ms` (4스레드, 256 MiB 버퍼) | 18,304 ms | 19,360 ms | 34,432 ms |
| 커밋 후 최종 세그먼트 수 | 10 | 5 | 9 |
| 최종 온디스크 인덱스 크기 | 1,844 MiB | 1,712 MiB | 1,738 MiB |
| 동적 수정 + 삭제 (`1t` / `4t`) | 53 ms / 57 ms | 74 ms / 75 ms | 69 ms |

## 검색 지연 (`p50`, 단일 샤드)

| 질의 | Wimble (`1t` / `4t` 인덱스) | Tantivy 0.27.0 | Lucene 10.5.2 |
| --- | ---: | ---: | ---: |
| `or_4term_wand` | 338 us / 333 us | 549 us | 453 us |
| `sort_tb_desc` (fast field 정렬) | 479 us / 452 us | 449 us | 1,757 us |
| `prefix_scien` | 525 us / 563 us | ~260 us | ~450 us |
| `fuzzy1_histry` | 5,133 us / 5,471 us | ~4,800 us | ~4,100 us |
| `phrase0_united_states` (`1t`) | 4,898 us | ~2,900 us | - |
| `phrase2_united_states` (`1t` / `4t`) | 4,991 us / 5,837 us | ~2,900 us | ~5,200 us |

## 결과 요약

**강점이 나타난 구간**
- 4스레드 병렬 색인(`18.3 s`)은 Tantivy(`19.4 s`)와 비슷한 수준이며 Lucene(`34.4 s`)보다 빠릅니다.
- 동적 수정과 삭제(`53~57 ms`)는 CRC32 무결성 검사를 유지하면서도 두 엔진보다 짧았습니다.
- Block-Max WAND(`or_4term_wand`, `333 us`)와 컬럼 정렬(`sort_tb_desc`, `452 us`)도 별도 런타임이나 C 의존성 없이 안정적으로 나왔습니다.

**아직 뒤처지는 구간**
- **구문(Phrase) 검색**: `phrase0`와 `phrase2`(`4.90~5.84 ms`)는 Tantivy(`~2.9 ms`)보다 느립니다.
- **접두사·퍼지 검색**: `prefix_scien`(`~525 us`)과 `fuzzy1_histry`(`~5.1 ms`)는 Tantivy와 Lucene보다 시간이 더 걸립니다.
- **디스크 사용량**: 최종 인덱스 크기(`1,844 MiB`)가 Tantivy(`1,712 MiB`)나 Lucene(`1,738 MiB`)보다 약 6~8% 큽니다.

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
