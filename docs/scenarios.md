# Failure and operations scenarios

What happens to pgduet when something goes wrong on two real machines. Every
number here was measured; anything not measured says so. Raw output:
`test/scenarios.sh` prints the details and writes one tab-separated row per
scenario (`test/.scenarios`).

Use only disposable servers. With no arguments `test/scenarios.sh`
selects all scenarios, including destructive recovery exercises. To run
a subset, pass one exact name per argument, such as `test/scenarios.sh s1 s4`.
The script rejects empty arguments, unknown names and quoted lists
before opening any database connections.

## Setup

- **Node 1** (A in the test output) and **node 2** (B): one KubeVirt VM each, on two different physical
  machines, 2 vCPU, 4 GiB of memory, 20 GiB root disk (local disk of each
  host). Rocky Linux 9.8, PostgreSQL 16.16 from the PGDG repository, default
  settings except `wal_level = logical`, `max_slot_wal_keep_size = 1GB`,
  `wal_retrieve_retry_interval = 1s`, 16 slots and WAL senders. Nothing else
  runs on the VMs: no Pacemaker, Patroni, etcd, witness, fencing or quorum.
- Network between them: 100 pings, median 0.685 ms, 95th percentile 1.130 ms.
- Disk: `pg_test_fsync` measured one `fdatasync` of 8 kB in 4.9 ms on node 1 and 8.8 ms on node 2, so a commit costs at least that long (details in [benchmarks.md](benchmarks.md)).
- The test client runs on node 1 and reaches node 2 over the network. Node 2 is
  controlled over SSH (kill, reboot, clock, firewall).
- **Partition** means one of two things, named in each row:
  - *subscription*: `ALTER SUBSCRIPTION pgduet_sub DISABLE` on both nodes
    (what the Docker tests do);
  - *firewall*: on each node, an nftables rule drops packets that the
    `postgres` OS user sends to the peer's port 5432, and the WAL senders on
    both nodes are ended, so the subscribers' reconnects (a SYN to port 5432)
    are dropped. The test client, another OS user, still reaches both nodes.
    The rule alone was not enough: the peer's WAL sender sends from port
    5432, so changes kept arriving until the TCP window filled. The first
    firewall runs (test suite run 2 and the first 65-minute soak) had that
    leak and were repeated.

Each scenario starts from a fresh database with a 5,000-row table `sc`, a
`probe` table and a `bulk` table, all managed by pgduet. Unless the row says
otherwise, both nodes run a write load (`pgbench`, a mix of 50 % UPDATE, 15 %
INSERT ... ON CONFLICT, 10 % UPDATE of a large value, 25 % DELETE over the same
5,000 keys, so the two nodes conflict all the time) and a probe writes one row
per node every half second.

## What the columns mean

- **Writes accepted / refused**: probe writes on each node between the start
  and the end of the event (a refused write is a failed INSERT; a write that
  waits is counted when it finishes).
- **Recovery**: seconds from the end of the event until `pgduet wait` reports
  that both directions have caught up (measured while the load still runs).
- **verify**: `pgduet verify` after recovery: OK means every managed table has
  the same content hash on both nodes.
- **Conflicts**: rows added to `pgduet.conflict_log` on each node during the
  scenario (each one is a write that lost and is kept with its full row).

## Results

| Scenario | What happened | Node 1 writes accepted / refused | Node 2 writes accepted / refused | Recovery | verify | Conflicts node 1 / node 2 |
|---|---|---|---|---|---|---|
| s1 | node 2's PostgreSQL stopped with `pg_ctl stop -m immediate` under load, started again 30 s later | 61 / 0 | 1 / 63 | 1.4 s | OK | 52 / 13 |
| s2 (run 2) | node 2's VM rebooted under load; down 10.6 s after the command, back at 46.1 s | 88 / 0 | 20 / 19 | 4.8 s | OK | 87 / 29 |
| s2 (run 3) | the same; down at 13.9 s, back at 47.8 s | 91 / 0 | 24 / 20 | 4.6 s | OK | 88 / 52 |
| s2 (run 1, before a fix) | the same; down at 10.8 s, back at 65.6 s | 47 / 0 | 20 / 12 | 131.8 s | OK | 62 / 31 |
| s3 | 30-minute partition (firewall) at about 100 transactions per second per node, on the same keys | 3,450 / 0 | 3,318 / 0 | 48.8 s | OK | 41,236 / 40,142 |
| s3b | partition (firewall) with `max_slot_wal_keep_size = 64MB` until node 1's slot was lost, then a rebuild | 15 / 0 | 14 / 0 | 16.0 s (the rebuild; 12.3 s in a second run) | OK | 0 / 0 |
| s4 | partition (subscription); each node updates the same 33,333 rows, deletes and updates against each other, inserts the same keys | 9 / 0 | 10 / 0 | 19.0 s | OK | 35,237 / 65,715 |
| s5 | `pgduet ddl "ALTER TABLE ... ADD COLUMN ... NOT NULL DEFAULT ..."` while 8 clients per node wrote | 1 / 0 | 0 / 0 | 0.4 s | OK | 169 / 99 |
| s6 | a transaction held open for 3 minutes, a 300,000-row INSERT in one transaction, about 6 kB values in 10 % of the load | 344 / 0 | 330 / 0 | 10.6 s | OK | 12,067 / 1,682 |
| s7 (3 runs) | node 2's clock 39.0, 39.3 and 39.6 s ahead (time sync stopped), contended load on 200 keys | 8 / 0 each | 7 or 8 / 0 | 2.1, 2.3, 1.5 s | OK | 839 / 8,397; 696 / 6,118; 651 / 6,246 |
| s8 | node 2's data directory deleted and a new empty server created while node 1 kept writing; rebuilt per the README | 40 / 0 | 3 / 21 | 0.6 s after init | OK | 0 / 0 |

