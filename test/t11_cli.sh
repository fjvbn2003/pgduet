#!/usr/bin/env bash
# 11. The command line: status, conflicts, ddl failing on one node, upgrade, teardown.
. "$(dirname "$0")/lib.sh"

# The suite shares a database. Stop before changing subscriptions if the setup is missing.
ready="SELECT to_regclass('pgduet.node') IS NOT NULL AND to_regclass('public.t1') IS NOT NULL AND to_regclass('public.t3') IS NOT NULL"
if [ "$(sa "$ready")|$(sb "$ready")" != "t|t" ]; then
    fail "check the two test databases and run test/run.sh t00_init t01 t03 t11"
    exit 1
fi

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

# psql -1 cannot undo what a COMMIT inside the SQL made permanent
has_col() { echo "SELECT count(*) FROM pg_attribute WHERE attrelid = 't3'::regclass AND attname = '$1' AND NOT attisdropped"; }
out="$(pgduet ddl "ALTER TABLE t3 ADD COLUMN whole int; SELECT 1/0" 2>&1)"; rc=$?
eq "$rc" 1 "ddl whose second statement fails on node A exits with status 1"
case "$out" in *"was rolled back there"*) pass "and says that node A was rolled back" ;; *) fail "and says that node A was rolled back: $out" ;; esac
both "$(has_col whole)" 0 "which is true: neither node has the column"
migration="$(mktemp)"
# psql can hide COMMIT tags. Inspect each schema independently.
for mode in '\set QUIET 1' '\o /dev/null'; do
    printf '%s\n' "$mode" "ALTER TABLE t3 ADD COLUMN quiet_col int;" "COMMIT;" "SELECT 1/0;" > "$migration"
    out="$(pgduet ddl -f "$migration" 2>&1)"; rc=$?
    eq "$rc|$(sa "$(has_col quiet_col)")|$(sb "$(has_col quiet_col)")" "3|1|0" "a hidden COMMIT can still persist on A ($mode)"
    case "$out" in
        *"rolled back there"*) fail "false rollback with $mode: $out" ;;
        *"rollback could not be confirmed"*) pass "ddl asks for inspection with $mode" ;;
        *) fail "unexpected message with $mode: $out" ;;
    esac
    sa "ALTER TABLE t3 DROP COLUMN quiet_col" >/dev/null
done

# With output redirected on A, psql can exit 0 without confirming the file.
printf '%s\n' '\o /dev/null' "ALTER TABLE t3 ADD COLUMN hidden_result int;" > "$migration"
out="$(pgduet ddl -f "$migration" 2>&1)"; rc=$?
eq "$rc|$(sa "$(has_col hidden_result)")|$(sb "$(has_col hidden_result)")" "3|1|0" "no completion line on A stops ddl before B"
case "$out" in
    *"node B was not touched"*"without confirming the end"*) pass "ddl explains why it stopped on A" ;;
    *) fail "unexpected result after hiding A's output: $out" ;;
esac
sa "ALTER TABLE t3 DROP COLUMN hidden_result" >/dev/null

# Only B has occupied. Redirect only there, so A can confirm completion.
# B commits first_part before its second ALTER TABLE fails.
sb "ALTER TABLE t3 ADD COLUMN occupied int" >/dev/null
cat > "$migration" <<'SQL'
SELECT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 't3'::regclass
               AND attname = 'occupied' AND NOT attisdropped) AS already_here
\gset
\if :already_here
\o /dev/null
\endif
ALTER TABLE t3 ADD COLUMN first_part int;
COMMIT;
ALTER TABLE t3 ADD COLUMN occupied int;
SQL
out="$(pgduet ddl -f "$migration" 2>&1)"; rc=$?
eq "$rc|$(sa "$(has_col first_part)")|$(sb "$(has_col first_part)")" "3|1|1" "node B kept a part despite the failure"
case "$out" in
    *"rolled back there"*) fail "false rollback on B: $out" ;;
    *"stopped on node B"*"rollback could not be confirmed"*"succeeded on node A"*) pass "ddl does not assume B rolled back" ;;
    *) fail "unexpected result after hiding B's output: $out" ;;
esac
sboth "ALTER TABLE t3 DROP COLUMN IF EXISTS first_part, DROP COLUMN IF EXISTS occupied" >/dev/null

