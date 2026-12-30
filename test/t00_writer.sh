#!/usr/bin/env bash
# Exercise real PostgreSQL ACLs on disposable containers after t00_init.
. "$(dirname "$0")/lib.sh"
if [ "$PGDUET_MODE" != docker ]; then
    echo "  SKIP  writer-grant fixture requires the disposable Docker pair"
    exit 0
fi

field() { sa "SELECT \$j\$$out\$j\$::jsonb #>> '{$1}'" 2>/dev/null; }
audit() {
    local rc
    out=$(pgduet check --app-role duet_writer --writer "$1" --json); rc=$?
    eq "$rc/$(field healthy)" "$2" "$3"
}
fault() {
    if [[ $(field reasons) == *"\"$1\""* ]]; then pass "$2"; else fail "$2 ($out)"; fi
}
attempt() {
    # An actual login, connected to the disposable server over its local socket.
    docker exec "$1" psql -XqAt -v ON_ERROR_STOP=1 -U duet_writer -d app \
        -c "BEGIN; UPDATE public.acct SET note = 'check privileges' WHERE id = 1 RETURNING id; ROLLBACK"
}

sboth "CREATE ROLE duet_writer LOGIN; CREATE ROLE duet_group NOLOGIN;
       GRANT SELECT ON public.acct TO duet_writer;
       CREATE ROLE duet_reader NOLOGIN;
       GRANT USAGE ON SCHEMA pgduet TO duet_reader;
       GRANT SELECT ON pgduet.node, pgduet.managed TO duet_reader"
audit none 0/true "neither node grants application DML while frozen"
audit a 1/false "declaring a writer is insufficient without a grant"
fault a_writer_missing "missing application writer is identified"
sa "GRANT UPDATE (note) ON public.acct TO duet_writer"
audit a 0/true "column grant authorizes only A"
eq "$(attempt "$CA")" 1 "real application login updates on A"
attempt "$CB" >/dev/null 2>&1; eq "$?" 1 "same login denied on B"
out=$(PGDUET_A_DSN="$PGDUET_A_DSN options='-c role=duet_reader'" \
      PGDUET_B_DSN="$PGDUET_B_DSN options='-c role=duet_reader'" \
      pgduet check --app-role duet_writer --writer a --json); rc=$?
eq "$rc/$(field healthy)" 0/true "monitor with only metadata access audits both nodes"

sb "GRANT INSERT (owner) ON public.acct TO duet_group; GRANT duet_group TO duet_writer"
audit a 1/false "an inherited grant on a single column is not read-only"
fault b_unexpected_writer "unexpected writer is identified"
sb "REVOKE duet_group FROM duet_writer; GRANT duet_group TO duet_writer WITH INHERIT FALSE"
audit a 1/false "SET ROLE can permit writing without inheritance"
sb "REVOKE duet_group FROM duet_writer; REVOKE INSERT (owner) ON public.acct FROM duet_group;
    GRANT TRUNCATE ON public.acct TO duet_writer"
audit a 1/false "dangerous TRUNCATE permission blocks the reader"
fault b_unsafe_role "unsafe role is reported"
sb "REVOKE TRUNCATE ON public.acct FROM duet_writer"
# Do not use a delay to decide when a pool connection is open or closed.
# Keep an UPDATE pending over stdin while another login revokes the grant.
dir=$(mktemp -d) || exit 1
trap 'rm -f "$dir/in"; rmdir "$dir"' EXIT
mkfifo "$dir/in" || exit 1
docker exec -i "$CA" psql -XqAt -v ON_ERROR_STOP=1 -U duet_writer -d app <"$dir/in" &
pending=$!
exec 3>"$dir/in"
printf "%s\n" "BEGIN; UPDATE public.acct SET note='in flight' WHERE id=1;" >&3
state=""
for ((i=0; i<50; i++)); do
    state=$(sa "SELECT state FROM pg_stat_activity WHERE datname='app' AND usename='duet_writer'")
    [ "$state" = "idle in transaction" ] && break
    sleep 0.1
done
eq "$state" "idle in transaction" "the application has not ended its transaction"
sa "REVOKE UPDATE (note) ON public.acct FROM duet_writer"
audit none 0/true "the grant check alone still passes with a pending transaction"
attempt "$CA" >/dev/null 2>&1; eq "$?" 1 "a new statement on A is refused"

