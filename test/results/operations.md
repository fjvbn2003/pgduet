# A write across a broken link

[Evidence in JSON](two-guest.json) · [Operations guide](../../docs/operations.md) · [한국어 운영 가이드](../../docs/operations.ko.md)

On 2026-12-14 UTC we wrote `v1` on A, waited for B to see it,
interrupted traffic between the guests and wrote `v2` on A. We read
a PostgreSQL row from both nodes at every step. Once traffic resumed, the
last value reached B without a promotion or a repair.

| Link | Read on A | Read on B | Check exit | Report |
| --- | --- | --- | --- | --- |
| Connected | `v1` | `v1` | 0 | Healthy |
| Partitioned | `v2` | `v1` | 1 | `b_unavailable` |
| Reconnected | `v2` | `v2` | 0 | Healthy |

A used a local psql client for its own database and the peer address for B. On a separate Docker admin network, both probes can stay reachable while an apply worker or slot fails. The reason codes can differ.

## How we checked

- Two x86-64 KubeVirt guests on separate workers, each with 4 vCPUs and
  5 GiB provisioned memory, Rocky Linux 9.8, SELinux enforcing and
  rootless Podman 5.8.2. Both used `docker.io/library/postgres:16`. The
  recording includes the container image ID and SHA-256 of the code.
- A temporary rule inside guest B dropped traffic to and from A.
  An independent management path stayed available. The observer ran
  `pgduet check --json --timeout 3` on site A with the pair settings.
  It waited for each row of the table above, then ran `verify --wait 60`.
- Prometheus 3.5.0 `promtool check metrics` accepted both the direct
  `check --prometheus` output and the textfile from `duet-lab collect`.

This is a functional trial with one writer. Timing includes polling and
command startup. It cannot establish a loss bound, a latency target or a
guarantee of convergence after conflicting writes.

## Try the same sequence locally

From [Duet Lab](https://github.com/fjvbn2003/duet-lab), run the following
with a local Docker engine. The disposable Docker networks reproduce the
three observations using containers on one machine. See the [differences
between the two rigs](https://github.com/fjvbn2003/duet-lab/blob/main/docs/validation.md).

```sh
./duet-lab run postgres --json evidence.json --report report.html
```

### Additional database checks

In an earlier Docker run, initialization and monitoring passed 62 checks on
each of PostgreSQL 16, 17, 18 and 19. The dedicated role could read the
metadata needed for monitoring. It could neither read the fixture's
application table nor insert a heartbeat. A full mixed 16.16 / 19.0 run
passed 394 checks, with four version-dependent skips. These counts come
from a separate disposable Docker guest.

```sh
test/offline.sh
test/run.sh t00
```

Run the container tests only on a disposable host. [Version matrix](../../docs/versions.md).

## One application writer

[Application login tests](application-writer.md) · [Observations](application-writer.json)

With the client routed to A we blocked traffic between the servers.
An actual INSERT on B failed. We closed both writers, reconnected and
verified both copies before opening only B. Both hosts then had two rows.

## Large transactions and a SQL upgrade

[Access patterns and timing](tombstone-plan.md) · [Raw measurements](tombstone-plan.json)

In the application login drill we used the previous SQL through the
partition. With writes closed and the link restored, we previewed the
upgrade, applied it and checked grants again. After the handoff we
inserted 150,000 rows on B and deleted half. Both databases retained
the two original rows plus the same 75,000 new rows.

The Docker suite passed 429 checks on 16.16 with eight version-specific
skips. A mixed pair running 17.12 and 18.7 passed 439 checks with three skips. We also ran
the 33 initialization and upgrade checks on 16.16 with 19.0 and on
two 19.0 servers.

## Rolling reboot

[Machine-readable observations and source hashes](rolling-reboot.json)

On 2026-12-14 UTC we used two Rocky Linux 9.8 KubeVirt guests
on separate workers, rootless Podman 5.8.2, SELinux enforcing and lingering
user sessions. After moving the services to systemd with a fixture,
we rebooted B and then A. We required a changed kernel boot ID for each
restart and checked systemd, the read-only probe, both copies and `verify`.
The writer was idle during each reboot.

| Operation | Both read before the next write | Both read after |
| --- | --- | --- |
| Move to Quadlet | `v1` | `v2` |
| Reboot B | `v2` | `v3` |
| Reboot A | `v3` | `v4` |

The test used a Quadlet fixture around two initialized PostgreSQL 16 volumes. pgduet manages logical replication. The database service manager belongs to the operator.

These are orderly guest restarts with intact disks. They do not establish
availability under load, safety after a simultaneous outage or recovery
from lost storage. No role change is authorized by a restart.
