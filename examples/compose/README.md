# pgduet with Docker Compose, rootless Docker included

Two PostgreSQL 16 nodes and the pgduet CLI, with no root anywhere:

- the servers and the CLI run as the image's `postgres` user (UID 999), with
  every capability dropped (`cap_drop: [ALL]`) and `no-new-privileges`;
- data lives in named volumes, so no host directory has to be chowned;
- ports are above 1024 and bound to `127.0.0.1`; no privileged mode, no host
  network;
- pgduet runs as the database role `pgduet`, which is not a superuser
  (created on first start by `initdb/10-pgduet-role.sh` with
  [`sql/grants.sql`](../../sql/grants.sql)).

The only bind mounts are read-only script files from this repository
(`initdb/`, `sql/grants.sql`, `bin/`, `sql/`). They must be readable by
everyone (mode 644, or 755 for the script), because under rootless Docker your
own files appear inside the container as owned by root.

| File | Use |
|---|---|
| `compose.yaml` | both nodes on one host, plus the CLI as service `pgduet` (profile `cli`) |
| `compose.node.yaml` | one node per host, for two machines |
| `.env.example`, `node.env.example` | settings; copy, `chmod 600`, fill in |
| `initdb/10-pgduet-role.sh` | runs once per empty volume: creates the `pgduet` role and sets its password |

## Both nodes on one host

```sh
cd examples/compose
cp .env.example .env && chmod 600 .env    # then set both passwords
docker compose up -d --wait

# tables must belong to the pgduet role (it adds columns and triggers to them)
docker compose exec -T db-a psql -U pgduet -d app -c \
  "CREATE TABLE orders (id bigserial PRIMARY KEY, item text NOT NULL)"

docker compose run --rm pgduet init --tables orders --copy-schema
docker compose run --rm pgduet status
docker compose run --rm pgduet verify --wait 30
```

Your application connects to `127.0.0.1:55451` (node A) or `127.0.0.1:55452`
(node B) as its own role; grant it `SELECT, INSERT, UPDATE, DELETE` on the
tables with `docker compose run --rm pgduet ddl "GRANT ..."` so that both nodes
get the same grants.

`docker compose down` keeps the data; `docker compose down -v` deletes it.

## One node per host

On each host, from this directory, with `node-a.env` on host A and
`node-b.env` on host B (see `node.env.example`; the `pgduet` password must be
the same on both):

```sh
docker compose -f compose.node.yaml --env-file node-a.env up -d --wait    # host A
docker compose -f compose.node.yaml --env-file node-b.env up -d --wait    # host B
# create the tables on A as the pgduet role, then from either host:
docker compose -f compose.node.yaml --env-file node-a.env run --rm pgduet init --tables orders --copy-schema
```

Each node publishes PostgreSQL on `PGDUET_LISTEN:PGDUET_PORT`, which must be an
address the other host can reach. Keep it on a private network or a VPN; on any
other link add `sslmode=verify-full` to the connection strings.

## How it was checked

On Docker Desktop 29.7 (macOS) with the local `postgres:16` image:
`compose.yaml` was started, a 100-row table was created as `pgduet`, `init
--copy-schema`, writes on both nodes, `verify` and `status` all succeeded, and
`/proc/1/status` in both servers showed `Uid 999`, `CapEff 0`, `NoNewPrivs 1`.
`compose.node.yaml` was started twice on one machine as two projects (`node-a`
and `node-b`) that reached each other only through published host ports
(`host.docker.internal`), as two hosts would; `init`, a write on B, `verify`
and `teardown --purge` succeeded. Not checked: an actual rootless Docker daemon
(Docker Desktop's engine runs as root inside its VM) and two real machines.

## Notes for rootless Docker

- `mem_limit` needs cgroup v2 with the memory controller delegated to your
  user; without it Docker warns and runs without a limit.
- Behind rootless port forwarding PostgreSQL may not see the client's real
  address. Check `SELECT client_addr FROM pg_stat_activity` before narrowing
  `pg_hba.conf` by address.
- The passwords reach the containers as environment variables (visible to
  anyone who can run `docker inspect`, which on rootless Docker is only you).
  Compose file secrets are not used because under rootless Docker a `chmod 600`
  file on the host is owned by root inside the container and UID 999 cannot
  read it.
- During `init --copy-schema` PostgreSQL prints `WARNING: no privileges were
  granted for "public"`: the schema dump replays the grants on schema `public`,
  which `pgduet` does not own. It is harmless.
