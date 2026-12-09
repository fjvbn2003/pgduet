# Verifying the rootless Podman example

The files in this directory have not yet run on Podman. This is the procedure
for a host that has it, written for Rocky Linux 9 (SELinux enforcing, cgroup
v2). Run every step as an ordinary user without `sudo`, except where a step
says it needs an administrator, and record the output of each check.

Expected result: every "Check" holds. If one does not, note the step, the
command and its output, fix the file in `examples/podman/`, and run the
procedure again from step 2.

## 0. The host

```sh
podman --version              # Quadlet needs 4.4 or later
id -u; grep "^$USER:" /etc/subuid /etc/subgid
getenforce
stat -fc %T /sys/fs/cgroup    # cgroup2fs
cat /sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/cgroup.controllers
podman info --format '{{.Host.Security.Rootless}} {{.Host.NetworkBackend}} {{.Host.RootlessNetworkCmd}}'
podman image exists docker.io/library/postgres:16 && echo image present
```

Check: rootless `true`, network backend `netavark`, a subuid and a subgid range
for the user. If the image is not present, pulling it (about 170 MB compressed)
needs the user's approval first. If `memory` is not in the controllers list,
remove the `PodmanArgs=--memory=1g` lines from both units for this run and
report it.

## 1. A clean start

```sh
systemctl --user stop pgduet-a pgduet-b 2>/dev/null
# The network and volume units stay active after the containers stop. If they
# are left running, step 2 starts them as "already done" and the network that
# was removed below is never created again (the containers exit with 125).
systemctl --user stop pgduet-network pgduet-a-data-volume pgduet-b-data-volume 2>/dev/null
podman rm -f pgduet-a pgduet-b 2>/dev/null
podman volume rm pgduet-a-data pgduet-b-data 2>/dev/null
podman network rm pgduet 2>/dev/null
podman secret rm pgduet-superuser pgduet-password 2>/dev/null
```

Only these names. Do not prune anything else on the host.

## 2. Install and start

Follow "Set up" in [README.md](README.md), steps 1 to 4. For an unattended
run, generate the two secrets instead of typing them:

```sh
head -c 18 /dev/urandom | base64 | tr -d '/+=\n' | podman secret create pgduet-superuser -
head -c 18 /dev/urandom | base64 | tr -d '/+=\n' | podman secret create pgduet-password -
```

Before starting, show what Quadlet generates and any errors:

```sh
/usr/lib/systemd/system-generators/podman-system-generator --user --dryrun
systemd-analyze --user --generators=true verify pgduet-a.service pgduet-b.service
```

Check: the generated `ExecStart` lines contain `--user 999:999` (or
`--user 999 --group 999` as separate flags), `--cap-drop all`,
`--security-opt no-new-privileges`, `--network pgduet`, the two secrets,
`/home/<user>/.local/share/pgduet/...` with `%h` expanded, and `--memory 1g`.

```sh
systemctl --user start pgduet-a pgduet-b
systemctl --user is-active pgduet-a pgduet-b
podman healthcheck run pgduet-a && podman healthcheck run pgduet-b && echo healthy
```

## 3. Not root, no capabilities

```sh
for c in pgduet-a pgduet-b; do podman exec $c sh -c 'grep -E "^(Uid|CapEff|NoNewPrivs):" /proc/1/status'; done
podman top pgduet-a user huser
podman unshare ls -ln "$(podman volume inspect -f '{{.Mountpoint}}' pgduet-a-data)" | head -3
ls -ln "$(podman volume inspect -f '{{.Mountpoint}}' pgduet-a-data)" 2>&1 | head -3
```

Check: `Uid: 999 999 999 999`, `CapEff: 0000000000000000`, `NoNewPrivs: 1` in
both; `podman top` shows user `postgres` and a host user that is a subordinate
UID, not 0 and not your own UID; inside the user namespace the data files
belong to 999.

## 4. The role and the network

Do not go on unless both containers report `healthy` in `podman ps`. If a
container is not running, the names `pgduet-a` and `pgduet-b` are resolved by
the host's DNS instead, and the commands below may reach a different machine
that happens to carry the same name.


