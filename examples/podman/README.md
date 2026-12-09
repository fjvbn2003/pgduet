# pgduet on rootless Podman

Two pgduet nodes as systemd user services through Quadlet (Podman 4.4 or
later), with no root on the host, no root in the containers and no database
superuser for pgduet itself.

> **Status: not yet run on Podman.** These files were written against the
> Podman and Quadlet documentation and checked for syntax only. The same
> container settings were tested under Docker (`test/t12_unprivileged.sh`,
> `examples/compose/`). [VERIFY.md](VERIFY.md) is the procedure for a real
> rootless Podman host.

| File | What it is |
|---|---|
| `quadlet/pgduet.network` | the network `pgduet`, so the containers find each other by name |
| `quadlet/pgduet-a-data.volume`, `pgduet-b-data.volume` | one named volume per node |
| `quadlet/pgduet-a.container`, `pgduet-b.container` | the two PostgreSQL 16 servers |
| `pgduet-podman.sh` | runs the pgduet CLI in a throwaway container on the same network |

The containers use `../compose/initdb/10-pgduet-role.sh` and `../../sql/grants.sql`
to create the non-superuser role `pgduet` the first time each volume is empty.

## Set up

Run everything as your ordinary user. No `sudo`.

```sh
# 1. scripts the containers read (owned by you, mounted read-only)
mkdir -p ~/.local/share/pgduet/initdb ~/.local/share/pgduet/sql
cp examples/compose/initdb/10-pgduet-role.sh ~/.local/share/pgduet/initdb/
cp sql/grants.sql ~/.local/share/pgduet/sql/

# 2. two passwords as podman secrets (typed, not left in shell history)
read -rs -p 'superuser password: ' P && printf '%s' "$P" | podman secret create pgduet-superuser - && unset P
read -rs -p 'pgduet role password (letters, digits, - and _): ' P && printf '%s' "$P" | podman secret create pgduet-password - && unset P

# 3. the units
mkdir -p ~/.config/containers/systemd
cp examples/podman/quadlet/* ~/.config/containers/systemd/
systemctl --user daemon-reload
systemctl --user start pgduet-a pgduet-b

# 4. keep them running after you log out, and start them at boot
loginctl enable-linger "$USER"
```

Then, with your tables created by the `pgduet` role on node A:

```sh
podman exec -i pgduet-a psql -U pgduet -d app -c "CREATE TABLE orders (id bigserial PRIMARY KEY, item text)"
examples/podman/pgduet-podman.sh init --tables orders --copy-schema
examples/podman/pgduet-podman.sh status
examples/podman/pgduet-podman.sh verify --wait 30
```

## Rootless pitfalls

**User namespace and file ownership.** In rootless mode UID 0 in a container is
your own UID on the host and every other container UID maps to a range from
`/etc/subuid` (`useradd` sets one up on RHEL 9 and Rocky 9). PostgreSQL runs as
UID 999 in the container, so its data files belong to a subordinate UID such
as 100998 on the host; `ls -l` shows a number, and you cannot edit them
directly. Use `podman unshare ls -ln <path>` to see them as the container does.
Named volumes need nothing more: Podman gives a new volume to the container's
user. A host directory you bind-mount for data would be owned by you, which
appears as root inside, and PostgreSQL could not write it; mount it with `:U`
(Podman chowns it to the container user, recursively, on every start, which is
slow for a large data directory) or prefer a named volume.

**Do not start the container as root.** With every capability dropped the
image's entrypoint cannot switch from root to `postgres` (it needs `SETUID`,
`SETGID` and `CHOWN`), so the units set `User=999` and `Group=999` and the
entrypoint runs as `postgres` from the start.

**SELinux labels (`:z`, `:Z`).** On RHEL, Rocky and Fedora, a container cannot
read files under your home directory until they are relabelled. `:z` relabels
for sharing between containers (both nodes read the same scripts), `:Z` for one
container only. Never use either on a system directory such as `/home` or
`/usr`.

**Ports below 1024.** An unprivileged user cannot bind them unless an
administrator lowers `net.ipv4.ip_unprivileged_port_start`. The units publish
55451 and 55452 and nothing below 1024.

**Container-to-container traffic.** The default `podman` network has no DNS,
and a rootless container that is not on any network (Podman 5 uses `pasta`,
Podman 4 `slirp4netns`) cannot reach another container directly. Both units
join the user-defined network `pgduet` (netavark and aardvark-dns), so
`host=pgduet-a` works inside it. To reach a node on another host, publish its
port on an address the other host can reach (not `127.0.0.1`) and use that host
address in the peer connection string.

**Source addresses.** Behind rootless port forwarding PostgreSQL may not see the
client's real address. Check `SELECT client_addr FROM pg_stat_activity` before
narrowing `pg_hba.conf` by address.

**Logging out stops the services.** systemd ends a user's services at logout
unless lingering is on: `loginctl enable-linger "$USER"`.

**Memory limits.** `--memory` needs cgroup v2 with the memory controller
delegated to your user. Check
`cat /sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/cgroup.controllers`;
if `memory` is missing, Podman refuses the limit, and you can remove the
`PodmanArgs=--memory=1g` line.

**Image names.** Rootless Podman does not guess a registry for a short name in a
unit, so the units say `docker.io/library/postgres:16`.

**Secrets.** `podman secret create` keeps the value under your own
`~/.local/share/containers/storage/secrets/`, readable only by you, and the
units pass it as an environment variable. The password of the `pgduet` role also
ends up in `pg_subscription.subconninfo` on both nodes, because a subscription
owned by a non-superuser must carry it (PostgreSQL 16, `password_required`); only
superusers can read that column.
