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

On Docker, the initialization and monitoring tests passed 62 checks on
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
