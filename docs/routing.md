# Sending clients to one node

[한국어](routing.ko.md) · [One application writer](operations.md#one-application-writer) · [Monitoring](operations.md) · [Overview](../README.md)

Both nodes of a pgduet pair accept writes. An application should still use one of
them at a time, because two sessions that change the same row on both nodes lose
one of the changes. `pgduet serve` answers HTTP health checks about one node, so
that a load balancer can keep all clients on one node and move them when that node
cannot be used. `serve` only reads. It never changes a grant, a setting or a row.

## Before you use it

> - **Routing is not fencing.** A 503 stops new connections at the balancer. A
>   client that knows the server's address can still write there, and both nodes
>   go on accepting writes.
> - **Both nodes normally answer 200.** That is not an error. The balancer has to
>   choose one node and stay with it, as the [HAProxy example](#haproxy) does. Do
>   not use round robin.
> - **A move can cost data.** Read [what a move can cost](#what-a-move-can-cost)
>   first. If that is not acceptable, let a person make the move, with
>   [`--app-role`](#one-application-writer).
> - Two balancers decide independently. If only one of them loses the first node,
>   clients write to both nodes at the same time.

## Start it

Run one `serve` for each node, on the server of that node. It needs Python 3
there (written for 3.6 or later, run with 3.9 and 3.12). The other pgduet commands
do not need Python.

```sh
bin/pgduet --config pgduet.conf serve --node a                              # answers on 127.0.0.1:8432
bin/pgduet --config pgduet.conf serve --node a --listen 192.0.2.11:8432     # for a balancer on another host
curl -i http://127.0.0.1:8432/writer
```

There is no login and no TLS. Anyone who reaches the port can read the state. Use
loopback or a private address and let the firewall admit the balancer only. Anyone
else who keeps 64 connections open keeps the balancer's checks out, and the node
then counts as failed. An IPv6 address goes in brackets, `--listen '[::1]:8432'`.

| Path | 200 when | Otherwise |
| --- | --- | --- |
| `/writer` | This node answered recently, is the node `--node` names, is not in recovery or read-only by default, and holds a complete copy. With `--app-role`, that role can also write here. | 503 |
| `/health` | The pair passes the same checks as `pgduet check`. For alerts, not for routing. | 503 |
| `/state` | Always. JSON with both results, all reasons, the age of each answer and the lag. | |

`GET`, `HEAD` and `OPTIONS` get the same status. Another path is 404, another
method 405, a request above 8 KiB 431, and one that takes longer than 5 s 408. At
most 64 connections are open at a time. More are closed at once.

**Broken replication does not change `/writer`.** Both nodes see a cut link. If
both answered 503 for it, a pair that has lost its redundancy would become an
outage. Alert on `/health` or on [`check`](operations.md#is-replication-healthy)
instead.

A 503 names its reasons in the body and in `/state`.

| Reason | Meaning |
| --- | --- |
| `local_unavailable` | The last probe of this node failed. A lost probe is repeated once, at once. |
| `local_stale` | No probe finished within `--stale-after`. |
| `in_recovery` | The server is a standby or is still recovering. |
| `read_only` | `default_transaction_read_only` is on for the account of the probe. The node cannot apply changes from its peer either while it is on, so do not use it to send clients away. |
| `node_identity` | The connection string leads to the other node. |
| `not_set_up` | The database has no pgduet schema or no subscription. An empty node during a [rebuild](#rebuild-a-node) looks like this. |
| `copying` | A table is still being copied from the peer. |
| `writer_missing` | With `--app-role`: the role lacks write grants on a managed table of this node. |
| `role_unavailable` | With `--app-role`: the role does not exist here or cannot log in. |

`/health` uses the names of `check`, and `check_failed` or `check_stale` when there
is no recent result.

| Option | Default | |
| --- | --- | --- |
| `--node a\|b` | required | The node to answer for. |
| `--listen HOST:PORT` | `127.0.0.1:8432` | |
| `--interval S` | 2 | Seconds between probes. |
| `--stale-after S` | 10 | An older answer counts as none. At least twice `--interval` and at least 1 s above it, at most 300. A probe may take 5 s to connect and 5 s for each query, for `/health` 3 s. A smaller value shortens these limits too. |
| `--app-role NAME` | off | See [one application writer](#one-application-writer). |
| `--max-lag-bytes N` | no limit | For `/health` only. |

Requests read the last result and never start a probe. The probe behind `/writer`
is also a command, `pgduet check --node a`, which exits 0 or 1.

### The account it uses

Give `serve` the [monitoring account](operations.md#separate-monitoring-account),
not the one that set pgduet up. When the application has taken every connection, an
ordinary account cannot connect either, and a node that works would answer 503. Set
aside connections for it (PostgreSQL 16 or later, `reserved_connections` needs a
restart):

```sql
ALTER SYSTEM SET reserved_connections = 3;
GRANT pg_use_reserved_connections TO orders_monitor;   -- the login that serve uses
```

If `PGDUET_PSQL` runs `psql` in a container, a client that hangs stays there when
`serve` gives up on it. Limit it inside as well:
`docker exec -i -e PGCONNECT_TIMEOUT db timeout 12 psql`.

### What it does not see

- A full disk, missing grants without `--app-role`, `synchronous_commit` waiting for
  a standby, and locks. No probe writes anything.
- A read-only setting that applies to the application's role only.
- That the application has no connections left, when the account of `serve` has its own.
- Rows that differ or are still missing. A node that comes back answers 200 as soon
  as its database accepts connections, before it has caught up.
- That its own host was suspended. The clock may stand still meanwhile, so that an
  old answer looks recent until the next probe ends. Not tested.

## What a move can cost

The clients move from A to B because A cannot be used.

- **Writes that A had committed but not sent are not on B.** They arrive when A
  comes back with its data. If A is lost, they are lost. If replication was already
  broken, these are all writes since it broke, and the balancer moves the clients all
  the same. If you do not want that, put B into maintenance while `/health` reports a
  fault ([commands](#move-the-clients-on-purpose)).
- **Rows changed on both sides keep one version.** If B changes a row whose last
  change on A had not arrived, the newer version wins when A returns and the
  other one goes to the [conflict log](../README.md#conflict-rules). Counters and
  balances can come out wrong without any error.
- **Rows deleted on one side and updated on the other are deleted.**
- **A UNIQUE constraint other than the primary key can stop replication** if both
  sides inserted the same value.
- A commit that was under way has an unknown result. The client has to check.
- Moving back too early repeats all of this in the other direction, and sessions on
  A read old rows. The example below therefore never moves back on its own.

After a move, look at `pgduet conflicts --since '1 day'` once replication is healthy.

## As a systemd user unit

Copy [pgduet-serve.service](../examples/routing/pgduet-serve.service) to
`~/.config/systemd/user/` and put in your own paths, node and address. The
configuration file holds the connection strings of both nodes. Keep passwords in
`~/.pgpass`.

```ini
[Unit]
Description=pgduet checks of node A for a load balancer
StartLimitIntervalSec=0

[Service]
ExecStart=/bin/bash %h/pgduet/bin/pgduet --config %h/.config/pgduet.conf serve --node a --listen 192.0.2.11:8432
Restart=on-failure
RestartSec=1

[Install]
WantedBy=default.target
```

```sh
systemctl --user daemon-reload
systemctl --user enable --now pgduet-serve
loginctl enable-linger "$USER"
journalctl --user -u pgduet-serve     # one line each time an answer changes
```

## HAProxy

The file is [haproxy.cfg](../examples/routing/haproxy.cfg).

```text
global
    maxconn 4096
    stats socket /run/haproxy/pgduet.sock mode 600 level admin

defaults
    mode tcp
    timeout connect 3s
    timeout check 3s
    timeout client 1h
    timeout server 1h

frontend pgduet
    bind 127.0.0.1:6432
    default_backend pgduet_writer

# All clients use one node. They move when it fails and stay there when it returns.
backend pgduet_writer
    # One entry: the node in use. The size is above maxconn, so that it is never dropped.
    stick-table type integer size 10k
    stick on int(1)
    option httpchk GET /writer
    http-check expect status 200
    default-server check port 8432 inter 2s downinter 1s fall 2 rise 2 on-marked-down shutdown-sessions
    server pgduet_a 192.0.2.11:5432
    server pgduet_b 192.0.2.12:5432 backup
```

- `pgduet_a` gets the clients at the start. When it fails, `pgduet_b` gets them. The
  stick table remembers the node in use, so **the clients stay on B when A returns**.
  A `backup` server without the table would send new clients back to A at once,
  while sessions on B are still open.
- **HAProxy forgets the table when it is started again or reloaded.** If the clients
  are on B then, move the word `backup` from the line of B to the line of A first.
  Otherwise new clients go to A.
- `on-marked-down shutdown-sessions` closes the sessions to the failed node, so that
  no client goes on writing there.
- Keep `fall` at 2 or more. One lost probe is a short 503, and with `fall 1` that is
  enough to move all clients.
- HAProxy also takes a node out when its `serve` does not answer, although the
  database works. The systemd unit starts `serve` again 1 s after a crash, in time for
  the next check. Before you stop it for longer, send `disable health` for that node as
  in [Rebuild a node](#rebuild-a-node).
- Do not add `option redispatch`. It sends a client to the other node before the
  first one counts as failed.
- If neither node answers 200, new connections are refused.
- PostgreSQL sees the balancer's address as the client. Allow that address in
  `pg_hba.conf`.
- Bind it where the applications run, or on an address only they can reach.

Another balancer has to do the same three things: use one node, keep it when the
other one returns, and close the sessions to a node that failed.

### Move the clients on purpose

This is also the way back to A after a failure. Check that replication is healthy,
and wait until both nodes have everything. For a move without conflicts stop the
application's writes before `wait`.

```sh
bin/pgduet check
bin/pgduet wait --timeout 60
echo "set server pgduet_writer/pgduet_b state maint" | sudo socat stdio /run/haproxy/pgduet.sock
echo "set server pgduet_writer/pgduet_b state ready" | sudo socat stdio /run/haproxy/pgduet.sock
```

The first command closes the sessions to B and sends the clients to A. Send the
second one when they have arrived. The clients then stay on A.

### Rebuild a node

`pgduet teardown` removes the subscription on both nodes, so **both answer 503**
until `init` has finished. Before you [rebuild B](../README.md#rebuilding-a-node),
tell HAProxy to keep the clients on A without asking:

```sh
echo "set server pgduet_writer/pgduet_b state maint" | sudo socat stdio /run/haproxy/pgduet.sock
echo "disable health pgduet_writer/pgduet_a" | sudo socat stdio /run/haproxy/pgduet.sock
# teardown, empty B, init and verify, as described there
# grant the monitoring account its rights on the pgduet schema again, on both nodes
curl http://192.0.2.11:8432/writer      # go on only when both say yes
curl http://192.0.2.12:8432/writer
echo "enable health pgduet_writer/pgduet_a" | sudo socat stdio /run/haproxy/pgduet.sock
echo "set server pgduet_writer/pgduet_b state ready" | sudo socat stdio /run/haproxy/pgduet.sock
```

While its checks are disabled, HAProxy does not notice that A fails.
`teardown --purge` also removes the [grants of the monitoring
account](operations.md#separate-monitoring-account). Without them `/writer` stays 503
(`local_unavailable`) on both nodes, and `enable health` would then take A out.

## One application writer

With [grants on one side only](operations.md#one-application-writer), start both
`serve` with `--app-role` and the login of the application:

```sh
bin/pgduet --config pgduet.conf serve --node a --app-role orders_app
```

`/writer` is then 200 only where this role may write to every managed table. The
clients follow the grants: revoke on A, wait, grant on B. If A fails, no node is
offered until a person has granted the role its rights on B. Nothing moves on its
own, neither forward nor back. `/writer` does not look for grants that are too wide.
Run `check --app-role orders_app --writer a` for that.

**A new managed table without a grant closes the node** and ends its sessions. Let
new tables have their grants from the start. Run this on the node the application
writes to, as the account that runs `pgduet ddl`, and move it together with the
other grants:

```sql
ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO orders_app;
```

## What was tested

`test/routing.sh` starts two PostgreSQL containers with separate networks for the
clients and for replication, and two `serve` with the default intervals. It checks a
healthy pair, a cut link, a stopped and a frozen node, both returns, a read-only node, a
node without free connections, changed grants, a rebuild and a standby. The table
shows one run each with PostgreSQL 16.16 and 19.0 on one arm64 machine with Docker
29.7.2 ([log](../test/results/routing-arm64-docker.log),
[log with 19](../test/results/routing-arm64-docker-pg19.log)).

| Event | Until `/writer` changed, 16 | 19 |
| --- | --- | --- |
| Replication link cut | no change (`/health` 503 after 8.7 s) | no change (8.8 s) |
| A stopped, counted from the end of `docker stop` | 0.4 s | 0.5 s |
| A frozen with `docker pause` | 5.6 s | 5.6 s |

- A change shows up at the next probe, so these times depend on when it falls into
  the interval. A frozen server is noticed after up to 7 s with the default options:
  2 s until the next probe and 5 s to connect. If it freezes during a probe, the
  answer expires after up to 10 s (`--stale-after`). The balancer adds its own delay.
- `/health` notices a cut link only when PostgreSQL gives the connection up. The test
  sets `wal_sender_timeout` and `wal_receiver_timeout` to 10 s. Their default is 60 s.
- `test/t00_writable.sh` checks `copying`, `node_identity`, the grants, and new and
  dropped tables on 16, 18 and 19.
- `test/test_serve.py` covers the HTTP answers, stale and lost probes and clients that
  hang, without a container.
- The systemd unit ran in the user session of systemd 257, in a container and with a
  stand-in for `psql` ([log](../test/results/routing-systemd257.log)). After SIGKILL
  `/writer` was 200 again after 1.1 s.

HAProxy 2.8.30 ran with this file in CI, on Ubuntu 24.04 with Docker 28.0.4 and
PostgreSQL 16.16 ([log](../test/results/routing-x86_64-ci-docker.log)). A client
opened a new connection for every write:

| Event | Without an accepted write | Clients afterwards |
| --- | --- | --- |
| A stopped, counted from the start of `docker stop` | 4.3 s | stayed on B when A returned |
| A frozen with `docker pause` | 8.1 s | stayed on B when A continued |
| Planned way back from B to A | 0.06 s | stayed on A |

These are single trials. At the end both nodes held the same rows, and no fewer than
the 1564 writes that the clients saw accepted. The same job started the systemd unit
with systemd 255. Check your own copy with `haproxy -c -f haproxy.cfg` and rehearse a
move in both directions before you use it.

Not tested: two real servers, two balancers, Podman, `socat` (the test sends the same
commands to the socket itself).

```sh
test/routing.sh                  # both parts
test/routing.sh haproxy          # one part
```

A part whose program is missing is skipped, and the script then ends with status 77.
Without HAProxy the first part still checks what `serve` tells a balancer in each step.
