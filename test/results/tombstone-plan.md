# A large delete with a small tombstone table

[Measurements, image IDs and source hashes](tombstone-plan.json) · [한국어](#한국어)

In [a CI run](https://github.com/fjvbn2003/pgduet/actions/runs/49412468766),
75,000 deletes on B committed while A still showed 150,000 rows when
verification timed out. The 17 → 18 and 19 → 19 jobs both reproduced the
delay. We kept the row counts and the existing verification timeout.

A newly analyzed table with just 44 tombstones can fit on a single page.
PostgreSQL can plan a sequential scan for a lookup at that size. Reusing
that plan for every key as the same transaction appends thousands of new
tombstones repeatedly reads the earlier rows. We reproduced this in a
single-server fixture and observed a `Seq Scan` with `auto_explain`.

`pgduet._latest_tombstone` keeps the newest timestamp for one table and
primary key, using the existing `(tbl, pk, ts)` index. The
[planner setting](https://www.postgresql.org/docs/current/runtime-config-query.html)
discourages sequential scans only [inside the function](https://www.postgresql.org/docs/current/sql-createfunction.html).
It remains [volatile](https://www.postgresql.org/docs/current/xfunc-volatility.html)
so it can see a deletion committed during a lock wait at READ COMMITTED.
The normal insert, replication and after-insert triggers all use it.
An existing installation needs an [SQL upgrade](../../docs/operations.md#upgrade-an-installed-pair).

## Repeat the lookup test

With the matching image available locally, run the following.

```sh
docker pull postgres:19
test/tombstone-plan.sh 19 9000
test/tombstone-plan.sh 19 75000
```

The [script](../tombstone-plan.sh) runs an isolated container with no
network, creates a fresh database fixture and exercises the replica DELETE
trigger inside one rolled-back transaction. It checks the actual lookup
work in `pg_stat_xact_user_tables`. The timing covers the loop with
inserts into the tombstone table and deletes from the managed table.
There is no replication link in this measurement.

| PostgreSQL | CPU | SQL | Deleted | Loop (ms) | Index scans | Rows read by sequential scans |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| 16.16 | aarch64 | previous | 9,000 | 22,610.740 | 0 | 40,900,500 |
| 16.16 | aarch64 | updated | 9,000 | 206.758 | 9,000 | 0 |
| 16.16 | aarch64 | updated | 75,000 | 1,807.210 | 75,000 | 0 |
| 19.0 | x86_64 | previous | 9,000 | 15,092.420 | 0 | 40,900,500 |
| 19.0 | x86_64 | updated | 9,000 | 175.264 | 9,000 | 0 |
| 19.0 | x86_64 | updated | 75,000 | 1,725.545 | 75,000 | 0 |
| 16.16 | x86_64 | updated | 9,000 | 176.845 | 9,000 | 0 |
| 17.12 | x86_64 | updated | 9,000 | 177.562 | 9,000 | 0 |
| 18.7 | x86_64 | updated | 9,000 | 164.857 | 9,000 | 0 |

Each line is one run on a shared test host. The previous version used
[04d15d7](https://github.com/fjvbn2003/pgduet/blob/04d15d7addb9c75b2e5b9e41142fdaab95a7a349/sql/pgduet.sql)
with the same probe. Its scan-count assertion failed as expected. The
regression check depends on the access pattern and final rows, without
a fixed speed target. The [two-node test](../t04c_insert_race.sh) also
checks lookup statistics and the caller's planner setting.

## Upgrade and replicate

We installed the previous SQL on two PostgreSQL 16.16 KubeVirt guests on
different physical hosts, connected through WireGuard. After one confirmed
application write and a partition, we closed application writes on both
nodes. With the link restored we confirmed identical rows. The upgrade
preview left the old functions intact. The upgrade installed the new
function on both sides and retained the row. The same login still could
not insert on either side. We granted access to B and confirmed a second
row on both hosts.

With 44 small test deletes already replicated, B then inserted 150,000
rows and deleted 75,000 even-numbered keys. The two original rows and
75,000 new rows remained on each host. No even-numbered key from the
batch remained. Both the writer audit and `verify` passed. The
[upgrade tests](../t00_upgrade.sh) separately exercise an incorrect peer
configuration, a failed trigger refresh and a partial two-node upgrade.

## 한국어

삭제 기록이 44건일 때 잡힌 순차 조회 계획이 한 트랜잭션 안에서 테이블이 커져도
다시 쓰일 수 있었습니다. 작은 재현 시험에서 9천 건을 삭제할 때 기존 SQL은
순차 조회로 40,900,500행을 읽었습니다. 수정한 SQL은 같은 조건에서 인덱스를
9천 회 조회했고 순차 조회로 읽은 행은 0건이었습니다. 위 시간은 한 서버의
반복문을 한 번씩 측정한 값입니다. 환경별 처리량이나 복구 시간을 보장하지 않습니다.

두 호스트에서는 [업그레이드 절차](../../docs/operations.ko.md#기존-설치-업그레이드)를
실행하고 쓰기 권한을 B로 넘겼습니다. 15만 건 삽입 후 7만 5천 건을 삭제했습니다.
기존 두 행을 포함해 각 노드에 75,002건이 남았고 양쪽의 비교 결과가 일치했습니다.
