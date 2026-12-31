# Changelog

## [Unreleased]

- The [HAProxy example](docs/routing.md#haproxy) starts closed. It checks
  both servers and requires explicit approval to send traffic to A. It
  uses port `16432` instead of `6432` and requires Duet Lab's Lua script.
  [The earlier file](test/routing-automatic.cfg) remains a test fixture.
  Review the migration notes before changing an existing proxy.

### Partly applied SQL and interrupted copies

- `ddl` no longer says `rolled back` when the SQL contains its own `COMMIT` or
  `ROLLBACK` and then fails. `psql -1` cannot undo that part. The message says
  that a part can be in place, and on node A the exit status is now 3
  instead of 1. Plain failing SQL behaves as before.
- `init --assume-synced` refuses a table that has rows on one node only. It
  used to start replication and exit 0, and the missing rows never arrived.
  At the end it now says that the rows were not compared.
- The messages of a stopped first copy point to the steps in
  [when init was interrupted](docs/operations.md#when-init-was-interrupted).
- The quick start uses `init --tables ... --copy-schema`. Without that option
  `init` refuses an empty node B.

### Tables that are not managed

- `status` and `verify` name the tables that pgduet does not replicate. A table
  created by a migration tool with its own connection used to go unmentioned:
  `check` said `HEALTHY`, `verify` said `OK`, and the rows of that table stayed
  on the node that wrote them. See
  [tables that are not managed](docs/operations.md#tables-that-are-not-managed).
- `verify --all-managed` exits 2 if there is such a table. `--allow-unmanaged`
  accepts one that is left out on purpose. Without these options all exit
  statuses stay as they were.
- `check` prints one more line in its text output when there is such a table.
  `check --json` and `check --prometheus` have the same fields as before.
  `status --json` has a new list `unmanaged_tables` for each node.
- This needs no `pgduet upgrade` on an installed pair.

### Checking a busy writer

- The [monitoring example](docs/routing.md#the-account-it-uses) leaves
  five reserved connections for overlapping probes. The routing test
  holds every ordinary connection before it checks the two logins.

### Rebuilding a node

- Inspect both databases before removing either subscription. A duplicate
  or swapped node, an unreachable or read-only peer, and an unexpected
  replication object in a replacement database all stop `teardown`.
  Check the subscription's slot and publications as well. Dropping a
  subscription can remove a slot on the other server.
  Use `teardown --purge --dry-run` to inspect both targets without
  stopping replication. The check recognizes an unconfigured
  replacement but does not inspect the data it holds.
- `teardown --purge` can run while a health check reads the registry.
  Take both metadata locks together before removing the schema. Retry
  only the lock acquisition for about five seconds, then report the
  affected node. A failed slot or schema check now stops teardown.
- Before replacing a database, run [the inspection query](sql/check-teardown.sql)
  on both nodes. The [rebuild instructions](README.md#rebuilding-a-node)
  explain when to stop.
- The HAProxy test checks the ID of each acknowledged write on both
  nodes before and after the rebuild. A matching row count could hide
  a lost write behind a request that timed out and still committed.

### Health checks for load balancers

- `serve --node a|b`: read-only HTTP checks about one node on `/writer`, `/health`
  and `/state`, for HAProxy or another balancer. Broken replication shows on
  `/health` and never closes `/writer`. With `--app-role` the answers follow the
  write grants of the application. It needs Python 3 on that server.
  See [routing](docs/routing.md), also for what a move of the clients can cost.
- `check --node a|b`: the same check as a command. It asks one node only.
- An HAProxy configuration that does not move the clients back when a node returns
  and a systemd unit in `examples/routing/`. `test/routing.sh` runs both with
  replaced addresses, ports and paths, and CI does so on Ubuntu 24.04.

### Verification and test safety

- Require node A to identify as 1 and B as 2. Reject empty inventories
  and row security filters. Compare column properties and primary key
  order inside one read-only snapshot per node. `--require-table` lets
  operators check independently known names.
- Match each heartbeat by sender, sequence and sender timestamp, even
  after the sequence was reset. Check both node IDs before sending.
- Require `PGDUET_TEST_DISPOSABLE=yes` for destructive DSN tests. Refuse
  unmatched test prefixes and malformed comparisons. Check the entire
  scenario list before starting the first test. An empty argument used
  to select every scenario, including a rebuild. Fix the Bash 3.2
  expansion of JSON paths in the version tests.
- Stop a benchmark on missing metrics, a failed transaction, incomplete
  initial sync, unconfirmed WAL or a mismatch in accounts or history.
  Exercise all three modes on PostgreSQL 16 in CI. See the
  [comparative measurements](test/results/paired-benchmark.md).

### Large inserts, deletes and upgrades

- Prefer indexed primary-key lookups in generated triggers when a
  freshly analyzed table grows in a single statement. Upgrade the SQL to
  refresh existing triggers. [Scans per role and upgrade drill](test/results/insert-plan.md).

- Keep the latest tombstone lookup on the existing key index when a tiny
  table grows in a single transaction. [Reproduce the scan counts](test/results/tombstone-plan.md).
- Implement `upgrade --dry-run`. Earlier versions ignored extra options to
  `upgrade` and could run the migration. Use the updated CLI for the preview.
- Check both installed node identities before changing either. Commit
  definitions, triggers and publications together per node. Exit 3 when
  A committed and B's result is uncertain. See the [maintenance procedure](docs/operations.md#upgrade-an-installed-pair).

- Refuse reserved Docker names already in use. Clean up test resources by their
  per-run labels and full IDs, including the low-privilege and WAL fixtures.
- Use the shared psql helpers for the WAL fixture on older ShellCheck versions.

- Record a rolling reboot on two guests, with checks and two-sided reads before and after every write.
- Add English and Korean contributor instructions, branch guidelines and issue templates.

### Added

- Audit application privileges with `check --app-role NAME --writer a|b|none`.
  Include column, inherited and assumable grants and flag unsafe privileges.
  Exercise the check with actual application logins in `test/t00_writer.sh`.

- Read-only `check` with JSON schema 1, Prometheus gauges and per-probe timeouts.
  See the [operations guide](docs/operations.md) and [two-guest trial](test/results/operations.md).
- Monitor both databases with metadata-only privileges. Detect broken
  publication membership, disabled triggers, inactive subscriptions and
  endangered slots. Optionally cap WAL lag with `--max-lag-bytes`.
- Preview retention with `purge --dry-run` before deleting tombstones or
  conflict history.

### Fixed

Back up, replace the CLI and the SQL file together and run `pgduet upgrade` on
installed pairs: the first three fixes below live in the generated triggers and
SQL functions. See the [upgrade procedure](docs/operations.md#upgrade-an-installed-pair).

- A row inserted again after a delete could disappear on one node when the
  application's session used another output setting than the apply worker.
  Affected keys: `bytea` with `bytea_output = 'escape'`, `interval` with another
  `IntervalStyle`, and a domain over `timestamptz` with another `TimeZone`. The
  generated trigger functions now pin these settings, `DateStyle` and
  `extra_float_digits`. Integer, text, uuid and plain `timestamptz` keys were not
  affected. **Tombstone format:** the keys above are now always recorded with
  hex `bytea`, `postgres` intervals and UTC. Tombstones an older version wrote in
  another form no longer match, so upgrade with writers stopped and both nodes
  caught up. The settings cost about 1 to 3 µs per trigger call
  ([design 7.14](docs/design.md#7-holes-found-and-how-they-were-handled)).
- An UPDATE of a row with a large array (over 1800 bytes) of an enum or another
  type outside `pg_catalog` failed with `type "..." does not exist`. With
  `extra_float_digits = 0` a large `float4[]` or `float8[]` was rounded on both
  nodes by any UPDATE of its row, which `verify` cannot show. Values rounded
  earlier stay rounded; restore them from their source.
- `pgduet ddl "DROP TABLE ..."` of a managed table left `check`, `verify`,
  `upgrade`, `teardown` and the regeneration of every other trigger broken.
  `init`, `ddl`, `upgrade` and `teardown` now forget tables that no longer exist,
  so `pgduet upgrade` repairs a pair in this state. A managed table that one `ddl`
  drops and creates again is registered as a new table. An older `ddl` left such
  a table unmanaged: `upgrade` and `ddl` now list the tables that are not
  replicated when a managed one is gone. Add yours with `pgduet add-table`.
- `pgduet ddl` exits 1 instead of 0 when it could not regenerate the triggers.
  The SQL itself is then in place on both nodes and must not be run again.
- `init` no longer passes the peer connection string, which can hold a password,
  as a `psql` argument. It goes through standard input. If other people can log
  in to the host where an earlier `init` ran, or its process accounting is kept,
  consider changing that password.
- Accept `postgresql://` URIs in `PGDUET_*_PEER_DSN`. `init` used to fail after
  it had already installed the triggers.

- Reject negative retention in the CLI and SQL functions. Run `pgduet upgrade`
  after backing up to update existing SQL objects.
- A large `verify --diff` now exits 2 for differences after printing the
  first 20 keys per direction, including when the underlying list fills a pipe.
