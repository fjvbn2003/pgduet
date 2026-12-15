# Benchmarks

Start with the [current single-writer comparison](../test/results/paired-benchmark.md).
It includes all runs, the native logical replication baseline and
post-run data checks on three systems. The earlier experiments below
used their own workload and sampling rules.

## Earlier VM tests

What pgduet costs, measured on two virtual machines on two different physical
machines, next to the same measurements without replication and with plain
built-in logical replication. Every number here was measured; anything not
measured says so. Failure scenarios are in [scenarios.md](scenarios.md).

## Environment

- **Node 1** and **node 2**: one KubeVirt VM each, on two different physical
  machines (node 1's host: 22 logical CPUs, 32 GB; node 2's host: 24 logical
  CPUs, 64 GB). Each VM: 2 vCPU, 4 GiB of memory (3.6 GiB visible), 20 GiB
  root disk on the host's local disk. The hosts ran other workloads at the
  same time; the VMs ran nothing but PostgreSQL and the test.
- Rocky Linux 9.8 (kernel 5.14.0-687), PostgreSQL 16.16 from the PGDG
  repository. Default settings except `wal_level = logical`,
  `max_slot_wal_keep_size = 1GB`, `wal_retrieve_retry_interval = 1s`,
  `max_wal_senders = 16`, `max_replication_slots = 16`.
