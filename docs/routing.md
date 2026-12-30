# Sending clients to one node

[한국어](routing.ko.md) · [One application writer](operations.md#one-application-writer) · [Monitoring](operations.md) · [Overview](../README.md)

Both databases can accept writes. During a partition, updates to the same
row at both sites can lose one change. The [HAProxy example](#haproxy)
sends clients to one server chosen by the operator. If it fails, the proxy
stops accepting connections. It never redirects them to the other server.

## Before you use it

- `pgduet serve` checks the nodes. It changes no grants, settings or rows.
- **Check which clients can reach PostgreSQL directly.** Include other
  proxies and existing connections.
- Without `--app-role`, both `/writer` probes can return 200. Enable the
  [application login check](#one-application-writer) and review
  [what a move can cost](#what-a-move-can-cost).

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
| `/health` | The pair passes the same checks as `pgduet check`. Also checked on both sides by the proxy. | 503 |
| `/state` | Always. JSON with both results, all reasons, the age of each answer and the lag. | |

**Which response can the proxy use?** When we started the probe with both
databases unreachable, `/writer` and `/health` returned 503. `/state` returned
200 with `writer.ready` and `health.ready` both false. A monitor that checks
only the status code of `/state` would have sent traffic to a failed node.

Use `/writer` to check the **already selected** server. An operator still
decides which server can receive writes. In the
[two-guest exercise](../test/results/ubuntu/approved-route.json)
the server recovered before the proxy reopened. A direct connection with
write privileges could bypass that hold. Isolate those connections too.

`GET`, `HEAD` and `OPTIONS` get the same status. Another path is 404, another
method 405, a request above 8 KiB 431, and one that takes longer than 5 s 408. At
most 64 connections are open at a time. More are closed at once.

**A broken replication link can leave `/writer` at 200.** Use `/health` or
[`check`](operations.md#is-replication-healthy) to detect it. This example
closes the application route on a failed `/health` even if `/writer` still succeeds.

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

Run `serve` with a [separate monitoring login](operations.md#separate-monitoring-account).
If the application fills the connection pool on the server, an ordinary
monitor cannot connect either. A healthy server can then answer 503.

In our two-node test, the writer probe on A can overlap with the pair
checks from A and B. With three reserved slots we saw all three probes
refused together. This example leaves two more slots for overlap during
login. [PostgreSQL applies the setting at restart](https://www.postgresql.org/docs/16/runtime-config-connection.html#GUC-RESERVED-CONNECTIONS).

```sql
ALTER SYSTEM SET reserved_connections = 5;
GRANT pg_use_reserved_connections TO orders_monitor;
```

With `max_connections = 40` and three superuser slots that leaves 32
ordinary connections. Size the pool for your own traffic. Test with the
ordinary slots full and watch the server log for rejected probes. A 200
from `/writer` still says nothing about space for the next client.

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

Before redirecting writes from an unavailable A to B, account for these cases.

- **Writes committed on A but never sent to B are missing on B.** Losing A
  can lose those orders. [Close the previous route](#move-the-clients-on-purpose)
  and check both acknowledged and unanswered requests.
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

A answers again. Can the application take orders? Look at the
[two-guest record](../test/results/ubuntu/approved-route.json) and
[follow order 2](https://fjvbn2003.github.io/duet-lab/route.html?lang=en&step=1).
A direct connection could still insert a row while the proxy was closed.

[This configuration](../examples/routing/haproxy.cfg) listens on `127.0.0.1:16432`.
**Only A gets application connections.** HAProxy probes B as well. A failed
check on either side closes existing sessions and refuses new ones. The route
stays `HELD` when both servers recover. Plan for downtime during maintenance too.

1. Give both `serve` processes the same `--app-role orders_app`. Add the option
   to the sample systemd units above. Check `pg_hba.conf` and firewall rules.
   Block direct connections and drain any sessions that bypass the proxy.
2. Expect `200` for both `/health` responses and A's `/writer`. B's `/writer`
   must return `503` with `no: writer_missing`. A different 503 stops the review.
   A missing grant on just one table is enough to produce that response.
   [Check every grant](operations.md#one-application-writer) and try a write
   as the application account to confirm that B refuses it.
3. Look up both acknowledged and unanswered order IDs on both servers.
   Keep retries and approval on hold until you can account for each request.

### Rehearse the decision

Tested with HAProxy 3.2.31 and Lua 5.4.9. Follow the [Duet Lab setup and operator steps](https://github.com/fjvbn2003/duet-lab/blob/957ee88004d012a9788ded8b22fd4506c4ae1f8b/examples/approved_route/README.md).
Run these from the root of that checkout. The first command simulates the
servers. The second prints a configuration. Neither alters a running service.

```sh
python3 -B examples/approved_route/rehearse.py pgduet A --expiry
python3 -B examples/approved_route/config.py pgduet A --a 192.0.2.11 --b 192.0.2.12
```

The exercise waits 61 seconds after issuing a review number. Stop if the
expired number opens the route, or if the same client session still works
after the peer disappears and comes back.

On a separate test host, replace the example addresses with your two server
addresses. Verify the [approval script](https://github.com/fjvbn2003/duet-lab/blob/957ee88004d012a9788ded8b22fd4506c4ae1f8b/examples/approved_route/approval.lua) against the
SHA-256 at the top of the configuration. Place it at `/etc/duet-route/approval.lua`.
Limit access to `/run/duet-route` to the proxy and its administrators. HAProxy
needs to create its socket there. Run `haproxy -c -f haproxy.cfg`. A missing
script must fail validation. Keep the approval check in place.

```text
# Start closed. Select one application destination. Only probe B, never route to it.
# Setup and the rehearsal are in docs/routing.md and docs/routing.ko.md.
# Requires HAProxy with Lua and the reviewed script from Duet Lab.
# https://github.com/fjvbn2003/duet-lab/blob/957ee88004d012a9788ded8b22fd4506c4ae1f8b/examples/approved_route/approval.lua
# SHA256  567e439a2966afe48dc30358a87c5b510eb0655d84bcc94ab2ea41a03daf4318
global
    stats socket /run/duet-route/pgduet.sock mode 600 level admin
    tune.lua.bool-sample-conversion normal
    lua-load /etc/duet-route/approval.lua pgduet

defaults
    mode tcp
    retries 0
    timeout connect 2s
    timeout check 2s
    timeout client 1h
    timeout server 1h

frontend application
    bind 127.0.0.1:16432
    tcp-request content reject unless { lua.duet-approved -m bool }
    default_backend pgduet

backend pgduet
    option httpchk
    http-check connect addr 192.0.2.12 port 8432
    http-check send meth GET uri /health
    http-check expect status 200
    http-check expect hdr name content-length value -m str 4
    http-check expect string "yes\n"
    http-check connect addr 192.0.2.12 port 8432
    http-check send meth GET uri /writer
    http-check expect status 503
    http-check expect hdr name content-length value -m str 19
    http-check expect string "no: writer_missing\n"
    http-check connect port 8432
    http-check send meth GET uri /health
    http-check expect status 200
    http-check expect hdr name content-length value -m str 4
    http-check expect string "yes\n"
    http-check connect port 8432
    http-check send meth GET uri /writer
    http-check expect status 200
    http-check expect hdr name content-length value -m str 4
    http-check expect string "yes\n"
    server A 192.0.2.11:5432 check init-state fully-down inter 2s fall 1 rise 2 on-marked-down shutdown-sessions
```

Send `duet status` to the admin socket at `/run/duet-route/pgduet.sock`.
In `HELD pgduet A 192.0.2.11:5432 healthy`, `healthy` reports the
checks and `HELD` still refuses clients. After the checks above, the operator
can request `duet review`. Read back the destination. Only if it matches,
send `duet approve pgduet A <new number>` within 60 seconds. An open
route stays open past 60 seconds. Use `duet hold` to close it.

The example has no TLS. Checks may miss a short outage between samples.
Start a fresh review after a restart. Overlapping proxy processes were
outside this test.

### Move the clients on purpose

Pause new requests and send `duet hold` to the proxy. Stop the old proxy,
block direct connections and drain the pools. Revoke writes on A.
[Check for old sessions and prepared work](drain.md) on both nodes. An order
entered before the revoke can still commit. Reconcile the copies with
acknowledged order IDs while the route stays closed.

Only after operator review, grant writes on B and [check both sets of grants](operations.md#one-application-writer).
Select B in the generator and start a single proxy. Check the destination and
both probe responses before asking for fresh approval.

### Rebuild a node

To keep A and rebuild B, stop writes to both and hold the route. Stop if B
has orders missing on A. Follow the [rebuild procedure](../README.md#rebuilding-a-node).
Preserve B if teardown fails or [check-teardown.sql](../sql/check-teardown.sql)
returns any `f`. Both `/writer` endpoints may return 503 while the subscriptions
are gone. Keep the checks enabled.

Compare the copies with `verify`. Restore the [monitoring grants](operations.md#separate-monitoring-account)
on both nodes. Run `check --app-role orders_app --writer a` and test with the
application login. Never grant access on B to get two `yes` responses.
Keep the route closed until both the orders and the grants check out.

Send `duet hold` and check `duet status` first. Inspect both headers and bodies below.
Expect `writer_missing` on B and both `/health` checks to pass.
These requests leave the route closed.

```sh
curl -sS -i --max-time 5 http://192.0.2.11:8432/writer
curl -sS -i --max-time 5 http://192.0.2.12:8432/writer
curl -sS -i --max-time 5 http://192.0.2.11:8432/health
curl -sS -i --max-time 5 http://192.0.2.12:8432/health
```

Request a new `duet review` only after reconciling the results and orders.

### If you already use the earlier file

The earlier example sent connections to B when A stopped answering.
`test/routing.sh haproxy` still reproduces that behavior with the
[automatic routing fixture](../test/routing-automatic.cfg). It does not wait
for approval. The HAProxy 2.8.30 results below refer to that experiment. [Reading the old logs](../test/routing-automatic.md)

The new listener uses port **16432** in place of 6432. Updating a checkout will not replace a
running proxy. Pause writes and inventory the old listeners, sockets and
sessions first. If validation fails, stay closed and investigate. Restoring
the previous file would also restore automatic redirection.

## One application writer

Suppose [only A grants write access](operations.md#one-application-writer)
to `orders_app`. Give both `serve` processes that application login to
check. Run one line on each server, using its own node letter.

```sh
bin/pgduet --config pgduet.conf serve --node a --app-role orders_app
bin/pgduet --config pgduet.conf serve --node b --app-role orders_app
```

An outage on A grants no rights on B. B still answers `503` with
`writer_missing` on `/writer`. [Test with the application login](../test/results/application-writer.md)
to confirm that a direct write to B also fails.

**What if A restarts?** If the grant is still in place, `/writer` on A can
turn 200 again. To keep writes closed pending operator review, send `duet hold`
before restarting A and block direct connections and existing
sessions as well. Use `check --app-role orders_app --writer a` to audit
both nodes for excessive grants. `/writer` does not check for those.

**A new managed table without a grant closes the node** and ends its sessions. Let
new tables have their grants from the start. Run this on the node the application
writes to, as the account that runs `pgduet ddl`, and move it together with the
other grants:

```sql
ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO orders_app;
```

## Two successes, two rows. Which order is missing?

Suppose the app sends three orders. It gets two successful replies, and B
holds two orders. Can you send traffic to B?

![The app saw success for requests 1 and 3. B has 1 and 2, including the request that timed out.](requests.svg)

**Find order 3 first.** You told the customer it went through, but B has no
record of it. Keep B isolated and compare A with the application log.
Order 2 already exists. Retrying it with a new ID could place a second order.

`pgduet verify` compares A with B. If both copies lost order 3, you need an
independent record of the replies to spot the loss. The [routing test](../test/routing.sh)
numbers each request from its reconnecting client. Once replication catches up,
and again after rebuilding B, it checks that each acknowledged ID appears
exactly once on each node. The [comparison tests](../test/test_routing_examples.py)
include the example above and reject it even though the totals match.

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

HAProxy 2.8.30 ran with the automatic routing fixture in CI, on Ubuntu 24.04 with Docker 28.0.4 and
PostgreSQL 16.16 ([log](../test/results/routing-x86_64-ci-docker.log)). A client
opened a new connection for every write:

| Event | Without an accepted write | Clients afterwards |
| --- | --- | --- |
| A stopped, counted from the start of `docker stop` | 4.3 s | stayed on B when A returned |
| A frozen with `docker pause` | 8.1 s | stayed on B when A continued |
| Planned way back from B to A | 0.06 s | stayed on A |

These are single trials. At the end both nodes held the same rows, and no fewer than
the 1564 writes that the clients saw accepted. The same job started the systemd unit
with systemd 255. These timings do not predict recovery time with approval.

This automatic routing experiment used one host and one proxy. It did not use
Podman or `socat`. The script spoke to the socket directly.

```sh
test/routing.sh                  # both parts
test/routing.sh haproxy          # one part
```

A part whose program is missing is skipped, and the script then ends with status 77.
Without HAProxy the first part still checks what `serve` tells a balancer in each step.
