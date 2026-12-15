# Changelog

## [Unreleased]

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

- Reject negative retention in the CLI and SQL functions. Run `pgduet upgrade`
  after backing up to update existing SQL objects.
- A large `verify --diff` now exits 2 for differences after printing the
  first 20 keys per direction, including when the underlying list fills a pipe.
