# Contributing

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
test/run.sh                    # every scenario, about 10 minutes
test/run.sh t02 t05            # selected scenarios
KEEP=1 test/run.sh t00 t03     # leave the containers running to poke at them
RANDOM_RUNS=10 RANDOM_SECS=60 test/run.sh t00 t08   # longer randomized load
BENCH=1 test/run.sh            # also measure the cost (several more minutes)
```

The scripts start two containers (`pgduet-a`, `pgduet-b`) on a private network,
publish their ports on 127.0.0.1 only, and remove them at the end. Results are
appended to `test/.results` (one `PASS`/`FAIL` line per check).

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
