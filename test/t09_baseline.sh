#!/usr/bin/env bash
# 9. The reason this tool exists: the same two scenarios (t02, t03) on plain
#    bidirectional logical replication (origin = none, nothing else), in the same
#    containers. A PASS here means "the breakage was observed".
. "$(dirname "$0")/lib.sh"

DB=postgres
sboth "DROP DATABASE IF EXISTS plain"
sboth "CREATE DATABASE plain"
DB=plain
sboth "CREATE TABLE p (id int PRIMARY KEY, v text)"
sboth "CREATE PUBLICATION plain_pub FOR TABLE p"
sa "CREATE SUBSCRIPTION plain_sub CONNECTION '$(peer_conn b)' PUBLICATION plain_pub WITH (origin = none, copy_data = false)" >/dev/null 2>&1
sb "CREATE SUBSCRIPTION plain_sub CONNECTION '$(peer_conn a)' PUBLICATION plain_pub WITH (origin = none, copy_data = false)" >/dev/null 2>&1

sa "INSERT INTO p SELECT g, 'init' FROM generate_series(1, 5) g" >/dev/null
sleep 2
eq "$(sb "SELECT count(*) FROM p")" 5 "baseline replicates ordinary writes"

# scenario 2: the same row updated on both nodes while apart
partition plain_sub
sa "UPDATE p SET v = 'A' WHERE id = 1" >/dev/null
sleep 0.1
sb "UPDATE p SET v = 'B' WHERE id = 1" >/dev/null
heal plain_sub
sleep 5
va="$(sa "SELECT v FROM p WHERE id = 1")"; vb="$(sb "SELECT v FROM p WHERE id = 1")"
ne "$va" "$vb" "baseline, same row updated on both: the nodes stay different for good (A has '$va', B has '$vb')"
eq "$va/$vb" "B/A" "baseline: each node ends up with the OTHER node's value (they swap)"
sleep 5
eq "$(sa "SELECT v FROM p WHERE id = 1")/$(sb "SELECT v FROM p WHERE id = 1")" "B/A" "baseline: still swapped 10 seconds later; nothing repairs it"

# scenario 3: the same primary key inserted on both nodes while apart
partition plain_sub
sa "INSERT INTO p VALUES (100, 'A')" >/dev/null
sb "INSERT INTO p VALUES (100, 'B')" >/dev/null
sa "INSERT INTO p VALUES (101, 'A-after')" >/dev/null     # an innocent later row
heal plain_sub
sleep 8
ea="$(sa "SELECT apply_error_count FROM pg_stat_subscription_stats WHERE subname = 'plain_sub'")"
eb="$(sb "SELECT apply_error_count FROM pg_stat_subscription_stats WHERE subname = 'plain_sub'")"
if [ "$ea" -gt 1 ] && [ "$eb" -gt 1 ]; then
    pass "baseline, same key inserted on both: both apply workers fail over and over (A $ea, B $eb errors in 8 s)"
else
    fail "baseline: expected repeated apply errors, got A $ea, B $eb"
fi
# The same failure is worded differently by version: up to 17 the apply worker
# reports the unique violation itself; from 18 it reports the conflict it
# detected (conflict=insert_exists) and names the index in the detail line.
if [ "$PG_B" -ge 18 ]; then dup='conflict=insert_exists'; else dup='duplicate key value violates unique constraint "p_pkey"'; fi
if server_log b | grep -q "$dup"; then
    pass "baseline: the server log shows the duplicate key error (PostgreSQL $PG_B: $dup)"
else
    fail "baseline: duplicate key error not found in the server log (PostgreSQL $PG_B, looked for: $dup)"
fi
eq "$(sb "SELECT count(*) FROM p WHERE id = 101")" 0 "baseline: replication is stuck, the later innocent row never arrives on B"
ne "$(sa "SELECT v FROM p WHERE id = 100")" "$(sb "SELECT v FROM p WHERE id = 100")" "baseline: key 100 differs between the nodes"

sboth "DROP SUBSCRIPTION plain_sub"
DB=postgres
sboth "DROP DATABASE plain"
finish
