#!/usr/bin/env bash
# 14. PostgreSQL versions (docs/versions.md).
#
# On a version pgduet supports (16 or later, the two nodes may differ) this
# checks what differs by version: the pinned streaming mode, the catalog columns
# status reads, the server's own conflict counters (18), idle_replication_slot_timeout
# (18), wal_level = replica (19) and the direction of --copy-schema between
# different major versions. A check that cannot hold on the version under test
# is reported as SKIP with the reason.
#
# On an older version it checks that init and sql/pgduet.sql refuse and change
# nothing, and (on 15) measures why a publication row filter cannot stand in
# for origin = none.
. "$(dirname "$0")/lib.sh"

REPO="$(cd "$TEST_DIR/.." && pwd)"
has() {  # has "TEXT" "NEEDLE" DESCRIPTION
    case "$1" in *"$2"*) pass "$3" ;; *) fail "$3: [$2] not in output"; printf '%s\n' "$1" | sed 's/^/        /' ;; esac
}
jget() { sa "SELECT (\$j\$$1\$j\$::jsonb) #>> '$2'"; }          # jget JSON PATH
jhas() { sa "SELECT (\$j\$$1\$j\$::jsonb) #> '$2' ? '$3'"; }     # jhas JSON PATH KEY
ver_of() { case "$1" in a) printf '%s' "$PG_A" ;; b) printf '%s' "$PG_B" ;; esac; }
s_of() { case "$1" in a) sa "$2" ;; b) sb "$2" ;; esac; }
# sql_file_a: run SQL from stdin on node A in one transaction, stopping at the first error
sql_file_a() {
    if [ "$PGDUET_MODE" = docker ]; then docker exec -i "$CA" psql -U postgres -d "$DB" -X -q -1 -v ON_ERROR_STOP=1 -f -
    else psql "host=$HA port=$PORT dbname=$DB user=$PGU" -X -q -1 -v ON_ERROR_STOP=1 -f -; fi
}