# Inspect and release only this test's prepared transaction before accessing t3 again.
gid="pgduet_t11_$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
[[ "$gid" =~ ^pgduet_t11_[0-9a-f]{32}$ ]] || exit 1
out="$(pgduet ddl "ALTER TABLE t3 ADD COLUMN held int; PREPARE TRANSACTION '$gid'; SELECT 1/0" 2>&1)"; rc=$?
pending="$(sa "SELECT count(*) FROM pg_prepared_xacts WHERE gid = '$gid' AND database = current_database() AND owner = current_user")"
if [ "$pending" = 1 ]; then sa "ROLLBACK PREPARED '$gid'" >/dev/null || exit 1; fi
eq "$rc|$pending" "3|1" "PREPARE leaves an unresolved transaction on A"
case "$out" in
    *"prepared transaction"*"pg_prepared_xacts"*) pass "ddl identifies a possible prepared transaction" ;;
    *) fail "ddl did not identify the prepared transaction: $out" ;;
esac

# A terminal PREPARE can leave pending work even when psql exits zero.
# Use a fresh ID and release our own transaction before asserting the result.
gid="pgduet_last_$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
[[ "$gid" =~ ^pgduet_last_[0-9a-f]{32}$ ]] || exit 1
qry="SELECT count(*) FROM pg_prepared_xacts WHERE gid = '$gid' AND database = current_database() AND owner = current_user"
[ "$(sa "$qry")|$(sb "$qry")" = "0|0" ] || exit 1
out="$(pgduet ddl "SELECT 42; PREPARE TRANSACTION '$gid'" 2>&1)"; rc=$?
a_pending="$(sa "$qry")"; b_pending="$(sb "$qry")"
if [ "$a_pending" = 1 ]; then sa "ROLLBACK PREPARED '$gid'" >/dev/null || exit 1; fi
if [ "$b_pending" = 1 ]; then sb "ROLLBACK PREPARED '$gid'" >/dev/null || exit 1; fi
eq "$rc|$a_pending|$b_pending" "3|1|0" "a terminal PREPARE on A stops ddl before B"
case "$out" in
    *"prepared transaction"*"pg_prepared_xacts"*) pass "ddl reports the pending work" ;;
    *) fail "missing prepared transaction advice: $out" ;;
esac
both "$qry" 0 "no pending transaction from the terminal PREPARE test"

# The same text can occur as data. A trailing comment can hide a semicolon.
out="$(pgduet ddl "SELECT 'PREPARE TRANSACTION'; SELECT 'ROLLBACK' -- values" 2>&1)"; rc=$?
eq "$rc" 0 "query values are not transaction tags"
printf '%s\n' '\q' 'ALTER TABLE t3 ADD COLUMN quit_col int;' >"$migration"
out="$(pgduet ddl -f "$migration" 2>&1)"; rc=$?
eq "$rc|$(sa "$(has_col quit_col)")|$(sb "$(has_col quit_col)")" "3|0|0" "an early psql exit is not success"
printf '%s\n' '\set ON_ERROR_STOP off' 'SELECT 1/0;' '\set ON_ERROR_STOP 1' >"$migration"
out="$(pgduet ddl -f "$migration" 2>&1)"; rc=$?
eq "$rc" 3 "restoring ON_ERROR_STOP cannot hide an earlier error"

printf '%s\n' "BEGIN;" "ALTER TABLE t3 ADD COLUMN part int;" "COMMIT;" "BEGIN;" "SELECT 1/0;" "COMMIT;" > "$migration"
out="$(pgduet ddl -f "$migration" 2>&1)"; rc=$?
eq "$(sa "$(has_col part)")|$(sb "$(has_col part)")" "1|0" "a COMMIT in the file leaves a part of it on node A only"
eq "$rc" 3 "ddl then exits with status 3"
case "$out" in *"rolled back there"*) fail "and does not claim a rollback: $out" ;; *"part of it can be in place"*) pass "and does not claim a rollback" ;; *) fail "unexpected message: $out" ;; esac
printf '%s\n' "ROLLBACK;" "ALTER TABLE t3 ADD COLUMN tail int;" "SELECT 1/0;" > "$migration"
out="$(pgduet ddl -f "$migration" 2>&1)"; rc=$?
eq "$rc|$(sa "$(has_col tail)")" "3|1" "statements after a ROLLBACK in the file are not undone either"
sa "ALTER TABLE t3 DROP COLUMN part; ALTER TABLE t3 DROP COLUMN tail" >/dev/null
sb "ALTER TABLE t3 ADD COLUMN here int" >/dev/null
out="$(pgduet ddl "ALTER TABLE t3 ADD COLUMN b1 int; COMMIT; ALTER TABLE t3 ADD COLUMN here int" 2>&1)"; rc=$?
eq "$rc|$(sb "$(has_col b1)")" "3|1" "a part of the SQL is in place on node B after its COMMIT"
case "$out" in *"(rolled back there)"*) fail "ddl does not claim a rollback on node B: $out" ;; *"run what is missing"*) pass "ddl does not claim a rollback on node B" ;; *) fail "unexpected message: $out" ;; esac
rm -f "$migration"
out="$(pgduet ddl "BEGIN ISOLATION LEVEL SERIALIZABLE; ALTER TABLE t3 DROP COLUMN b1; ALTER TABLE t3 DROP COLUMN here; COMMIT" 2>&1)"; rc=$?
eq "$rc" 0 "a file with its own BEGIN and COMMIT that succeeds still works"
converged "after the partly applied SQL was completed by hand"