drain() {
    PGDUET_A_DSN="$PGDUET_A_DSN options='-c role=duet_reader'" \
    PGDUET_B_DSN="$PGDUET_B_DSN options='-c role=duet_reader'" \
    pgduet check --app-role duet_writer --writer none --check-drain "$@"
}
out=$(drain --json); rc=$?
eq "$rc/$(field healthy)" 1/false "a metadata reader can still see the old app connection"
fault a_app_sessions "pending application session reported on A"
printf "%s\n" "ROLLBACK;" >&3
exec 3>&-
wait "$pending"; eq "$?" 0 "the app rolled back and closed its own connection"

# A prepared transaction outlives the session, even under another login.
sb "BEGIN; SELECT 1; PREPARE TRANSACTION 'duet_test_waiting'" >/dev/null
out=$(drain --json); rc=$?
eq "$rc/$(field healthy)" 1/false "a prepared transaction holds the drain on B"
fault b_prepared_transactions "prepared work is reported separately from a login"
out=$(drain --prometheus); rc=$?
if [[ $rc == 1 && $out == *'reason="b_prepared_transactions"'* &&
      $out != *duet_test_waiting* && $out != *duet_writer* ]]; then
    pass "Prometheus reports only the fixed drain reason"
else fail "unexpected drain metrics"; fi
eq "$(sb "SELECT count(*) FROM pg_prepared_xacts WHERE gid='duet_test_waiting'")" 1 \
   "the probe leaves prepared work alone"
sb "ROLLBACK PREPARED 'duet_test_waiting'"
out=$(drain --json); rc=$?
eq "$rc/$(field healthy)" 0/true "both checks pass after the owner resolves the transaction"

# Reducing a monitoring role's visibility must not turn an unknown into a pass.
sa "REVOKE SELECT ON pg_catalog.pg_stat_activity FROM PUBLIC"
out=$(drain --json); rc=$?
eq "$rc/$(field healthy)" 1/false "unavailable session evidence stops the check"
fault a_drain_check "failed query names A without echoing the server response"
# No change to the permissions-only audit when session data is private.
out=$(PGDUET_A_DSN="$PGDUET_A_DSN options='-c role=duet_reader'" \
      PGDUET_B_DSN="$PGDUET_B_DSN options='-c role=duet_reader'" \
      pgduet check --app-role duet_writer --writer none --json); rc=$?
eq "$rc/$(field healthy)" 0/true "grant-only checks do not need session statistics"
sa "GRANT SELECT ON pg_catalog.pg_stat_activity TO PUBLIC"
sb "REVOKE SELECT ON pg_catalog.pg_prepared_xacts FROM PUBLIC"
out=$(drain --json); rc=$?
eq "$rc/$(field healthy)" 1/false "unavailable prepared work cannot count as zero"
fault b_drain_check "failed prepared transaction query names B"
sb "GRANT SELECT ON pg_catalog.pg_prepared_xacts TO PUBLIC"

sb "GRANT UPDATE (note) ON public.acct TO duet_writer"
audit b 0/true "approved writer moved to B"
eq "$(attempt "$CB")" 1 "writer login updates on B after handoff"
attempt "$CA" >/dev/null 2>&1; eq "$?" 1 "old writer cannot update on A"
sb "ALTER ROLE duet_writer NOLOGIN"
audit b 1/false "a disabled login cannot be reported as an active writer"
fault b_role_unavailable "disabled application role is reported"
out=$(pgduet check --app-role absent_duet_role --writer none --json); rc=$?
eq "$rc/$(field healthy)" 1/false "unknown role fails closed"
fault a_role_unavailable "missing role on A"
fault b_role_unavailable "missing role on B"
pgduet check --app-role duet_writer >/dev/null 2>&1; eq "$?" 1 "writer policy cannot be omitted"
pgduet check --writer a >/dev/null 2>&1; eq "$?" 1 "role cannot be omitted"
pgduet check --app-role duet_writer --writer a --writer b >/dev/null 2>&1; eq "$?" 1 "conflicting options fail"
pgduet check --app-role 'bad role' --writer none >/dev/null 2>&1; eq "$?" 1 "invalid name fails before SQL"
sboth "DROP OWNED BY duet_writer, duet_group, duet_reader; DROP ROLE duet_writer, duet_group, duet_reader"
pgduet check >/dev/null; eq "$?" 0 "plain check is unchanged"
finish