# ============================================================================
# Unsupported versions: refuse clearly, change nothing
# ============================================================================
if ! pg_ge "$PG_SUPPORTED_MIN"; then
    note "node A runs PostgreSQL $PG_A, node B runs PostgreSQL $PG_B: pgduet needs $PG_SUPPORTED_MIN or later"
    use_db app
    sa "CREATE TABLE IF NOT EXISTS vt (id int PRIMARY KEY, v text)" >/dev/null
    out="$(pgduet init --tables vt --copy-schema 2>&1)"; rc=$?
    eq "$rc" 1 "init is refused on PostgreSQL $(pg_min)"
    has "$out" "is not supported" "the refusal says the version is not supported"
    has "$out" "origin = none" "and names the missing feature (origin = none)"
    has "$out" "docs/versions.md" "and points to docs/versions.md"
    has "$out" "nothing was changed" "and says nothing was changed"
    for n in a b; do
        if [ "$(ver_of "$n")" -lt "$PG_SUPPORTED_MIN" ]; then
            has "$out" "node $n  FAIL  PostgreSQL $(ver_of "$n")." "the refusal names node $n and its version"
        fi
    done
    both "SELECT to_regnamespace('pgduet') IS NULL" t "the refused init created no pgduet schema"
    both "SELECT count(*) FROM pg_publication" 0 "and no publication"
    both "SELECT count(*) FROM pg_subscription" 0 "and no subscription"
    eq "$(sb "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'")" 0 "and copied no table to B"

    if [ "$PG_A" -lt "$PG_SUPPORTED_MIN" ]; then
        out="$(sql_file_a < "$REPO/sql/pgduet.sql" 2>&1)"; rc=$?
        ne "$rc" 0 "sql/pgduet.sql run by hand is refused on PostgreSQL $PG_A"
        has "$out" "version 16 or later is required" "with the version requirement in the error"
        eq "$(sa "SELECT to_regnamespace('pgduet') IS NULL")" t "and it created nothing"
    fi
    sa "DROP TABLE vt" >/dev/null

    # ---- measured: why a row filter on the node column is no substitute -----
    # PostgreSQL 15 has publication row filters, which looks like a way to send
    # only locally written rows (WHERE pgduet_node = <this node>). Two plain
    # tables, no pgduet, show what the documented rules do to that idea.
    if [ "$PG_A" = 15 ] && [ "$PG_B" = 15 ]; then
        reset_db rf
        DB=rf
        out="$(sa "CREATE SUBSCRIPTION nope CONNECTION '$(peer_conn b)' PUBLICATION nopub WITH (connect = false, origin = none)" 2>&1)"; rc=$?
        ne "$rc" 0 "15: CREATE SUBSCRIPTION ... WITH (origin = none) is an error"
        has "$out" 'unrecognized subscription parameter: "origin"' "15: the server does not know the origin parameter"

        # a filter on a column outside the replica identity blocks UPDATE and DELETE
        sa "CREATE TABLE g (id int PRIMARY KEY, node int NOT NULL, v text);
            CREATE PUBLICATION g_pub FOR TABLE g WHERE (node = 1);
            INSERT INTO g VALUES (1, 1, 'a')" >/dev/null
        out="$(sa "UPDATE g SET v = 'a2' WHERE id = 1" 2>&1)"; rc=$?
        ne "$rc" 0 "15: with the primary key as replica identity, a row filter on the node column makes UPDATE fail"
        has "$out" "replica identity" "15: the error names the replica identity"
        sa "DROP PUBLICATION g_pub; DROP TABLE g" >/dev/null

        # so the node column must be in the replica identity (FULL here)
        sboth "CREATE TABLE f (id int PRIMARY KEY, node int NOT NULL, v text)"
        sboth "ALTER TABLE f REPLICA IDENTITY FULL"
        sa "CREATE PUBLICATION f_pub FOR TABLE f WHERE (node = 1)" >/dev/null
        sb "CREATE PUBLICATION f_pub FOR TABLE f WHERE (node = 2)" >/dev/null
        sa "CREATE SUBSCRIPTION f_sub CONNECTION '$(peer_conn b)' PUBLICATION f_pub WITH (copy_data = false)" >/dev/null 2>&1
        sb "CREATE SUBSCRIPTION f_sub CONNECTION '$(peer_conn a)' PUBLICATION f_pub WITH (copy_data = false)" >/dev/null 2>&1
        _a_has() { [ "$(sa "SELECT count(*) FROM f WHERE id = $1")" = 1 ]; }

        sb "INSERT INTO f VALUES (10, 2, 'b')" >/dev/null
        if wait_until 30 _a_has 10; then pass "15, row filter: a row written on B reaches A"; else fail "15, row filter: a row written on B reaches A"; fi
        sa "DELETE FROM f WHERE id = 10" >/dev/null
        sleep 5
        eq "$(sa "SELECT count(*) FROM f WHERE id = 10")/$(sb "SELECT count(*) FROM f WHERE id = 10")" "0/1" \
           "15, row filter: a DELETE on A of a row B wrote last is never sent; B keeps the row (A/B row count)"

        sb "INSERT INTO f VALUES (11, 2, 'b')" >/dev/null
        wait_until 30 _a_has 11 || fail "15, row filter: second row reaches A"
        # what a local write does under pgduet: it stamps the row with this node
        sa "UPDATE f SET node = 1, v = 'a' WHERE id = 11" >/dev/null
        _b_apply_failed() { [ "$(sb "SELECT apply_error_count FROM pg_stat_subscription_stats WHERE subname = 'f_sub'")" -gt 0 ]; }
        if wait_until 30 _b_apply_failed; then
            pass "15, row filter: an UPDATE on A of a row B wrote last makes B's apply worker fail"
        else
            fail "15, row filter: expected B's apply worker to fail on the UPDATE sent as INSERT"
        fi
        if server_log b | grep -q 'duplicate key value violates unique constraint "f_pkey"'; then
            pass "15, row filter: because the UPDATE arrived as an INSERT of a key B already has (duplicate key in B's log)"
        else
            fail "15, row filter: duplicate key error not found in B's log"
        fi
        eq "$(sb "SELECT v FROM f WHERE id = 11")" b "15, row filter: B still holds its old value; the two nodes differ"
        reset_db rf
        DB=postgres; sboth "DROP DATABASE IF EXISTS rf WITH (FORCE)"
    else
        skip "row filter measurement" "needs PostgreSQL 15 on both nodes (row filters do not exist before 15; nodes run $PG_A and $PG_B)"
    fi
    use_db app
    finish
    exit $?
