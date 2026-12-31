# Operating pgduet

[Rolling reboot on two guests](../test/results/operations.md#rolling-reboot) · [Observations](../test/results/rolling-reboot.json) · [Application role observations](../test/results/application-writer.md)

[한국어](operations.ko.md) · [Quick start](../README.md#quick-start) · [Security](../SECURITY.md)

## Is replication healthy?

Set `PGDUET_A_DSN` and `PGDUET_B_DSN` as in the quick start or put `--config /path/to/pgduet.conf` before `check`. Use a trusted configuration and a protected password file.

```sh
bin/pgduet check --json --timeout 5
bin/pgduet check --prometheus --max-lag-bytes 16777216
```

Use [`pgduet serve` with HAProxy](routing.md#haproxy) to check both the
selected writer and replication. Both databases may take writes after
a cut. The sample route closes on a failed check and waits for approval.

`check` reads existing state. Use `status` when an actual test write is acceptable. Run `verify` separately to compare data. It can be expensive. Plan for a quiet interval.

| Signal | Interpretation |
| --- | --- |
| Exit 0 | The probe passed with the chosen threshold. |
| Exit 1 | Inspect the fault list. A valid degraded report is useful monitoring data. |
| Other exit, missing or invalid report | Treat monitoring as failed and inspect the configuration, permissions and runtime. |
| JSON schema 1 | `tool`, `healthy`, `nodes` (`a`, `b`), `reasons` and numeric `metrics`. Missing measurements are unknown. |
| Prometheus | `duet_healthy{tool="pgduet"}` is 1 or 0. `duet_node_up` records probe responses. `duet_fault` appears only for active reasons. Tool measurements start with `duet_pgduet_`. |

The threshold above is an example. `--timeout` accepts 1 to 999 seconds per probe, default 5. Use a separate deadline for the whole command. A missing response can also mean that the probe lacks access.

Both node identities, the two expected publications, the subscription configuration, a running apply worker, tables in the ready state and an active slot with usable WAL must be visible. A connection to A in both DSNs fails the identity check.

- `lag_bytes` is the larger gap between current WAL and confirmed flush on the two outgoing slots. WAL includes other activity on the server. This is an estimate of transport progress.
- `retained_wal_bytes` uses the restart LSN instead. Also monitor free disk space and slot invalidation. Neither value predicts an exact recovery point.
- There is no default byte ceiling. Choose a threshold using normal WAL volume and the disk available during an outage.

The timeout sets `PGCONNECT_TIMEOUT` for the client and `statement_timeout` for the catalog query. An explicit DSN option can take precedence. If `PGDUET_PSQL` wraps a container command, forward the environment to the client. A subscription worker establishing its own connection can still wait for the kernel. In a PostgreSQL 16 Docker partition trial, we saw `LibPQWalReceiverConnect` for over 90 seconds despite the subscription's `connect_timeout=10`.

The probe checks publication membership and operation flags, and requires the four managed triggers per table to be enabled in their intended modes. It does not parse trigger bodies. A user without catalog visibility may see `*_unavailable` even when the database is online.

### Separate monitoring account

After setup, grant access to the two metadata tables on each database. Have a database administrator grant this group role to a dedicated login that can connect to the application database. Keep the setup account out of the scheduler.

```sql
CREATE ROLE pgduet_probe NOLOGIN;
GRANT USAGE ON SCHEMA pgduet TO pgduet_probe;
GRANT SELECT ON pgduet.node, pgduet.managed TO pgduet_probe;
```

The Docker tests run the probe under this role and confirm it cannot read the fixture's application rows or write a heartbeat. Check inherited privileges and catalog access in your environment. Use separate credentials for migrations, `verify` and `status`.

## One application writer

For an application which must write on just one side, use a dedicated
login on both databases. Keep the replication and administration
credentials out of the application. Run this read-only check with the
monitoring account described above.

```sh
bin/pgduet check --app-role orders_app --writer a --json
bin/pgduet check --app-role orders_app --writer none --check-drain --json
bin/pgduet check --app-role orders_app --writer b --prometheus
```

These are checks for three **different stages** of a planned handoff.
They never change grants, route clients or promote a node. A load balancer can
follow the grants with [`pgduet serve --app-role`](routing.md#one-application-writer).

1. Verify the initial grants and replication health. Stop writers and
   drain open transactions and pooled sessions. Isolate any other access.
2. Revoke the app's write access on A. Test write refusals on both nodes
   with the actual app login, then close those test connections. `--writer none`
   checks grants. [Add `--check-drain`](drain.md) to check for remaining
   sessions and prepared transactions. Wait for replication, run
   `verify --wait 60 --fk` and reconcile acknowledged orders with both copies.
3. Grant the minimum required rights on B after operator review. Check
   `--writer b`, test a rollback-only write as the application on both sides
   and reopen only the B route. Recheck after migrations and role changes.

Both endpoints must respond and have the expected node IDs and matching,
nonempty managed table lists. The login must exist and be enabled on both
nodes. On the designated side it must have schema usage and at least one
effective INSERT, UPDATE or DELETE grant on every managed table. On the
other side any such grant fails, including through PUBLIC, columns,
inheritance and `SET ROLE`. `none` applies this last rule to both nodes.
Both sides reject superuser, replication, role or database creation,
BYPASSRLS, global data writing, table ownership, schema creation, TRIGGER
or TRUNCATE powers. Check the [PostgreSQL privilege functions](https://www.postgresql.org/docs/16/functions-info.html#FUNCTIONS-INFO-ACCESS-TABLE)
and [role membership](https://www.postgresql.org/docs/16/role-membership.html)
when investigating a failed audit.

The JSON `reasons` list and Prometheus fault labels identify each side
with `a_` or `b_` and one of `role_unavailable`, `grant_check`,
`unsafe_role`, `writer_missing` or `unexpected_writer`. Different table
sets produce `managed_tables_mismatch`. Keep role names out of metric labels.

This is a point-in-time catalog audit. The two reads are independent.
It cannot prove network isolation or that every real write will succeed.
`--check-drain` requires `--writer none` on the pair. In this database,
`a_app_sessions` flags a connection under that login, `a_prepared_transactions`
flags prepared work by any user, and `a_drain_check` can indicate an incomplete
query. B uses the `b_` prefix. See [examples and limits](drain.md).

Review executable functions (including SECURITY DEFINER), writable views,
policies, sequence access, database CONNECT and login rules, replication
users, other databases, non-managed tables and in-flight transactions
separately. Logical replication is bidirectional. If one node is down,
this check cannot authorize writes on the other one.

## Verify the expected tables

Pause application writes and schema changes on both nodes. Drain open
transactions and check replication. Choose required names from an
independent deployment record. A table missing from **both** registries
cannot be detected by comparing those registries alone.

```sh
bin/pgduet check --app-role orders_app --writer none --check-drain --json
bin/pgduet wait --timeout 60
bin/pgduet verify --require-table public.orders --require-table public.customers --fk
```

Adapt the first line to your login and expected grant state. Each
`--require-table` takes a simple case-sensitive `schema.table` name,
as printed by `verify`. It adds a requirement and keeps every managed
table in the comparison. Exit 0 means the sampled checks matched. Exit 2
reports a difference, including one-sided registration. Exit 1 means the
comparison could not finish, including a required name absent on both sides,
the wrong node ID, an empty inventory or insufficient visibility.

`wait` and `verify --wait` **write** heartbeats. They check both node IDs,
then wait in each direction for a receipt with the sender, sequence and
original timestamp of that send. A high old sequence number alone cannot
satisfy the check. Allow for connection and query time on top of the retry
budget. A heartbeat can pass while a particular table is outside publication.
Keep the replication and application checks.

Plain `verify` takes one read-only repeatable-read snapshot on A, then one
on B. It sets [`row_security`](https://www.postgresql.org/docs/16/ddl-rowsecurity.html)
to `off` so a query that would filter rows fails. It grants no extra
privileges. It compares column names, formatted types, array dimensions,
nullability, identity and generation flags, collation names and primary key
order, then row counts and aggregate hashes. `--diff` and `--fk` take
additional reads. The snapshots do not share a timestamp. Hash collisions
are possible. Compare full DDL, constraints and acknowledged writes separately.
See [tested failure cases](../test/results/verify-scope.md).

## Collect from a scheduler

With [Duet Lab](https://github.com/fjvbn2003/duet-lab) checked out alongside this repository, run the following once a minute as the same operator. Use a private writable directory already configured in node_exporter and readable by the exporter.

```sh
../duet-lab/duet-lab collect --pair west --directory /var/lib/node_exporter/textfile_collector \
  bin/pgduet --max-lag-bytes 16777216
```

[Collector setup and alert rules](https://github.com/fjvbn2003/duet-lab/tree/main/monitoring) cover failed probes, missing files and stale samples. Treat an alert as a request to investigate. Never automate a role change or repair from this signal.

## Recovery checklist

Coordinate changes on both databases through one operator. Coordinate across sites before acting. Retain independent backups and record both nodes' roles and the last application writes you can confirm.

1. For `a_slot` or `b_slot`, check `pg_replication_slots` on the named sender. Inspect disk headroom, `wal_status`, `restart_lsn` and `confirmed_flush_lsn`. If the required WAL is gone, follow [Rebuilding a node](../README.md#rebuilding-a-node). A fresh slot cannot recover missed transactions.
2. For `*_subscription`, inspect the subscriber log and `pg_stat_subscription`. For `*_publication` or `*_triggers`, pause application writes and compare the table list, publication settings and trigger modes on both nodes. Restoring the settings alone cannot replay changes that were never published.
3. Once the link is stable, let both sides catch up, inspect conflicts, then compare content. The diff prints at most 20 keys per direction per table. Foreign key checks can be expensive.
4. Preview cleanup separately. Preserve the conflict log for investigation. Choose retention longer than the longest outage plus catch-up and a safety margin. A preview counts eligible rows at read time. A real purge checks for catch-up again.

```sh
bin/pgduet wait --timeout 60
bin/pgduet conflicts --since '1 day'
bin/pgduet verify --diff --fk
bin/pgduet purge --dry-run --tombstones '30 days' --conflicts '90 days'
```

Schedule one change at a time across the pair. To apply SQL retention checks
to an existing installation, back up both nodes and run `bin/pgduet upgrade`
during a maintenance window.

<a id="after-ddl"></a>
### A migration stopped while adding a column

Suppose the connection dropped while you were adding `paid_at` to `orders`.
Pause writes to the table on both nodes before retrying. First find out
which nodes received the file.

| Message from `pgduet ddl` | Exit | Where to look |
| --- | --- | --- |
| `rolled back there` and `node B was not touched` | 1 | A rolled back the transaction. Check the failing SQL. |
| `A rollback could not be confirmed` or `a part` | 3 | Find which node stopped. If it was A, the SQL never went to B. |
| `psql exited without confirming the end of the SQL` | 3 | The client may have stopped early or ignored an error. Inspect both sides. |
| `succeeded on node A but FAILED on node B` | 3 | A has the change. Decide whether to apply the missing steps on B or undo the change on A. |
| `the triggers of the managed tables are out of date` | 1 | Both nodes have the SQL. Fix the reported error and run `bin/pgduet upgrade`. Do not repeat the migration. |

If you used `PREPARE TRANSACTION` or the outcome is unclear, run this
query on each node first. A prepared transaction can hold locks even after
the client exits.

```sql
SELECT gid, prepared, owner, database
FROM pg_prepared_xacts
WHERE database = current_database();
```

Match each `gid` to the transaction coordinator's record before anyone
commits or rolls it back. Other work can appear here. An empty result
does not rule out a previous commit.

Now connect to the application database on each node. Use `\d+ public.orders`
with your actual table name to compare the column type, default and any
indexes or constraints the migration touched. Recheck both schemas after
repair. Check `bin/pgduet wait` and `bin/pgduet verify --diff --fk` before
resuming writes.

One [CLI test](../test/t11_cli.sh) ends a migration with
`PREPARE TRANSACTION`. The client exits successfully, yet a transaction
remains prepared on A. In this case `pgduet` exits 3 before sending the
file to B. It leaves the transaction for the operator to investigate.

Give `ddl` plain SQL. Leave out `BEGIN`, `COMMIT`, `ROLLBACK` and
`PREPARE TRANSACTION`. Avoid `psql` commands such as `\set` and `\o`.
They can hide the output needed to interpret a failure or change error
handling. On a connection or client failure, or when a failed script
contains a backslash (even in a string), treat rollback as unconfirmed.

### When init was interrupted

`init` copies one table after another. If it is stopped or its
`--sync-timeout` passes, some tables are complete on the node that was being
filled and others are empty. A new `init` then finds rows on both nodes.
`--assume-synced` does not help here, because it copies nothing.

The example copies from A to B. Keep applications away from B.

1. Remove the unfinished setup.

   ```sh
   bin/pgduet teardown --yes --purge
   ```

2. Check that B holds nothing but the copy. Then empty all selected tables
   **on B** in one statement. A statement for one table fails if a foreign key
   refers to it.

   ```sql
   TRUNCATE orders, customers;
   ```

3. Start again without `--copy-schema`, since B has the tables now. Allow
   enough time for the copy, in seconds.

   ```sh
   bin/pgduet init --tables orders,customers --sync-timeout 36000
   bin/pgduet verify --wait 60
   ```

### When the subscription points to another slot

If `teardown --purge --dry-run` reports `unexpected slot or publication`, run
this query in the affected database. It leaves out the connection string,
which can contain a password.

```sql
SELECT subenabled, subslotname, subpublications
FROM pg_catalog.pg_subscription
WHERE subdbid = (SELECT oid FROM pg_catalog.pg_database
                 WHERE datname = pg_catalog.current_database())
  AND subname = 'pgduet_sub';
```

On a working pair, expect one row with `t`, `pgduet_sub` and
`{pgduet_pub,pgduet_pub_meta}`. The two publications can appear in either
order. If you see a slot such as `inventory_reader`, stop. Dropping the
subscription [can remove that slot on the other server](https://www.postgresql.org/docs/16/sql-dropsubscription.html).

If the query returns no rows or the slot name is blank, check whether
someone already started teardown. A slot can outlive its subscription.
Compare the maintenance log with [the checks on both servers](../sql/check-teardown.sql)
and find out which process uses the slot before you proceed.

## Drop a managed table

A change to a table that the receiving node has already dropped stops its apply
worker for good, so no change to the table may be on its way during the drop.

1. Stop writing to the table on both nodes and wait for open transactions.
2. Run the drop through the CLI. It also removes the table from pgduet.

   ```sh
   bin/pgduet wait --timeout 60
   bin/pgduet ddl "DROP TABLE old_events"
   bin/pgduet wait --timeout 60
   bin/pgduet check
   ```

If a table was dropped with `psql` on both nodes instead, `check` reports
`*_subscription`, `*_publication` and `*_triggers`. Run `bin/pgduet upgrade`
to clean up. A pair on which an older version of `pgduet ddl` dropped a table is
in the same state and is repaired the same way. `verify` cannot run until then;
use `bin/pgduet wait` to confirm that both nodes have caught up.

If the table was also created again under the same name, that new table is not
replicated, and `check` is healthy without it. `upgrade` therefore lists the
tables that are not managed. Make the rows the same on both nodes, then run
`bin/pgduet add-table` for the ones you want replicated.

If the server log of one node repeats `logical replication target relation
"public.old_events" does not exist`, a change arrived after the drop. Create the
table on that node again with `psql`, with the old columns plus
`pgduet_ts timestamptz, pgduet_node smallint, pgduet_born timestamptz`. The
worker then skips the leftover changes. Run `bin/pgduet wait`, drop the table
there and run `bin/pgduet check`.

## Upgrade an installed pair

Use this procedure for the pgduet SQL functions and generated triggers.
An engine major-version upgrade has [different prerequisites](versions.md).
Refresh existing triggers to avoid repeated table scans during
[large inserts](../test/results/insert-plan.md) and
[large deletes](../test/results/tombstone-plan.md). The upgrade is also needed
if you use a `bytea` or `interval` key or a key domain over `timestamptz`, or
have large arrays of enums, of types from an extension or of floats
([changes](../CHANGELOG.md)). Tombstones of such keys that an older version
wrote in another text form no longer match afterwards. With writers stopped and
both nodes caught up, as below, no older delete is still on its way that would
need them.

1. Back up both sites independently and test a restore. Compare the database,
   host, role and intended pgduet node ID behind each DSN. Record the current
   CLI and SQL revision. Review the new files together. Use one operator and
   a maintenance window. Stop application writes, wait for active transactions
   to finish and confirm that neither site has a writer.
2. Run these checks on the installed pair. Substitute your application role
   and verify that your administrative login owns the managed objects. The
   preview checks both PostgreSQL versions, node IDs (A = 1, B = 2),
   recovery mode and default read-only setting. It reads the managed table
   counts. It skips migration SQL and trigger generation. It cannot establish
   that every DDL permission, data value and lock will permit the upgrade.

   If the installed CLI predates `--check-drain`, inspect [sessions and
   prepared work](drain.md) on both nodes before proceeding.

   ```sh
   bin/pgduet check --app-role orders_app --writer none --check-drain --json
   bin/pgduet verify --wait 60 --fk
   bin/pgduet upgrade --dry-run
   ```

3. With clean results and operator approval, run `bin/pgduet upgrade`. Keep
   the checkout immutable throughout the operation. Use only the trusted SQL
   that accompanies this revision. On each node the tool locks and rechecks
   its identity, installs functions, regenerates triggers and refreshes
   publications in one local transaction. The two commits are independent.

   | Exit | Action |
   | --- | --- |
   | 0 | Confirm both installations, replication and data before enabling one writer. |
   | 1 | Inspect the error and verify A's state. A failed preflight changes neither node. After a failed first commit attempt B is untouched. |
   | 3 | A committed. The result on B is unconfirmed. Keep writes closed and inspect both installations. |

4. After any error, resolve the cause, inspect each node's schema, triggers
   and publications and rehearse the repair on a copy. Avoid downgrading one
   side in isolation. Reapply the same reviewed release only after checking
   its compatibility with the observed state. Run the first two checks again
   after success. Test the real login on each side before admitting traffic.

An SQL error during trigger regeneration rolls back that node's transaction.
A lost connection during COMMIT can leave an uncertain result. See the
[upgrade failure cases](../test/t00_upgrade.sh) and
[two-host upgrade record](../test/results/tombstone-plan.json).

## Rehearse first

Run `./duet-lab run postgres --report report.html` inside [Duet Lab](https://github.com/fjvbn2003/duet-lab) to see a disposable pair disconnect, disagree and converge. This rehearsal creates its own Docker containers and uses no production addresses.
