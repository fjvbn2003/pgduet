# Security policy

Only the latest release is supported. pgduet is experimental (0.x); fixes go
into a new release rather than being backported.

## Reporting a vulnerability

Please do not open a public issue for a security problem. Report it privately
through GitHub: open the repository's **Security** tab and choose
**Report a vulnerability** (GitHub private vulnerability reporting). Include:

- the pgduet version (`pgduet version`, `SELECT pgduet.version()`) and the
  PostgreSQL version on both nodes,
- what an attacker needs (a database role with which privileges, network
  access to which port, write access to which file),
- the steps to reproduce, ideally as a script in the style of `test/t*.sh`.

We aim to acknowledge a report within a week and to agree on a disclosure date
with the reporter.

## What pgduet trusts and what it does not

| Party | Trusted for | Not trusted for |
|---|---|---|
| The role that runs `pgduet init` / `ddl` / `upgrade` | Everything pgduet does. A superuser, or a role with REPLICATION, `pg_create_subscription`, CREATE on the database and ownership of the managed tables (tested in t12; see [docs/unprivileged.md](docs/unprivileged.md)). Whoever owns the managed tables can get code run as this role, so the table owner must be trusted as much as this role. | |
| Application roles that write managed tables | Ordinary `INSERT` / `UPDATE` / `DELETE` | Choosing the version stamp (`pgduet_ts`, `pgduet_node`, `pgduet_born` are overwritten by the trigger), writing tombstones directly, calling `pgduet.*` functions (EXECUTE is revoked from PUBLIC, the schema has no USAGE for PUBLIC) |
| The peer node | The rows it sends. A compromised peer can rewrite any managed table, as with any logical replication setup. | |
| Values passed to the CLI (table names, intervals, limits) | | Table names are checked against an unquoted-identifier pattern; every value reaches SQL as a psql variable (`:'name'`), and generated SQL quotes identifiers with `format('%I')` and literals with `%L`. |
| The config file (`pgduet.conf`) | Connection strings | It is parsed as `KEY=VALUE`, never sourced, and unknown keys are rejected. |

## Things to know when deploying

- **Passwords.** Put them in `~/.pgpass` or `PGPASSFILE`, not on the command
  line. `PGDUET_A_DSN` and `PGDUET_B_DSN` are passed to `psql` as an argument
  that other local users can see, so keep passwords out of them. The connection
  string each node uses to reach its peer (`PGDUET_*_PEER_DSN`) is stored in `pg_subscription.subconninfo`, which only
  superusers can read; if it carries a password, that password is at rest in
  the catalog. Prefer certificate or `.pgpass` authentication on the peer
  connection. That choice exists only for a superuser: a subscription owned by
  a non-superuser must carry the password in the connection string
  (`password_required`); there `subconninfo` is the one place it is stored,
  readable by superusers only.
- **Network.** Replication traffic is ordinary libpq traffic. Use
  `sslmode=verify-full` in the peer connection strings when the nodes are not on
  a private network.
- **SECURITY DEFINER.** The generated trigger functions run as their owner (the
  role that installed pgduet) so that unprivileged writers can record
  tombstones. Their `search_path` is pinned to `pg_catalog, pg_temp`, and every
  object inside is schema-qualified.
- **Conflict log contents.** `pgduet.conflict_log.lost_row` keeps full copies
  of discarded rows, including any sensitive columns. It is never replicated,
  only readable by the owner by default, and purged by `pgduet purge`.
- **WAL retention.** While the peer is unreachable its replication slot holds
  WAL. Set `max_slot_wal_keep_size`; `pgduet init` warns when it is unlimited.
