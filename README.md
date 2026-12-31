# pgduet

[한국어](README.ko.md) · [Illustrated drill](#reads-after-a-commit) · [Quick start](#quick-start) · [Monitoring and recovery](docs/operations.md) · [Load balancers](docs/routing.md) · [Wiki](https://github.com/fjvbn2003/pgduet/wiki) · [Contribute](CONTRIBUTING.md) · [Security](SECURITY.md) · [![CI](https://github.com/fjvbn2003/pgduet/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/fjvbn2003/pgduet/actions/workflows/ci.yml)

**Compare two PostgreSQL sites and resolve row conflicts after an outage.**
pgduet sets up bidirectional logical replication. Both sites can accept writes
while disconnected. It runs on PostgreSQL 16+ with Bash and SQL.

[A committed `v2` while B still returned `v1`](https://fjvbn2003.github.io/duet-lab/cases/pgduet.html). Default writers can overwrite each other’s work on the same row. For one application writer, [check both roles](docs/operations.md#one-application-writer) before routing writes. [Replay the outage](https://fjvbn2003.github.io/duet-lab/?engine=postgres).

## Read one row across a partition

On `main`, choose **Code → Download ZIP**. Open the extracted `pgduet-main` directory or the root of your clone.

In a [separate trial](test/results/two-guest.json), we cut the link between two VMs and wrote `v2` to A. Use Python 3.9+ to replay both reads of one PostgreSQL row at each step. This example never contacts a server or changes settings.

```sh
python3 -I -B test/replay.py
```

Expected output

```text
pgduet  recorded trial
connected  A=v1  B=v1  check passed
partitioned  A=v2  B=v1  b_unavailable
reconnected  A=v2  B=v2  check passed
```

B returned `v1` after A committed `v2`. The last line covers one row. Before routing writes, compare all affected rows and check where the app can still write.

### Reads after a commit

[![A reads v2 while B still returns v1 during the replication cut.](docs/recovery.svg)](https://fjvbn2003.github.io/duet-lab/flow.html?tool=pgduet&lang=en&step=1)

Here the app writes only to A. Route the next read to A if the session needs its own write immediately. The default pair also accepts writes on B. If both sites edited the same row, check the row and `pgduet.conflict_log` together.

[Interactive walkthrough](https://fjvbn2003.github.io/duet-lab/flow.html?tool=pgduet&lang=en&step=1) · [Watch the GIF](https://fjvbn2003.github.io/duet-lab/animations/pgduet.gif) · [Recovery checklist](https://github.com/fjvbn2003/duet-lab/wiki/Recovery-decisions)

## Before you deploy

> **Concurrent edits to one row can overwrite each other.**
> By default, each node accepts writes even when the link is down.
> Suppose A changes the shipping address and B changes the phone number on
> the same order. After replication catches up, one whole row survives.
> Compare the displaced row in `pgduet.conflict_log` with your application
> history. If every edit must survive, keep this configuration out of the
> order write path.

Status: experimental (0.1.0). Tested with PostgreSQL 16 to 19 in Docker (see
[PostgreSQL versions](docs/versions.md)), and with PostgreSQL 16 on two
Rocky Linux 9 VMs on separate machines ([benchmarks](docs/benchmarks.md),
[failure scenarios](docs/scenarios.md)). Released under the
[MIT No Attribution](LICENSE) license: use it for anything, no credit required.

## What it does

- Lets both nodes accept `INSERT`, `UPDATE` and `DELETE` on the same tables.
- Resolves every conflict the same way on both nodes, so after replication
  catches up the two nodes hold identical rows. Concurrent updates of a row,
  concurrent inserts of the same key, delete against update, delete and
  re-insert: replication keeps running and the nodes converge.
- Records every discarded write, with the losing row, in a local conflict log.
- Splits sequences (serial and identity columns): node 1 hands out odd
  numbers, node 2 even numbers.
- Provides a CLI for setup, status, verification (row counts and content
  hashes of every table on both nodes), DDL on both nodes, and teardown.

## What it does not do

- More than two nodes, synchronous replication, or any quorum.
- Merge concurrent changes. Resolution is per row: the newer row wins as a
  whole, even if the two sides changed different columns.
- Replicate DDL by itself (use `pgduet ddl`), TRUNCATE (refused), or changes
  of a primary key value (refused).
- Repair differences. `pgduet verify` reports them.

## When not to use it

- **Balances, counters, stock levels, anything where every write must count.**
  `UPDATE account SET balance = balance - 10` on both nodes during a partition
  becomes a single deduction. Use one primary and a standby. If every
  acknowledged transaction must reach the standby, plan for
  [synchronous replication](https://www.postgresql.org/docs/16/warm-standby.html#SYNCHRONOUS-REPLICATION)
  and blocked commits. Verify the commit setting in the application
  transaction. Require operator approval and external fencing before
  switching to the standby.
- Tables with UNIQUE constraints besides the primary key that both nodes write
  concurrently (see Known limitations).
- When you cannot keep the nodes' clocks in sync with NTP.

## Quick start

Use two disposable nodes with synthetic data and dedicated test credentials.
[Install and roll back](https://github.com/fjvbn2003/duet-lab/blob/main/docs/deployment.md) covers the verified client bundle. Rolling the client back does not undo database changes.

Requirements: PostgreSQL 16 or later on both nodes
([which versions](#postgresql-versions)) with `wal_level = logical`,
a superuser for setup, network access from each node to the other, and `psql`
(plus `pg_dump` for `--copy-schema`) where the CLI runs.

```sh
# postgresql.conf on both nodes (restart needed for wal_level)
#   wal_level = logical
#   max_slot_wal_keep_size = 10GB     # limit WAL held for an unreachable peer

export PGDUET_A_DSN="host=db-a dbname=app user=postgres"
export PGDUET_B_DSN="host=db-b dbname=app user=postgres"
# passwords go in ~/.pgpass, not on the command line

bin/pgduet init --tables orders,customers --copy-schema   # node A has the data; B gets the schema and a copy
#   or: bin/pgduet init --all --copy-schema
bin/pgduet status
bin/pgduet verify --wait 60 --require-table public.orders --require-table public.customers
bin/pgduet ddl "ALTER TABLE orders ADD COLUMN note text"
bin/pgduet conflicts --since '1 day'
bin/pgduet purge --dry-run --tombstones '7 days'
bin/pgduet upgrade --dry-run
```

`init` checks both nodes first (version, `wal_level`, privileges, free slots
and workers, existing subscriptions) and refuses to touch anything if a check
fails or a selected table has no primary key. Each managed table gets three
columns, `pgduet_ts`, `pgduet_node` and `pgduet_born`, and four triggers
([design notes](docs/design.md)).

List critical tables from a trusted application inventory. `--require-table`
checks each name and leaves the other managed tables in scope. Read the
[comparison rules](docs/operations.md#verify-the-expected-tables) and
[reproduction tests](test/results/verify-scope.md).

pgduet replicates only the tables it manages. If a migration tool creates a
table with its own connection, the table exists on both nodes but its rows stay
where they are written. `status` and `verify` name such tables. Run migrations
through `pgduet ddl`, or take the table over with `pgduet add-table`
([tables that are not managed](docs/operations.md#tables-that-are-not-managed)).

## Monitor an existing pair

Use `check` for periodic, read-only monitoring of WAL lag, slot health and subscription workers.
`status` attempts a real test write by default.

```sh
bin/pgduet check --json
bin/pgduet check --prometheus --max-lag-bytes 16777216
```

If only A takes orders, check grants on both nodes with
`bin/pgduet check --app-role orders_app --writer a --json`. Revoking write
access before a handoff can still leave an order waiting to commit.
[See when order 2 appeared](docs/drain.md).

After blocking new connections and revoking writes, use a [separate monitor](docs/operations.md#separate-monitoring-account)
to check for lingering app sessions and prepared transactions too.

```sh
bin/pgduet check --app-role orders_app --writer none --check-drain --json
```

A healthy check exits 0. A degraded check exits 1. The threshold above is an example.
A table that is not managed does not make `check` fail. Schedule
`verify --all-managed` if that has to raise an alarm.
Use `purge --dry-run` to preview retention counts. Keep tombstones longer than the longest plausible outage and catch-up combined.

Before updating an installed pair, review the [preflight and partial
commit procedure](docs/operations.md#upgrade-an-installed-pair). In a
[reproducible 9,000-row delete](test/results/tombstone-plan.md), the new lookup
reduced rows read by sequential scans from 40,900,500 to zero.

The [HAProxy example with `pgduet serve`](docs/routing.md) sends clients only to A.
A failed probe on either side closes the route. After recovery, an operator must
approve reopening it.

See the [operations guide](docs/operations.md) for metrics and recovery steps.
To try a partition on a disposable pair, run
`./duet-lab run postgres --report replay.html` in [Duet Lab](https://github.com/fjvbn2003/duet-lab).

## PostgreSQL versions

| PostgreSQL | Status | Notes |
|---|---|---|
| 19 | supported | `wal_level = replica` is enough from this version on |
| 18 | supported | pgduet pins `streaming = off` (the default became `parallel` in 18); `status` also shows the server's own conflict counters |
| 17 | supported | `status` also shows since when a slot is idle and why it was invalidated |
| 16 | supported | the oldest version that works: the first with `origin = none` |
| two different versions, both 16 or later | limited | for the time an upgrade takes; `--copy-schema` only from the older node to the newer one, with the newer version's `psql` and `pg_dump` |
| 15 and older | not supported | `init` refuses and changes nothing: without `origin = none` each node would send the other's changes back, and a publication row filter cannot replace it |

Checked on 2026-12-10 in GitHub Actions with the official `postgres` images
(15.20, 16.16, 17.12, 18.7, 19.0): 346 to 354 checks passed and none failed on
each of 16, 17, 18 and 19, and 353 to 358 on each of four mixed pairs (16 with
17, 17 with 18, 18 with 19, 16 with 19). On 15 the 23 checks of the refusal
passed. The measurements on two VMs and the cost figures below are from 16
only.

[docs/versions.md](docs/versions.md) has the differences between the versions
with their sources, the measurement on 15, the upgrade path and what was not
measured.

## Conflict rules

Every row carries a version `(pgduet_ts, pgduet_node)`. A local write stamps
`greatest(clock_timestamp(), previous pgduet_ts + 1 µs)`, so a write that has
seen another version is always newer than it, even on a node whose clock is
behind. Values supplied by the application for these columns are ignored.

| Conflict | Outcome on both nodes |
|---|---|
| Both nodes update the same row | the higher version wins, whole row; the other update is logged (`update_stale`) |
| Both nodes insert the same key | the higher version wins with all its columns (`insert_exists`) |
| One node deletes, the other updates the same row | the delete wins, even over a later update (`delete_over_update`) |
| A delete meets an insert of the key that is older than the delete | the insert is dropped (`insert_dead`) |
| A key is deleted and inserted again (a new incarnation) | the new row survives; changes aimed at the deleted incarnation are dropped (`update_dead`, `delete_stale`) |
| Truly concurrent writes and one clock is behind | the node with the slower clock loses; both nodes agree |

Deletes leave a tombstone (`pgduet.tombstone`) that replicates with the delete.
Details and the reasoning behind each rule: [docs/design.md](docs/design.md).

## Rebuilding a node

Use this procedure when B has lost its database or a replication slot has
been invalidated. **A is the source. You will replace the database on B.**
An order recorded only on B will be missing from the new copy.

1. Block writes to B and drain existing sessions. Check both server addresses
   and database names. Back up the remaining data and save the conflict log.
   If B can still send changes to A, let it catch up. Compare A with the writes
   your application acknowledged. Stop if any are missing or if you cannot tell
   which copy to keep.

   [Using HAProxy?](docs/routing.md#rebuild-a-node) Send `duet hold`.
   Stop application writes and block direct access too. Both `/writer`
   probes may return 503 during the rebuild. Leave the checks enabled.

2. If B is new, create an empty database on it. **Inspect both targets**
   while replication is still in place.

   ```sh
   bin/pgduet teardown --purge --dry-run
   ```

   Expect `ID 1` on an installed A and `ID 2` on an installed B. A fresh B
   may say `pgduet is absent`. This checks for pgduet only. Inspect the
   server address, database name and tables yourself. Every pgduet pair
   uses the same two IDs. Check where each subscription connects. If
   the preview flags an [unexpected slot or publication](docs/operations.md#when-the-subscription-points-to-another-slot), find out who
   uses it before making changes.

   The pgduet in [Duet Lab RC2](https://github.com/fjvbn2003/duet-lab/blob/v0.1.0-rc.2/clients.lock.json)
   also prints `0.1.0` but predates this check. If you get
   `unknown option --dry-run`, do not drop that flag and try again. Take
   the CLI and SQL from the same revision as these instructions and test
   them on an isolated pair first.

   Only proceed with operator approval after checking both targets.
   This removes subscriptions, pgduet columns and the conflict log.

   ```sh
   bin/pgduet teardown --yes --purge
   ```

   **If this fails, leave B intact.** The subscriptions may already be gone.
   A probe reading `pgduet.node` or `pgduet.managed` can delay the final schema
   removal. The command allows about five seconds for those locks. If it runs
   out of attempts, find out what the blocking session is doing.

   After a successful exit, run [this read-only query](sql/check-teardown.sql)
   in the target database on each node. Both rows must show `t` for `no_schema`,
   `no_subscription`, `no_publications` and `no_slot`. If `no_slot` is `f`,
   check whether another database on that server owns `pgduet_sub`. These
   results cannot tell you whether A has every order.

3. Recheck that A is the source. Empty **only the target database on B**,
   then copy the schema and data from A. If the original setup covered a
   subset of tables, use the same `--tables` list.

   ```sh
   bin/pgduet init --all --copy-schema
   ```

4. Pause application writes for the comparison. Run `bin/pgduet verify --wait 60 --fk`
   and compare the [acknowledged request IDs](docs/routing.md#two-successes-two-rows-which-order-is-missing) with each copy.
   Keep B isolated if anything differs. If [only A takes writes](docs/operations.md#one-application-writer),
   restore the monitoring grants without giving the application write access to B.

Measured on two VMs ([docs/scenarios.md](docs/scenarios.md)): steps 2 to 4
took 12 to 16 seconds for 400,000 rows with no other load (s3b). With 205,000
rows while node A kept taking about 1,300 writes per second, it took 140
seconds from wiping node B until both nodes were identical (s8).

## Known limitations

- **Lost writes during a partition**, as described at the top.
- **TRUNCATE** is refused on managed tables (it leaves no tombstones).
- **Primary key changes** are refused; delete and insert instead.
- **UNIQUE constraints other than the primary key**: if both nodes insert
  different rows that collide on such a constraint, the apply worker stops
  until a person deletes one of the rows and runs `pgduet.discard_key` on the
  stuck node. `pgduet status` and `verify` show it; `add-table` warns.
- **Foreign keys** are not checked when replicated changes are applied (a
  property of logical replication). A parent deleted on one node while the
  other inserts a child leaves an orphan on both; `pgduet verify --fk` finds it.
- **Increments do not add up** (`n = n + 1` on both nodes counts once).
- **Large values** (over about 2 kB, stored out of line) are rewritten on every
  update of their row; otherwise a conflict could leave the nodes different.
  This costs WAL and I/O (one test row with about 90 kB of large values wrote
  97 kB of WAL per update).
- **Tombstone retention** must exceed the longest time the nodes can be apart.
- **Apply retries.** When a local insert and an incoming insert of the same key
  meet at the same moment, the apply worker fails, restarts after
  `wal_retrieve_retry_interval` (default 5 s) and then resolves the conflict.
  The data converges, but replication pauses for that time.
- Tables need a primary key of a built-in scalar type or an enum. Partitioned
  tables, inheritance, unlogged tables and deferrable keys are refused.
- Sequences that are not owned by a column of a managed table are not split.
- DDL must go through `pgduet ddl`. If it fails on the second node the CLI
  exits with status 3 and the schemas differ until you fix them. Leave `BEGIN`,
  `COMMIT` and `ROLLBACK` out of the SQL. With them a part can stay in place
  after a failure, also on the first node.
- **Dropping a table that still receives writes stops replication.** Stop
  writing to it on both nodes and run `pgduet wait` before
  `pgduet ddl "DROP TABLE ..."` ([procedure](docs/operations.md#drop-a-managed-table)).
- **One pgduet setup per pair of servers.** The replication slot is called
  `pgduet_sub`, and slot names are unique per server, not per database, so a
  second database on the same two servers cannot be set up; `init` refuses
  while the slot exists.
- **An insert overtaken by the peer's delete disappears at the end of its
  statement.** If, while a local INSERT is under way, the peer's insert and
  delete of the same key arrive and are applied, the delete is newer than the
  local row's birth: the peer drops the insert, so this node drops it too and
  logs it (`insert_dead`, `discarded_local`). The client saw the INSERT
  succeed (docs/design.md, 7.13).
- Tested only with `READ COMMITTED`, on Linux containers (PostgreSQL 16 to 19)
  and on Rocky Linux 9 VMs (PostgreSQL 16 only); see
  [PostgreSQL versions](#postgresql-versions).

## Compared with other tools

Only facts confirmed in each project's own documentation or repository are
listed. "not confirmed" means the source we read did not say.

| | License | Needs a server extension | Conflict handling |
|---|---|---|---|
| **pgduet** | [MIT-0](LICENSE) | No (SQL, PL/pgSQL, bash) | Row-level last writer wins by `(timestamp, node)`, delete wins over update, tombstones; losers logged |
| [pgEdge Spock](https://github.com/pgEdge/spock) | PostgreSQL License | Yes (`shared_preload_libraries = 'spock'`, `CREATE EXTENSION`) | Configurable `spock.conflict_resolution`, e.g. `last_update_wins` using commit timestamps; an INSERT of an existing row is turned into an UPDATE by default |
| [AWS pgactive](https://github.com/aws/pgactive) | Apache-2.0 | Yes (a PostgreSQL extension) | Last-update-wins or a custom handler; an UPDATE that arrives after a DELETE is discarded; conflict history table ([AWS docs](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Appendix.PostgreSQL.CommonDBATasks.pgactive.actact.replication.html)) |
| [EDB Postgres Distributed](https://www.enterprisedb.com/docs/pgd/latest/) | Commercial, under an EDB subscription (our reading of EDB's licensing pages; the exact terms were not confirmed) | Yes (`bdr` in `shared_preload_libraries`) | Default `update_if_newer`, last update wins by commit timestamp |
| [Bucardo](https://bucardo.org/Bucardo/) | BSD | Not confirmed; changes are recorded by triggers and replicated by an external Perl daemon | A standard or custom conflict handler, set per table |
| [SymmetricDS](https://www.symmetricds.org/) | GPL v3 per the 3.16 branch README; the main branch shows AGPL v3 | No; captures changes with database triggers and runs as a separate Java service | Default detection `USE_CHANGED_DATA` with resolution `NEWER_WINS`; also `FALLBACK`, `IGNORE`, `MANUAL` |

## Measured cost

[Compare all three modes and download the results](test/results/paired-benchmark.md)
for Docker on arm64 and amd64 and two separate Rocky Linux hosts. The
test counts completed transactions and checks the replicated data.
The [six-order comparison](test/results/paired-benchmark.md#varying-the-order)
uses `BENCH_ORDER` to vary the mode order and [test/bench-series.sh](test/bench-series.sh)
to report the median and change within each order.
See also [large inserts after an upgrade](test/results/insert-plan.md)
and [what a matching pair can hide](test/results/verify-scope.md).

### Earlier container results

Workload: `pgbench -N` (simple update: one UPDATE of `pgbench_accounts`, one
SELECT, one INSERT into `pgbench_history` per transaction), scale 10, 8 clients,
4 threads, 30 seconds per run, all load on node A. `pgbench_history` got a
`bigserial` primary key in every mode so the three modes do the same work.
The first run of each round is a warm-up and is dropped; the table shows the
median of the remaining runs. Script: `test/bench.sh`.

| Mode | Round 1 TPS (3 runs) | Round 2 TPS (5 runs) | Both rounds TPS (8 runs) | Latency, both rounds | B caught up after the run |
|---|---|---|---|---|---|
| (a) no replication | 4701 (4070 to 4918) | 4184 (3587 to 4676) | 4282 | 1.86 ms | n/a |
| (b) built-in logical replication, both directions | 3832 (3454 to 3910) | 4551 (3815 to 5015) | 4139 | 1.93 ms | 0.3 s or less |
| (c) pgduet | 3721 (3268 to 4114) | 3950 (3285 to 4178) | 3836 | 2.08 ms | 0.3 s or less |

How to read it: on the pooled medians pgduet ran about 10% below no
replication and about 7% below plain logical replication. **The spread between
runs of the same mode (up to 1400 TPS) is larger than the differences between
modes**, and in round 2 plain replication even beat no replication, so treat
these as rough. After every pgduet round `pgduet verify` found both nodes
identical (1,000,000 accounts and every history row).

Large values cost much more. One node, 100 rows each holding a 22 kB
out-of-line text value, `UPDATE ... SET small = ...` of all 100 rows, three
runs each:

| | WAL per statement | Time per statement |
|---|---|---|
| table without pgduet | 16 to 19 kB | 1.1 to 1.5 ms |
| table managed by pgduet | 2.5 MB | 51 to 53 ms |

That is the price of rebuilding large values on every update
(docs/design.md, 7.4).

Environment: Apple M1 Max (10 cores, 64 GB) running macOS 26.5.2; Docker
Desktop 29.7.2 with a Linux VM of 10 CPUs and 7.7 GiB; image `postgres:16`
(PostgreSQL 16.16, Debian build); each container limited to 1 GB of memory
(`--memory 1g`); both containers on one host and one Docker bridge network,
so there is no real network latency; default PostgreSQL settings except
`wal_level = logical`, `max_slot_wal_keep_size = 1GB`,
`wal_retrieve_retry_interval = 1s`, `max_wal_senders = 12`,
`max_replication_slots = 12`. Another unrelated
PostgreSQL container was running on the same machine.

### On two VMs

Two KubeVirt VMs on two different physical machines, 2 vCPU and 4 GiB each,
Rocky Linux 9.8, PostgreSQL 16.16 from PGDG, ping median 0.685 ms. Each commit
waits for a disk flush of 4.9 ms (node 1) or 8.8 ms (node 2), which caps every
number here. Details, raw data and what was not measured:
[docs/benchmarks.md](docs/benchmarks.md).

The same `pgbench -N` workload as above (load on node 1 only, 8 clients, 6
runs per mode, the first dropped, median of 5):

| Mode | TPS, median (range) | Latency | Node 2 caught up after the run |
|---|---|---|---|
| (a) no replication | 1,362 (1,355 to 1,380) | 5.81 ms | n/a |
| (b) built-in logical replication, both directions | 1,348 (1,326 to 1,357) | 5.89 ms | 0.9 s |
| (c) pgduet | 1,242 (1,196 to 1,278) | 6.37 ms | 1.3 s |

Next to the containers:

| | Containers, one laptop | VMs, two machines |
|---|---|---|
| no replication | 4,282 TPS | 1,362 TPS |
| pgduet | 3,836 TPS (-10 %) | 1,242 TPS (-9 %) |
| spread between runs of one mode | up to 30 % | 2 to 7 % |

- **Load on both nodes at once** (`test/load.sh`, one-row UPDATEs, 4 to 32
  clients per node): pgduet ran 3 to 5 % below no replication and 2 to 6 %
  below plain logical replication on disjoint keys; with both nodes writing
  the same keys it was as fast as no replication. Replication backlog stayed
  under 3 MB and caught up within about 0.5 s; no transaction failed.
- **65 minutes, two 5-minute partitions** (`test/soak.sh`, 200 transactions
  per second per node on the same 20,000 keys): memory, disk and `pg_wal`
  stayed flat; WAL held for the peer grew to about 29 MiB per partition and
  fell back within a minute; tombstones grow until purged.
- **Failures** ([docs/scenarios.md](docs/scenarios.md)): PostgreSQL killed,
  VM rebooted, a 30-minute partition, a lost slot, mass conflicts, DDL under
  load, long and huge transactions, a 40-second clock skew and a wiped node.
  The surviving node always kept taking writes, both nodes kept taking writes
  in every partition, and every scenario ended with both nodes identical.

Not measured: larger data sets, fast-flushing disks, more than 2 vCPU, a
network slower than one data center. The cost figures above are from
PostgreSQL 16; on 17, 18 and 19 only the test suite has run
([docs/versions.md](docs/versions.md)), no benchmark.

## Tests

**Can a client still write while HAProxy is closed?** Yes, if it can reach
the database directly with a role that still has write access. In the
[two-VM order drill](test/results/ubuntu/approved-route.json) we ran PostgreSQL
16.16 and 19.0 separately. On each version the proxy turned away 175 test
connections while held. A direct insert on the authorized server still worked.
We rolled it back on each side. Both servers ended with orders 1, 2 and 3.
Check [the other ways into the database](docs/routing.md) before switching.

**What if we also revoke writes?** In a [separate experiment](docs/drain.md),
order 2 was already in an open transaction when we revoked writes. It committed
later. Both nodes rejected new attempts to insert order 3. See the open connections
at [all five checks](test/results/check-drain.json).

The [partition](test/results/ubuntu/two-guest.json) and
[rolling reboot](test/results/ubuntu/rolling-reboot.json) used a different
16.16 pair. Both servers returned the previous value after each guest restarted.
The PostgreSQL service unit was part of the test setup.

`test/run.sh` starts two `postgres:16` containers (it never pulls an image) and
runs the scenarios below. Each scenario ends by comparing a content hash of
every managed table on both nodes. `PGDUET_PG_VERSION=18 test/run.sh` uses
`postgres:18` instead, and `PGDUET_PG_VERSION_B` gives node B a different
version; a check that cannot hold on a version is reported as skipped with the
reason. CI runs the suite on every supported version and on four mixed pairs
([docs/versions.md](docs/versions.md)).

| Test | Scenario |
|---|---|
| t00 | init: precheck, refusal of keyless tables, schema and data copy, sequence split, application grants, partial upgrade handling, tables that are not managed, and the check whether one node takes writes |
| t01 | different rows on each node; no loop (tuple counters and WAL stay still when idle) |
| t02 | same row updated on both nodes while apart |
| t03 | same key inserted on both nodes while apart; apply worker never fails |
| t04 | delete against update |
| t04b | large (TOASTed) values in conflicts, large arrays of enums, floats and dates |
| t04c | a local insert racing a delete of the same key, local or from the peer; one transaction of 150,000 inserts and 75,000 deletes |
| t05 | deletes against inserts, re-insert after delete, incarnations, time zones and other output settings, purge |
| t06 | sequences: 4000 concurrent inserts, no duplicate id |
| t07 | one node's clock an hour behind |
| t08 | randomized load on both nodes over the same keys with a partition in the middle, several seeds |
| t09 | the same conflicts on plain logical replication, without pgduet (they diverge or stop) |
| t10 | refused and detected cases: key change, TRUNCATE, forged versions, privileges, unique and foreign-key conflicts |
| t11 | CLI: status, conflicts, injection attempts, ddl on one node only, dropped tables, upgrade, teardown, URI connection strings |
| t13 | rebuilding a node: node B loses its database, teardown drops the orphaned slot, init sets B up again from A |
| t14 | PostgreSQL versions: what `status` and the precheck read on 17, 18 and 19, `wal_level = replica` on 19, `--copy-schema` between two versions, the refusal on 15 and why a row filter does not help there |

Last full run (`RANDOM_RUNS=6 RANDOM_SECS=40 test/run.sh`): **318 checks
passed, 0 failed**. The randomized test converged in every run: 6 runs of 40 s
(seeds 1001 to 1006, 4 clients per node, 200 keys, about 60,000 to 90,000
transactions per node per run) and 5 more runs of 40 s with more contention
(seeds 2001 to 2005, 8 clients per node, 50 keys, about 117,000 to 149,000
transactions per node per run), each with a partition in the middle. With the
large-value fix switched off, the same test diverged in 2 of 2 runs.

During the randomized runs the apply worker failed and restarted 115 (A) and
132 (B) times in the first series and 66 to 68 times in the second, when a
local insert and an incoming insert of the same key met at the same moment
(the incoming insert hits the unique index and the worker retries). The tests
set `wal_retrieve_retry_interval = 1s`; with the default of 5 s each such retry
delays replication by about 5 s.

**Destructive test mode** requires two disposable database servers.
The tests can drop several databases and replication slots, change server
settings and interrupt traffic. Some [fault scenarios](docs/scenarios.md)
can reboot or rebuild a host. Set `PGDUET_MODE=dsn PGDUET_TEST_DISPOSABLE=yes`
only for that test command after checking the hosts and backups. See `test/lib.sh`.
This acknowledgement applies only to scripts in `test/`.

Earlier tests used a disabled subscription and a firewall rule
(`PGDUET_PARTITION=firewall`) on the two VMs under "Measured cost". Both ways passed **277 checks, 0
failed** (`RANDOM_RUNS=6 RANDOM_SECS=40 SKEW_RUNS=10`; t12 needs Docker and
was skipped); the randomized test converged in all 6 runs of each (about
33,000 transactions on node 1 and 11,000 on node 2 per run). The container
counts above are from before the changes the VM runs led to (the 7.13 fix,
the subscription connect timeout).

Scripts that only run against two real servers:

| Script | What it does |
|---|---|
| `test/bench.sh` | `pgbench -N` on node A with no replication, plain logical replication and pgduet |
| `test/load.sh` | load on both nodes at once: 4 to 32 clients, two write mixes, TPS, latency percentiles, replication lag |
| `test/soak.sh` | a long run (65 minutes by default) with two partitions, recording memory, disk, WAL and tombstones each minute |
| `test/scenarios.sh` | failures: PostgreSQL killed, machine rebooted, long partitions, lost slot, mass conflicts, DDL under load, big and long transactions, clock skew, a wiped node ([docs/scenarios.md](docs/scenarios.md)) |

## Running without root

pgduet runs without a database superuser and without root on the host or in
the containers. Details and sources: [docs/unprivileged.md](docs/unprivileged.md).

**Database role.** A superuser runs [`sql/grants.sql`](sql/grants.sql) once on
each node; after that a role that is not a superuser can do everything,
`init` through `teardown`. The role needs:

- `LOGIN` and `REPLICATION` (the peer logs in with it to stream changes),
- the privileges of `pg_create_subscription` and `CREATE` on the database,
- ownership of the managed tables (or membership in the role that owns them).

`pgduet init` checks this first and, if something is missing, prints the exact
`GRANT`, `ALTER ROLE` or `ALTER TABLE ... OWNER TO` to run and changes nothing.
PostgreSQL 16 requires a subscription owned by a non-superuser to carry its
password **inside the connection string**, so `PGDUET_A_PEER_DSN` and
`PGDUET_B_PEER_DSN` must contain `password=...` (keep them in a `pgduet.conf`
only you can read) and the peer must authenticate that connection by password
(`scram-sha-256`, not `trust`). Still for a superuser: server settings such as
`wal_level`, `pg_hba.conf`, creating the role, and password-less certificate
authentication between the nodes.

**Containers.** The servers run as the image's `postgres` user (UID 999) with
`--cap-drop ALL` and `no-new-privileges`, data in named volumes, ports above
1024. The CLI needs no root either; it can run in a throwaway container from
the same image, which already has `psql`.

- [examples/compose](examples/compose/): Docker Compose, rootless Docker
  included; both nodes on one host, or one node per host. Tested with Docker.
- [examples/podman](examples/podman/): rootless Podman with Quadlet (systemd
  user units) and the rootless pitfalls (UID mapping, `:z`/`:U`, ports below
  1024, `loginctl enable-linger`, container networking). Not yet run on Podman;
  [VERIFY.md](examples/podman/VERIFY.md) is the procedure.

`test/t12_unprivileged.sh` runs the whole cycle this way (UID 999, no
capabilities, a role that is not a superuser).

## Security

See [SECURITY.md](SECURITY.md). In short: identifiers reach SQL through
`format('%I')`, values through `%L` or psql variables; application roles cannot
forge versions or tombstones; the conflict log keeps full row images and is not
replicated.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

## Related

Two service nodes. No automatic promotion. Check the old writer is isolated before changing who can write.

[Two-VM trial](test/results/operations.md) · [Application writer handoff](test/results/application-writer.md)

[Restore drill](https://fjvbn2003.github.io/duet-lab/recovery.html?engine=postgres) · [Compare alternatives](https://fjvbn2003.github.io/duet-lab/compare.html?tool=pgduet&lang=en) · [Tool guide](https://fjvbn2003.github.io/duet-lab/tools.html?tool=pgduet&lang=en) · [12 recovery cases](https://fjvbn2003.github.io/duet-lab/cases/)

Two-node tools in the same series: [mariaduet](https://github.com/fjvbn2003/mariaduet) (MariaDB) · [valkeyduet](https://github.com/fjvbn2003/valkeyduet) (Valkey) · [clickduet](https://github.com/fjvbn2003/clickduet) (ClickHouse) · [etcdduet](https://github.com/fjvbn2003/etcdduet) (etcd) · [weedduet](https://github.com/fjvbn2003/weedduet) (SeaweedFS) · [sqliteduet](https://github.com/fjvbn2003/sqliteduet) (SQLite) · [couchduet](https://github.com/fjvbn2003/couchduet) (CouchDB) · [natsduet](https://github.com/fjvbn2003/natsduet) (NATS JetStream) · [s3duet](https://github.com/fjvbn2003/s3duet) (S3) · [ociduet](https://github.com/fjvbn2003/ociduet) (OCI images) · [gitduet](https://github.com/fjvbn2003/gitduet) (Git). [Duet Lab](https://github.com/fjvbn2003/duet-lab) compares them and ships the offline kit.

[Report a problem or share a trial](https://github.com/fjvbn2003/pgduet/issues/new/choose) · [Branches](BRANCHING.md) · [Security](SECURITY.md)
