#!/usr/bin/env bash
# 2. Both nodes update the same row while apart: the higher version wins on both.
. "$(dirname "$0")/lib.sh"

pgduet ddl "CREATE TABLE t2 (id int PRIMARY KEY, v text, n int DEFAULT 0)" 2>/dev/null
sa "INSERT INTO t2 SELECT g, 'init' FROM generate_series(1, 10) g" >/dev/null
converged "seed rows"

partition
sa "UPDATE t2 SET v = 'A-first' WHERE id = 1" >/dev/null
sleep 0.1
sb "UPDATE t2 SET v = 'B-later' WHERE id = 1" >/dev/null
sb "UPDATE t2 SET v = 'B-first' WHERE id = 2" >/dev/null
sleep 0.1
sa "UPDATE t2 SET v = 'A-later' WHERE id = 2" >/dev/null
# several updates of one row inside one transaction, on both sides
sa "BEGIN; UPDATE t2 SET n = n + 1 WHERE id = 3; UPDATE t2 SET n = n + 1 WHERE id = 3; UPDATE t2 SET v = 'A-multi' WHERE id = 3; COMMIT" >/dev/null
sleep 0.1
sb "BEGIN; UPDATE t2 SET n = n + 10 WHERE id = 3; UPDATE t2 SET n = n + 10 WHERE id = 3; UPDATE t2 SET v = 'B-multi' WHERE id = 3; COMMIT" >/dev/null
# different columns of one row: the whole row of the later writer wins
sa "UPDATE t2 SET v = 'A-col' WHERE id = 4" >/dev/null
sleep 0.1
sb "UPDATE t2 SET n = 99 WHERE id = 4" >/dev/null
ne "$(sa "SELECT v FROM t2 WHERE id = 1")" "$(sb "SELECT v FROM t2 WHERE id = 1")" "the nodes differ while apart"
heal
converged "same row updated on both nodes while apart"
both "SELECT v || '/' || pgduet_node FROM t2 WHERE id = 1" "B-later/2" "row 1: the later write (B) won on both"
both "SELECT v || '/' || pgduet_node FROM t2 WHERE id = 2" "A-later/1" "row 2: the later write (A) won on both"
both "SELECT v || '/' || n FROM t2 WHERE id = 3" "B-multi/20" "row 3: the later transaction won as a whole"
both "SELECT v || '/' || n FROM t2 WHERE id = 4" "init/99" "row 4: row-level, so A's change to another column is lost"
eq "$(sa "SELECT count(*) FROM t2 t JOIN pgduet.conflict_log c ON c.tbl = 'public.t2' AND (c.pk->>'id')::int = t.id WHERE (t.pgduet_ts, t.pgduet_node) <= (c.remote_ts, c.remote_node)")" 0 "on A every surviving row is newer than the version it discarded"
# The node that holds the winner is the one that discards (and logs) the loser.
eq "$(conflicts_a public.t2 update_stale)" 1 "A logged the one update it discarded (row 2)"
eq "$(conflicts_b public.t2 update_stale)" 5 "B logged the five updates it discarded (row 1, three for row 3, row 4)"
eq "$(sa "SELECT lost_row->>'v' FROM pgduet.conflict_log WHERE tbl = 'public.t2' AND (pk->>'id')::int = 2")" "B-first" "the discarded row image is kept in the conflict log"
out="$(pgduet conflicts --table t2 --limit 5 2>&1)"
case "$out" in *update_stale*) pass "pgduet conflicts shows them" ;; *) fail "pgduet conflicts shows them: $out" ;; esac
finish
