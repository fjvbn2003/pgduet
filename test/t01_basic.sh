#!/usr/bin/env bash
# 1. Different rows written on each node converge; nothing loops.
. "$(dirname "$0")/lib.sh"

pgduet ddl "CREATE TABLE t1 (id int PRIMARY KEY, v text)" 2>/dev/null
eq "$(sa "SELECT count(*) FROM pgduet.managed WHERE rel = 't1'::regclass")" 1 "ddl registered the new table on A"
eq "$(sb "SELECT count(*) FROM pg_subscription_rel r JOIN pg_class c ON c.oid = r.srrelid WHERE c.relname = 't1'")" 1 "ddl refreshed the subscription on B"

sa "INSERT INTO t1 SELECT g, 'a' || g FROM generate_series(1, 199, 2) g" >/dev/null
sb "INSERT INTO t1 SELECT g, 'b' || g FROM generate_series(2, 200, 2) g" >/dev/null
converged "inserts of different rows"
both "SELECT count(*) FROM t1" 200 "200 rows on both"
both "SELECT count(*) FROM t1 WHERE pgduet_node = 1 AND id % 2 = 1" 100 "rows written on A carry node 1 on both sides"

sa "UPDATE t1 SET v = v || '!' WHERE id % 4 = 0" >/dev/null     # rows that B inserted
sb "UPDATE t1 SET v = v || '?' WHERE id % 4 = 1" >/dev/null     # rows that A inserted
sa "DELETE FROM t1 WHERE id % 10 = 2" >/dev/null
sb "DELETE FROM t1 WHERE id % 10 = 3" >/dev/null
converged "updates and deletes of different rows"
both "SELECT count(*) FROM t1" 160 "160 rows left on both"
both "SELECT v FROM t1 WHERE id = 4" "b4!" "A's update of a row from B arrived"
both "SELECT v FROM t1 WHERE id = 5" "a5?" "B's update of a row from A arrived"
both "SELECT count(*) FROM pgduet.conflict_log WHERE tbl = 'public.t1'" 0 "no conflict was logged"

# No ping-pong: once idle, the tables are not touched again and WAL barely moves.
stat="SELECT n_tup_ins || '/' || n_tup_upd || '/' || n_tup_del FROM pg_stat_user_tables WHERE relname = 't1'"
sleep 3
a1="$(sa "$stat")"; b1="$(sb "$stat")"
la1="$(sa "SELECT pg_current_wal_lsn()")"; lb1="$(sb "SELECT pg_current_wal_lsn()")"
sleep 6
a2="$(sa "$stat")"; b2="$(sb "$stat")"
eq "$a2" "$a1" "tuple counters on A stay still while idle ($a1)"
eq "$b2" "$b1" "tuple counters on B stay still while idle ($b1)"
# 200 inserts, 100 updates, 40 deletes were made in total; each node performed its
# own half and applied the other half once
eq "$a1" "200/100/40" "A performed every change exactly once (ins/upd/del)"
eq "$b1" "200/100/40" "B performed every change exactly once (ins/upd/del)"
da="$(sa "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), '$la1')::bigint")"
db="$(sb "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), '$lb1')::bigint")"
if [ "$da" -lt 65536 ] && [ "$db" -lt 65536 ]; then
    pass "WAL grew by $da / $db bytes in 6 idle seconds (no loop)"
else
    fail "WAL grew by $da / $db bytes while idle"
fi
finish
