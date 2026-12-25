# Running pgduet without a superuser and without root

pgduet needs neither a database superuser nor root on the host. This document
lists the privileges it does need, why, what still needs a superuser, and how
the containers run without root. Every statement about PostgreSQL behaviour
below was either checked on PostgreSQL 16.16 (`test/t12_unprivileged.sh` and
the experiment in "Checked behaviour") or is quoted from the PostgreSQL 16
documentation named next to it.

## 1. The database role

### Recommended setup

One role, called `pgduet` here, that

- owns the managed tables (or is a member of the role that owns them),
- has `LOGIN` and `REPLICATION`,
- has the privileges of the predefined role `pg_create_subscription`,
- has `CREATE` on the database (and on schema `public` if pgduet should create
  tables there, as `init --copy-schema` and `pgduet ddl` do),

and is used both by the CLI and by each node to log in to its peer. A
superuser runs [`sql/grants.sql`](../sql/grants.sql) once on each node:

```sh
psql -d app -v role=pgduet -f sql/grants.sql                   # pgduet owns the tables
psql -d app -v role=pgduet -v owner=app_owner -f sql/grants.sql # another role owns them
psql -d app -c '\password pgduet'
```

Application roles need nothing in the `pgduet` schema: plain `SELECT`,
`INSERT`, `UPDATE`, `DELETE` on the tables and `USAGE` on their sequences.
Grant them through `pgduet ddl "GRANT ..."` so both nodes get the same grants.

### Why each privilege

| Privilege | Needed for | Source |
|---|---|---|
| `CREATE` on the database | `CREATE SCHEMA pgduet`, `CREATE PUBLICATION`, `CREATE SUBSCRIPTION` | PG16 31.9: "To create a publication, the user must have the CREATE privilege in the database." CREATE SUBSCRIPTION: "you must have the privileges of the pg_create_subscription role, as well as CREATE privileges on the current database." |
| `pg_create_subscription` | `CREATE SUBSCRIPTION` by a non-superuser | same sentences |
| ownership of each managed table | `ALTER TABLE ... ADD COLUMN`, `CREATE TRIGGER`, `ALTER TABLE ... ENABLE REPLICA TRIGGER`, `ALTER PUBLICATION ... ADD TABLE`, `ALTER SEQUENCE` on owned sequences | PG16 31.9: "To add tables to a publication, the user must have ownership rights on the table." ALTER TABLE requires ownership. |
| `REPLICATION` and `LOGIN` on the role the peer logs in as | the peer's walsender connection and its replication slot here | PG16 31.9: "The role used for the replication connection must have the REPLICATION attribute (or be a superuser)." CREATE ROLE: REPLICATION is needed "to connect to the server in replication mode ... and in order to be able to create or drop replication slots." |
| `SELECT` on the managed tables for the peer's role | the initial copy (`copy_data = true`) | PG16 31.9: "the role used for the replication connection must have the SELECT privilege on a published table". Ownership covers it. |
| subscription owner able to `SET ROLE` to each table owner | the apply worker | PG16 31.9: the apply process "will switch roles to the table owner ... the subscription owner needs to be able to SET ROLE to each role that owns a replicated table." Ownership or membership with `SET TRUE` covers it. |
| optional: `pg_read_all_stats` | the `sender` part of `pgduet status` (WAL sender state and lag) | PostgreSQL shows the columns of `pg_stat_replication` other than `pid` only to members of `pg_read_all_stats`, even to the role the WAL sender runs as (checked, t12). Without it `status` shows `replay lag -` and everything else. |

Not needed: superuser, `CREATEROLE`, `CREATEDB`, `BYPASSRLS`, `FOR ALL TABLES`
publications (pgduet lists tables explicitly), `session_replication_role`
(pgduet relies on `ENABLE REPLICA TRIGGER` instead; a non-superuser cannot set
it, checked).

`REPLICATION` is a strong attribute. The CREATE ROLE page says: "A role having
the REPLICATION attribute is a very highly privileged role, and should only be
used on roles actually used for replication." A role with it can open a
replication connection and decode every change in the database, whatever its
table privileges. Give it only to the `pgduet` role, not to application roles.

### What `pgduet init` checks

When the role is not a superuser, the precheck prints one line per missing
privilege with the statement a superuser has to run, and stops before changing
anything:

