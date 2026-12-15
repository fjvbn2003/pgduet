# What is the cost of conflict handling?

[Raw observations and source hashes](paired-benchmark.json) · [Harness for these runs](https://github.com/fjvbn2003/pgduet/blob/b0b08b11ebbd72d4479e3b77a0558587962a92bb/test/bench.sh) · [한국어](#한국어)

On 2026-12-15 we measured a single writer against three PostgreSQL 16.16
configurations. `plain` uses built-in logical replication in both directions
with `origin = none`. `pgduet` adds per-row metadata and conflict handling.
`none` has no replication. If one primary and an exact physical standby
meet your needs, evaluate [streaming replication](https://www.postgresql.org/docs/16/warm-standby.html)
first. It was outside this test. For actual overlapping writes, see the
[conflict control](../t09_baseline.sh) and [scenarios](../../docs/scenarios.md).

## Varying the order

[All 324 samples](ordered-benchmark.json) · [Current harness](../bench.sh) · [Offline table builder](../bench-series.sh)

To reduce bias from testing pgduet last, we ran **all six permutations**
on each platform. Each ordering used a fresh database pair. Each mode ran
six times. We removed the first run of that mode as warm-up and took the
median of the next five. For each row, TPS is the median of six such medians.
The change is the median of six within-order changes measured against
plain logical replication. It can differ from the ratio of the two columns.

| System | No replication TPS | Plain TPS | pgduet TPS | Median change | Change range | pgduet history |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS × 1 | 10,091.9 | 9,559.3 | 8,335.9 | -12.86% | -17.82% ~ -6.43% | 8,865,191 |
| Ubuntu × 1 | 1,276.0 | 1,323.3 | 1,271.1 | -0.57% | -14.31% ~ +18.18% | 1,330,936 |
| Rocky Linux × 2 | 1,325.1 | 1,333.7 | 1,348.2 | +0.24% | -7.35% ~ +6.31% | 1,403,962 |

Across these runs, both pgduet copies contained 11,600,089 history rows in
total **per side**, counting warm-ups. We checked all four tables after
each pgduet block. These results describe this workload and the shared
test machines. The ranges show how much the six comparisons differed.
They are not confidence intervals. A positive change in a run can reflect
unrelated load or caching. We did not measure synchronous replication,
multi-writer contention or recovery under load here.

| System | Order | No replication TPS | Plain TPS | pgduet TPS | Change | Median latency (ms) plain / pgduet |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| macOS × 1 | none → plain → pgduet | 10,127.1 | 9,674.9 | 7,950.7 | -17.82% | 0.824 / 1.003 |
| macOS × 1 | pgduet → plain → none | 10,056.8 | 9,206.2 | 8,492.6 | -7.75% | 0.866 / 0.939 |
| macOS × 1 | plain → pgduet → none | 9,257.1 | 9,728.5 | 8,110.7 | -16.63% | 0.819 / 0.984 |
| macOS × 1 | none → pgduet → plain | 10,206.3 | 9,086.4 | 8,501.7 | -6.43% | 0.877 / 0.938 |
| macOS × 1 | pgduet → none → plain | 9,955.1 | 9,443.7 | 8,527.7 | -9.70% | 0.844 / 0.935 |
| macOS × 1 | plain → none → pgduet | 10,166.7 | 9,738.7 | 8,179.2 | -16.01% | 0.818 / 0.975 |
| Ubuntu × 1 | none → plain → pgduet | 1,161.5 | 1,342.4 | 1,327.7 | -1.09% | 5.956 / 6.024 |
| Ubuntu × 1 | pgduet → plain → none | 1,195.7 | 1,316.1 | 1,307.8 | -0.63% | 6.076 / 6.115 |
| Ubuntu × 1 | plain → pgduet → none | 1,291.4 | 1,213.9 | 1,234.5 | +1.70% | 6.586 / 6.478 |
| Ubuntu × 1 | none → pgduet → plain | 1,260.6 | 913.6 | 1,079.7 | +18.18% | 8.753 / 7.406 |
| Ubuntu × 1 | pgduet → none → plain | 1,351.8 | 1,343.2 | 1,150.9 | -14.31% | 5.953 / 6.948 |
| Ubuntu × 1 | plain → none → pgduet | 1,366.5 | 1,330.5 | 1,323.7 | -0.51% | 6.010 / 6.041 |
| Rocky Linux × 2 | none → plain → pgduet | 1,282.3 | 1,326.5 | 1,373.3 | +3.52% | 6.006 / 5.806 |
| Rocky Linux × 2 | pgduet → plain → none | 1,230.3 | 1,266.5 | 1,346.3 | +6.31% | 6.285 / 5.922 |
| Rocky Linux × 2 | plain → pgduet → none | 1,295.8 | 1,271.8 | 1,178.4 | -7.35% | 6.260 / 6.775 |
| Rocky Linux × 2 | none → pgduet → plain | 1,365.9 | 1,340.9 | 1,361.1 | +1.51% | 5.937 / 5.862 |
| Rocky Linux × 2 | pgduet → none → plain | 1,354.5 | 1,364.1 | 1,350.1 | -1.02% | 5.841 / 5.900 |
| Rocky Linux × 2 | plain → none → pgduet | 1,371.4 | 1,342.8 | 1,319.0 | -1.77% | 5.932 / 6.050 |

### Reproduce the six orders

Use a disposable Docker test host with no service credentials. This
creates and removes a new pair each time and takes over an hour on some
machines. The last command can run offline against the six TSV files.
It checks matching run counts and the expected order in each file.
Make sure the versions, duration, scale and clients match as well.

```bash
set -e
docker pull postgres:16
out=$(mktemp -d)
for order in none,plain,pgduet pgduet,plain,none plain,pgduet,none \
             none,pgduet,plain pgduet,none,plain plain,none,pgduet; do
  PGDUET_MODE=docker PGDUET_PG_VERSION=16 PGDUET_PG_VERSION_B=16 \
    BENCH_ORDER="$order" BENCH_OUT="$out/${order//,/-}.tsv" \
    BENCH=1 BENCH_RUNS=6 BENCH_SECS=30 BENCH_SCALE=10 BENCH_CLIENTS=8 \
    test/run.sh t00_init
done
test/bench-series.sh "$out"
```

## First run with updated triggers

The following single-order comparison preceded the six-order experiment.
It always ran `none` first and `pgduet` last. Keep its samples separate.


| System | No replication TPS | Plain TPS | pgduet TPS | Change vs plain | Plain / pgduet ms | pgduet history |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS × 1 | 9,389.7 | 8,945.0 | 7,509.9 | -16.04% | 0.891 / 1.062 | 1,357,032 |
| Ubuntu × 1 | 1,369.4 | 1,249.5 | 1,334.5 | +6.81% | 6.400 / 5.992 | 238,869 |
| Rocky Linux × 2 | 1,083.1 | 1,117.6 | 1,132.3 | +1.31% | 7.131 / 7.049 | 195,020 |

These are medians of five runs after warm-up. The latency columns are
medians of pgbench's per-run averages. The last column counts all six
pgduet runs including warm-up. Across the three environments, 1,790,921
transactions produced that many history rows in both copies. Every run
reported zero failed transactions. After each run we checked the total
history count against completed transactions. After each replicated mode
we compared counts and summed row fingerprints on accounts and history.
We also ran `pgduet verify` on all four tables after the pgduet mode.
A matching fingerprint can miss collisions and does not establish durability.

| System | Mode | Observed TPS range | Median WAL confirmation (s) |
| --- | --- | ---: | ---: |
| macOS | none | 8,860.5 – 9,468.5 | — |
| macOS | plain | 8,565.9 – 9,008.0 | 0.613 |
| macOS | pgduet | 7,313.6 – 7,678.3 | 0.625 |
| Ubuntu | none | 1,363.3 – 1,389.0 | — |
| Ubuntu | plain | 1,220.3 – 1,312.3 | 0.686 |
| Ubuntu | pgduet | 1,306.1 – 1,339.6 | 0.686 |
| Rocky Linux | none | 880.8 – 1,322.1 | — |
| Rocky Linux | plain | 925.0 – 1,184.7 | 0.628 |
| Rocky Linux | pgduet | 1,005.2 – 1,250.8 | 0.626 |

After the load stopped, we sampled a WAL position on A and polled until
the active slot's `confirmed_flush_lsn` reached it. This includes client
startup, polling and query time. It cannot measure the loss window in a
crash. The range is the smallest to largest of the five TPS values.
Scheduling, storage caches, WAL and background work can change these
numbers. All three systems used shared resources. Mode order was fixed.
Do not infer a throughput target or a causal effect from small differences.

## Repeat on an isolated Docker host

Use disposable databases only. The harness drops databases and slots.
Expect at least nine minutes. `BENCH_OUT` points to a new private directory.

```sh
docker pull postgres:16
out=$(mktemp -d)
PGDUET_MODE=docker PGDUET_PG_VERSION=16 PGDUET_PG_VERSION_B=16 \
  BENCH=1 BENCH_RUNS=6 BENCH_SECS=30 BENCH_SCALE=10 BENCH_CLIENTS=8 \
  BENCH_OUT="$out/results.tsv" test/run.sh t00_init
cat "$out/results.tsv"
```

We used [pgbench](https://www.postgresql.org/docs/16/pgbench.html) simple
updates (`-n -N`), scale 10, eight clients in four threads on A, six runs
of 30 seconds per mode. Each mode started with a fresh database, a
`bigserial` primary key on history and a million accounts. We requested
a checkpoint before each run. The JSON gives image IDs, versions, per-run
latencies, standard deviations, transaction counts and the SHA-256 of
each headerless TSV. A tag can point to a different image later.

macOS arm64 and Ubuntu amd64 used two Docker containers on one host per
test. The third system used two Rocky Linux 9.8 amd64 KubeVirt guests
on separate physical hosts, rootless Podman 5.8.2 and SELinux enforcing.
Each container had a 1 GiB memory limit and `wal_level=logical`. In the
Rocky test we ran `test/bench.sh` directly in the A container with the
[disposable DSN settings](../lib.sh), local pgbench and WireGuard between
the guests. No automatic promotion, outage or multi-writer traffic was
part of this measurement.

## Before changing the insert triggers

| System | No replication TPS | Plain TPS | pgduet TPS | Change vs plain | Plain / pgduet ms | pgduet history |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS × 1 | 8,712.1 | 8,824.7 | 7,698.5 | -12.76% | 0.903 / 1.036 | 1,219,114 |
| Ubuntu × 1 | 1,312.7 | 1,321.4 | 1,258.2 | -4.78% | 6.052 / 6.355 | 221,678 |
| Rocky Linux × 2 | 1,364.1 | 1,394.0 | 1,247.1 | -10.54% | 5.718 / 6.388 | 224,669 |

These earlier measurements used [the previous SQL](https://github.com/fjvbn2003/pgduet/blob/5969bf2e6c59a9977423f68dfb12b23d8b0b0e15/sql/pgduet.sql)
and the same test code. During a separate upgrade exercise we discovered
a [bulk insert problem](insert-plan.md). We repeated the benchmark after
fixing it. Compare modes within one environment and one series. This
workload inserts one history row per transaction and cannot reproduce
the large single-transaction regression.

## 한국어

### 측정 순서를 바꾼 결과

[324회 원자료](ordered-benchmark.json) · [여섯 순서 재현](#reproduce-the-six-orders)

세 방식을 가능한 여섯 순서로 바꿔서 측정했습니다. 매번 새 노드 한 쌍으로
시작했습니다. 각 방식의 첫 회를 제외한 5회 중앙값을 구한 뒤, 여섯 순서의
중앙값을 한 번 더 구했습니다. 차이 열은 각 순서에서 기본 양방향 복제와
비교해 계산한 증감률 여섯 개의 중앙값이므로 표의 두 TPS 열을 나눈 값과
다를 수 있습니다.

| 환경 | 복제 없음 TPS | 기본 양방향 TPS | pgduet TPS | 두 방식 차이 중앙값 | 차이 범위 | pgduet 이력 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS × 1 | 10,091.9 | 9,559.3 | 8,335.9 | -12.86% | -17.82% ~ -6.43% | 8,865,191 |
| Ubuntu × 1 | 1,276.0 | 1,323.3 | 1,271.1 | -0.57% | -14.31% ~ +18.18% | 1,330,936 |
| Rocky Linux × 2 | 1,325.1 | 1,333.7 | 1,348.2 | +0.24% | -7.35% ~ +6.31% | 1,403,962 |

pgduet으로 수행한 거래는 예열 포함 총 11,600,089건으로 두 사본의 이력 건수와
각각 일치했습니다. 매번 네 테이블을 대조했습니다. 차이 범위는 같은 환경의
여섯 결과 중 최솟값과 최댓값입니다. 공유 호스트에 걸리는 부하와 캐시도
결과에 영향을 줍니다. 이 수치로 다른 환경의 처리량을 보장할 수 없습니다.

### 순서를 고정했던 첫 측정

아래 수치는 여섯 순서로 바꾸기 전 `none`, `plain`, `pgduet` 순으로만
실행했던 별도 표본입니다.


2026년 12월 15일에 PostgreSQL 16.16과 한 개의 쓰기 클라이언트 그룹으로
측정했습니다. 기본 양방향 논리 복제는 `origin = none`을 사용합니다.
pgduet은 여기에 각 행의 버전과 충돌 처리 기능을 더합니다. 쓰기 서버
한 대와 그대로 따라오는 복제본이면 충분한 환경에서는 먼저
[물리 스트리밍 복제](https://www.postgresql.org/docs/16/warm-standby.html)를
검토하세요. 이번 시험은 물리 복제와 자동 장애 조치를 다루지 않았습니다.

| 환경 | 복제 없음 TPS | 기본 양방향 TPS | pgduet TPS | 기본 대비 | 기본 / pgduet 지연(ms) | pgduet 이력 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS × 1 | 9,389.7 | 8,945.0 | 7,509.9 | -16.04% | 0.891 / 1.062 | 1,357,032 |
| Ubuntu × 1 | 1,369.4 | 1,249.5 | 1,334.5 | +6.81% | 6.400 / 5.992 | 238,869 |
| Rocky Linux × 2 | 1,083.1 | 1,117.6 | 1,132.3 | +1.31% | 7.131 / 7.049 | 195,020 |

노드 A에서만 `pgbench -n -N`을 실행했습니다. 계정 100만 개, 클라이언트 8개,
스레드 4개, 30초씩 6회를 사용했습니다. 방식별로 새 데이터베이스를 만들고
이력 테이블에 같은 기본 키를 붙였습니다. 실행 전에 체크포인트를 요청했습니다.
첫 회를 뺀 5회의 TPS와 회당 평균 지연의 중앙값입니다. 마지막 열만 예열을
포함했습니다. 각 환경의 pgduet 이력은 합계 1,790,921건이었고 두 복제본에
같은 수의 행이 있었습니다. 실패한 트랜잭션은 관찰되지 않았습니다.

| 환경 | 방식 | 최소 ~ 최대 TPS | WAL 확인 시간 중앙값(초) |
| --- | --- | ---: | ---: |
| macOS | none | 8,860.5 – 9,468.5 | — |
| macOS | plain | 8,565.9 – 9,008.0 | 0.613 |
| macOS | pgduet | 7,313.6 – 7,678.3 | 0.625 |
| Ubuntu | none | 1,363.3 – 1,389.0 | — |
| Ubuntu | plain | 1,220.3 – 1,312.3 | 0.686 |
| Ubuntu | pgduet | 1,306.1 – 1,339.6 | 0.686 |
| Rocky Linux | none | 880.8 – 1,322.1 | — |
| Rocky Linux | plain | 925.0 – 1,184.7 | 0.628 |
| Rocky Linux | pgduet | 1,005.2 – 1,250.8 | 0.626 |

매회 완료 건수를 이력 행 수와 대조했습니다. 두 복제 방식 모두 마지막에
계정과 이력의 행 수와 해시 합계를 비교했습니다. pgduet은 네 테이블을 다시
검증했습니다. 해시는 충돌할 수 있습니다. WAL 확인 시간에는 부하 종료 후
A가 기록한 위치까지 응답을 확인하는 질의와 대기 시간도 들어갑니다. 이를
장애 시 유실 한도로 해석하면 안 됩니다.

macOS와 Ubuntu는 각 한 호스트에 컨테이너 두 개를 띄웠습니다. Rocky Linux는
물리 호스트가 서로 다른 VM 두 대를 WireGuard로 연결했습니다. 서버별 메모리는
1 GiB이며 다른 작업과 자원을 공유합니다. 측정 순서를 고정했기에 작은 차이에는
캐시와 실행 시점도 영향을 줍니다. 위 재현 명령은 폐기할 수 있는 Docker
환경에서만 실행하세요. [전체 원자료](paired-benchmark.json)에는 대량 삽입
개선 전 결과도 함께 실었습니다. 같은 시리즈와 같은 환경 안에서 비교하세요.
