# Changelog

## [Unreleased]

### Added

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