```sh
podman exec pgduet-a psql -U postgres -d app -XAtc "SELECT rolsuper, rolreplication FROM pg_roles WHERE rolname = 'pgduet'"
podman exec pgduet-a getent hosts pgduet-b
podman exec pgduet-b getent hosts pgduet-a
```

Check: `f|t` (the role is not a superuser but has REPLICATION); each container
resolves the other by name.

## 5. pgduet end to end, as the non-superuser

```sh
podman exec -i pgduet-a psql -U pgduet -d app -v ON_ERROR_STOP=1 <<'SQL'
CREATE TABLE orders (id bigserial PRIMARY KEY, item text NOT NULL, qty int NOT NULL DEFAULT 1);
INSERT INTO orders (item) SELECT 'item ' || g FROM generate_series(1, 100) g;
SQL
examples/podman/pgduet-podman.sh init --tables orders --copy-schema; echo "rc=$?"
podman exec pgduet-a psql -U pgduet -d app -XAtc "INSERT INTO orders (item) VALUES ('a') RETURNING id"
podman exec pgduet-b psql -U pgduet -d app -XAtc "INSERT INTO orders (item) VALUES ('b') RETURNING id"
examples/podman/pgduet-podman.sh verify --wait 30; echo "rc=$?"
```

Check: init prints `role pgduet is not a superuser` and ends with `rc=0`; the id
from A is odd and the id from B is even; verify prints `OK public.orders 102 rows`
and `rc=0`.

A conflict, made by the role that owns the subscriptions:

```sh
for c in pgduet-a pgduet-b; do podman exec $c psql -U pgduet -d app -XAtc "ALTER SUBSCRIPTION pgduet_sub DISABLE"; done
sleep 2
podman exec pgduet-a psql -U pgduet -d app -XAtc "UPDATE orders SET item = 'A' WHERE id = 10"
sleep 0.2
podman exec pgduet-b psql -U pgduet -d app -XAtc "UPDATE orders SET item = 'B' WHERE id = 10"
for c in pgduet-a pgduet-b; do podman exec $c psql -U pgduet -d app -XAtc "ALTER SUBSCRIPTION pgduet_sub ENABLE"; done
examples/podman/pgduet-podman.sh verify --wait 60; echo "rc=$?"
for c in pgduet-a pgduet-b; do podman exec $c psql -U pgduet -d app -XAtc "SELECT item FROM orders WHERE id = 10"; done
examples/podman/pgduet-podman.sh conflicts
examples/podman/pgduet-podman.sh status
```

Check: verify `rc=0`; both nodes print `B`; node 2 (B) shows one `update_stale`;
status shows both subscriptions enabled with an apply worker pid and both slots
active.

## 6. Survives a restart and a logout

```sh
systemctl --user restart pgduet-a
sleep 5
examples/podman/pgduet-podman.sh verify --wait 60; echo "rc=$?"
loginctl show-user "$USER" --property=Linger
```

Check: `rc=0` after the restart, `Linger=yes`. If the host can be rebooted,
reboot it, log in over SSH, and check that `systemctl --user is-active pgduet-a
pgduet-b` prints `active` twice before anything else is started by hand.

## 7. Clean up

```sh
examples/podman/pgduet-podman.sh teardown --yes --purge
systemctl --user stop pgduet-a pgduet-b
rm ~/.config/containers/systemd/pgduet*.container ~/.config/containers/systemd/pgduet*.volume ~/.config/containers/systemd/pgduet.network
systemctl --user daemon-reload
podman volume rm pgduet-a-data pgduet-b-data
podman network rm pgduet
podman secret rm pgduet-superuser pgduet-password
rm -r ~/.local/share/pgduet
```

Leave lingering as it was before step 2 (`loginctl disable-linger "$USER"` if it
was off).

## What to report

The Podman version and network command from step 0, the result of every Check
(pass or the actual output), any change made to the files, and the facts the
README states but could not be confirmed here: the ownership of new named
volumes, `%h` in `Volume=`, and the memory limit under rootless cgroups.