```
  node a  FAIL  role weak lacks CREATE on database app. As a superuser run: GRANT CREATE ON DATABASE app TO weak;
  node a  FAIL  role weak may not create subscriptions. As a superuser run: GRANT pg_create_subscription TO weak;
  node a  FAIL  role weak, which the peer logs in as to replicate from here, needs LOGIN and REPLICATION. As a superuser run: ALTER ROLE weak LOGIN REPLICATION;
  node a  FAIL  the subscription on this node would be owned by non-superuser weak, so PostgreSQL requires a password inside its connection string (password_required): ...
  node a  FAIL  table public.not_mine is not owned by the role pgduet runs as. As a superuser run: ALTER TABLE not_mine OWNER TO duet;  (or: GRANT postgres TO duet;)
```

The peer role is the `user` in the node's `PGDUET_*_PEER_DSN` (the CLI's own
role when the string has none). `add-table` runs the ownership check too.

## 2. The subscription password

A subscription owned by a non-superuser must carry its password **inside the
connection string**. The CREATE SUBSCRIPTION page, on `password_required`:
"connections to the publisher made as a result of this subscription must use
password authentication and the password must be specified as a part of the
connection string. This setting is ignored when the subscription is owned by a
superuser. ... Only superusers can set this value to false."

Consequences, all checked on 16.16:

- `PGDUET_A_PEER_DSN` and `PGDUET_B_PEER_DSN` must contain `password=...`. A
  `~/.pgpass` on the server does not count: PostgreSQL refuses with "Non-superusers
  must provide a password in the connection string." The `init` precheck
  refuses first.
- The peer must actually ask for the password: its `pg_hba.conf` line for that
  connection must be `scram-sha-256` (or `md5`), not `trust`. Otherwise:
  "Non-superuser cannot connect if the server does not request a password."
  The official image trusts `127.0.0.1` and asks for a password from other
  addresses, which is what the examples use.
- Certificate-only authentication (`password_required = false`) is reserved
  to superusers: "password_required=false is superuser-only".
- Where the password is at rest: in `pg_subscription.subconninfo` on both
  nodes. A non-superuser, the subscription owner included, cannot read that
  column ("permission denied for table pg_subscription" when it is selected;
  checked). Outside the database it lives wherever you keep the CLI settings:
  a `pgduet.conf` readable only by you (`chmod 600`), environment variables of a
  one-off container, or a Podman secret (see the examples). Never on the
  command line: `init` hands the peer connection strings to `psql` on standard
  input, not as an argument. `PGDUET_A_DSN` and `PGDUET_B_DSN` are `psql`
  arguments, so keep passwords out of these two and use `~/.pgpass` or
  `PGPASSWORD` for them.
- Changing the password: `ALTER ROLE pgduet PASSWORD ...` on both nodes, then
  on each node `ALTER SUBSCRIPTION pgduet_sub CONNECTION '...password=new...'`
  as `pgduet`. Until both are done, the apply workers fail to connect and
  retry; nothing is lost, the slots keep the WAL.

## 3. SECURITY DEFINER functions

The generated trigger functions (`pgduet.l_<oid>`, `pgduet.a_<oid>`,
`pgduet.x_<oid>`) are
`SECURITY DEFINER`, so they run as the role that installed pgduet. That is what
lets an application role, which has no access to the `pgduet` schema, still
record tombstones. Installing as a non-superuser makes this safer, not riskier:
the functions now run with the `pgduet` role's privileges instead of a
superuser's.

Checked for privilege escalation:

- `search_path` is pinned to `pg_catalog, pg_temp` on every one of them
  (`pg_temp` last, so a temporary object cannot shadow a catalog one), and every
  pgduet object inside is schema-qualified. t12 asserts this for each
  `SECURITY DEFINER` function in the schema.
- `EXECUTE` is revoked from `PUBLIC`, and `PUBLIC` has no `USAGE` on the schema.
  Trigger functions cannot be called directly anyway.
- Values written by the application into `pgduet_ts`, `pgduet_node`,
  `pgduet_born` are overwritten (t10, t12), and an application role cannot
  read or write `pgduet.tombstone` (t12).
- `pgduet.bypass` is a custom setting any session can set, but it is read only
  by the apply trigger, which fires only in the apply worker.

