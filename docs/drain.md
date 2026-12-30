[pgduet](../README.md) / [One application writer](operations.md#one-application-writer) / [한국어](drain.ko.md)

# One more order after we revoked write access

A and B both show order 1. On A the app has inserted order 2 but hasn't sent
`COMMIT` yet. Anyone reading from another connection still sees just order 1.

We revoked the app's write access on A. It never had write access on B.
A fresh attempt to insert order 3 failed on both nodes with `42501`.
The `--writer none` check passed.

**What happens if the original connection sends `COMMIT` now?**

![Order 2 reached both copies after the revoke. The extra check held at steps 1, 2 and 4 and passed at 3 and 5.](drain.svg)

Order 2 landed on A and replicated to B. The app had finished the `INSERT`
before we revoked the grant. Even after committing, it kept the connection open.

Compare rows 3 and 4. Same orders, same grants. All the app did was log back in.
That's how quickly a passing result can go stale.

## If you're on call

1. Block new requests and reconnects. Include direct connections, background
   jobs and pools. If you can't inspect both servers, stop the handoff.
2. Check outstanding orders with the app owner. Use the request log and payment
   records to decide how to finish each transaction. After revoking writes, run
   this check from a [separate monitoring account](operations.md#separate-monitoring-account).
   Substitute the **actual login** the app uses.

   ```sh
   bin/pgduet check --app-role orders_app --writer none --check-drain --json
   ```

3. Check both the exit status and the JSON. Keep the command and time alongside
   the report. A passing report has empty `reasons` with or without the extra check.

| Result | Follow up |
| --- | --- |
| `a_app_sessions` | A still has a connection for this login. Idle sessions count. Check whether the pool opens another one. |
| `b_prepared_transactions` | A transaction in this database on B is waiting for a two-phase commit decision. It may belong to another user. Check the transaction coordinator's records. |
| `a_drain_check` | A could not confirm the grants and connection state. Check the monitor's access to the views, database and node identity. |
| Other error, missing or unreadable output | Keep the route closed. Review the [health checks](operations.md). |
| Exit 0 and `healthy: true` | Each node passed when queried. Keep reconnects blocked while you reconcile orders. |

The prefix (`a_` or `b_`) identifies the node. This command leaves sessions and
transactions alone. Guessing the outcome of a prepared transaction can leave
your orders out of step with the payment processor.

If you tested write refusals using the app login, close those connections too.
Run the check again. With access to the data, run `bin/pgduet verify --wait 60 --fk`.
Both copies could be missing the same acknowledged order. Check
[the IDs the app acknowledged](routing.md) before the operator decides
[whether to proceed](operations.md#one-application-writer).

## Count what's left

Open a fresh monitoring connection to the **target database** on each node.
Replace `orders_app` with the actual login. A new connection avoids reusing
statistics cached in a previous transaction.

```sql
SELECT (SELECT count(*) FROM pg_catalog.pg_stat_activity
        WHERE datname = current_database() AND usesysid = app.oid) AS app_sessions,
       (SELECT count(*) FROM pg_catalog.pg_prepared_xacts
        WHERE database = current_database()) AS prepared_transactions
FROM pg_catalog.pg_roles AS app
WHERE app.rolname = 'orders_app' AND app.rolcanlogin
  AND EXISTS (SELECT FROM pg_catalog.pg_stat_activity
              WHERE pid = pg_backend_pid() AND datname = current_database());
```

At step 1 this returns `1 | 0` on A and `0 | 0` on B. The first count
includes idle connections. A failed query or an empty result means you couldn't
check. Even with `0 | 0` you still need to check grants and replication.

## What it can miss

Use `--check-drain` only with `--app-role … --writer none` on the pair.
It reads [sessions](https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ACTIVITY-VIEW)
and [prepared transactions](https://www.postgresql.org/docs/current/view-pg-prepared-xacts.html)
in the current database on each node. A session that logged in under another
name and used `SET ROLE` won't count as the app login. Neither will work in a
different database or a connection opened after the check. A and B are sampled
at different times. `serve` and `check --node` don't perform this extra check.

## Try it

[Run the order experiment in Duet Lab](https://github.com/fjvbn2003/duet-lab/blob/main/examples/approved_route/README.md#commit-after-revoking-access).
It starts two disposable databases in local Docker, replicates order 1, inserts
order 2 and tries order 3 from fresh connections at all five steps.
In the [observations](../test/results/check-drain.json), `visible_orders` comes
from **other connections**. The original connection could see both orders
as soon as it inserted the second one.

We repeated both Docker runs on two KubeVirt guests on separate physical hosts,
with one database per guest over WireGuard. In the recording, compare each
`two_guests` entry's `result` with its counterpart in `local`. The guest records
identify the image by its requested digest. Docker's local image ID can differ
between platforms.

The [regression test](../test/t00_writer.sh) also covers a rollback on A.
On B it checks that a transaction prepared by a different user keeps the handoff
on hold even after disconnecting. Leave production database settings alone.
