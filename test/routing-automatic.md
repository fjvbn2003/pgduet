# Why B answered in the automatic routing experiment

[한국어](routing-automatic.ko.md) · [Operator approval](../docs/routing.md#haproxy)

> **Disposable tests only.** The [earlier configuration](routing-automatic.cfg)
> redirects connections without waiting for an operator. These notes cover
> `test/routing.sh haproxy` and the commands for the old fixture. Never use
> them against a live application.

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

This example keeps A and replaces B. If you are unsure which copy to keep,
stop writes on both nodes and reconcile the orders your application acknowledged.

**Drain B.** Confirm that new connections and writes reach A. Run these
commands one at a time. After the second command HAProxy cannot detect a
failure of A. Monitor A separately until you turn its checks back on.

```sh
echo "set server pgduet_writer/pgduet_b state maint" | sudo socat stdio /run/haproxy/pgduet.sock
echo "disable health pgduet_writer/pgduet_a" | sudo socat stdio /run/haproxy/pgduet.sock
```

Follow the [rebuild procedure](../README.md#rebuilding-a-node). Leave B intact
if `teardown --yes --purge` fails or [check-teardown.sql](../sql/check-teardown.sql)
returns any `f`. Both `/writer` endpoints return 503 while the subscriptions
are absent.

**Check the data and the grants separately.** Compare both copies with
`verify` after the copy finishes. Restore the [monitoring grants](../docs/operations.md#separate-monitoring-account)
that `--purge` removed on both nodes. In the example where both nodes accept
application writes, each of these requests should print `yes`.

```sh
curl -fsS http://192.0.2.11:8432/writer
curl -fsS http://192.0.2.12:8432/writer
```

For `local_unavailable`, check that the monitoring login can connect and
read its tables. If [only A takes application writes](../docs/routing.md#one-application-writer),
a `503` with `writer_missing` on B can be correct. Never grant access to B
just to get two `yes` responses. Run `check --app-role orders_app --writer a`,
test with the application login and leave B in `maint`.

**Resume checks on A.** Confirm that HAProxy marks A `UP`.

```sh
echo "enable health pgduet_writer/pgduet_a" | sudo socat stdio /run/haproxy/pgduet.sock
```

Only run the next command if you allow writes on both nodes and the
operator has cleared B for traffic. Skip it if only A takes writes.

```sh
echo "set server pgduet_writer/pgduet_b state ready" | sudo socat stdio /run/haproxy/pgduet.sock
```
