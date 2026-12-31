# pgduet design

This document records what pgduet does, why each piece exists, which
alternatives were dropped, and which holes the scenario tests found. The tests
named here live in `test/`.

## 1. Goal and non-goals

Two PostgreSQL servers (16 or later, see [versions.md](versions.md)) both accept writes to the same tables.
After every network partition and every burst of concurrent writes, the two
nodes must end up holding **exactly the same rows**, and replication must not
stop on an ordinary conflict.

Non-goals: more than two nodes, synchronous or quorum writes, preserving every
write. Two nodes cannot form a majority, so when both sides change the same row
while apart, one change is discarded (and recorded in the conflict log). Data in
which every write must survive (money balances, stock counts, anything built
from increments) does not belong on an active-active pair; use a primary with a
standby.

Constraints chosen up front: no extension, no daemon. Only built-in logical
replication, PL/pgSQL and a bash CLI. That keeps pgduet installable on managed
PostgreSQL services that allow logical replication but not custom extensions
(not verified on any particular service).

## 2. Moving parts

| Piece | Where | Purpose |
|---|---|---|
| `pgduet_pub` | each node | publishes the managed tables; `publish = 'insert, update, delete'` (no TRUNCATE) |
| `pgduet_pub_meta` | each node | publishes `pgduet.tombstone` and `pgduet.heartbeat (node, seq, ts)`, inserts only |
| `pgduet_sub` | each node | subscribes to the other node's two publications with `origin = none`, so changes that arrived from the peer are never sent back, and with `streaming = off` spelled out (its default differs by version, [versions.md](versions.md)). Its connection string is the peer DSN plus `connect_timeout=10` and TCP keepalives unless the DSN sets them. A worker can still wait on a TCP connection for longer than ten seconds ([scenario s2](scenarios.md#notes-per-scenario)) |
| `pgduet_ts`, `pgduet_node`, `pgduet_born` | each managed table | the row's version and the birth time of its incarnation |
| `zzz_pgduet_local` | each managed table | BEFORE INSERT/UPDATE/DELETE, fires for local writes only |
| `zzz_pgduet_apply` | each managed table | BEFORE INSERT/UPDATE/DELETE, `ENABLE REPLICA`, fires only in the apply worker |
| `zzz_pgduet_born_check` | each managed table | AFTER INSERT, local writes only: drops a new row that a delete arriving by replication already overtook (7.13) |
| `pgduet_no_truncate` | each managed table | refuses TRUNCATE |
| `pgduet.tombstone` | each node | one row per DELETE: table, key as jsonb, time, node |
| `pgduet.conflict_log` | each node, never replicated | every discarded write, with the losing row image |
| `pgduet.heartbeat` | each node | lets `pgduet wait` / `verify --wait` know the peer has applied everything up to a point |

The triggers are named `zzz_*` so they run after user BEFORE triggers: the
stamp is final, and a tombstone is written only for a delete no other trigger
cancelled. They are generated per table (`pgduet.refresh_table`) with the key
columns spelled out, because PL/pgSQL cannot address columns by a runtime name
without dynamic SQL on every row.

## 3. Versions

A row's version is `(pgduet_ts, pgduet_node)`, compared lexicographically;
the node number breaks ties so two different writes never compare equal.

The local trigger stamps every INSERT and UPDATE with

    pgduet_ts = greatest(clock_timestamp(), OLD.pgduet_ts + 1 µs)

and ignores any value the writer supplied (t10). The `greatest` makes a write
that has *seen* another version always newer than it, even when the local clock
is behind (t07a). This is a per-row hybrid logical clock: causality is
respected for every row a node has seen; only truly concurrent writes (neither
saw the other) are ordered by wall clock, and there a node whose clock is
behind loses (t07d). That is consistent on both nodes, but not "last in real
time".

### Why a third column, `pgduet_born`

The planned design had two columns. Test t05(c) found a hole in it:

1. Node A deletes key 2 (tombstone at t1) and inserts it again at t2, a new
   *incarnation*.
2. Node B, apart, updates the old key 2 at t3, later than t2.
3. On A, B's update arrives, compares t3 > t2 and overwrites the new
   incarnation with data of the deleted one.
4. On B, A's delete removes B's row (a delete wins over updates of the row it
   deleted) and A's insert arrives and is applied. B holds A's new row, A holds
   B's stale update: the nodes differ.