# adding a column through ddl keeps conflict handling working for it
pgduet ddl "ALTER TABLE t3 ADD COLUMN added int" 2>/dev/null
partition
sa "INSERT INTO t3 (id, v, added) VALUES (900, 'A', 1)" >/dev/null
sleep 0.1
sb "INSERT INTO t3 (id, v, added) VALUES (900, 'B', 2)" >/dev/null
heal
converged "insert conflict on a table that got a new column"
both "SELECT added FROM t3 WHERE id = 900" 2 "the winner's value of the new column is on both nodes"

# dropping a managed table leaves nothing of it behind
stale="SELECT count(*) FROM pgduet.managed m WHERE NOT EXISTS (SELECT 1 FROM pg_class c WHERE c.oid = m.rel)"
orphans="SELECT count(*) FROM pg_proc p WHERE p.pronamespace = 'pgduet'::regnamespace AND p.proname ~ '^[lax]_[0-9]+\$'
         AND NOT EXISTS (SELECT 1 FROM pg_class c WHERE c.oid = substr(p.proname, 3)::oid)"
healthy() { pgduet check | grep -qx HEALTHY; }
pgduet ddl "CREATE TABLE gone (id int PRIMARY KEY, v text); CREATE TABLE gone2 (id int PRIMARY KEY)" 2>/dev/null
sa "INSERT INTO gone VALUES (1, 'x')" >/dev/null
converged "before the drop"
out="$(pgduet ddl "DROP TABLE gone" 2>&1)"; rc=$?
eq "$rc" 0 "ddl drops a managed table"
both "$stale" 0 "the dropped table is no longer managed"
both "$orphans" 0 "and its trigger functions are gone"
if wait_until 10 healthy; then pass "check is healthy after the drop"; else fail "check after the drop: $(pgduet check)"; fi
converged "after the drop"
out="$(pgduet ddl "ALTER TABLE t3 ADD COLUMN big text" 2>&1)"; rc=$?
eq "$rc" 0 "ddl still works after the drop"
both "SELECT prosrc LIKE '%NEW.big%' FROM pg_proc WHERE proname = 'l_' || 't3'::regclass::oid" t "and regenerates the triggers of the other tables"

# dropped and created again by one ddl: a new table under a known name
out="$(pgduet ddl "DROP TABLE gone2; CREATE TABLE gone2 (id int PRIMARY KEY, v text)" 2>&1)"; rc=$?
eq "$rc" 0 "ddl drops and recreates a managed table"
both "SELECT count(*) FROM pgduet.managed WHERE rel = 'gone2'::regclass" 1 "the recreated table is managed"
sa "INSERT INTO gone2 VALUES (1, 'x')" >/dev/null
converged "rows of the recreated table"
both "SELECT count(*) FROM gone2" 1 "and it is replicated"
out="$(pgduet ddl "SELECT pgduet.remove_table('gone2')" 2>&1)"; rc=$?
eq "$rc" 0 "ddl can run remove_table"
both "SELECT count(*) FROM pgduet.managed WHERE rel = 'gone2'::regclass" 0 "ddl does not take back a table that remove_table released"
pgduet add-table gone2 2>/dev/null
out="$(pgduet ddl --no-register "DROP TABLE gone2; CREATE TABLE gone2 (id int PRIMARY KEY, v text)" 2>&1)"
case "$out" in *"NOT replicated:"*public.gone2*) pass "ddl --no-register says that the recreated table is not replicated" ;; *) fail "ddl --no-register says that the recreated table is not replicated: $out" ;; esac
pgduet add-table gone2 2>/dev/null