The remaining exposure is **whoever owns the managed tables**. A table owner can
add a column of a type whose input or output function it wrote, and that
function would then run inside pgduet's trigger as the `pgduet` role (for
example when a row image goes into the conflict log). PostgreSQL warns about
the same pattern for `run_as_owner = true` (PG16 31.9: "any user who owns a
table into which replication is happening can execute arbitrary code with the
privileges of the subscription owner"). So:

- prefer the `pgduet` role owning the tables itself, or
- make it a member of the owning role only when that role is trusted as much as
  `pgduet` (which has `REPLICATION`).

pgduet keeps `run_as_owner = false` (the default; t12 checks it), so the apply
worker switches to the table owner and the owner's own triggers do not run with
the subscription owner's privileges.

## 4. What still needs a superuser

Only the one-time setup around pgduet, never pgduet's own operations:

| Task | Why | Who |
|---|---|---|
| `wal_level = logical`, `max_slot_wal_keep_size`, slot and worker limits | server configuration, needs a restart for `wal_level` | whoever manages the server (`postgresql.conf`, `ALTER SYSTEM` by a superuser or a role granted `ALTER SYSTEM` on those parameters, or the container command line as in the examples) |
| creating the `pgduet` role with `REPLICATION` and granting `pg_create_subscription` | only superusers (or roles with `REPLICATION`) may give `REPLICATION`; granting a predefined role needs `ADMIN OPTION` on it | `sql/grants.sql`, once per node |
| `pg_hba.conf` | server configuration | the same person |
| a peer connection without a password (certificates only) | `password_required = false` is superuser-only | not possible without a superuser |
| reading `pg_subscription.subconninfo` | catalog privilege | superuser only |
| `ALTER TABLE ... OWNER TO pgduet` for tables owned by others | needs membership in both roles | the table owner or a superuser |

On a managed PostgreSQL service the provider's administrator role usually plays
the superuser part here; whether it may grant `REPLICATION` and
`pg_create_subscription` varies by provider and was not checked.

## 5. Without root on the host

Nothing in the CLI needs root. `bin/pgduet` uses only `psql` (and `pg_dump`
for `--copy-schema`), reads `./pgduet.conf` or `--config FILE`, writes nothing
except a temporary directory under `$TMPDIR` for `verify --diff`, and never
calls `sudo` or touches `/etc`.

The server containers run as the image's `postgres` user (UID 999) with every
capability dropped and `no-new-privileges`. Starting as UID 999 matters: the
official image's entrypoint, started as root, switches to `postgres` with
`gosu`, which needs `SETUID`, `SETGID` and `CHOWN`. Started as 999 it skips
that and needs no capability. Data goes into named volumes, whose owner the
engine sets. See [examples/compose](../examples/compose/) (tested with Docker)
and [examples/podman](../examples/podman/) (Quadlet; not yet run on Podman, see
its VERIFY.md).

The CLI can run in a throwaway container from the same image, which already
has `psql` and `pg_dump`:

```sh
docker run --rm --network <the nodes' network> \
  --user postgres --cap-drop ALL --security-opt no-new-privileges \
  -v "$PWD/bin:/pgduet/bin:ro" -v "$PWD/sql:/pgduet/sql:ro" \
  -e PGPASSWORD -e PGDUET_A_DSN -e PGDUET_B_DSN -e PGDUET_A_PEER_DSN -e PGDUET_B_PEER_DSN \
  --entrypoint /pgduet/bin/pgduet postgres:16 status
```

(`-e NAME` without a value passes the variable from your shell, so the password
is not on the command line.)

## 6. Checked behaviour

`test/t12_unprivileged.sh` (59 checks) starts two `postgres:16` containers with
`--user postgres --cap-drop ALL --security-opt no-new-privileges` and runs, as a
role that is not a superuser: the refusal of a role without grants (with the
GRANT lines), `sql/grants.sql` twice, the refusal without a peer password and
of a table owned by another role, `init --copy-schema`, writes by an
application role, forged versions, update, insert and delete conflicts across a
partition made by the role itself, `status`, `conflicts`, `ddl`, `verify` from a
`docker run --rm` container, and `teardown --purge`.

A separate experiment on 16.16 confirmed the four error messages quoted in
section 2 and that a non-superuser cannot set `session_replication_role`.

t12 also passes unchanged on PostgreSQL 17.12, 18.7 and 19.0 and with the two
nodes on different major versions ([versions.md](versions.md), section 6). A
non-superuser setup is not possible before 16: `pg_create_subscription` and
`password_required` were added in that version.