The fix records the birth time of each incarnation (`pgduet_born`, set on
INSERT, kept on UPDATE). An incoming UPDATE whose `pgduet_born` differs from
the stored row's belongs to another incarnation; if a tombstone at or after its
birth exists, the incarnation it belongs to is dead and the update is dropped
(`update_dead`). A tombstone kills every incarnation born at or before it.

## 4. Conflict rules

| Incoming change | Local state | Result | Logged as |
|---|---|---|---|
| INSERT | key absent, no tombstone at/after its birth | applied | |
| INSERT | key absent, tombstone at/after its birth | dropped: it was deleted elsewhere | `insert_dead` |
| INSERT | key present, incoming version higher | local row replaced by the incoming one, all columns | `insert_exists / applied_remote` (local row kept in log) |
| INSERT | key present, incoming version lower | dropped | `insert_exists / kept_local` |
| UPDATE | same incarnation, incoming version higher | applied, whole row | |
| UPDATE | same incarnation, incoming version lower | dropped | `update_stale` |
| UPDATE | other incarnation, which a tombstone has killed | dropped | `update_dead` |
| UPDATE | key absent | skipped by PostgreSQL (the delete wins) | not logged by pgduet |
| DELETE | row born at/before the tombstone | deleted, even if the local row was updated after the delete | `delete_over_update` if it was |
| DELETE | row born after the tombstone (a newer incarnation) | kept | `delete_stale` |

Resolution is per row, not per column: when A changes column x and B later
changes column y of the same row, B's whole row wins and A's x is lost (t02 row 4).

A delete beats any concurrent update of the same incarnation regardless of
time. The other choice (an update newer than the delete resurrects the row)
needs the full row to travel with the update, which logical replication does
not guarantee (TOAST, see 7.4), and it would make a delete unreliable.

## 5. Deletes and tombstones

The local BEFORE DELETE trigger inserts the tombstone first, in the same
transaction, so the peer applies the tombstone before the row delete. Tombstones
are insert-only on the wire, so two nodes deleting the same key never collide.

New local inserts must outlive every known tombstone of their key: if the local
clock says otherwise, `pgduet_born` is pushed to just after the newest
tombstone (t07b, a node with a slow clock re-inserting a key).

`pgduet.purge_tombstones(retention)` deletes old tombstones on one node
(`pgduet purge` does both and refuses unless both directions are caught up).
**The retention must exceed the longest time the nodes can be apart.** A
tombstone purged too early can no longer stop a stale insert, and a deleted row
can come back on one node only.

The tombstone key is the primary key as jsonb. A `timestamptz` key is rendered
in UTC, because the apply worker and a client session may run with different
`TimeZone` settings (t05g found a mismatch before this). The generated trigger
functions also pin `TimeZone`, `DateStyle`, `IntervalStyle`,
`extra_float_digits` and `bytea_output`, so no other key type follows the
session either (7.14). Key types are limited
to built-in scalar types and enums (no float, json, arrays, composite or
extension types) so that the jsonb form is exact and comparable inside
functions whose `search_path` is pinned.

## 6. Sequences, DDL, initial copy

**Sequences** owned by a managed table (serial and identity) are switched to
`INCREMENT BY 2`; node 1 hands out odd numbers, node 2 even ones, both starting
above the larger of the two nodes' current maximum (t06). Sequences not owned
by a column are not touched.

**DDL** is not replicated by logical replication. `pgduet ddl` runs the same SQL
on A, then on B, with `psql -1` on each node. Only plain SQL without its own
transaction control fits that contract. `psql` exit 3 indicates a script
error with `ON_ERROR_STOP`. A client or connection failure gives less
information. Transaction tags can reveal an earlier commit, rollback or
prepare. On a failed script a backslash alone is enough to withhold a
rollback claim.

A clean `psql` exit can also leave pending work. For example, a file can
end in `PREPARE TRANSACTION`. To tell rows from command tags, `ddl` asks
`psql` to put borders around query results. A row whose value happens to be
`ROLLBACK` is then just data. After the SQL, `\qecho` writes a completion line
to the same channel as the results. The line must occur once, at the end,
with quiet mode off, error stopping enabled and no recorded SQL error.
An early `\q` skips it and `\o` can redirect it. An explicit rollback or
prepare tag still stops the run even with the completion line.