fi

# ============================================================================
# Supported versions
# ============================================================================
# The slot name pgduet_sub is unique per server: take down what earlier tests left.
use_db app
pgduet teardown --yes --purge >/dev/null 2>&1
reset_db ver
use_db ver
sa "CREATE TABLE vt (id bigserial PRIMARY KEY, v text);
    INSERT INTO vt (v) SELECT 'row' || g FROM generate_series(1, 100) g" >/dev/null
out="$(pgduet init --all --copy-schema 2>&1)"; rc=$?
eq "$rc" 0 "init succeeds (node A PostgreSQL $PG_A, node B PostgreSQL $PG_B)"
[ "$rc" = 0 ] || printf '%s\n' "$out" | sed 's/^/        /'
if pg_mixed; then
    has "$out" "node A runs PostgreSQL $PG_A and node B runs PostgreSQL $PG_B" "init reports that the nodes run different major versions"
else
    case "$out" in *"Different major versions"*) fail "init reported different versions on equal nodes" ;; *) pass "init does not mention a version difference when both nodes run $PG_A" ;; esac
fi
both "SELECT count(*) FROM vt" 100 "the initial copy worked"

# ---- streaming is pinned, whatever the version's default --------------------
both "SELECT substream::text FROM pg_subscription WHERE subname = 'pgduet_sub'" f \
     "subscriptions use streaming = off (the default is off up to 17 and parallel from 18)"

j="$(pgduet status --json 2>/dev/null)"
eq "$(( $(jget "$j" '{a,server_version_num}') / 10000 ))" "$PG_A" "status --json: node A reports major version $PG_A"
eq "$(( $(jget "$j" '{b,server_version_num}') / 10000 ))" "$PG_B" "status --json: node B reports major version $PG_B"
eq "$(jget "$j" '{a,subscription,streaming}')/$(jget "$j" '{b,subscription,streaming}')" "off/off" "status --json carries the streaming mode"
eq "$(jhas "$j" '{a,slot}' inactive_since)/$(jhas "$j" '{b,slot}' inactive_since)" "f/f" "an active slot reports no inactive_since on any version"
eq "$(jhas "$j" '{a,slot}' invalidation_reason)/$(jhas "$j" '{b,slot}' invalidation_reason)" "f/f" "a healthy slot reports no invalidation_reason on any version"
out="$(pgduet status 2>&1)"; rc=$?
eq "$rc" 0 "status (text) works on PostgreSQL $PG_A / $PG_B"
case "$out" in *"streaming ="*|*"was invalidated"*) fail "status warns about streaming or an invalidated slot on a fresh setup: $out" ;; *) pass "a fresh setup raises no version-related warning" ;; esac

# ---- conflicts across a partition: resolved the same way on every version ---
sa "INSERT INTO vt (id, v) VALUES (1001, 'to-delete'), (1003, 'to-update')" >/dev/null
pgduet wait --timeout 30 || fail "wait before the partition"
PGDUET_PARTITION=subscription partition
_slot_idle() { [ "$($1 "SELECT count(*) FROM pg_replication_slots WHERE slot_name = 'pgduet_sub' AND NOT active")" = 1 ]; }
wait_until 20 _slot_idle sa || note "A's slot stayed active"
wait_until 20 _slot_idle sb || note "B's slot stayed active"
j="$(pgduet status --json --no-probe 2>/dev/null)"
for n in a b; do
    if [ "$(ver_of "$n")" -ge 17 ]; then
        slot_path="{$n,slot}"
        eq "$(jhas "$j" "$slot_path" inactive_since)" t "node $n (PostgreSQL $(ver_of "$n")): status shows since when the idle slot is inactive"
    else
        skip "node $n: status shows since when the idle slot is inactive" "pg_replication_slots.inactive_since was added in PostgreSQL 17; node $n runs $(ver_of "$n")"
    fi
