# Why a first large insert could take minutes

[Measurements and SHA-256 digests](insert-plan.json) · [SQL probe](../insert-plan.sql) · [한국어](#한국어)

A test client timed out at 150 seconds while inserting 150,000 events
after an upgrade. Repeating a much smaller insert exposed the cause.
Both the local trigger (`FOR KEY SHARE`) and the replica trigger
(`FOR UPDATE`) lock an existing row by primary key before checking
tombstones. When PostgreSQL had recently analyzed a table with two rows,
a [cached plan](https://www.postgresql.org/docs/16/plpgsql-implementation.html)
could scan the entire growing table for each new key. For 9,000 keys,
reading 2 + 3 + … + 9,001 rows means 40,513,500 reads **in each role**.

The generated row triggers now discourage sequential scans while they
execute. Lookups use every column of the primary key. This keeps the row
locks and the visibility check after a lock wait. PostgreSQL restores
the [function's settings](https://www.postgresql.org/docs/16/sql-createfunction.html)
on return. The setting is local to the trigger and anything it calls.
It [cannot prohibit every scan](https://www.postgresql.org/docs/16/runtime-config-query.html).
Keep representative application triggers in your own acceptance test.

## Count work, including on the replica

Each sample started with two rows in a new table, ran `ANALYZE`, enabled
sequential scans for the caller and requested a generic plan. A single
statement then inserted the listed number of new keys. We checked the
change in [transaction counters](https://www.postgresql.org/docs/16/monitoring-stats.html)
for that table before reading back the count. The old trigger failed the
scan check. For both versions the two roles had identical scan counts.
Times are individual observations on shared hosts, excluding replication
transport, setup and commit. The probe rolls back.

| PostgreSQL | CPU | SQL | Keys | Local ms | Replica ms | Index scans per role | Sequential rows per role |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| 16.16 | aarch64 | old | 9,000 | 1643.250 | 1662.660 | 0 | 40,513,500 |
| 16.16 | aarch64 | new | 9,000 | 154.842 | 103.837 | 9,000 | 0 |
| 16.16 | aarch64 | new | 150,000 | 2794.053 | 1771.974 | 150,000 | 0 |
| 19.0 | x86_64 | old | 9,000 | 1073.298 | 1026.205 | 0 | 40,513,500 |
| 19.0 | x86_64 | new | 9,000 | 106.367 | 77.704 | 9,000 | 0 |
| 19.0 | x86_64 | new | 150,000 | 1851.701 | 1469.887 | 150,000 | 0 |
| 19.0 | aarch64 | new | 9,000 | 129.132 | 92.087 | 9,000 | 0 |
| 19.0 | aarch64 | new | 150,000 | 2181.727 | 1609.917 | 150,000 | 0 |
| 16.16 | x86_64 | new | 9,000 | 132.912 | 90.785 | 9,000 | 0 |
| 17.12 | x86_64 | new | 9,000 | 109.094 | 76.284 | 9,000 | 0 |
| 18.7 | x86_64 | new | 9,000 | 126.096 | 83.056 | 9,000 | 0 |

The [old SQL](https://github.com/fjvbn2003/pgduet/blob/5969bf2e6c59a9977423f68dfb12b23d8b0b0e15/sql/pgduet.sql)
already had the [tombstone fix](tombstone-plan.md). This is a separate
lookup on the application table. To exercise both roles and the larger
replication case on disposable Docker instances, run the tests from a
trusted checkout.

```sh
docker pull postgres:16
PGDUET_MODE=docker PGDUET_PG_VERSION=16 PGDUET_PG_VERSION_B=16 \
  test/run.sh t00_init t04c
```

The [race scenario](../t04c_insert_race.sh) exercises the 9,000-key
probe twice. It then sends 150,000 inserts through actual logical
replication and deletes 75,000 keys from the other node.

## Upgrade from the previous version

We initialized two PostgreSQL 16.16 guests on different physical hosts
with the old SQL and this CLI. With clients paused, we checked that both
logins could not insert. `upgrade --dry-run` left all six generated row
triggers unchanged. After [the actual upgrade](../../docs/operations.md#upgrade-an-installed-pair),
all three row triggers on each site carried the setting. The original
event remained and neither login gained write access. We then explicitly
granted access to B. With two rows, 44 tombstones and fresh statistics,
B inserted 150,000 rows and deleted 75,000 even-numbered bulk keys. Each
site retained the two original events and 75,000 new ones. The insert
through the next health and data checks took 7.176 seconds in that trial.
This interval includes the control client, polling and verification.

Copying the CLI alone leaves existing triggers unchanged. Back up and
test a restore, pause writers, review the preview and regenerate the
triggers during a maintenance window.

## 한국어

행이 두 개일 때 실행 계획을 잡으면 이후 같은 트랜잭션에서 새 키를
넣을 때마다 앞서 넣은 행까지 다시 읽을 수 있었습니다. 9천 건을 넣는 동안
로컬 트리거와 복제 적용 트리거에서 각각 40,513,500행을 순차로 읽었습니다.
수정 후에는 양쪽 모두 인덱스 조회 9천 회, 순차 읽기 0행을 기록했습니다.
동시 삭제를 처리하는 행 잠금과 삭제 기록 확인은 유지했습니다. 실행 계획
설정은 트리거와 트리거가 호출하는 코드에만 적용됩니다.

표의 시간은 한 서버에서 역할별로 한 번씩 측정한 값입니다. 별도로 물리
호스트가 다른 VM 두 대에서도 이전 SQL에서 갱신했습니다. 미리보기 때
기존 설정이 유지됐고, 실제 업그레이드 뒤에도 양쪽 모두 쓰기가 차단된
상태였습니다. 운영자가 B에만 권한을 준 뒤 15만 건을 넣고 7만 5천 건을
삭제했습니다. 두 노드 모두 기존 2건을 포함한 75,002건을 보존했습니다.

이미 설치한 경우에는 CLI를 교체한 뒤 [점검 시간에 SQL도 갱신](../../docs/operations.ko.md#기존-설치-업그레이드)하세요.