# regeneration that cannot work must not look like success
out="$(pgduet ddl "ALTER TABLE gone2 DROP CONSTRAINT gone2_pkey" 2>&1)"; rc=$?
eq "$rc" 1 "ddl exits 1 when the triggers cannot be regenerated"
case "$out" in *"do not run it again"*) pass "and says that the SQL itself is in place" ;; *) fail "and says that the SQL itself is in place: $out" ;; esac
out="$(pgduet ddl "ALTER TABLE gone2 ADD PRIMARY KEY (id)" 2>&1)"; rc=$?
eq "$rc" 0 "a later ddl that removes the cause regenerates them"

# a table dropped and created again behind pgduet's back (or by an older ddl):
# upgrade cleans up, and must not let the healthy check hide the new table
sboth "DROP TABLE gone2; CREATE TABLE gone2 (id int PRIMARY KEY)"
out="$(pgduet upgrade 2>&1)"; rc=$?
eq "$rc" 0 "upgrade reinstalls the SQL objects"
both "$stale" 0 "upgrade forgets a table that was dropped without pgduet"
case "$out" in *"NOT replicated:"*public.gone2*) pass "and names the table that took its place" ;; *) fail "and names the table that took its place: $out" ;; esac
if wait_until 10 healthy; then pass "check is healthy after the upgrade"; else fail "check after the upgrade: $(pgduet check)"; fi
sa "UPDATE t3 SET v = 'after-upgrade' WHERE id = 900" >/dev/null
converged "after upgrade"

inspection="$(cat "$TEST_DIR/../sql/check-teardown.sql")" || exit 1
both "$inspection" "f|f|f|f" "the operator check sees the live pair"
out="$(pgduet teardown --dry-run --purge </dev/null 2>&1)"; rc=$?
eq "$rc" 0 "teardown can inspect both targets without a prompt"
case "$out" in
    *"node a"*"ID 1"*"node b"*"ID 2"*"pgduet schema"*"no changes"*) pass "preview reports both IDs and the planned purge" ;;
    *) fail "unexpected teardown preview: $out" ;;
esac
both "$inspection" "f|f|f|f" "a teardown preview preserves the live pair"
out="$(PGDUET_B_DSN="$PGDUET_A_DSN" pgduet teardown --yes --purge 2>&1)"; rc=$?
eq "$rc" 1 "teardown refuses two connections to A"
both "$inspection" "f|f|f|f" "a duplicate endpoint leaves both subscriptions intact"
first_dsn="$PGDUET_A_DSN"; second_dsn="$PGDUET_B_DSN"
out="$(PGDUET_A_DSN="$second_dsn" PGDUET_B_DSN="$first_dsn" pgduet teardown --yes --purge 2>&1)"; rc=$?
eq "$rc" 1 "teardown refuses swapped nodes"
both "$inspection" "f|f|f|f" "swapped endpoints leave both subscriptions intact"
out="$(PGDUET_B_DSN="$PGDUET_B_DSN options='-c default_transaction_read_only=on'" pgduet teardown --yes 2>&1)"; rc=$?
eq "$rc" 1 "teardown refuses a read-only peer"
both "$inspection" "f|f|f|f" "a read-only peer leaves both subscriptions intact"

# DROP SUBSCRIPTION can reach the publisher and remove its configured slot.
# Never try the destructive command against an unexpected slot in this fixture.
sb "ALTER SUBSCRIPTION pgduet_sub DISABLE" >/dev/null || fail "pause the B subscription"
sb "ALTER SUBSCRIPTION pgduet_sub SET (slot_name = 'another_consumer')" >/dev/null || fail "change the slot"
out="$(pgduet teardown --purge --dry-run 2>&1)"; rc=$?
eq "$rc" 1 "preview rejects a subscription pointing at another consumer's slot"
case "$out" in *"node b"*"slot"*) pass "preview identifies B's slot mismatch" ;; *) fail "unexpected slot preview: $out" ;; esac
sb "ALTER SUBSCRIPTION pgduet_sub SET (slot_name = 'pgduet_sub')" >/dev/null || fail "restore the slot"
sb "ALTER SUBSCRIPTION pgduet_sub SET PUBLICATION inventory WITH (refresh = false)" >/dev/null || fail "change the publications"
out="$(pgduet teardown --dry-run 2>&1)"; rc=$?
eq "$rc" 1 "preview rejects a subscription to an unrelated publication"
both "$inspection" "f|f|f|f" "the subscription checks leave both nodes intact"
sb "ALTER SUBSCRIPTION pgduet_sub SET PUBLICATION pgduet_pub, pgduet_pub_meta WITH (refresh = false)" >/dev/null || fail "restore the publications"
sb "ALTER SUBSCRIPTION pgduet_sub ENABLE" >/dev/null || fail "resume the B subscription"
converged "after restoring the B subscription"

