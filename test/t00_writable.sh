#!/usr/bin/env bash
# After t00_init. What a load balancer asks: can clients write on this node?
# Broken replication must never close a node. A node without its data must.
. "$(dirname "$0")/lib.sh"
[ "$PGDUET_MODE" = docker ] || { echo "  SKIP  changes settings and roles; requires the disposable Docker pair"; exit 0; }

# node_is a|b "WRITABLE" or "NOT WRITABLE reasons" DESCRIPTION [check options]
node_is() {
    local node="$1" want="$2" text="$3" got rc; shift 3
    got="$(pgduet check --node "$node" "$@")"; rc=$?
    case "$want" in WRITABLE) want="0 WRITABLE" ;; *) want="1 $want" ;; esac
    eq "$rc $got" "$want" "$text"
}
is_now() { [ "$(pgduet check --node "$1")" = "$2" ]; }

node_is a WRITABLE "A takes writes"
node_is b WRITABLE "B takes writes too"
beats="$(sa 'SELECT count(*) FROM pgduet.heartbeat')"
pgduet check --node a >/dev/null
eq "$(sa 'SELECT count(*) FROM pgduet.heartbeat')" "$beats" "the probe writes nothing"

# the read-only account of docs/operations.md is enough
sboth "CREATE ROLE pgduet_probe NOLOGIN; GRANT USAGE ON SCHEMA pgduet TO pgduet_probe;
       GRANT SELECT ON pgduet.node, pgduet.managed TO pgduet_probe"
PGDUET_B_DSN="$PGDUET_B_DSN options='-c role=pgduet_probe'" node_is b WRITABLE "metadata grants are enough for the probe"
sboth "DROP OWNED BY pgduet_probe; DROP ROLE pgduet_probe"

# replication is broken: both nodes stay
PGDUET_PARTITION=subscription partition
pgduet check >/dev/null; eq "$?" 1 "check reports the broken replication"
node_is a WRITABLE "A stays in service while replication is broken"
node_is b WRITABLE "B stays in service while replication is broken"
PGDUET_PARTITION=subscription heal

# states in which this node cannot serve
PGDUET_B_DSN="$PGDUET_A_DSN" node_is b "NOT WRITABLE node_identity" "the address of B leads to A"
PGDUET_B_DSN="host=127.0.0.1 port=1 dbname=never_print_me" node_is b "NOT WRITABLE unavailable" "nothing listens"
PGDUET_A_DSN="$PGDUET_A_DSN options='-c default_transaction_read_only=on'" node_is a "NOT WRITABLE read_only" "sessions are read-only by default"
PGDUET_A_DSN="${PGDUET_A_DSN/dbname=$DB/dbname=postgres}" node_is a "NOT WRITABLE not_set_up" "a database without pgduet"

# A table is being copied. A lock on B holds the copy up.
pgduet ddl "CREATE TABLE halfcopy (id int PRIMARY KEY)" 2>/dev/null
pgduet wait --timeout 30
sa "ALTER PUBLICATION pgduet_pub DROP TABLE halfcopy"
sb "ALTER SUBSCRIPTION pgduet_sub REFRESH PUBLICATION WITH (copy_data = false)"
sa "ALTER PUBLICATION pgduet_pub ADD TABLE halfcopy"
sb "BEGIN; LOCK TABLE halfcopy IN SHARE MODE; SELECT pg_sleep(600)" >/dev/null 2>&1 &
_table_locked() { [ "$(sb "SELECT count(*) FROM pg_locks WHERE relation = 'halfcopy'::regclass AND mode = 'ShareLock' AND granted")" = 1 ]; }
wait_until 10 _table_locked || fail "hold a lock on the table"
# PostgreSQL warns about copy_data with origin = none; the table is empty
sb "ALTER SUBSCRIPTION pgduet_sub REFRESH PUBLICATION WITH (copy_data = true)" 2>/dev/null
node_is b "NOT WRITABLE copying" "B is closed while a table is being copied"
node_is a WRITABLE "A, which has the data, stays open"
sb "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE query LIKE '%LOCK TABLE halfcopy%' AND pid <> pg_backend_pid()" >/dev/null
wait_until 30 is_now b WRITABLE
node_is b WRITABLE "B opens when the copy is complete"
pgduet wait --timeout 30 && pgduet ddl "DROP TABLE halfcopy" 2>/dev/null

# --app-role: the node is offered only where the application may write
sboth "CREATE ROLE duet_app LOGIN; GRANT SELECT ON ALL TABLES IN SCHEMA public TO duet_app"
node_is a "NOT WRITABLE writer_missing" "the application may not write anywhere yet" --app-role duet_app
sa "GRANT INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO duet_app"
node_is a WRITABLE "the grant opens A for this application" --app-role duet_app
node_is b "NOT WRITABLE writer_missing" "B stays closed for it" --app-role duet_app
node_is b "NOT WRITABLE role_unavailable" "an unknown role" --app-role nobody_here

# A new managed table needs its grant. A table that somebody drops without pgduet must not close the only
# node on which the application may write, although "check" of the pair reports it.
pgduet ddl "CREATE TABLE brief (id int PRIMARY KEY)" 2>/dev/null
node_is a "NOT WRITABLE writer_missing" "a new table without a grant closes the node" --app-role duet_app
sa "GRANT INSERT ON brief TO duet_app"
node_is a WRITABLE "the grant opens it" --app-role duet_app
pgduet wait --timeout 30
sboth "DROP TABLE brief"
node_is a WRITABLE "a managed table dropped without pgduet does not close it" --app-role duet_app
node_is b "NOT WRITABLE writer_missing" "B is still closed for it" --app-role duet_app
eq "$(pgduet check --app-role duet_app --writer a | grep -c a_grant_check)" 1 "the check of the pair still reports the dropped table"
pgduet ddl "SELECT 1" 2>/dev/null
sa "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO duet_app"
pgduet ddl "CREATE TABLE brief (id int PRIMARY KEY)" 2>/dev/null
node_is a WRITABLE "default privileges keep the node open for a new table" --app-role duet_app
pgduet wait --timeout 30 && pgduet ddl "DROP TABLE brief" 2>/dev/null
sboth "DROP OWNED BY duet_app; DROP ROLE duet_app"

pgduet wait --timeout 30 && pgduet check >/dev/null
eq "$?" 0 "the pair is healthy again"
finish
