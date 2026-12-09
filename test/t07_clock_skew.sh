#!/usr/bin/env bash
# 7. A node whose clock is wrong. The containers share the host clock, so the
#    function the triggers read the time from (pgduet.now) is replaced on B:
#    B believes it is one hour earlier than it is.
. "$(dirname "$0")/lib.sh"

pgduet ddl "CREATE TABLE t7 (id int PRIMARY KEY, v text)" 2>/dev/null
sa "INSERT INTO t7 SELECT g, 'init' FROM generate_series(1, 5) g" >/dev/null
converged "seed rows"
sb "CREATE OR REPLACE FUNCTION pgduet.now() RETURNS timestamptz LANGUAGE sql VOLATILE AS \$\$ SELECT clock_timestamp() - interval '1 hour' \$\$" >/dev/null

# (a) B updates a row it has already seen A's version of. Its clock says an hour
#     ago, but the stamp is pushed just past the version it replaces.
sa "UPDATE t7 SET v = 'A-now' WHERE id = 1" >/dev/null
converged "(a) A's update"
sb "UPDATE t7 SET v = 'B-after-seeing-A' WHERE id = 1" >/dev/null
converged "(a) B's update with a clock one hour behind"
both "SELECT v FROM t7 WHERE id = 1" "B-after-seeing-A" "(a) a causally later write wins although its clock is behind"
eq "$(sb "SELECT pgduet_ts > clock_timestamp() - interval '5 minutes' FROM t7 WHERE id = 1")" t "(a) its stamp is just past A's, not one hour old"

# (b) A deletes; B re-inserts the key afterwards with the slow clock.
sa "DELETE FROM t7 WHERE id = 2" >/dev/null
converged "(b) A's delete"
sb "INSERT INTO t7 VALUES (2, 'B-reinsert-slow-clock')" >/dev/null
converged "(b) re-insert on the node whose clock is behind"
both "SELECT v FROM t7 WHERE id = 2" "B-reinsert-slow-clock" "(b) the re-insert survives the tombstone on both"

# (c) B deletes with the slow clock a row A has just written.
sa "UPDATE t7 SET v = 'A-fresh' WHERE id = 3" >/dev/null
converged "(c) A's update"
sb "DELETE FROM t7 WHERE id = 3" >/dev/null
converged "(c) delete on the node whose clock is behind"
both "SELECT count(*) FROM t7 WHERE id = 3" 0 "(c) the delete took effect on both"
sa "INSERT INTO t7 VALUES (3, 'A-again')" >/dev/null
converged "(c) re-insert on A"
both "SELECT v FROM t7 WHERE id = 3" "A-again" "(c) and A can insert the key again"

# (d) True concurrency under skew: no causal order exists, so the clock decides.
#     B writes last in real time but loses, on both nodes alike.
partition
sa "UPDATE t7 SET v = 'A-earlier-in-real-time' WHERE id = 4" >/dev/null
sleep 0.2
sb "UPDATE t7 SET v = 'B-later-in-real-time' WHERE id = 4" >/dev/null
heal
converged "(d) concurrent updates with a skewed clock"
both "SELECT v FROM t7 WHERE id = 4" "A-earlier-in-real-time" "(d) the skewed node loses a concurrent conflict: consistent, but not 'last' in real time"

# (e) a short random load with the skew still in place, SKEW_RUNS rounds with
#     fixed seeds. 30 keys and 3 clients per node keep inserts and deletes of the
#     same key colliding; a single round left one key on one node about once in
#     ten runs before the key lock (design.md 7.13).
put_script skew.sql <<'EOF'
\set k random(1, 30)
\set op random(1, 10)
\if :op <= 3
INSERT INTO t7 VALUES (:k + 100, 'r') ON CONFLICT DO NOTHING;
\elif :op <= 8
UPDATE t7 SET v = 'r' || :op WHERE id = :k + 100;
\else
DELETE FROM t7 WHERE id = :k + 100;
\endif
EOF
r=1
while [ "$r" -le "${SKEW_RUNS:-5}" ]; do
    pgb a -n -f "$(script_path skew.sql)" -c 3 -T 10 --random-seed=$((69 + 2 * r)) >/dev/null 2>&1 &
    pa=$!
    pgb b -n -f "$(script_path skew.sql)" -c 3 -T 10 --random-seed=$((70 + 2 * r)) >/dev/null 2>&1 &
    pb=$!
    sleep 3; partition; sleep 3; heal
    wait $pa; ra=$?; wait $pb; rb=$?
    eq "$ra/$rb" "0/0" "(e) round $r: random load with one clock an hour behind ran without error"
    converged "(e) round $r: random load with one clock an hour behind"
    r=$((r + 1))
done

sb "CREATE OR REPLACE FUNCTION pgduet.now() RETURNS timestamptz LANGUAGE sql VOLATILE AS \$\$ SELECT clock_timestamp() \$\$" >/dev/null
finish
