#!/usr/bin/env bash
# 3. Both nodes insert the same primary key: replication keeps running and converges.
. "$(dirname "$0")/lib.sh"

pgduet ddl "CREATE TABLE t3 (id int PRIMARY KEY, v text, extra text)" 2>/dev/null
errs="SELECT apply_error_count FROM pg_stat_subscription_stats WHERE subname = 'pgduet_sub'"
partition
# counted after the cut: a firewall partition ends the WAL senders, and each
# apply worker counts that lost connection as one error (seen on two VMs)
sleep 3
ea="$(sa "$errs")"; eb="$(sb "$errs")"
sa "INSERT INTO t3 VALUES (1, 'A-first', 'xa'), (2, 'A-only', NULL)" >/dev/null
sleep 0.1
sb "INSERT INTO t3 VALUES (1, 'B-later', 'xb'), (3, 'B-only', NULL)" >/dev/null
sb "INSERT INTO t3 VALUES (4, 'B-first', 'xb')" >/dev/null
sleep 0.1
sa "INSERT INTO t3 VALUES (4, 'A-later', 'xa')" >/dev/null
heal
converged "same primary key inserted on both nodes"
both "SELECT v || '/' || extra FROM t3 WHERE id = 1" "B-later/xb" "key 1: the later insert (B) won with all its columns"
both "SELECT v || '/' || extra FROM t3 WHERE id = 4" "A-later/xa" "key 4: the later insert (A) won with all its columns"
both "SELECT count(*) FROM t3" 4 "4 rows on both"
eq "$(sa "$errs")" "$ea" "apply worker on A never failed"
eq "$(sb "$errs")" "$eb" "apply worker on B never failed"
res="SELECT string_agg(resolution, ',' ORDER BY (pk->>'id')::int) FROM pgduet.conflict_log WHERE tbl = 'public.t3' AND kind = 'insert_exists'"
eq "$(sa "$res")" "applied_remote,kept_local" "A logged both insert conflicts"
eq "$(sb "$res")" "kept_local,applied_remote" "B logged both insert conflicts"
eq "$(sa "SELECT lost_row->>'v' FROM pgduet.conflict_log WHERE tbl = 'public.t3' AND resolution = 'applied_remote'")" "A-first" "the overwritten local row is kept in the log"
finish
