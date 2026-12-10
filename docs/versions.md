# PostgreSQL versions

Which PostgreSQL major versions pgduet runs on, what differs between them, and
how each statement here was checked. A statement is either quoted from the
PostgreSQL documentation or release notes named next to it, or it was run in the
test matrix (section 6). What was neither is listed as **not measured** in
section 7.

## 1. Verdict per version

The versions are the ones the PostgreSQL project supports on 2026-12-10
([versioning policy](https://www.postgresql.org/support/versioning/): 19, 18, 17,
16 and 15; 14 reached its end of life on 2026-11-12).

| PostgreSQL | Verdict | Why | Checked by |
|---|---|---|---|
| 19 | supported | everything pgduet uses is there; `wal_level = replica` is enough from this version on | whole suite, section 6 |
| 18 | supported | as 17; pgduet pins `streaming = off`, whose default became `parallel` in 18 | whole suite |
| 17 | supported | as 16; `status` also reads the slot columns added in 17 | whole suite |
| 16 | supported | the first version with `origin = none`, `pg_create_subscription`, `password_required` and `run_as_owner` | whole suite (and the two-VM measurements in [benchmarks.md](benchmarks.md) and [scenarios.md](scenarios.md)) |
| two different versions, both 16 or later | limited | replication and conflict handling work; meant for the time an upgrade takes. `--copy-schema` only from the older node to the newer one (section 5) | whole suite on four pairs |
| 15 | **not supported**, `init` refuses | no `origin = none`; a row filter cannot replace it (section 4) | `t14` on 15: refusal and the row filter measurement |
| 14 and older | **not supported**, `init` refuses | no `origin = none` and no row filters either; outside the PostgreSQL support window | not measured (the refusal is the same code path as on 15) |

`pgduet init` reads `server_version_num` on both nodes before anything else and
stops with one line per unsupported node:

```
  node a  FAIL  PostgreSQL 15.20 (Debian 15.20-1.pgdg13+1) is not supported: pgduet needs version 16 or later. Subscriptions have no "origin = none" before 16, so every change this node applies from its peer would be sent straight back, and no setting of an older server stops that safely (docs/versions.md)
pgduet: error: unsupported PostgreSQL version; nothing was changed
```

`sql/pgduet.sql` run by hand refuses the same way (run it with
`-v ON_ERROR_STOP=1`; without it psql carries on after the error). A version
newer than 19 gets a warning that it has not been tested, not a refusal.

## 2. What differs by version

"16.0 notes" and so on are the release notes at
`https://www.postgresql.org/docs/release/<version>/`.

| Feature | 15 | 16 | 17 | 18 | 19 | What pgduet does |
|---|---|---|---|---|---|---|
| `CREATE SUBSCRIPTION ... WITH (origin = none)` | no | yes | yes | yes | yes | Required. [16.0 notes](https://www.postgresql.org/docs/release/16.0/): "Allow logical replication subscribers to process only changes that have no origin ... This can be used to avoid replication loops." The [15 page](https://www.postgresql.org/docs/15/sql-createsubscription.html) lists no such parameter, and in the 15 source the output plugin's origin filter is a stub that "always forward[s]" ([pgoutput.c, `pgoutput_origin_filter`](https://github.com/postgres/postgres/blob/REL_15_STABLE/src/backend/replication/pgoutput/pgoutput.c)). |
| Publication row filters | yes | yes | yes | yes | yes | Not used. Section 4 shows why they do not replace `origin = none`. |
| Subscription by a non-superuser: `pg_create_subscription`, `password_required` | no | yes | yes | yes | yes | Used for the non-superuser setup ([unprivileged.md](unprivileged.md)). 15: "To create a subscription, the user must be a superuser." ([15, Security](https://www.postgresql.org/docs/15/logical-replication-security.html)). 16.0 notes: "Add predefined role pg_create_subscription with permission to create subscriptions". So the lowest version for a non-superuser install is 16, the same as for pgduet itself. |
| Apply as the table owner, `run_as_owner` | no (applies as the subscription owner) | yes | yes | yes | yes | Left at the default `false` (t12 checks it). 16.0 notes: "Perform logical replication SELECT and DML actions as the table owner". |
| Default of `streaming` | `off` | `off` | `off` | `parallel` | `parallel` | Pinned to `off` on every version, so a transaction reaches the apply trigger only after it committed on the peer, as in every measurement in this repository. [18.0 notes](https://www.postgresql.org/docs/release/18.0/): "Change the default CREATE SUBSCRIPTION streaming option from off to parallel". `on` and `parallel` are not measured; `status` warns when a subscription uses them. |
| `pg_stat_subscription.leader_pid` | no | yes | yes | yes | yes | `status` uses it to pick the leader apply worker (16.0 notes: "Column leader_pid was added to system view pg_stat_subscription"). |
| `pg_replication_slots`: `wal_status`, `safe_wal_size` | yes | yes | yes | yes | yes | Read by `status`. |
| `pg_replication_slots.conflicting` | no | yes | yes | yes | yes | Shown in `status --json` when set. It is about logical slots on a standby ([16 view](https://www.postgresql.org/docs/16/view-pg-replication-slots.html)), which pgduet does not use. |
| `pg_replication_slots`: `inactive_since`, `invalidation_reason`, `failover`, `synced` | no | no | yes | yes | yes | `status --json` shows `inactive_since`, `invalidation_reason` and `failover` when the server has them and they are set; an invalidated slot raises a warning. The columns are read from the row as jsonb, so the same function runs on 16. [17.0 notes](https://www.postgresql.org/docs/release/17.0/): "Add column pg_replication_slots.invalidation_reason", "Add column pg_replication_slots.inactive_since". |
| Failover of logical slots (`failover` subscription option, `sync_replication_slots`) | no | no | yes | yes | yes | Not used: a pgduet node has no physical standby in this design. Not measured. |
| `pg_createsubscriber` | no | no | yes | yes | yes | Not used. It turns a physical standby into a logical subscriber (17.0 notes); pgduet's initial copy is `copy_data = true` from the node that has the data. Not measured. |
| `pg_upgrade` keeps slots and subscriptions | no | no | from 17 to newer | yes | yes | See section 5. 17.0 notes: "This only works for old PostgreSQL clusters that are version 17 or later." |
| Conflicts detected and counted by the apply worker (`confl_*` in `pg_stat_subscription_stats`, `conflict=...` in the log) | no | no | no | yes | yes | Additional information only; what the worker does on a conflict is unchanged (below). `status` prints the counters on 18 and later. 18.0 notes: "Log conflicts while applying logical replication changes ... Also report in new columns of pg_stat_subscription_stats." |
| `idle_replication_slot_timeout` | no | no | no | yes | yes | Default 0 (off). When set, the peer's slot is invalidated after a partition longer than the value, and the peer has to be rebuilt; `init` and `status` warn when it is not 0 ([18, replication settings](https://www.postgresql.org/docs/18/runtime-config-replication.html)). |
| `max_active_replication_origins` | no (`max_replication_slots`) | no | no | yes | yes | The precheck counts origins against the right setting for the version (18.0 notes: "This was previously controlled by max_replication_slots"). |
| Replication of generated columns (`publish_generated_columns`) | no | no | no | yes | yes | Not used. pgduet's publications have no column list and leave the option at its default, so generated columns are computed on each node as before. Not measured with generated columns. |
| `AFTER` triggers run as the role that queued them | no | no | no | yes | yes | No effect: pgduet's only `AFTER` trigger function is `SECURITY DEFINER` (18.0 notes, incompatibilities). |
| `sync_error_count` renamed to `sync_table_error_count` | | | | | yes | No effect: `status` passes the statistics row through as jsonb and reads only `apply_error_count` ([19.0 notes](https://www.postgresql.org/docs/release/19.0/), incompatibilities). |
| Logical decoding with `wal_level = replica` | no | no | no | no | yes | The precheck accepts `replica` on 19; older versions still need `logical`. [19, `wal_level`](https://www.postgresql.org/docs/19/runtime-config-wal.html): "The system automatically increases the effective WAL level to logical when creating the first logical replication slot". |
| Sequence replication, `retain_dead_tuples` / `update_deleted` | no | no | no | no | yes | Not used. pgduet splits sequences into odd and even numbers and resolves delete against update with its tombstones. Not measured together with pgduet. |

### Conflict detection in 18 and later

From 18 the apply worker names the conflicts it sees
([18, Conflicts](https://www.postgresql.org/docs/18/logical-replication-conflicts.html)).
What it then does is what earlier versions did without naming it:

- `insert_exists`: "an error will be raised until the conflict is resolved
  manually". pgduet's apply trigger runs before the insert reaches the unique
  index and removes or keeps the local row first, so an ordinary insert conflict
  does not get that far. The two cases that still do are the ones listed under
  Known limitations: a collision on a UNIQUE constraint other than the primary
  key, and a local insert that meets the incoming one at the same moment (the
  worker retries and the trigger resolves it). The server log line for it
  changed in 18 from `duplicate key value violates unique constraint` to
  `conflict detected on relation ... conflict=insert_exists` (t09 checks the
  wording of each version).
- `update_missing`, `delete_missing`: "will simply be skipped", as before. This
  is the "delete wins" row of the conflict rules.
- `update_origin_differs`, `delete_origin_differs`: detected only with
  `track_commit_timestamp = on`, and "the update is always applied". pgduet does
  not need that setting, and the trigger has already decided by then.

The counters measured after one update conflict, one delete against update and
one insert conflict are in section 6.

## 3. Privileges

Nothing in [unprivileged.md](unprivileged.md) changes between 16 and 19: t12
(the whole flow as a role that is not a superuser, in containers without root)
passes on every supported version and pair in section 6. 19 warns after a
successful MD5 password login (19.0 notes: "Issue a warning after successful MD5
password authentication"); use `scram-sha-256` for the peer connection.

## 4. Why not 15

The task of `origin = none` is to keep a node from sending back what it applied
from its peer. 15 has no such switch, so the question was whether something
else in 15 can do it.

**A row filter on `pgduet_node`.** 15 added publication row filters, and every
row carries the number of the node that wrote it last. A publication
`WHERE (pgduet_node = <this node>)` looks like "send only what was written
here". The documented rules say otherwise
([15, Row Filters](https://www.postgresql.org/docs/15/logical-replication-row-filter.html)):

1. "If a publication publishes UPDATE or DELETE operations, the row filter WHERE
   clause must contain only columns that are covered by the replica identity."
   `pgduet_node` is not part of the primary key, so every managed table would
   need `REPLICA IDENTITY FULL` (or a second unique index that includes the
   column), and every update and delete would log the whole old row.
2. A DELETE is tested against the **old** row. The old row carries the number of
   the node that wrote it last, not of the node that deletes it. A row the peer
   wrote last does not match this node's filter, so its DELETE is not sent.
3. For an UPDATE "the row filter expression is evaluated for both the old and
   new row". Old row no match, new row match: "the UPDATE is transformed into an
   INSERT". That is every update of a row the peer wrote last. Old row match,
   new row no match (the row this node wrote last, replaced by the peer's
   version on apply): "transformed into a DELETE", sent back to the peer that
   just wrote the row. (This last case follows from the table in the manual; it
   was not run.)

Measured on 15.20 with two plain tables and no pgduet (`t14`, section 6):

| Step | Result |
|---|---|
| `CREATE SUBSCRIPTION ... WITH (origin = none)` | `unrecognized subscription parameter: "origin"` |
| row filter on the node column, primary key as replica identity, then `UPDATE` | the UPDATE fails; the error names the replica identity |
| `REPLICA IDENTITY FULL`, filters `node = 1` on A and `node = 2` on B; B inserts a row, A deletes it | the DELETE is never sent: A has 0 rows, B still has 1 |
| B inserts a row, A updates it and stamps it with its own number | the UPDATE arrives on B as an INSERT of a key B already has; B's apply worker fails with a duplicate key error and B keeps its old value |

pgduet's apply trigger could absorb the UPDATE that arrives as an INSERT (it
would be logged as a conflict for every ordinary update), but nothing brings
back the DELETE that was not sent, and the UPDATE turned into a DELETE removes a
live row on the peer. Making that safe means a different replication design for
15 (deletes carried by the tombstone stream, every table on
`REPLICA IDENTITY FULL`), with its own holes to find. That is not the tool that
was tested, so 15 is refused instead.

**Without any filter** (reasoned from the trigger code, not run). The echo of an INSERT or UPDATE would be recognisable
(it carries this node's own number). The echo of a DELETE carries only the key.
When the apply trigger replaces a local row by the peer's newer insert, it
deletes the local row first; echoed back, that DELETE would remove the row on
the node that wrote it, with no tombstone to stop it. The insert-only tables
`pgduet.tombstone` and `pgduet.heartbeat` have no version to stop an echo at
all. Not safe.

**14 and older** have neither `origin = none` nor row filters, and their output
plugin forwards everything as well. Everything else pgduet relies on is older
than 16 (`CREATE OR REPLACE TRIGGER` and subscripting handlers for types are
from [14](https://www.postgresql.org/docs/release/14.0/); publication column
lists and `pg_stat_subscription_stats` from
[15](https://www.postgresql.org/docs/release/15.0/)), so the origin switch is
what sets the limit at 16.

## 5. Two different major versions, and upgrading

Logical replication between major versions is a use the PostgreSQL manual names
("Replicating between different major versions of PostgreSQL",
[Logical Replication](https://www.postgresql.org/docs/current/logical-replication.html)).
pgduet installs the same SQL on both nodes and decides per node what the server
has, so a pair on two versions, both 16 or later, is accepted. `init` says so:

```
pgduet: node A runs PostgreSQL 16 and node B runs PostgreSQL 17. Different major versions replicate with each other; meant for the time an upgrade takes (docs/versions.md)
```

Rules for such a pair:

- Run the CLI with the client programs (`psql`, `pg_dump`) of the **newer**
  version. "pg_dump cannot dump from PostgreSQL servers newer than its own major
  version" ([pg_dump, Notes](https://www.postgresql.org/docs/18/app-pgdump.html)).
- `init --copy-schema` copies from the older node to the newer one only. The
  other direction is refused before anything is changed, because "it is not
  guaranteed that pg_dump's output can be loaded into a server of an older major
  version" (same page). Create the tables on the older node yourself and run
  `init` without `--copy-schema`; t14 does that on every mixed pair.
- A version-specific warning (`idle_replication_slot_timeout`, the server's
  conflict counters) appears only for the node that has the feature.

**Upgrading a pair.** The way that is tested is the one the README describes
under "Rebuilding a node", with the rebuilt node on the new version: take node B
out (`teardown`), install the new PostgreSQL there with an empty database, run
`init --copy-schema` (A, the older node, has the data), and repeat for node A
once B is in service. Between the two steps the pair runs on two versions. t13
(rebuild) passes on the mixed pairs in section 6.

`pg_upgrade` in place is not measured with pgduet. The manual has a procedure
for exactly this topology ("Steps to Upgrade a Two-node Circular Logical
Replication Cluster",
[Upgrade](https://www.postgresql.org/docs/current/logical-replication-upgrade.html)),
but it states that "migration of logical replication clusters is possible only
when all the members of the old logical replication clusters are version 17.0 or
later"; logical slots and subscription state of a 16 cluster "will silently be
ignored". So from 16 the rebuild above is the way; from 17 the manual's
procedure may work and has not been tried.

## 6. Test results

GitHub Actions, workflow `CI`, 2026-12-10, [run 48446227666](https://github.com/fjvbn2003/pgduet/actions/runs/48446227666)
of commit `02b1b73`: GitHub-hosted runner image `ubuntu-26.04` (20261129.15.1),
Docker 29.4.2, the official `postgres` images of that day, both containers on
one host, `test/run.sh` with its defaults. One job per row; each job starts its
own containers.

| Node A | Node B | Passed | Failed | Skipped | Skipped because |
|---|---|---|---|---|---|
| 15.20 | 15.20 | 23 | 0 | 16 | t00 to t13 (one entry per file) need a working `init`, which 15 cannot have. The 23 checks are t14: the refusal and the row filter measurement |
| 16.16 | 16.16 | 346 | 0 | 8 | `inactive_since` (17), conflict counters (18), `idle_replication_slot_timeout` (18), each once per node; the `--copy-schema` direction rule (same version on both nodes); the run with `wal_level = replica` (19) |
| 17.12 | 17.12 | 348 | 0 | 6 | conflict counters and `idle_replication_slot_timeout` per node; `--copy-schema` direction; `wal_level = replica` |
| 18.7 | 18.7 | 352 | 0 | 2 | `--copy-schema` direction; `wal_level = replica` |
| 19.0 | 19.0 | 354 | 0 | 1 | `--copy-schema` direction |
| 16.16 | 17.12 | 353 | 0 | 6 | `inactive_since` on A; conflict counters and `idle_replication_slot_timeout` on both; `wal_level = replica` |
| 17.12 | 18.7 | 356 | 0 | 3 | conflict counters and `idle_replication_slot_timeout` on A; `wal_level = replica` |
| 18.7 | 19.0 | 358 | 0 | 1 | `wal_level = replica` (A runs 18; the refusal for A was checked instead) |
| 16.16 | 19.0 | 355 | 0 | 4 | `inactive_since`, conflict counters and `idle_replication_slot_timeout` on A; `wal_level = replica` |

Every skipped check prints its reason in the job log and again in the summary
at the end of the log. The 318 checks of t00 to t13 passed on every supported
row, the same number as on `main` before this change (16.16, 318 passed). The
difference between the rows is t14.

Image ids (first 12 hex digits of the sha256): 15 `868b5ee21902`, 16
`ce8115080264`, 17 `97fb53376be3`, 18 `64c8b0d31e4a`, 19 `4ea94de574c1`; the
full values are in the "Pull the PostgreSQL images" step of each job.

What the suite shows per version:

- **Conflict rules** (t02 to t08, t14): the same outcome on 16, 17, 18, 19 and
  on the four mixed pairs. The randomized test (t08) converged in every job.
- **t09 baseline** (plain logical replication without pgduet): breaks the same
  way on every version. On 18 and 19 the log line is
  `conflict=insert_exists` instead of `duplicate key value violates unique constraint`.
- **Server conflict counters after pgduet resolved an update conflict, a delete
  against an update and an insert conflict** (t14, 18.7 and 19.0): on the node
  that deleted the row, `confl_update_missing = 1` (the peer's update of the
  deleted row, skipped by PostgreSQL: delete wins). Every other counter 0 on
  both nodes, `confl_insert_exists` included: the apply trigger had removed the
  losing row before the insert reached the index. So these counters do not
  count pgduet's conflicts; `pgduet.conflict_log` does.
- **Non-superuser setup** (t12, 59 checks): passes on every supported row.
- **Rebuilding a node** (t13, 11 checks): passes on every supported row,
  including the four pairs where node B runs a newer version than node A.
- **19 with `wal_level = replica`** (t14): `init`, writes on both nodes,
  `verify` and `teardown` pass; `effective_wal_level` is `logical` on both
  nodes once the slots exist. On every older version `init` refuses that
  setting and names the node.
- **Mixed pairs** (t14): `init --copy-schema` from the newer node is refused
  and changes nothing; `init` without it, with the table created on both
  nodes, works and the pair converges.

The apply worker retries when a local insert meets an incoming one (Known
limitations) happened on every version; t08 printed between 24 and 70 restarts
per node across the eight jobs.

## 7. Not measured

- The two-VM measurements ([benchmarks.md](benchmarks.md),
  [scenarios.md](scenarios.md): reboot, firewall partition, long partition,
  large transactions on real disks) were made on PostgreSQL 16 only. On 17, 18
  and 19 only the container suite has run.
- Performance on 17, 18 and 19. The cost figures in the README are from 16.
- `streaming = on` and `streaming = parallel`.
- `pg_upgrade` of a pgduet pair, `pg_createsubscriber`, slots with
  `failover = true` and a physical standby behind a node.
- `retain_dead_tuples`, sequence replication (19) and `publish_generated_columns`
  (18) together with pgduet; tables with generated columns in general.
- PostgreSQL 14 and older (the refusal on 15 was run; older versions take the
  same branch but were not started).
- A slot actually invalidated by `idle_replication_slot_timeout`: the warning
  was checked, the invalidation and the rebuild after it were not.
- Minor versions other than the ones in section 6, other operating systems, and
  managed PostgreSQL services.

## 8. Running the tests on a version

```sh
docker pull postgres:18                                   # the tests never pull
PGDUET_PG_VERSION=18 test/run.sh                          # both nodes on 18
PGDUET_PG_VERSION=16 PGDUET_PG_VERSION_B=17 test/run.sh   # node A on 16, node B on 17
```

`PGDUET_TEST_IMAGE` and `PGDUET_TEST_IMAGE_B` take full image names instead. In
a mixed run node A should be the older one: most tests create their tables on A
and call `init --copy-schema`. A check that cannot hold on the version under
test is printed as `SKIP` with the reason and listed again in the summary; on a
version pgduet refuses, only t14 runs.
