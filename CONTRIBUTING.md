# Contributing to pgduet

[한국어](CONTRIBUTING.ko.md) · [Branches and releases](BRANCHING.md) · [Security](SECURITY.md)

`/health` returns 503. The same process returns 200 on `/writer`. Which answer would you change?

## Read both responses from A

Run these [two HTTP tests](test/test_serve.py) from the repository root.
They need Bash and Python 3.9+ on Linux or macOS. A stand-in for `psql`
reads temporary files. All HTTP requests use loopback.

```sh
python3 -B test/test_serve.py -v -k broken_replication -k lost_peer
```

The first test reports trouble with the slots and subscriptions. In the
second, B stops answering altogether. Here is what the second test expects on A.

| Request | HTTP | Body |
| --- | ---: | --- |
| `/health` | 503 | `no: b_unavailable` |
| `/writer` | 200 | `yes` |

Both answers are correct. A can take a write without knowing whether B
received the order. The [operator-controlled proxy](docs/routing.md#haproxy)
checks both answers. In this case it drops client connections and leaves B alone.

`test/routing.sh haproxy` reproduces the [earlier proxy behavior](test/routing-automatic.md).
When you report a change, say which configuration you tested.

## Start with a small reproduction

1. Check the [issues](https://github.com/fjvbn2003/pgduet/issues) for related work.
   Include the command, versions, expected behavior and the smallest
   synthetic fixture that demonstrates the problem.
2. Fork the project and create a short-lived branch from current `main`.
3. Run the offline checks below. For a bug, reproduce it in a test first,
   then run the checks again after the fix. Exercise the changed behavior on a disposable host.
4. Open a focused pull request against `main`. Describe the risk to existing
   data, test output, compatibility and how an operator can roll back.
   Drafts are welcome for early feedback.

### Offline

```sh
test/offline.sh
```

To check just the first example with Python 3.9+, run `python3 -B test/test_replay.py`.
It runs both [English](README.md) and [Korean](README.ko.md) commands,
compares their output and checks that an incomplete record stops the replay.
If you collect a new [two-host trial](test/results/two-guest.json), review
each read and the probe result before updating the example. Preserve any
unexpected outcome in the test notes. Remove host details and secrets.
The pgduet command itself still uses Bash and the PostgreSQL client.

### Small live test

Use a clean test account and a separate host. Integration scripts can
create and remove containers, networks, volumes or local fixtures with
reserved names. Keep production credentials and data off this host.

```sh
docker pull postgres:16
test/run.sh t00 t01
```

## Safety and review

Keep exactly two service endpoints. A third host may observe a test.
A failed probe must never promote, replace, redirect or delete a writer.
Show both refused and successful operations when changing recovery behavior.
Cover a retry after interruption and preserve both originals on uncertainty.
Redact identifiers, secrets, local paths and private network details from
public output. Use [private reporting](SECURITY.md) for vulnerabilities.

## Project-specific notes

Run `test/offline.sh` for argument validation without a database.
Use `test/run.sh t00` with disposable Docker containers for initialization,
read-only monitoring, the least-privilege probe and retention safeguards.
The same cases run in the full version matrix.

Thank you for looking. pgduet is small on purpose: plain SQL, PL/pgSQL and
bash on top of PostgreSQL's built-in logical replication, no extension and no
daemon. Changes that keep it that way are the easiest to accept.

## Before you change anything

Read [`docs/design.md`](docs/design.md). Most rules in the code exist because a
scenario test found a way for the two nodes to end up different. If a change
looks like it simplifies something, check the "holes found" section first.

## Running the tests

You need Docker and a local `postgres:16` image (the scripts never pull one).

```sh
test/run.sh                    # every scenario
test/run.sh t00_init t01 t03 t11  # CLI checks and their setup
KEEP=1 test/run.sh t00 t03     # leave the containers running to poke at them
RANDOM_RUNS=10 RANDOM_SECS=60 test/run.sh t00 t08   # longer randomized load
BENCH=1 test/run.sh            # also measure the cost (several more minutes)
```

The files share a database during a run. For the CLI checks in `t11`,
`t00_init` sets up replication, `t01` creates `t1` and `t03` creates `t3`.
Look for the case where the file ends in `PREPARE TRANSACTION`. The test
expects one prepared transaction on A and none on B. After it cleans up,
neither node should have that transaction.

The scripts start two containers (`pgduet-a`, `pgduet-b`) on a private network,
publish their ports on 127.0.0.1 only, and remove them at the end. Each run
starts a fresh `test/.results` file with a `PASS`, `FAIL` or `SKIP` per check.

Every scenario ends by comparing a content hash of every managed table on both
nodes (`pgduet verify`). A change is not done until all scenarios pass and the
randomized test (`t08`) converges on every seed.

## Adding a scenario

- Name it `test/tNN_topic.sh`, source `lib.sh`, end with `finish`.
- Use `partition` / `heal` to simulate a network split, and `converged
  "description"` after every phase.
- State the expected winner of each conflict in the check's description, so a
  failure explains itself.
- If the scenario shows something pgduet cannot handle, keep the test, make it
  assert the documented behaviour, and add the case to "Known limitations" in
  both READMEs.

## Style

- SQL: identifiers through `format('%I')`, literals through `%L`; nothing
  user-supplied is concatenated into SQL. Functions that run as SECURITY
  DEFINER pin `search_path`.
- bash: must run on bash 3.2 (macOS). Values reach SQL only as psql variables.
- Comments say why, not what.

## Reporting bugs

Include `pgduet status --json` from both nodes, the output of
`pgduet verify --diff`, and the relevant part of `pgduet conflicts`. For a
security problem, see [`SECURITY.md`](SECURITY.md) instead.

### Reusing a test machine

The harness refuses occupied container and network names. It labels the
objects created by a run and removes those IDs only. If you used
`KEEP=1`, inspect your previous test objects and retire them intentionally
before the next run. The preflight is not a lock across concurrent jobs.
Use a separate Docker daemon per job. DSN mode can reset application
databases. Restrict that mode to explicitly disposable database pairs.