done
sa "UPDATE vt SET v = 'A' WHERE id = 1" >/dev/null
sleep 0.1
sb "UPDATE vt SET v = 'B' WHERE id = 1" >/dev/null
sa "DELETE FROM vt WHERE id = 1001" >/dev/null
sb "UPDATE vt SET v = 'B after delete' WHERE id = 1001" >/dev/null
sa "INSERT INTO vt (id, v) VALUES (2001, 'A')" >/dev/null
sleep 0.1
sb "INSERT INTO vt (id, v) VALUES (2001, 'B')" >/dev/null
sa "UPDATE vt SET v = 'A only' WHERE id = 1003" >/dev/null
PGDUET_PARTITION=subscription heal
converged "update, delete and insert conflicts on PostgreSQL $PG_A / $PG_B"
both "SELECT v FROM vt WHERE id = 1" B "the later update won on both nodes"
both "SELECT count(*) FROM vt WHERE id = 1001" 0 "the delete won over the update on both nodes"
both "SELECT v FROM vt WHERE id = 2001" B "the later insert won on both nodes"
both "SELECT count(*) FROM pg_stat_subscription WHERE subname = 'pgduet_sub' AND pid IS NOT NULL" 1 "both apply workers are running afterwards"

# ---- PostgreSQL's own conflict counters (18) ---------------------------------
j="$(pgduet status --json 2>/dev/null)"
out="$(pgduet status 2>&1)"
want=0
for n in a b; do
    # Bash 3.2 expands the braces when the path is nested in "$(...)".
    stats_path="{$n,subscription,stats}"
    if [ "$(ver_of "$n")" -ge 18 ]; then
        want=$((want + 1))
        eq "$(jhas "$j" "$stats_path" confl_insert_exists)" t "node $n (PostgreSQL $(ver_of "$n")): status --json carries the server's conflict counters"
        note "node $n server counters after the conflicts above: $(sa "SELECT string_agg(key || '=' || value, ' ' ORDER BY key) FROM jsonb_each_text((\$j\$$j\$j\$::jsonb) #> '{$n,subscription,stats}') WHERE key LIKE 'confl%'")"
    else
        eq "$(jhas "$j" "$stats_path" confl_insert_exists)" f "node $n (PostgreSQL $(ver_of "$n")): no server conflict counters, as expected before 18"
        skip "node $n: status shows the server's conflict counters" "pg_stat_subscription_stats has no confl_* columns before PostgreSQL 18; node $n runs $(ver_of "$n")"
    fi
done
eq "$(printf '%s\n' "$out" | grep -c 'PostgreSQL conflict counters')" "$want" "status (text) prints the server's counters for the $want node(s) on 18 or later"
eq "$(jhas "$j" '{a,subscription,stats}' apply_error_count)/$(jhas "$j" '{b,subscription,stats}' apply_error_count)" "t/t" "apply_error_count is there on every version"

# ---- idle_replication_slot_timeout (18) --------------------------------------
_idle_is() { [ "$(s_of "$1" "SHOW idle_replication_slot_timeout")" = "$2" ]; }
for n in a b; do
    if [ "$(ver_of "$n")" -lt 18 ]; then
        skip "node $n: status warns when idle_replication_slot_timeout is set" "the setting was added in PostgreSQL 18; node $n runs $(ver_of "$n")"
        continue
    fi
    if [ "$PGDUET_MODE" != docker ]; then
        skip "node $n: status warns when idle_replication_slot_timeout is set" "the check changes a server setting; it runs in docker mode only"
        continue
    fi
    settings_path="{$n,settings}"
    eq "$(jhas "$j" "$settings_path" idle_replication_slot_timeout)" t "node $n: status --json carries idle_replication_slot_timeout"
    s_of "$n" "ALTER SYSTEM SET idle_replication_slot_timeout = '2h'" >/dev/null
    s_of "$n" "SELECT pg_reload_conf()" >/dev/null
    wait_until 20 _idle_is "$n" 2h || fail "node $n: idle_replication_slot_timeout did not change"
    j2="$(pgduet status --json --no-probe 2>/dev/null)"
    eq "$(sa "SELECT count(*) FROM jsonb_array_elements_text((\$j\$$j2\$j\$::jsonb) #> '{$n,warnings}') w WHERE w LIKE 'idle_replication_slot_timeout is 2h%'")" 1 \
       "node $n (PostgreSQL $(ver_of "$n")): status warns that a long partition would invalidate the peer's slot"
    s_of "$n" "ALTER SYSTEM RESET idle_replication_slot_timeout" >/dev/null
    s_of "$n" "SELECT pg_reload_conf()" >/dev/null
    wait_until 20 _idle_is "$n" 0 || fail "node $n: idle_replication_slot_timeout did not reset"
done

out="$(pgduet teardown --yes --purge 2>&1)"; rc=$?
eq "$rc" 0 "teardown --purge on PostgreSQL $PG_A / $PG_B"
both "SELECT count(*) FROM pg_replication_slots WHERE slot_name = 'pgduet_sub'" 0 "no slot left"

# ---- --copy-schema between different major versions --------------------------
if pg_mixed; then
    # tables only on the NEWER node: a dump of them is not promised to load into
    # the older one, so init must refuse before changing anything
    reset_db cs
    use_db cs
    if [ "$PG_A" -gt "$PG_B" ]; then newer=a; older=b; else newer=b; older=a; fi
    s_of "$newer" "CREATE TABLE cst (id int PRIMARY KEY, v text)" >/dev/null
    out="$(pgduet init --all --copy-schema 2>&1)"; rc=$?
    eq "$rc" 1 "init --copy-schema from the newer node ($newer, $(ver_of "$newer")) to the older one ($older, $(ver_of "$older")) is refused"
    has "$out" "not guaranteed to load into an older major version" "the refusal gives the reason"
    eq "$(s_of "$older" "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'")" 0 "nothing was copied to the older node"
    both "SELECT to_regnamespace('pgduet') IS NULL" t "and nothing was installed"
    # without --copy-schema, with the table created on both, the same pair works
    s_of "$older" "CREATE TABLE cst (id int PRIMARY KEY, v text)" >/dev/null
    out="$(pgduet init --all 2>&1)"; rc=$?
    eq "$rc" 0 "init without --copy-schema works on the same pair"
    [ "$rc" = 0 ] || printf '%s\n' "$out" | sed 's/^/        /'
    s_of "$newer" "INSERT INTO cst VALUES (1, 'from the newer node')" >/dev/null
    s_of "$older" "INSERT INTO cst VALUES (2, 'from the older node')" >/dev/null
    converged "writes on both nodes of the mixed pair"
    pgduet teardown --yes --purge >/dev/null 2>&1
    DB=postgres; sboth "DROP DATABASE IF EXISTS cs WITH (FORCE)"
else
    skip "init --copy-schema from a newer node to an older one is refused" "both nodes run PostgreSQL $PG_A; the rule only exists between different major versions"
fi
DB=postgres; sboth "DROP DATABASE IF EXISTS ver WITH (FORCE)"
use_db app

# ---- wal_level = replica (19) --------------------------------------------------
# Needs servers started with wal_level = replica, so two more containers.
if [ "$PGDUET_MODE" != docker ]; then
    skip "wal_level = replica" "needs its own containers started with wal_level = replica; docker mode only"
    finish
    exit $?
fi
WA=pgduet-w-a; WB=pgduet-w-b; WNET=pgduet-w-net
. "$TEST_DIR/rig.sh"
pg_test_claim "$WNET" "$WA" "$WB" || { fail "test rig name collision or inventory failure"; exit 1; }
[ "${KEEP:-0}" = 1 ] || trap pg_test_cleanup EXIT
WPW="t$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
docker network create --label "$PG_TEST_LABEL" "$WNET" >/dev/null || { fail "create network $WNET"; finish; exit 1; }
for c in "$WA:$IMAGE" "$WB:$IMAGE_B"; do
    img="${c#*:}"; c="${c%%:*}"
    docker run -d --label "$PG_TEST_LABEL" --name "$c" --network "$WNET" --memory 1g --pull never \
        -e POSTGRES_PASSWORD="$WPW" -e POSTGRES_DB=app \
        "$img" \
        -c wal_level=replica -c max_slot_wal_keep_size=1GB -c wal_retrieve_retry_interval=1s \
        >/dev/null || { fail "start $c"; finish; exit 1; }
done
for c in "$WA" "$WB"; do
    i=0
    until PGPASSWORD="$WPW" docker exec -e PGPASSWORD "$c" psql -h "$c" -U postgres -d app -XqAtc 'select 1' >/dev/null 2>&1; do
        i=$((i + 1)); [ "$i" -gt 120 ] && { fail "$c did not start"; docker logs "$c" 2>&1 | tail -20; finish; exit 1; }
        sleep 0.5
    done
done
WC="$WA"; [ "$CC" = "$CB" ] && WC="$WB"
# Use lib.sh's original helpers for this last section, bound to the WAL fixture.
CA=$WA; CB=$WB; DB=app
export PGPASSWORD="$WPW"
export PGDUET_PSQL="docker exec -i -e PGPASSWORD $WC psql"
export PGDUET_PG_DUMP="docker exec -i -e PGPASSWORD $WC pg_dump"
export PGDUET_A_DSN="host=$WA port=5432 dbname=app user=postgres"
export PGDUET_B_DSN="host=$WB port=5432 dbname=app user=postgres"
export PGDUET_A_PEER_DSN="$PGDUET_A_DSN password=$WPW"
export PGDUET_B_PEER_DSN="$PGDUET_B_DSN password=$WPW"

both "SHOW wal_level" replica "two more servers run with wal_level = replica"
sa "CREATE TABLE wt (id bigserial PRIMARY KEY, v text); INSERT INTO wt (v) VALUES ('one'), ('two')" >/dev/null
out="$(pgduet init --all --copy-schema 2>&1)"; rc=$?
if pg_ge 19; then
    eq "$rc" 0 "PostgreSQL 19: init succeeds with wal_level = replica"
    [ "$rc" = 0 ] || printf '%s\n' "$out" | sed 's/^/        /'
    has "$out" "enough on PostgreSQL 19 and later" "the precheck says why replica is enough"
    both "SHOW effective_wal_level" logical "the server raised its effective WAL level to logical for the slot"
    sb "INSERT INTO wt (v) VALUES ('from b')" >/dev/null
    sa "UPDATE wt SET v = 'changed on a' WHERE id = 1" >/dev/null
    converged "writes on both nodes with wal_level = replica"
    both "SELECT count(*) FROM wt" 3 "both nodes hold the three rows"
    out="$(pgduet teardown --yes --purge 2>&1)"; rc=$?
    eq "$rc" 0 "teardown with wal_level = replica"
else
    eq "$rc" 1 "init is refused with wal_level = replica when a node runs a version before 19"
    for n in a b; do
        if [ "$(ver_of "$n")" -lt 19 ]; then
            has "$out" "node $n  FAIL  wal_level = replica (must be logical" "the refusal names node $n (PostgreSQL $(ver_of "$n")) and the setting"
        else
            has "$out" "node $n  ok    wal_level = replica (enough on PostgreSQL 19" "node $n (PostgreSQL $(ver_of "$n")) passes the wal_level check"
        fi
    done
    both "SELECT to_regnamespace('pgduet') IS NULL" t "the refused init changed nothing"
    skip "init, replication and teardown with wal_level = replica" "before PostgreSQL 19 logical decoding needs wal_level = logical; nodes run $PG_A and $PG_B"
fi
finish