- Network between the VMs (the cluster's pod network across two hosts): 100
  pings, median 0.685 ms, 95th percentile 1.130 ms, minimum 0.394 ms,
  maximum 1.280 ms.
- Disk: `pg_test_fsync`, `fdatasync` 8 kB writes: node 1 4.9 ms per flush
  (about 206 per second), node 2 8.8 ms (about 113 per second). **Every
  number below is bounded by this.** A commit waits for one flush, so a
  single client cannot do more than about 200 (node 1) or 110 (node 2)
  commits per second; more clients share flushes (group commit), which is why
  throughput grows with the number of clients while latency stays the same.
- Not measured: the disk model and whether the hosts' disks have a write
  cache; the hosts' CPU models (the VMs see a generic virtual CPU model).

## 1. Load on node 1 only (`test/bench.sh`)

The same workload as the container measurement in the README, so the two can
be compared: `pgbench -N` (one UPDATE of `pgbench_accounts`, one SELECT, one
INSERT into `pgbench_history` per transaction), scale 10, 8 clients, 30
seconds per run, all load on node 1, the client on node 1. `pgbench_history`
gets a `bigserial` primary key in every mode. 6 runs per mode; the first is a
warm-up and is dropped; the table shows the median of the other 5.

| Mode | TPS, median (range) | Latency, median | Node 2 caught up after the run, median |
|---|---|---|---|
| no replication | 1,362 (1,355 to 1,380) | 5.81 ms | n/a |
| built-in logical replication, both directions | 1,348 (1,326 to 1,357) | 5.89 ms | 0.9 s |
| pgduet | 1,242 (1,196 to 1,278) | 6.37 ms | 1.3 s |

pgduet ran 8.8 % below no replication and 7.9 % below plain logical
replication; the ranges do not overlap. Unlike in containers (below), the
spread between runs here is small (2 to 7 %), so the difference is real.

## 2. Load on both nodes at once (`test/load.sh`)

Each node runs its own `pgbench` locally (over the Unix socket, as OS user
`postgres`) against a table `kv` of 100,000 rows (`id bigserial`, an `int`,
100 bytes of padding). 30 seconds per run, 6 runs per row, the first dropped,
median of the other 5. Four modes:

- **none**: no replication; each node takes its own load.
- **plain**: built-in logical replication in both directions
  (`origin = none`). The nodes write **disjoint keys** (node 1 odd, node 2
  even), since plain replication cannot survive conflicts.
- **pgduet**: pgduet, the same disjoint keys. This is the cost of pgduet itself.
- **pgduet_conflict**: pgduet, both nodes write the **same** keys at random,
  so conflicts happen all the time and are resolved.

Two mixes: *update* is 100 % `UPDATE kv SET v = ... WHERE id = key`; *mixed*
is 60 % UPDATE, 20 % INSERT (a new id from the sequence), 20 % DELETE by key.

**Max lag** is the largest amount of WAL either node had not yet confirmed to
the other, sampled every second during the run; **catch-up** is the time after
the run until both directions confirmed everything (sampling resolution
about 0.5 s). **Failed tx** counts transactions pgbench reported as failed
over all 5 runs.

| Mode | Mix | Clients per node | TPS node 1 + node 2 | TPS node 1 / node 2 | p50 ms node 1 / node 2 | p95 ms | p99 ms | Max lag | Catch-up s | Failed tx |
|---|---|---|---|---|---|---|---|---|---|---|
| none | update | 4 | 891 | 671 / 227 | 5.73 / 16.79 | 7.9 / 17.8 | 11.0 / 50.2 | - | - | 0 |
| none | update | 16 | 3,552 | 2,656 / 896 | 5.71 / 16.51 | 7.2 / 17.7 | 10.3 / 50.0 | - | - | 0 |
| none | update | 32 | 7,013 | 5,204 / 1,797 | 5.72 / 16.04 | 7.3 / 17.5 | 10.0 / 49.0 | - | - | 0 |
| plain | update | 4 | 900 | 675 / 225 | 5.69 / 16.84 | 7.6 / 17.8 | 10.2 / 58.9 | 116 kB | 0.5 | 0 |
| plain | update | 16 | 3,524 | 2,618 / 900 | 5.71 / 16.83 | 7.8 / 18.0 | 10.9 / 50.5 | 154 kB | 0.5 | 0 |
| plain | update | 32 | 7,039 | 5,303 / 1,761 | 5.60 / 16.99 | 7.6 / 18.8 | 9.9 / 59.1 | 142 kB | 0.5 | 0 |
| pgduet | update | 4 | 860 | 628 / 231 | 5.88 / 16.79 | 9.2 / 17.6 | 13.3 / 41.8 | 99 kB | 0.5 | 0 |
| pgduet | update | 16 | 3,434 | 2,520 / 906 | 5.79 / 16.85 | 8.9 / 18.2 | 11.7 / 42.8 | 176 kB | 0.5 | 0 |
| pgduet | update | 32 | 6,648 | 4,864 / 1,780 | 5.80 / 16.95 | 9.1 / 19.0 | 12.7 / 42.7 | 284 kB | 0.4 | 0 |
| pgduet_conflict | update | 4 | 877 | 646 / 231 | 5.84 / 16.79 | 8.9 / 17.6 | 11.8 / 41.8 | 688 kB | 0.5 | 0 |
| pgduet_conflict | update | 16 | 3,587 | 2,673 / 912 | 5.67 / 16.86 | 7.4 / 18.3 | 9.9 / 41.8 | 184 kB | 0.5 | 0 |
| pgduet_conflict | update | 32 | 7,022 | 5,245 / 1,777 | 5.59 / 16.96 | 7.3 / 19.2 | 10.1 / 50.1 | 205 kB | 0.5 | 0 |
| none | mixed | 4 | 1,113 | 877 / 245 | 5.64 / 16.76 | 6.4 / 17.3 | 9.4 / 41.8 | - | - | 0 |
| none | mixed | 16 | 13,539 | 12,081 / 1,458 | 0.07 / 15.57 | 5.8 / 17.1 | 7.4 / 38.3 | - | - | 0 |
| none | mixed | 32 | 33,351 | 25,767 / 7,176 | 0.07 / 0.16 | 5.7 / 16.4 | 7.1 / 18.0 | - | - | 0 |
| plain | mixed | 4 | 1,097 | 847 / 249 | 5.57 / 16.75 | 7.1 / 17.4 | 9.9 / 42.1 | 2,171 kB | 0.5 | 0 |
| plain | mixed | 16 | 12,905 | 11,486 / 1,419 | 0.09 / 15.82 | 5.9 / 17.5 | 8.2 / 40.6 | 91 kB | 0.5 | 0 |
| plain | mixed | 32 | 31,762 | 24,731 / 6,504 | 0.08 / 0.17 | 5.8 / 16.9 | 7.9 / 30.0 | 156 kB | 0.2 | 0 |
| pgduet | mixed | 4 | 1,018 | 794 / 238 | 5.80 / 16.75 | 8.9 / 17.6 | 11.8 / 50.1 | 97 kB | 0.5 | 0 |
| pgduet | mixed | 16 | 11,187 | 9,832 / 1,356 | 0.11 / 15.72 | 6.6 / 17.9 | 9.7 / 50.1 | 115 kB | 0.5 | 0 |
| pgduet | mixed | 32 | 27,086 | 20,811 / 6,725 | 0.12 / 0.36 | 6.4 / 16.9 | 9.3 / 19.1 | 188 kB | 0.3 | 0 |
| pgduet_conflict | mixed | 4 | 1,072 | 802 / 269 | 5.66 / 16.72 | 6.7 / 17.6 | 9.5 / 52.0 | 107 kB | 0.5 | 0 |
| pgduet_conflict | mixed | 16 | 9,788 | 7,404 / 2,383 | 0.18 / 0.74 | 6.1 / 17.4 | 8.1 / 27.3 | 225 kB | 0.4 | 0 |
| pgduet_conflict | mixed | 32 | 31,762 | 23,100 / 8,723 | 0.10 / 0.20 | 5.9 / 16.7 | 7.7 / 18.0 | 145 kB | 0.3 | 0 |

How to read it:

- **The update mix is the honest comparison.** Every transaction changes one
  row and waits for one disk flush. pgduet with disjoint keys ran 3 to 5 %
  below no replication (860 against 891, 3,434 against 3,552, 6,648 against
  7,013) and 2 to 6 % below plain replication; its p95 latency on node 1 was
  about 1.5 ms higher (the trigger work), and its p50 the same within 0.2 ms.
  With every key contended (pgduet_conflict) the throughput was the same as
  without replication; contention between the two nodes does not slow the
  writers down, because conflicts are resolved by the apply worker after the
  fact.
- **Node 2 is about three times slower than node 1 in every mode**, including
  without replication: its disk flush takes 8.8 ms against 4.9 ms. That is
  the disk, not pgduet.
- **Replication kept up.** In every row with replication, the largest backlog
  was under 3 MB (mostly 100 to 300 kB), and both directions were caught up
  within about half a second after the load stopped. No transaction failed.
- **Do not read the mixed rows at 16 and 32 clients as throughput.** The
  DELETEs remove keys from the range the UPDATEs and DELETEs pick from, and
  the INSERTs add rows outside it (new sequence values). After a few runs most
  UPDATEs and DELETEs match no row: those transactions write nothing, commit
  without a disk flush, and finish in a tenth of a millisecond (see the p50
  column). The numbers then mostly count no-op transactions, and how many
  there were depends on how many keys earlier runs deleted. The share of
  no-op transactions was not measured. At 4 clients the effect is small and
  the mixed rows agree with the update rows.

## 3. A long run with partitions (`test/soak.sh`)

Both nodes write the same 20,000 keys at a steady 200 transactions per
second each (4 clients per node, `pgbench --rate`; 55 % UPDATE, 20 % INSERT ... ON
CONFLICT DO UPDATE, 5 % UPDATE of a 1.3 kB value, 20 % DELETE) for 65 minutes, with two firewall
partitions of 5 minutes (minutes 16 to 20 and 39 to 43). Once a minute the
script records each node's memory in use (whole VM), root disk in use,
`pg_wal`, database size, WAL held by the slot for the peer, tombstones and
conflicts. The question: does anything grow without bound? Each cell below is node 1 / node 2.

Result: 779,226 transactions on node 1 and 781,868 on node 2, none failed;
both nodes kept accepting writes during both partitions; after the load
stopped both directions were caught up at once and `verify` found the nodes
identical. After each partition, the backlog was applied within the next
one-minute sample.

| Minute | State | Memory node 1 / node 2 MiB | Root disk used MiB | pg_wal MiB | Database MiB | WAL held for the peer MiB | Tombstones | Conflicts (cumulative) |
|---|---|---|---|---|---|---|---|---|
| 0 | up | 611 / 499 | 1563 / 1660 | 192.0 / 272.0 | 9.2 / 9.9 | 0.0 / 0.0 | 0 / 19 | 0 / 0 |
| 5 | up | 601 / 504 | 1569 / 1664 | 192.0 / 272.0 | 16.7 / 16.6 | 7.3 / 3.3 | 16624 / 16642 | 9 / 0 |
| 10 | up | 611 / 514 | 1577 / 1672 | 192.0 / 272.0 | 19.0 / 19.0 | 3.5 / 6.7 | 29130 / 29140 | 9 / 1 |
| 15 | up | 602 / 509 | 1578 / 1673 | 192.0 / 272.0 | 21.5 / 21.4 | 1.5 / 2.2 | 41198 / 41212 | 16 / 2 |
| 16 | partitioned | 607 / 509 | 1579 / 1675 | 192.0 / 272.0 | 22.0 / 21.9 | 0.2 / 3.7 | 43557 / 43566 | 17 / 2 |
| 17 | partitioned | 606 / 509 | 1576 / 1677 | 192.0 / 272.0 | 22.2 / 22.1 | 3.9 / 7.4 | 44720 / 44744 | 17 / 2 |
| 18 | partitioned | 607 / 511 | 1564 / 1661 | 176.0 / 256.0 | 22.4 / 22.3 | 7.5 / 11.0 | 45875 / 45938 | 17 / 2 |
| 19 | partitioned | 606 / 511 | 1564 / 1661 | 176.0 / 256.0 | 22.6 / 22.5 | 11.1 / 14.7 | 47061 / 47141 | 17 / 2 |
| 20 | partitioned | 604 / 507 | 1565 / 1661 | 176.0 / 256.0 | 22.8 / 22.8 | 18.0 / 22.1 | 48225 / 48339 | 17 / 2 |
| 21 | healing | 606 / 512 | 1565 / 1661 | 176.0 / 256.0 | 23.1 / 23.0 | 25.0 / 28.6 | 49491 / 49583 | 17 / 2 |
| 25 | up | 604 / 516 | 1582 / 1679 | 176.0 / 256.0 | 36.2 / 36.2 | 6.9 / 7.8 | 65163 / 65172 | 15586 / 15561 |
| 30 | up | 600 / 519 | 1582 / 1647 | 176.0 / 224.0 | 38.5 / 38.4 | 6.9 / 7.5 | 77108 / 77125 | 15591 / 15562 |
| 35 | up | 606 / 511 | 1565 / 1647 | 160.0 / 224.0 | 41.1 / 40.9 | 6.1 / 6.5 | 89111 / 89116 | 15597 / 15562 |
| 39 | partitioned | 602 / 513 | 1573 / 1635 | 160.0 / 208.0 | 42.8 / 42.7 | 0.5 / 1.9 | 98645 / 98646 | 15601 / 15563 |
| 40 | partitioned | 604 / 513 | 1573 / 1635 | 160.0 / 208.0 | 43.0 / 42.9 | 7.2 / 9.1 | 99843 / 99858 | 15601 / 15563 |
| 41 | partitioned | 607 / 509 | 1573 / 1635 | 160.0 / 208.0 | 43.3 / 43.1 | 15.8 / 17.3 | 101061 / 101089 | 15601 / 15563 |
| 42 | partitioned | 604 / 509 | 1573 / 1635 | 160.0 / 208.0 | 43.5 / 43.3 | 20.6 / 21.8 | 102301 / 102278 | 15601 / 15563 |
| 43 | partitioned | 602 / 511 | 1573 / 1635 | 160.0 / 208.0 | 43.6 / 43.5 | 24.7 / 25.9 | 103531 / 103498 | 15601 / 15563 |
| 44 | healing | 602 / 508 | 1568 / 1638 | 160.0 / 208.0 | 43.8 / 43.7 | 28.5 / 29.8 | 104745 / 104692 | 15601 / 15563 |
| 45 | up | 608 / 521 | 1594 / 1656 | 160.0 / 208.0 | 55.7 / 55.8 | 7.8 / 6.0 | 113191 / 113205 | 31323 / 31273 |
| 50 | up | 609 / 531 | 1593 / 1640 | 160.0 / 192.0 | 57.7 / 57.8 | 6.3 / 6.1 | 125080 / 125094 | 31326 / 31273 |
| 55 | up | 608 / 531 | 1590 / 1618 | 160.0 / 176.0 | 59.9 / 60.0 | 6.0 / 8.2 | 137102 / 137110 | 31328 / 31275 |
| 60 | up | 602 / 534 | 1590 / 1628 | 160.0 / 176.0 | 62.4 / 62.4 | 7.9 / 7.4 | 149213 / 149227 | 31330 / 31277 |
| 65 | up | 596 / 542 | 1595 / 1632 | 160.0 / 176.0 | 64.8 / 64.6 | 7.4 / 3.0 | 161312 / 161312 | 31330 / 31277 |

How to read it:

- **Flat:** memory (about 600 MiB on node 1, 500 to 540 MiB on node 2, the
  whole VM), root disk, and `pg_wal` (which shrank as checkpoints recycled
  segments).
- **Bounded by the partition:** WAL held for the peer grew by about 6 MiB a
  minute while apart (to about 29 MiB after 5 minutes) and fell back to the
  usual few MiB within a minute of healing.
- **Growing on purpose:** tombstones (one per deleted key, about 2,400 a
  minute here) and with them the database size (9 to 65 MB). They are
  removed by `pgduet purge --tombstones '<age>'`, which this run did not call;
  their retention must exceed the longest partition. Conflicts are
  cumulative: about 15,600 per node per 5-minute partition, none while
  connected (the few before the first partition are from concurrent
  same-key inserts).
- An earlier 65-minute run used a firewall partition that did not fully cut
  the link (see [scenarios.md](scenarios.md), Setup) and is not shown.
- Not measured: runs longer than 65 minutes, purging tombstones under load.

## Next to the container measurement

The README's first measurement ran in two containers on one laptop
(Apple M1 Max, Docker Desktop, no real network, the laptop's SSD). Same
`pgbench -N` workload, scale 10, 8 clients, load on node A only, median after
dropping warm-ups.

| | Containers, one laptop | VMs, two machines |
|---|---|---|
| no replication | 4,282 TPS, 1.86 ms | 1,362 TPS, 5.81 ms |
| built-in logical replication | 4,139 TPS, 1.93 ms (-3 %) | 1,348 TPS, 5.89 ms (-1 %) |
| pgduet | 3,836 TPS, 2.08 ms (-10 %) | 1,242 TPS, 6.37 ms (-9 %) |
| spread between runs of one mode | up to 1,400 TPS (about 30 %) | 2 to 7 % |
| second node caught up after the run | 0.3 s or less | 0.9 s (plain), 1.3 s (pgduet) |
| load on both nodes at once | not measured | section 2 |
| long run with partitions | not measured | section 3 (65 minutes, 2 partitions) |

The VMs are about three times slower because each commit waits for a disk
flush that takes 5 to 9 ms there; the relative cost of pgduet (about 9 to
10 % with this workload, 3 to 5 % with single-row updates) is the same in
both places.

## Not measured

- Large data sets (the largest table here had 1,000,000 rows; scale 10).
- Disks with a fast flush (NVMe with power-loss protection, a battery-backed
  cache): the cost of the triggers would be a larger share there.
- More than 2 vCPU per node, PostgreSQL 17 or 18, other operating systems.
- Read-heavy workloads (pgduet adds nothing to reads; not measured).
- Networks with higher latency than one data center.

## Raw data and scripts

`test/bench.sh`, `test/load.sh` and `test/soak.sh` write one tab-separated
row per run (`test/.bench`, `test/.load`, `test/.soak`); their comments list
the settings. They need two nodes reachable over SSH in `dsn` mode
(`test/lib.sh`).
