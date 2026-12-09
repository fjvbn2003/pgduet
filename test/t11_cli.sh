#!/usr/bin/env bash
# 11. The command line: status, conflicts, ddl failing on one node, upgrade, teardown.
. "$(dirname "$0")/lib.sh"

json_ok() { sa "SELECT (\$json\$$1\$json\$::jsonb) IS NOT NULL" 2>/dev/null; }

out="$(pgduet status --json 2>/dev/null)"
eq "$(json_ok "$out")" t "status --json is valid JSON"
eq "$(sa "SELECT (\$json\$$out\$json\$::jsonb) #>> '{a,subscription,enabled}'")" true "status --json carries the subscription state"
eq "$(sa "SELECT (\$json\$$out\$json\$::jsonb) #>> '{b,slot,wal_status}'")" reserved "status --json carries the slot state"
out="$(pgduet conflicts --json --node a --limit 3 2>/dev/null)"
eq "$(json_ok "$out")" t "conflicts --json is valid JSON"

# this check is about a DISABLED subscription, whatever PGDUET_PARTITION says
PGDUET_PARTITION=subscription partition
out="$(pgduet status --no-probe 2>&1)"
case "$out" in *DISABLED*"is disabled"*) pass "status warns when a subscription is disabled" ;; *) fail "status warns when a subscription is disabled: $out" ;; esac
sa "CREATE TABLE IF NOT EXISTS walfill (id int PRIMARY KEY, pad text)" >/dev/null
PGDUET_PARTITION=subscription heal
pgduet wait --timeout 30 && pass "wait returns once both directions caught up" || fail "wait"

for bad in 't1;DROP TABLE t1' 't1"x' "t1'--" 'a.b.c' '../x' ''; do
    out="$(pgduet add-table "$bad" 2>&1)"; rc=$?
    eq "$rc" 1 "add-table rejects the name [$bad]"
done
out="$(pgduet conflicts --since "1 hour'; DROP TABLE t1; --" 2>&1)"; rc=$?
ne "$rc" 0 "conflicts --since with an injection attempt fails as a bad interval"
eq "$(sa "SELECT to_regclass('t1') IS NOT NULL")" t "and the table it tried to drop is still there"
out="$(pgduet conflicts --since '1 hour' --limit 2 2>&1)"; rc=$?
eq "$rc" 0 "conflicts --since '1 hour' works"

# ddl that fails on node B only
sb "CREATE TABLE only_on_b (id int PRIMARY KEY)" >/dev/null
out="$(pgduet ddl "CREATE TABLE only_on_b (id int PRIMARY KEY)" 2>&1)"; rc=$?
eq "$rc" 3 "ddl that fails on node B exits with status 3"
case "$out" in *"succeeded on node A but FAILED on node B"*) pass "and says which node has it" ;; *) fail "and says which node has it: $out" ;; esac
eq "$(sa "SELECT count(*) FROM pgduet.managed WHERE rel = to_regclass('only_on_b')")" 0 "the half-applied table was not registered"
out="$(pgduet ddl "CREATE TABLE syntax error here" 2>&1)"; rc=$?
eq "$rc" 1 "ddl that fails on node A exits with status 1 and leaves B alone"

# adding a column through ddl keeps conflict handling working for it
pgduet ddl "ALTER TABLE t3 ADD COLUMN added int" 2>/dev/null
partition
sa "INSERT INTO t3 (id, v, added) VALUES (900, 'A', 1)" >/dev/null
sleep 0.1
sb "INSERT INTO t3 (id, v, added) VALUES (900, 'B', 2)" >/dev/null
heal
converged "insert conflict on a table that got a new column"
both "SELECT added FROM t3 WHERE id = 900" 2 "the winner's value of the new column is on both nodes"

out="$(pgduet upgrade 2>&1)"; rc=$?
eq "$rc" 0 "upgrade reinstalls the SQL objects"
sa "UPDATE t3 SET v = 'after-upgrade' WHERE id = 900" >/dev/null
converged "after upgrade"

nman="$(sa "SELECT count(*) FROM pgduet.managed")"
out="$(pgduet teardown --yes 2>&1)"; rc=$?
eq "$rc" 0 "teardown succeeds"
both "SELECT count(*) FROM pg_subscription WHERE subname = 'pgduet_sub'" 0 "no subscription left"
both "SELECT count(*) FROM pg_replication_slots" 0 "no replication slot left"
both "SELECT count(*) FROM pg_publication" 0 "no publication left"
both "SELECT count(*) FROM pg_trigger WHERE tgname LIKE '%pgduet%' AND tgrelid::regclass::text NOT LIKE 'pgduet.%'" 0 "no trigger left on the user's tables"
both "SELECT count(*) FROM information_schema.columns WHERE column_name = 'pgduet_ts'" "$nman" "plain teardown keeps the pgduet_* columns ($nman tables)"
sa "TRUNCATE t1" >/dev/null && pass "after teardown the table behaves like any other (TRUNCATE works)"
out="$(pgduet teardown --yes --purge 2>&1)"; rc=$?
eq "$rc" 0 "teardown --purge succeeds"
both "SELECT count(*) FROM information_schema.columns WHERE column_name LIKE 'pgduet\\_%'" 0 "teardown --purge drops the columns"
both "SELECT to_regnamespace('pgduet') IS NULL" t "teardown --purge drops the schema"
finish