nman="$(sa "SELECT count(*) FROM pgduet.managed")"
# one more table, gone by the time of the teardown
pgduet ddl "CREATE TABLE gone3 (id int PRIMARY KEY)" 2>/dev/null
sboth "DROP TABLE gone3"
out="$(pgduet teardown --yes 2>&1)"; rc=$?
eq "$rc" 0 "teardown succeeds"
both "$inspection" "f|t|t|t" "a plain teardown keeps the schema"
both "SELECT count(*) FROM pg_subscription WHERE subname = 'pgduet_sub'" 0 "no subscription left"
both "SELECT count(*) FROM pg_replication_slots" 0 "no replication slot left"
both "SELECT count(*) FROM pg_publication" 0 "no publication left"
both "SELECT count(*) FROM pg_trigger WHERE tgname LIKE '%pgduet%' AND tgrelid::regclass::text NOT LIKE 'pgduet.%'" 0 "no trigger left on the user's tables"
both "SELECT count(*) FROM information_schema.columns WHERE column_name = 'pgduet_ts'" "$nman" "plain teardown keeps the pgduet_* columns ($nman tables)"
sa "TRUNCATE t1" >/dev/null && pass "after teardown the table behaves like any other (TRUNCATE works)"

# A probe can read managed before node. Pause it until the purge is waiting
# for it. With the old DROP SCHEMA, each backend then waited for the other.
probe_active() {
    [ "$(sa "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid)
             WHERE a.datname = current_database() AND a.application_name = 'pgduet_test_reader'
               AND l.relation = 'pgduet.managed'::regclass AND l.granted AND l.mode = 'AccessShareLock'")" = 1 ]
}
sa "$(cat <<'SQL'
BEGIN READ ONLY;
SET LOCAL application_name = 'pgduet_test_reader';
SET LOCAL statement_timeout = '45s';
DO $probe$
BEGIN
    PERFORM 1 FROM pgduet.managed;
    LOOP
        PERFORM pg_stat_clear_snapshot();
        EXIT WHEN EXISTS (
            SELECT FROM pg_stat_activity
            WHERE datname = current_database() AND application_name = 'pgduet_test_purge'
              AND (wait_event = 'PgSleep' OR pg_backend_pid() = ANY(pg_blocking_pids(pid)))
        );
        PERFORM pg_sleep(0.025);
    END LOOP;
    PERFORM node_id FROM pgduet.node;
END $probe$;
COMMIT;
SQL
)" &
probe=$!
wait_until 10 probe_active || fail "the reader never reached pgduet.managed"
out="$(PGDUET_A_DSN="$PGDUET_A_DSN application_name=pgduet_test_purge" pgduet teardown --yes --purge 2>&1)"; rc=$?
wait "$probe" && pass "the reader finished during purge" || fail "reader blocked by purge"
eq "$rc" 0 "teardown --purge succeeds with a probe in flight"
both "$inspection" "t|t|t|t" "the operator check confirms cleanup on both nodes"
both "SELECT count(*) FROM information_schema.columns WHERE column_name LIKE 'pgduet\\_%'" 0 "teardown --purge drops the columns"
both "SELECT to_regnamespace('pgduet') IS NULL" t "teardown --purge drops the schema"

# a plain teardown keeps the list of tables; init must cope with one dropped since
sboth "CREATE TABLE torn (id int PRIMARY KEY); CREATE TABLE torn2 (id int PRIMARY KEY)"
{ pgduet init --tables torn,torn2 && pgduet teardown --yes; } >/dev/null 2>&1 || fail "init and teardown of two tables"
sboth "DROP TABLE torn2"
out="$(pgduet init --tables torn 2>&1)"; rc=$?
eq "$rc" 0 "init works after a teardown and a dropped table"
if wait_until 10 healthy; then pass "check is healthy after that init"; else fail "check after that init: $(pgduet check)"; fi
pgduet teardown --yes --purge >/dev/null 2>&1 || fail "teardown after that init"
sboth "DROP TABLE torn"