Every scenario ended with both nodes identical (`pgduet verify`), and in every
partition both nodes kept accepting writes. "Refused" writes on node 2 are
the probe's attempts while node 2 was down (s1, s2, s8), not refusals by a
running node.

### Notes per scenario

- **s1, s2.** Node 1 never stopped taking writes. Node 2's own clients
  failed while it was down, as they would against any single server. After a
  reboot, recovery took 4.6 to 4.8 s once node 2 answered again.
  In the first run it took 131.8 s. Node 1's apply worker waited for TCP
  while its peer rebooted. pgduet now adds `connect_timeout=10` and TCP
  keepalives to the subscription connection unless the DSN sets them.
  The t00 tests check these settings. They do not bound the worker's wall
  time. In a later PostgreSQL 16 Docker network partition trial,
  `pg_stat_activity` showed `LibPQWalReceiverConnect` for over 90 seconds
  with these defaults. Measure the reconnect path on your own network.
- **s3.** WAL held by each node's slot grew steadily, about 1.8 MB per minute
  at this load, to 54 MB on node 1 and 55 MB on node 2 after 30 minutes;
  `pg_wal` itself did not grow (352 MB and 112 MB, unchanged). `pgduet
  status` warned that each slot was inactive and showed how much WAL it held.
  After the partition the 30 minutes of conflicting writes were applied in
  48.8 s while the load continued.

  | Minute | WAL held for the peer, node 1 / node 2 |
  |---|---|
  | 0 | 0.4 MB / 1.4 MB |
  | 5 | 10.7 MB / 11.6 MB |
  | 10 | 19.4 MB / 20.3 MB |
  | 15 | 28.1 MB / 28.8 MB |
  | 20 | 36.7 MB / 37.7 MB |
  | 25 | 45.4 MB / 46.5 MB |
  | 30 | 54.4 MB / 55.6 MB |

- **s3b.** With a 64 MB limit, node 1 wrote about 260 MB of WAL (400,000 rows)
  during the partition and its slot was invalidated (`wal_status lost`).
  `pgduet status` said the peer must be rebuilt, node 2's log named the
  invalidated slot, and `verify` reported the difference. Node 2's writes
  from the partition still reached node 1 (only the node 1 to node 2
  direction was lost), then node 2 was rebuilt from node 1 following the
  README in 16 s (12.3 s in a second run), and node 2's partition rows were still there.
  **Found and fixed:** for a lost slot the warning printed "holds  of WAL"
  with an empty size; it now says "holds no WAL", and s3b checks it (passed in the second run).
- **s4.** About 100,000 conflicts were resolved in 19 s; every one is in the
  conflict log with the losing row.
- **s5.** The DDL took 0.3 s. While the new column existed on one node only,
  the apply workers failed 4 (node 1) and 6 (node 2) times and retried; this
  is expected for the short window between the two `ALTER TABLE`s and ended
  on its own.
- **s6.** The 300,000-row transaction took 4.0 s. **Found and fixed:** the
  first fix for a race between a local insert and a delete of the same key
  (`docs/design.md`, 7.13) took one lock per new key and held it to commit,
  so s4 and s6 failed with "out of shared memory". The current fix takes no
  lock per key; t04c (c) inserts 150,000 and deletes 75,000 rows in single
  transactions to keep it that way.
- **s7.** Conflicts were resolved by the skewed timestamps, as designed: the
  node whose clock is ahead wins concurrent conflicts. Both nodes stayed
  identical. Time sync was restored afterwards and checked (skew under 1 s).
- **s8.** Node 2 was an empty server again 12.5 s after the wipe started;
  teardown, `init --all --copy-schema` (205,000 rows) and catching up took
  the rest: 140 s in total from the wipe until both nodes were identical,
  while node 1 took writes throughout (about 1,300 transactions per second).

## Not measured

- A partition long enough to fill a disk (`max_slot_wal_keep_size` prevents
  it; s3b shows the slot being given up instead).
- A failure of node 1 (the node the test client runs on); the scenarios are
  symmetric in pgduet, but only node 2 was stopped, rebooted or wiped.
- Disk full, disk errors, memory pressure on a node.
- A network that drops or delays some packets instead of all of them.
- Clock skew larger than about 40 seconds, and skew on both nodes.

## How to run them

Use disposable hosts only. These scripts can drop databases and slots,
change host or server settings, interrupt service, reboot B and run a rebuild
command. Check both host identities and your recovery path first. The
disposable-host acknowledgement applies only to the test harness.

```sh
PGDUET_MODE=dsn PGDUET_TEST_DISPOSABLE=yes PGDUET_B_SH="ssh user@node-b" test/scenarios.sh            # all
PGDUET_MODE=dsn PGDUET_TEST_DISPOSABLE=yes PGDUET_B_SH="ssh user@node-b" test/scenarios.sh s1 s7      # some
```

The header of `test/scenarios.sh` lists what node 2 needs (sudo, the systemd
unit, nft, chronyd) and the settings. s8 also needs `PGDUET_REBUILD_CMD`,
a command that turns node 2 into an empty running server; without it s8 is
skipped.