These checks catch common mistakes in trusted migrations. They cannot
validate arbitrary `psql` programs. A script can change the settings,
switch databases or forge output. Send plain SQL, keep control of the
transactions in `pgduet` and check both schemas after an interruption.

`pgduet ddl` exits 3 on an uncertain outcome on A or a failure on B (t11).
If both nodes accept the SQL it refreshes triggers and registers new tables
with a primary key. If trigger regeneration fails, it exits 1 and says
so. A managed table that the SQL dropped is removed from `pgduet.managed` along
with its generated functions (7.16). Between the two steps,
changes to an altered table cannot be applied on the node that does not have the
new column yet; its apply worker retries until the DDL arrives.

**Initial copy.** If only one node has data, the empty node subscribes first with
`copy_data = true`; when every table is ready the node with data subscribes
with `copy_data = false`. Rows that already exist carry version
`(2000-01-01, node 0)` from the column default, which costs no table rewrite.
With data on both sides `init` refuses unless `--assume-synced` is given. That
option copies nothing, so it refuses a table that has rows on one node only.

## 7. Holes found and how they were handled

| # | Found by | Hole | Handling |
|---|---|---|---|
| 7.1 | t05(c) | An update of a deleted incarnation, made later in time, overwrote the new incarnation on one node | `pgduet_born`; incoming updates of a dead incarnation are dropped |
| 7.2 | t07(b) | A node with a slow clock re-inserted a deleted key; its row was older than the tombstone and was dropped on the other node only | local INSERT pushes `pgduet_born` past the newest tombstone of the key |
| 7.3 | t05(g) | A `timestamptz` key produced different tombstone keys under different `TimeZone` settings | keys rendered in UTC |
| 7.4 | t04b, t08 | **TOAST.** An UPDATE that leaves an out-of-line value unchanged does not send it; the receiver keeps its own copy. If that copy came from the losing side of a conflict, the nodes differ for good. Without the fix the randomized test diverged in 2 of 2 runs. | The local UPDATE trigger replaces each large (over 1800 bytes) varlena value with a detached copy (`(ARRAY[v])[1]`; array columns via their text form), so PostgreSQL stores and logs it again. A plain cast does not work: `text::text` keeps the TOAST pointer. **Cost:** every update of such a row rewrites its large values; one update of a row with about 90 kB of large values wrote 97 kB of WAL in t04b; updating a small column of 100 rows with a 22 kB value each wrote 2.5 MB of WAL in 52 ms, against 17 kB in 1.4 ms without pgduet. |
| 7.5 | t03 | An incoming INSERT of an existing key stops plain logical replication for good (t09) | the apply trigger compares versions; when the incoming row wins, the local row is deleted (with a bypass flag so it leaves no tombstone) and the insert proceeds with every column |
| 7.6 | review | An incoming INSERT could read the tombstones before a concurrent local DELETE of the key committed | the apply trigger locks the existing row (`FOR UPDATE`) first, then reads the tombstones with a fresh snapshot |
| 7.7 | t06 | Sequence values already handed out on either side could repeat | the new start is above the maximum of both nodes' sequence and column values |
| 7.8 | t10 | Writers could forge versions or tombstones | version columns are always overwritten; the trigger functions are SECURITY DEFINER with a pinned `search_path`; application roles have no access to the `pgduet` schema |
| 7.9 | t10, t11 | `pgduet status` failed with "malformed array literal" exactly when it had a warning to show (an untyped literal appended to `text[]`) | literals cast to `text` |
| 7.10 | t11 | `teardown --purge` after a plain `teardown` left the `pgduet_*` columns behind, because the plain teardown forgot which tables had been managed | a plain teardown keeps the table list |
| 7.11 | t10 | The CLI exited with 3 (reserved for "ddl applied on one node only") whenever psql reported an SQL error | psql failures map to exit status 1 |
| 7.12 | t09 (test bug) | A wait helper evaluated its condition once instead of polling | rewritten as a function |
| 7.13 | t07(e), about 1 run in 10; t04c every time | **Insert stamped before a delete of the same key commits.** The local INSERT trigger takes the birth time, then the row reaches the unique index. A delete of the key that commits in between (another local session, or the peer's delete applied here) leaves a tombstone newer than the row's birth. This node keeps the row; the other node drops the insert as `insert_dead`. One key stayed on one node only. Earlier versions of this document described the cross-node variant as not found; it needs no long transaction, only two writers on one key within a few milliseconds. | Two parts, neither of which holds a lock per new key. (1) Before stamping, the local INSERT trigger takes `FOR KEY SHARE` on any row that already holds the key. If another session is deleting that row, the insert waits for it, then reads the clock and the tombstones with a fresh snapshot, so the new row is born after that tombstone; a live row stays locked against deletion until the inserting transaction ends (the insert then meets it in the unique index, as without pgduet). This is a row lock, kept in the row itself, not in shared memory. (2) A row that was inserted and deleted by replication while the local insert was on its way to the index cannot be seen by (1). An AFTER INSERT trigger (`zzz_pgduet_born_check`) therefore looks at the tombstones once more: by then any earlier delete of the key has committed (the insert waited for it in the unique index) and any later one waits for this transaction and goes through the apply trigger. If a tombstone at or after the row's birth is found, the row has already lost on the other node by the conflict rules, so it is deleted here too and logged as `insert_dead` / `discarded_local` with the full row. t04c (a) and (b) fail without these and pass with them. **First attempt, withdrawn:** a per-key advisory lock held to commit by inserts, deletes and incoming tombstones. It closed the race, but a transaction inserting or deleting many rows took one lock per row and failed with "out of shared memory" (100,000 rows with default settings; found on two VMs, scenarios s4 and s6). t04c (c) now runs a 150,000-row insert and a 75,000-row delete in single transactions. **Cost:** one extra index lookup and one AFTER trigger per inserted row. An `INSERT ... ON CONFLICT DO NOTHING` that meets an existing row keeps it locked against deletion until the transaction ends. In the cross-node race the inserting session sees its INSERT succeed, but the row is gone when the transaction ends (same outcome as on the other node). Isolation levels above READ COMMITTED take their snapshot before the wait and are not covered. |
| 7.14 | review, t05(i) | Tombstone keys of type `bytea`, `interval` or a domain over `timestamptz` were written in the format of the client session (`bytea_output`, `IntervalStyle`, `TimeZone`). The apply worker looked for another text, found no tombstone and let an old delete remove the row that was inserted after it, on one node only and without a log entry. | The generated functions pin the output settings that `verify` uses. The keys of a session with default settings and `TimeZone` UTC do not change; a tombstone written earlier in another form no longer matches, hence the upgrade with both nodes caught up. **Cost:** five more settings to enter and leave per trigger call. 50,000 rows in one statement, 7 paired runs, `postgres:16` in Docker on a laptop busy with other work, medians without and with them: UPDATE 277 and 343 ms, DELETE 541 and 623 ms, INSERT (two triggers) 1247 and 1501 ms. That is 1.3 to 1.6 µs per row for UPDATE and DELETE and about 5 µs for INSERT; the INSERT figures are rough, four of the 14 runs stalled for 4 to 23 s with and without the settings. |
| 7.15 | review, t04b(d) | The rebuilt copy of a large array (7.4) goes through its text form. For an enum or another type outside `pg_catalog` the generated cast named the type without its schema and the UPDATE failed; a session with `extra_float_digits = 0` rounded float arrays, and `DateStyle = 'SQL, YMD'` made the cast of a date array fail. | `refresh_table` runs with the same `search_path` as the code it generates, so the type is named with its schema; the settings of 7.14 make the text form exact |
| 7.16 | review, t11 | `DROP TABLE` of a managed table left its OID in `pgduet.managed`. Regeneration, `upgrade`, `verify` and `teardown` then failed for the whole pair. | `pgduet.forget_dropped()` removes such rows and the generated functions; `init`, `ddl`, `upgrade` and `teardown` call it first. Only the OID is known by then, so a table created again under the same name cannot be recognised: `ddl` and `upgrade` list the unmanaged tables instead |

## 8. Alternatives considered and dropped

- **Commit timestamps** (`track_commit_timestamp`) as the version. The apply
  trigger runs before commit and has no access to the remote commit time per
  row in PL/pgSQL, and a row-level stamp gives the same ordering for our
  purpose without a server setting that needs a restart.
- **Soft delete** (a `deleted` flag instead of a tombstone table). Every
  application query would need to filter it, and unique constraints would see
  the dead rows. A separate insert-only table keeps the user's tables clean.
- **Versions in a side table.** One more write and one more lookup per change,
  and a second place that can disagree with the row. The columns live in the
  row so a row and its version always travel in the same change.
- **UPDATE instead of DELETE + INSERT** when an incoming insert wins. It would
  need a generated column list per table and still miss columns added later;
  deleting the local row and letting the incoming insert through carries every
  column as sent.
- **Replicating TRUNCATE.** A TRUNCATE leaves no tombstones, so rows written
  concurrently on the other node would survive on one side only. It is refused.
- **Per-column merge.** Needs either a version per column (wide rows, more
  write cost) or the full old row on the wire. Row-level last-writer-wins is
  documented instead.
- **A daemon that watches and repairs.** Rejected by the no-daemon constraint;
  `pgduet verify --diff` reports differences instead of repairing them.
  `pgduet serve` (section 10) runs all the time but only reads. Replication and
  every other command work without it.

## 9. Known limitations

- Two nodes only; no quorum. Concurrent writes to the same row: one is lost
  (logged in `pgduet.conflict_log`).
- TRUNCATE is refused on managed tables.
- Changing a primary key value is refused (DELETE and INSERT instead).
- UNIQUE or exclusion constraints other than the primary key: a concurrent
  collision stops the apply worker until a person removes one row and calls
  `pgduet.discard_key` (t10). `add-table` warns.
- Foreign keys are not checked while replicated changes are applied (that is
  how logical replication works). A parent deleted on one node while the other
  adds a child leaves an orphan on both nodes; `pgduet verify --fk` finds it
  (t10).
- Increments are not merged: `n = n + 1` on both nodes counts once.
- Tables need a primary key of a supported type; partitioned tables,
  inheritance, unlogged tables and DEFERRABLE keys are refused.
- Large values are rewritten on every update of their row (7.4).
- Tombstones must outlive the longest partition (`pgduet purge` retention).
- A local insert and an incoming insert of the same key that meet at the same
  moment make the apply worker fail on the unique index and retry after
  `wal_retrieve_retry_interval` (t08 saw 66 to 132 such retries per series).
- Sequences not owned by a managed column are not split.
- A node whose clock runs behind loses concurrent conflicts; keep NTP running.
- DDL goes through `pgduet ddl` only; a failure on the second node leaves the
  schemas different until fixed by hand.
- A change to a table that the receiving node has already dropped stops its
  apply worker. Stop writes to the table and run `pgduet wait` before the drop
  ([operations](operations.md#drop-a-managed-table)).
- Only tested with `READ COMMITTED`. PostgreSQL 16 to 19 in containers; the
  two-VM scenarios on 16 only ([versions.md](versions.md)).

## 10. Health checks for a load balancer

`pgduet serve` answers HTTP checks about one node ([routing.md](routing.md)).

**What the balancer is told.** `/writer` depends only on what is true on the node
itself. A pair in which replication is broken still has two servers that accept
writes. Both see the fault, so taking a node out for it would take both out. Lag,
a missing slot or a stopped worker therefore appear only under `/health`. The
exceptions are a node without a subscription and a node with a table still being
copied: its database answers, but its data is missing or incomplete. Both states
occur during a rebuild.

**No waiting for a returning node.** `/writer` does not hold a node back until it
has caught up. That would need the peer's answer, and after a power loss at both
sites each node would wait for the other one, for good if replication is broken.
The [HAProxy example](routing.md#haproxy) also checks replication on both
nodes. A failed check closes the route until both servers are healthy and an
operator approves the selected destination. The earlier stick table belongs
to the [automatic routing experiment](../test/routing-automatic.md).

**Why a Python file.** bash cannot listen on a port. A one-line loop around `nc`
depends on which of several incompatible `nc` programs is installed, serves one
connection at a time and has no time limit. systemd socket activation would start
one database session per request, and it is not available everywhere. A server in
the Python standard library needs no package that is not on a current Linux server.
`lib/serve.py` contains no SQL. It runs `pgduet check --node` and `pgduet check`, so
the rules stay in one place and a person can run the same check by hand. Without
Python every other command works as before.
