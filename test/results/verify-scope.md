# What a matching pair can hide

Two connections to the same database returned a match in a control run.
So did reversing the endpoints, removing both registrations, hiding all
rows from the reader or changing a text column to `varchar(72)` on B.
A second control reset the heartbeat sequence during a partition. The
old receipt passed the wait even though the new heartbeat could not arrive.

The [regression fixture](../t00_verify.sh) uses two disposable containers.
It also checks the positive cases, including an unfiltered reader with
`SELECT` access and convergence after the link returns.

| Condition | Observed exit |
| --- | --- |
| Registered table required on both nodes | 0 |
| One present and a second required table absent on both | 1 |
| Same endpoint twice or reversed node identities | 1 before any heartbeat |
| Row security filters both reads | 1 |
| No managed tables | 1 |
| Same row text, different column types | 2 |
| Sequence reused under isolation, then link restored | `wait` returned 1, then 0 |

## Reproduce

Use a dedicated Docker host. The test harness resets databases. Run
`test/run.sh t00_init t00_verify` in a clean checkout with no service
credentials. For the complete suite, choose the two major versions, e.g.

```sh
PGDUET_MODE=docker PGDUET_PG_VERSION=16 PGDUET_PG_VERSION_B=19 test/run.sh
```

| Tested PostgreSQL pair | Docker platform | Passed | Failed | Skipped |
| --- | --- | ---: | ---: | ---: |
| 16.16 / 16.16 | arm64 | 449 | 0 | 8 |
| 19.0 / 19.0 | arm64 | 457 | 0 | 1 |
| 19.0 / 19.0 | amd64 | 457 | 0 | 1 |
| 16.16 / 19.0 | amd64 | 458 | 0 | 4 |
| 17.12 / 18.7 | amd64 | 459 | 0 | 3 |

The skips cover unavailable version-specific features or comparisons
that require different majors. No result in this table certifies a
deployment. The two read-only snapshots are taken independently.
The aggregate row hash can collide. Check the full schema, acknowledged
operations, and membership of the publication separately. [Operator guide](../../docs/operations.md).

CLI SHA-256 `9c2bcece931b0d332aa6beb3ef38584197085403ec5f42b010960599bff855e4`

## 한국어

같은 데이터베이스에 두 번 접속하거나, A와 B를 뒤바꾸거나, 양쪽의 관리 테이블 목록이
모두 비어 있는 경우를 재현했습니다. 행 보안으로 모든 행이 가려진 경우와 예상 테이블이
두 노드에서 모두 빠진 경우도 종료 코드 1로 중단했습니다. 값이 같아도 열 형식이 다르면
2를 반환했습니다. 통신이 차단된 상태에서 이전 순번을 재사용하면 `wait`가 실패하고
통신이 복구되면 다시 통과했습니다.

위 표는 폐기 가능한 Docker 환경에서 실행한 전체 시험입니다. 두 스냅샷의 시점은 다를 수 있고
집계 해시는 충돌할 수 있습니다. 쓰기를 재개하기 전에 실제 테이블 정의와 복제 대상,
고객에게 성공으로 응답한 거래를 별도로 확인하세요. [운영 가이드](../../docs/operations.ko.md)
