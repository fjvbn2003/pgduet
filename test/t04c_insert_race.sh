#!/usr/bin/env bash
# 4c. A local INSERT racing a DELETE of the same key (design.md 7.13).
#     The local INSERT trigger takes the birth time of the new row first and the
#     row reaches the unique index later. If a delete of the key commits in
#     between, the row is born BEFORE that delete's tombstone: the deleting node
#     drops the insert as "insert_dead" while the inserting node keeps the row.
#     A user trigger that runs after pgduet's (zzzz_pause) widens the gap to
#     seconds so the race happens every time. Found by t07(e) as one key left on
#     one node only, about once in ten runs.
#     (c) The first fix, a per-key lock held to commit, made any transaction
#     that inserts or deletes many rows fail with "out of shared memory"; found
#     on two VMs (docs/scenarios.md, s4 and s6). The current fix takes no lock
#     per new key, and this case keeps it that way.
. "$(dirname "$0")/lib.sh"

pgduet ddl "CREATE TABLE t04c (id int PRIMARY KEY, v text)" 2>/dev/null
# pause after pgduet's trigger has stamped the row, only for rows marked 'slow'
sboth "CREATE FUNCTION t04c_pause() RETURNS trigger LANGUAGE plpgsql AS \$\$
       BEGIN IF NEW.v LIKE 'slow%' THEN PERFORM pg_sleep(6); END IF; RETURN NEW; END \$\$"
sboth "CREATE TRIGGER zzzz_pause BEFORE INSERT ON t04c FOR EACH ROW EXECUTE FUNCTION t04c_pause()"
sa "INSERT INTO t04c VALUES (1, 'base'), (2, 'base')" >/dev/null
converged "seed rows"

# (a) both on node A: the insert is stamped, then another session deletes the
#     key and commits, then the insert goes through
sa "DELETE FROM t04c WHERE id = 1" >/dev/null
sa "INSERT INTO t04c VALUES (1, 'base-again')" >/dev/null
converged "(a) setup"
sa "INSERT INTO t04c VALUES (1, 'slow-a') ON CONFLICT (id) DO NOTHING" >/dev/null 2>&1 &
p=$!
sleep 1
sa "DELETE FROM t04c WHERE id = 1" >/dev/null &
d=$!
wait "$p"; wait "$d"
converged "(a) local insert racing a local delete of the same key"
both "SELECT count(*) FROM t04c WHERE id = 1" "$(sa "SELECT count(*) FROM t04c WHERE id = 1")" "(a) both nodes agree on key 1"

# (b) across nodes: node A stamps an insert, node B's delete of the key is
#     applied on A, then A's insert goes through
partition
sb "INSERT INTO t04c VALUES (3, 'b-only')" >/dev/null
sa "INSERT INTO t04c VALUES (3, 'slow-a') ON CONFLICT (id) DO NOTHING" >/dev/null 2>&1 &
p=$!
sleep 1
sb "DELETE FROM t04c WHERE id = 3" >/dev/null
heal
wait "$p"
converged "(b) local insert racing the peer's delete of the same key"
both "SELECT count(*) FROM t04c WHERE id = 3" "$(sa "SELECT count(*) FROM t04c WHERE id = 3")" "(b) both nodes agree on key 3"

# a conflict_log entry on A says why key 3 went away there, if it did
note "(b) conflicts on A for key 3: $(sa "SELECT coalesce(string_agg(kind || '/' || resolution, ', '), 'none') FROM pgduet.conflict_log WHERE tbl = 'public.t04c' AND pk = jsonb_build_object('id', 3)")"

sboth "DROP TRIGGER zzzz_pause ON t04c"

# (c) big transactions: 150,000 new keys in one INSERT, then 75,000 deletes in
#     one DELETE (default max_locks_per_transaction = 64)
pgduet ddl "CREATE TABLE t04c_big (id int PRIMARY KEY, v text)" 2>/dev/null
# A plan cached before a bulk insert can scan all earlier rows for every
# new key. Start each role with a separate freshly analyzed two-row table.
if [ "$(sa "SHOW track_counts")" = on ]; then
    if probe="$(cat "$TEST_DIR/insert-plan.sql")" && [ -n "$probe" ]; then
        for side in origin replica; do
            sa "SET probe.side = '$side'; SET probe.rows = '9000'; $probe" >/dev/null
            eq "$?" 0 "(c) $side inserts use indexed key lookups and restore planner settings"
        done
    else
        fail "(c) cannot load the indexed insert test"
    fi
else
    skip "(c) insert lookup statistics" "track_counts is disabled"
fi
big_out="$(mktemp "${TMPDIR:-/tmp}/t04c.XXXXXX")"
sa "INSERT INTO t04c_big SELECT g, 'big' FROM generate_series(1, 150000) g" > "$big_out" 2>&1
eq "$?" 0 "(c) one transaction inserting 150,000 rows succeeds"
grep -q "shared memory" "$big_out" && fail "(c) the insert ran out of shared memory"
# the delete on B must see the rows: without this wait it can run before they
# arrive and delete nothing (seen once on two VMs)
converged "(c) the insert reached node B"
# Cache a plan against a tiny, freshly analyzed table. A sequential scan
# per deletion becomes quadratic as that same transaction adds tombstones.
# Count actual scans in the transaction, independent of hardware or timing.
if [ "$(sa "SHOW track_counts")" = on ]; then
    indexed="$(sa "
        BEGIN;
        SET LOCAL enable_seqscan = on;
        SET LOCAL plan_cache_mode = force_generic_plan;
        SET LOCAL session_replication_role = replica;
        INSERT INTO pgduet.tombstone
         SELECT 'public.t04c_big', jsonb_build_object('id',id), clock_timestamp(), 2
         FROM t04c_big WHERE id BETWEEN 1 AND 32;
        ANALYZE pgduet.tombstone;
        CREATE TEMP TABLE counters_before ON COMMIT DROP AS
         SELECT seq_tup_read, idx_scan FROM pg_stat_xact_user_tables
         WHERE relid = 'pgduet.tombstone'::regclass;
        DELETE FROM t04c_big WHERE id BETWEEN 1 AND 32;
        SELECT current_setting('enable_seqscan') = 'on'
           AND s.seq_tup_read = b.seq_tup_read
           AND s.idx_scan - b.idx_scan >= 32
           AND NOT EXISTS (SELECT FROM t04c_big WHERE id BETWEEN 1 AND 32)
         FROM pg_stat_xact_user_tables s CROSS JOIN counters_before b
         WHERE s.relid = 'pgduet.tombstone'::regclass;
        ROLLBACK;")"
    eq "$indexed" t "(c) replica deletes use indexed tombstone lookups and restore planner settings"
else
    skip "(c) tombstone lookup statistics" "track_counts is disabled"
fi
sb "DELETE FROM t04c_big WHERE id % 2 = 0" > "$big_out" 2>&1
eq "$?" 0 "(c) one transaction deleting 75,000 rows on the other node succeeds"
converged "(c) after the big transactions"
both "SELECT count(*) FROM t04c_big" 75000 "(c) 75,000 rows left on both nodes"
rm -f "$big_out"
finish