# An interrupted first copy leaves finished tables on both nodes and the others on one.
sboth "CREATE TABLE copied (id int PRIMARY KEY, v text); INSERT INTO copied VALUES (1, 'x'), (2, 'y');
       CREATE TABLE missed (id int PRIMARY KEY, v text)"
sa "INSERT INTO missed VALUES (1, 'only on a')" >/dev/null
out="$(pgduet init --tables copied,missed 2>&1)"; rc=$?
eq "$rc" 1 "init refuses rows on both nodes"
case "$out" in *"empty the tables on the node that was being filled"*) pass "and names the way on after an interrupted copy" ;; *) fail "and names the way on after an interrupted copy: $out" ;; esac
out="$(pgduet init --tables copied,missed --assume-synced 2>&1)"; rc=$?
eq "$rc" 1 "init --assume-synced refuses a table with rows on one node only"
case "$out" in *"public.missed has rows on node A only"*) pass "and names the table and the node" ;; *) fail "and names the table and the node: $out" ;; esac
both "SELECT count(*) FROM pg_subscription WHERE subname = 'pgduet_sub'" 0 "replication was not started"
sb "TRUNCATE copied, missed" >/dev/null
out="$(pgduet init --tables copied,missed 2>&1)"; rc=$?
eq "$rc" 0 "init copies both tables once node B is empty"
both "SELECT (SELECT count(*) FROM copied) || '|' || (SELECT count(*) FROM missed)" "2|1" "every row is on both nodes"
converged "after the repeated first copy"
pgduet teardown --yes --purge >/dev/null 2>&1 || fail "teardown after the repeated first copy"
out="$(pgduet init --tables copied,missed --assume-synced 2>&1)"; rc=$?
eq "$rc" 0 "init --assume-synced accepts identical tables"
case "$out" in *"were not compared"*) pass "and says that it did not compare the rows" ;; *) fail "and says that it did not compare the rows: $out" ;; esac
converged "after --assume-synced"
pgduet teardown --yes --purge >/dev/null 2>&1 || fail "teardown after --assume-synced"
sboth "DROP TABLE copied, missed"

# connection strings in URI form, a password that needs quoting, and none of it
# on the psql command line
if [ "$PGDUET_MODE" = docker ]; then
    sboth "CREATE TABLE uri_t (id int PRIMARY KEY, v text);
           CREATE ROLE uri_peer SUPERUSER LOGIN REPLICATION PASSWORD \$pw\$p'\\ w\$pw\$"
    wrap="$(mktemp -d)"
    cat > "$wrap/psql" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$WRAP_LOG"
exec $WRAP_PSQL "$@"
EOF
    chmod +x "$wrap/psql"
    real_psql="$PGDUET_PSQL"
    out="$(WRAP_LOG="$wrap/args" WRAP_PSQL="$real_psql" PGDUET_PSQL="$wrap/psql" \
           PGDUET_A_PEER_DSN="postgresql://uri_peer:p%27%5C%20w@$PA:$PORT/$DB" \
           PGDUET_B_PEER_DSN="host=$PB port=$PORT dbname=$DB user=uri_peer password='p\\'\\\\ w'" \
           pgduet init --tables uri_t 2>&1)"; rc=$?
    eq "$rc" 0 "init with a URI and with a quoted password in the peer connection strings"
    [ "$rc" = 0 ] || printf '%s\n' "$out" | sed 's/^/        /'
    eq "$(grep -c 'connect_timeout\|password=\|p%27' "$wrap/args")" 0 "no peer connection string among the psql arguments"
    ne "$(grep -c . "$wrap/args")" 0 "the psql arguments were recorded"
    rm -f "$wrap/args" "$wrap/psql"; rmdir "$wrap"
    both "SELECT subconninfo LIKE '%connect_timeout=10%application_name=pgduet_sub' FROM pg_subscription" t "both forms carry the default timeouts"
    sa "INSERT INTO uri_t VALUES (1, 'a')" >/dev/null; sb "INSERT INTO uri_t VALUES (2, 'b')" >/dev/null
    converged "over the URI connection"
    both "SELECT count(*) FROM uri_t" 2 "both directions replicate"
    pgduet teardown --yes --purge >/dev/null 2>&1 || fail "teardown after the URI setup"
    sboth "DROP TABLE uri_t; DROP ROLE uri_peer"
fi
finish
