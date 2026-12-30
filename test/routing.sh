#!/usr/bin/env bash
# Exercise the service unit and the automatic routing fixture on two real nodes.
#
#   test/routing.sh [haproxy] [systemd]      default: both
#
#   haproxy   two PostgreSQL containers, two `pgduet serve` and one HAProxy. Without HAProxy
#             only the answers of `serve` are checked, and the part counts as skipped.
#   systemd   systemd-analyze verify, and the unit in the systemd user session if there is one.
#
# Only addresses, ports and paths are replaced, and every replacement is printed.
# PGDUET_TEST_IMAGE (default postgres:16) must be present; nothing is pulled.
# Exit status: 0 all parts ran, 1 a check failed, 77 nothing failed but a part was skipped.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
[ "$#" -gt 0 ] || set -- haproxy systemd
for part in "$@"; do
    case "$part" in haproxy|systemd) ;; *) echo "unknown part: $part" >&2; exit 2 ;; esac
done
EX=examples/routing
echo "== the examples and the documentation show the same text"
python3 -B test/test_routing_examples.py || exit 1

. test/rig.sh
PATH="$PATH:/usr/sbin:/sbin"
IMAGE="${PGDUET_TEST_IMAGE:-postgres:16}"
WORK="$(mktemp -d)" || exit 1
RIG="pgduet-routing-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
A="$RIG-a"; B="$RIG-b"; C="$RIG-client"
PASS=0; FAIL=0; SKIPPED=''; JOBS=''; UNIT=''; UNIT_DIR=''; CLAIMED=''; HAPROXY=''
BAL="python3 -B test/balancer.py"

ok()  { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; }
ms()  { python3 -c 'import time; print(int(time.time() * 1000))'; }
eq()  { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (expected [$2], got [$1])"; fi; }
skip_part() { SKIPPED="$SKIPPED $1"; echo "  skipped: $2"; }
show() { [ ! -s "$1" ] || tail -n "${3:-40}" "$1" | sed "s#$WORK#.work#g; s/^/  | $2: /"; }

# end PID...: ask processes this script started to stop, and make sure
end() {
    local pid=''
    for pid in "$@"; do
        kill "$pid" 2>/dev/null
        for _ in $(seq 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
        kill -KILL "$pid" 2>/dev/null
        wait "$pid" 2>/dev/null
    done
    return 0
}
unit_remove() {
    [ -n "$UNIT" ] || return 0
    systemctl --user disable --now "$UNIT" >/dev/null 2>&1
    rm -f "${UNIT_DIR:?}/${UNIT:?}"
    systemctl --user reset-failed "$UNIT" >/dev/null 2>&1
    systemctl --user daemon-reload
    UNIT=''
}
routing_exit() {
    local rc=$?
    trap - EXIT INT TERM
    touch "$WORK/clients.log.stop" "$WORK/watch.log.stop"
    # shellcheck disable=SC2086
    end $JOBS
    unit_remove
    if [ -n "$CLAIMED" ]; then pg_test_cleanup || rc=1; fi
    # the files are listed by the script that owns the directory
    python3 -c 'import shutil, sys; shutil.rmtree(sys.argv[1])' "${WORK:?}"
    exit "$rc"
}
trap routing_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ------------------------------------------------------------- the two nodes
# Two networks: the clients, the checks and the published ports use one, the
# subscriptions use the other. Cutting the second leaves both nodes reachable.
sql() { docker exec -i "$1" psql -U postgres -d "${3:-app}" -XqAt -v ON_ERROR_STOP=1 -c "$2"; }
wait_sql() {
    for _ in $(seq 120); do
        docker exec -e PGPASSWORD "$C" psql "host=$1 user=postgres dbname=app connect_timeout=2" -XqAtc 'SELECT 1' >/dev/null 2>&1 && return 0
        sleep 0.5
    done
    echo "$1 does not answer" >&2
    return 1
}
pgduet() { bin/pgduet "$@"; }
cut_link()  { docker network disconnect "$RIG-link" "$A"; }
heal_link() { docker network connect --alias a.link "$RIG-link" "$A"; }

# run_node NAME ID PORT. The sysctl only shortens the wait after the link is back: a subscription worker that
# tries to connect to an address which does not answer waits for the kernel (docs/operations.md).
run_node() {
    docker run -d --pull never --sysctl net.ipv4.tcp_syn_retries=2 --label "$PG_TEST_LABEL" --name "$1" --network "$RIG" --memory 512m \
        -p "127.0.0.1:$3:5432" -e POSTGRES_PASSWORD="$PGPASSWORD" -e POSTGRES_DB=app -e POSTGRES_HOST_AUTH_METHOD=password \
        "$IMAGE" -c cluster_name="$2" -c wal_level=logical -c max_slot_wal_keep_size=1GB -c wal_retrieve_retry_interval=1s \
        -c wal_sender_timeout=10s -c wal_receiver_timeout=10s \
        -c max_connections=40 -c superuser_reserved_connections=3 -c reserved_connections=5 >/dev/null &&
        docker network connect --alias "$2.link" "$RIG-link" "$1"
}
# Roles belong to the server and are not replicated.
roles() {
    sql "$1" "CREATE ROLE app LOGIN PASSWORD '$PGPASSWORD'; CREATE ROLE writer_app LOGIN;
              CREATE ROLE probe LOGIN PASSWORD '$PGPASSWORD'; GRANT pg_use_reserved_connections TO probe;
              CREATE ROLE plain_probe LOGIN PASSWORD '$PGPASSWORD'"
}
# Run again after a rebuild: "teardown --purge" drops the pgduet schema with its grants.
grants() {
    sql "$1" "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO app; GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO app;
              GRANT USAGE ON SCHEMA pgduet TO probe, plain_probe; GRANT SELECT ON pgduet.node, pgduet.managed TO probe, plain_probe"
}
pair_up() {
    docker image inspect "$IMAGE" >/dev/null 2>&1 || { echo "image $IMAGE is not present; this script does not pull" >&2; return 1; }
    pg_test_claim "$RIG" "$A" "$B" "$C" || return 1
    CLAIMED=1
    PGPASSWORD="t$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
    export PGPASSWORD ROUTING_PASSWORD="$PGPASSWORD"
    docker network create --label "$PG_TEST_LABEL" "$RIG" >/dev/null &&
        docker network create --internal --label "$PG_TEST_LABEL" "$RIG-link" >/dev/null &&
        docker run -d --pull never --label "$PG_TEST_LABEL" --name "$C" --network "$RIG" --init --entrypoint sleep "$IMAGE" 7200 >/dev/null &&
        run_node "$A" a "$PA" && run_node "$B" b "$PB" && wait_sql "$A" && wait_sql "$B" || return 1
    # When "docker exec" is killed its client stays in the container, so it gets a time limit there as well.
    export PGDUET_PSQL="docker exec -i -e PGPASSWORD -e PGCONNECT_TIMEOUT $C timeout -k 1 60 psql"
    export PGDUET_PG_DUMP="docker exec -i -e PGPASSWORD $C pg_dump"
    export PGDUET_A_DSN="host=$A dbname=app user=postgres" PGDUET_B_DSN="host=$B dbname=app user=postgres"
    export PGDUET_A_PEER_DSN="host=a.link dbname=app user=postgres password=$PGPASSWORD"
    export PGDUET_B_PEER_DSN="host=b.link dbname=app user=postgres password=$PGPASSWORD"
    sql "$A" "CREATE TABLE orders (id int PRIMARY KEY, note text);
              CREATE TABLE moves (id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, note text);
              INSERT INTO orders VALUES (1, 'start')"
    roles "$A" && roles "$B" && pgduet init --all --copy-schema 2> "$WORK/init.log" || { show "$WORK/init.log" init; return 1; }
    grants "$A" && grants "$B" || return 1
    echo "  | server A $(sql "$A" 'SHOW server_version'), B $(sql "$B" 'SHOW server_version'), image $IMAGE"
}

# serve_up NODE PORT LOG [options]: with the intervals it is shipped with and a read-only account
serve_up() {
    local node="$1" port="$2" log="$3"; shift 3
    PGDUET_A_DSN="host=$A dbname=app user=probe" PGDUET_B_DSN="host=$B dbname=app user=probe" \
        PGDUET_PSQL="docker exec -i -e PGPASSWORD -e PGCONNECT_TIMEOUT $C timeout -k 1 12 psql" \
        bin/pgduet serve --node "$node" --listen "127.0.0.1:$port" "$@" > "$WORK/$log.log" 2>&1 &
    LAST_JOB=$!
    JOBS="$JOBS $LAST_JOB"
}

# ---------------------------------------------------------------- judgements
# answers TEXT PATH a|b|none|both [SECONDS [PORT_A PORT_B]]: what the two `serve` processes tell a balancer
answers() {
    local t=''
    if t="$($BAL answers "${4:-40}" "$2" "$3" "${5:-$HA}" "${6:-$HB}")"; then ok "$1 (after $t ms)"; else bad "$1: $t"; fi
}
says() { eq "$($BAL body /writer "$1")" "no: $2" "$3"; }
# steady TEXT SINCE a|b|none|both: /writer did not change since then
steady() {
    local t=''
    if t="$($BAL steady "$WORK/watch.log" "$2" "$3")"; then ok "$1"; else bad "$1: $t"; fi
}
# clients TEXT a|b: new connections through HAProxy end there, for 3 s in a row
clients() {
    local t=''
    [ -n "$HAPROXY" ] || return 0
    if t="$($BAL until 40 "$2" "$WP")"; then ok "$1 (after $t ms)"; else bad "$1: $t"; fi
}
# moves TEXT SINCE OLD NEW: the same move as seen by a client that connects again all the time
moves() {
    local t=''
    [ -n "$HAPROXY" ] || return 0
    if t="$($BAL moved "$WORK/clients.log" "$2" "$3" "$4")"; then ok "$1: $t"; else bad "$1: $t"; fi
}
# stay TEXT SINCE a|b
stay() {
    local t=''
    [ -n "$HAPROXY" ] || return 0
    if t="$($BAL stayed "$WORK/clients.log" "$2" "$3")"; then ok "$1: $t"; else bad "$1: $t"; fi
}
# hold NAME a|b: a session through HAProxy that stays open and writes twice a second
hold() {
    [ -n "$HAPROXY" ] || return 0
    $BAL hold "$WP" "$WORK/hold-$1.log" &
    JOBS="$JOBS $!"
    $BAL event "$WORK/hold-$1.log" 0 "open $2" 10 >/dev/null || bad "open a session to $2: $(cat "$WORK/hold-$1.log")"
}
# closed TEXT NAME SINCE
closed() {
    local t=''
    [ -n "$HAPROXY" ] || return 0
    if t="$($BAL event "$WORK/hold-$2.log" "$3" closed 30)"; then ok "$1 after $t ms"; else bad "$1: $t"; fi
}
# runtime COMMAND: what docs/routing.md sends to the HAProxy socket
runtime() {
    local out=''
    [ -n "$HAPROXY" ] || return 0
    out="$($BAL haproxy "$WORK/haproxy.sock" "$1")" || bad "HAProxy, $1: $out"
}
haproxy_start() {
    [ -n "$HAPROXY" ] || return 0
    # -db: stay in the foreground, so that the log and the process belong to this script
    $HAPROXY -db -f "$1" >> "$WORK/haproxy.log" 2>&1 &
    HAPROXY_PID=$!
    JOBS="$JOBS $HAPROXY_PID"
}
logs() {
    show "$WORK/haproxy.log" haproxy
    show "$WORK/serve-a.log" "serve A"
    show "$WORK/serve-b.log" "serve B"
    show "$WORK/watch.log" "both answers"
}
# identical TEXT: both nodes caught up and hold the same rows. The clients pause, because "verify" reads one
# node after the other. No attempt of theirs takes longer than 2 s.
identical() {
    local out='' node
    if [ -n "$HAPROXY" ]; then
        touch "$WORK/clients.log.pause"
        for _ in $(seq 100); do [ ! -f "$WORK/clients.log.paused" ] || break; sleep 0.1; done
        if [ ! -f "$WORK/clients.log.paused" ]; then
            bad "client did not pause for comparison"
            rm -f "${WORK:?}/clients.log.pause"
            return 1
        fi
    fi
    if out="$(pgduet verify --wait 90 2>&1)"; then ok "$1"; else bad "$1: $out"; fi
    if [ -n "$HAPROXY" ]; then
        for node in "$A" "$B"; do
            if out="$(sql "$node" "SELECT note FROM moves" | $BAL confirm "$WORK/clients.log")"; then
                ok "$node: $out"
            else
                bad "$node: $out"
            fi
        done
        rm -f "${WORK:?}/clients.log.pause"
    fi
}

# ---------------------------------------------------------------- HAProxy
part_haproxy() {
    local t0='' t='' out='' n='' crowd='' cfg="$WORK/haproxy.cfg" swapped="$WORK/swapped.cfg" before="$FAIL"
    HAPROXY="$(command -v haproxy || true)"
    read -r PA PB HA HB WP HA2 HB2 <<< "$($BAL ports 7)"
    echo "== haproxy (automatic test fixture): which node a balancer is told to use, and where the clients are"
    if [ -n "$HAPROXY" ]; then
        $HAPROXY -v | head -1 | sed 's/^/  | /'
    else
        echo "  haproxy is not installed here. Only the answers it would act on are checked."
    fi
    out="$($BAL fill test/routing-automatic.cfg "$cfg" "/run/haproxy/pgduet.sock=>$WORK/haproxy.sock*1" "bind 127.0.0.1:6432=>bind 127.0.0.1:$WP*1" \
        "192.0.2.11:5432=>127.0.0.1:$PA port $HA*1" "192.0.2.12:5432=>127.0.0.1:$PB port $HB*1")" ||
        { bad "fill in the example: $out"; return 1; }
    diff test/routing-automatic.cfg "$cfg" | sed -n "s#$WORK#.work#; s/^> */  | replaced: /p"
    # what docs/routing.md says to do before a restart while the clients are on B
    sed -e "s/\(server pgduet_a .*\)/\1 backup/" -e "s/\(server pgduet_b .*\) backup/\1/" "$cfg" > "$swapped"
    if [ -n "$HAPROXY" ]; then
        for n in "$cfg" "$swapped"; do
            if out="$($HAPROXY -c -f "$n" 2>&1)"; then ok "haproxy -c accepts $(basename "$n")"; else bad "haproxy -c: $out"; fi
            [ -z "$out" ] || printf '%s\n' "$out" | sed "s#$WORK#.work#g; s/^/  | /"
        done
    fi
    pair_up || { bad "could not build the pair"; return 1; }
    serve_up a "$HA" serve-a
    serve_up b "$HB" serve-b
    answers "healthy pair: both nodes can take writes" /writer both
    answers "healthy pair: /health is 200 on both" /health both
    [ "$FAIL" = "$before" ] || { logs; return 1; }
    $BAL watch "$WORK/watch.log" "$HA" "$HB" &
    JOBS="$JOBS $!"
    if [ -n "$HAPROXY" ]; then
        haproxy_start "$cfg"
        clients "HAProxy started: the clients are on A" a
        $BAL clients "$WP" "$WORK/clients.log" &
        JOBS="$JOBS $!"
    fi
    sleep 1

    echo "  -- the replication link is cut"
    hold cut a
    t0="$(ms)"; cut_link || bad "cut the link"
    answers "/health is 503 on both" /health none 60
    echo "  | A: $($BAL body /health "$HA")"
    sleep 5
    steady "/writer stayed 200 on both nodes all that time" "$t0" both
    stay "the clients stayed on A" "$t0" a
    sql "$A" "UPDATE orders SET note = 'written on A' WHERE id = 1; INSERT INTO orders VALUES (2, 'only on A')"

    echo "  -- A is stopped while B lacks its last writes"
    t0="$(ms)"; docker stop -t 20 "$A" >/dev/null || bad "stop A"
    echo "  the stop took $(( $(ms) - t0 )) ms"
    answers "only B is offered" /writer b
    clients "new connections go to B" b
    moves "the move, counted from the start of the stop" "$t0" a b
    closed "the session that was open to A was closed" cut "$t0"
    eq "$(sql "$B" "SELECT string_agg(id || ' ' || note, ', ' ORDER BY id) FROM orders")" "1 start" \
        "the documented risk, B does not have the last two writes of A"
    sql "$B" "UPDATE orders SET note = 'written on B' WHERE id = 1"

    echo "  -- A comes back, first without the link"
    t0="$(ms)"; docker start "$A" >/dev/null || bad "start A"
    answers "both are offered again" /writer both
    eq "$(sql "$A" "SELECT note FROM orders WHERE id = 1")" "written on A" "the documented limit, A is offered although it lacks the writes of B"
    sleep 5
    heal_link || bad "restore the link"
    answers "the link is back: /health is 200 on both" /health both 90
    stay "the clients stayed on B" "$t0" b
    identical "the pair caught up and holds the same rows"
    eq "$(sql "$A" "SELECT string_agg(id || ' ' || note, ', ' ORDER BY id) FROM orders")" "1 written on B, 2 only on A" \
        "one version of the row that changed on both sides is left"
    eq "$(sql "$B" "SELECT count(*) FROM pgduet.conflict_log WHERE tbl = 'public.orders' AND kind = 'update_stale'")" 1 \
        "the other version is in the conflict log of B"

    echo "  -- the planned way back to A"
    hold back b
    pgduet wait --timeout 60 2>/dev/null || bad "pgduet wait"
    t0="$(ms)"; runtime "set server pgduet_writer/pgduet_b state maint"
    clients "the clients are on A" a
    moves "the move" "$t0" b a
    closed "the session that was open to B was closed" back "$t0"
    t0="$(ms)"; runtime "set server pgduet_writer/pgduet_b state ready"
    [ -z "$HAPROXY" ] || sleep 8
    stay "B is available again and the clients stayed on A" "$t0" a

    echo "  -- A freezes"
    hold freeze a
    t0="$(ms)"; docker pause "$A" >/dev/null || bad "pause A"
    answers "only B is offered" /writer b
    says "$HA" local_unavailable "the answer about A names the reason"
    clients "new connections go to B" b
    moves "the move, counted from the start of the freeze" "$t0" a b
    closed "the session that was open to A was closed" freeze "$t0"
    sleep 15
    n="$(docker exec "$C" sh -c 'cat /proc/[0-9]*/comm' 2>/dev/null | grep -c '^psql$')"
    if [ "$n" -le 6 ]; then ok "15 s later $n psql processes are in the client container"; else bad "$n psql processes pile up"; fi
    t0="$(ms)"; docker unpause "$A" >/dev/null || bad "unpause A"
    answers "A continues: both are offered" /writer both
    answers "/health is 200 on both" /health both 90
    [ -z "$HAPROXY" ] || sleep 8
    stay "the clients stayed on B" "$t0" b

    if [ -n "$HAPROXY" ]; then
        echo "  -- HAProxy is started again while the clients are on B"
        end "$HAPROXY_PID"; haproxy_start "$cfg"
        clients "the documented limit, with the same file they go back to A" a
        runtime "set server pgduet_writer/pgduet_a state maint"
        clients "on B again" b
        runtime "set server pgduet_writer/pgduet_a state ready"
        end "$HAPROXY_PID"; t0="$(ms)"; haproxy_start "$swapped"
        clients "with the word backup moved to A they stay on B" b
        t="$($BAL accepted "$WORK/clients.log" "$t0" a)"
        eq "$t" 0 "writes that reached A since that start"
        runtime "set server pgduet_writer/pgduet_b state maint"
        clients "back on A" a
        runtime "set server pgduet_writer/pgduet_b state ready"
    fi

    echo "  -- B refuses writes"
    sql "$B" "ALTER SYSTEM SET default_transaction_read_only = on" && sql "$B" "SELECT pg_reload_conf()" >/dev/null
    answers "only A is offered" /writer a
    says "$HB" read_only "the answer about B names the reason"
    sql "$B" "ALTER SYSTEM RESET default_transaction_read_only" && sql "$B" "SELECT pg_reload_conf()" >/dev/null
    answers "both are offered" /writer both

    echo "  -- the application takes every connection of A"
    sleep 1                     # `watch` asks on its own and can be behind the answer above
    t0="$(ms)"
    $BAL crowd "$PA" 9 > "$WORK/crowd.log" &
    crowd=$!; JOBS="$JOBS $crowd"
    for _ in $(seq 100); do
        if [ -s "$WORK/crowd.log" ] || ! kill -0 "$crowd" 2>/dev/null; then break; fi
        sleep 0.1
    done
    if [ -s "$WORK/crowd.log" ]; then
        echo "  | the application got $(cat "$WORK/crowd.log")"
        out="$(PGDUET_A_DSN="host=$A dbname=app user=plain_probe" pgduet check --node a)"
        eq "$out" "NOT WRITABLE unavailable" "the documented limit, an account without reserved connections cannot look"
        sleep 6
        steady "the account with pg_use_reserved_connections kept A in service" "$t0" both
    else
        bad "the application did not fill the ordinary connections of A"
    fi
    wait "$crowd" || bad "the connection fixture failed"

    echo "  -- one application writer: the answers follow the grants of the role"
    serve_up a "$HA2" role-a --app-role writer_app; n="$LAST_JOB"
    serve_up b "$HB2" role-b --app-role writer_app
    answers "no grant: no node is offered" /writer none 40 "$HA2" "$HB2"
    for _ in $(seq 100); do [ "$($BAL body /writer "$HA2")" = "no: writer_missing" ] && break; sleep 0.1; done
    says "$HA2" writer_missing "the answer names the reason"
    sql "$A" "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO writer_app"
    answers "granted on A" /writer a 40 "$HA2" "$HB2"
    sql "$A" "REVOKE ALL ON ALL TABLES IN SCHEMA public FROM writer_app"
    answers "revoked on A" /writer none 40 "$HA2" "$HB2"
    sql "$B" "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO writer_app"
    answers "granted on B" /writer b 40 "$HA2" "$HB2"
    end "$n" "$LAST_JOB"

    if [ -n "$HAPROXY" ]; then
        identical "the pair holds the same rows"
    fi

    echo "  -- B is rebuilt from A"
    runtime "set server pgduet_writer/pgduet_b state maint"
    runtime "disable health pgduet_writer/pgduet_a"
    [ "$FAIL" = "$before" ] || { logs; return 1; }
    t0="$(ms)"
    pgduet teardown --yes --purge 2> "$WORK/teardown.log" || { bad "teardown"; show "$WORK/teardown.log" teardown; return 1; }
    answers "no node is offered without pgduet" /writer none
    says "$HA" not_set_up "the answer names the reason"
    [ "$FAIL" = "$before" ] || { logs; return 1; }
    local inspection
    inspection="$(cat sql/check-teardown.sql)" || { bad "read the operator check"; return 1; }
    for n in "$A" "$B"; do
        if [ "$(sql "$n" "$inspection")" != "t|t|t|t" ]; then
            bad "teardown incomplete on $n"
            return 1
        fi
    done
    ok "the operator check confirms removal on both nodes"
    { sql "$B" "DROP DATABASE app WITH (FORCE)" postgres && sql "$B" "CREATE DATABASE app" postgres; } ||
        { bad "recreate the database on B"; return 1; }
    sleep 5
    says "$HB" not_set_up "the empty B answers and is not offered"
    pgduet init --all --copy-schema 2> "$WORK/init.log" || { bad "init"; show "$WORK/init.log" init; return 1; }
    { grants "$A" && grants "$B"; } || { bad "restore the monitoring grants"; return 1; }
    answers "both are offered after init" /writer both
    stay "with its checks disabled HAProxy kept the clients on A" "$t0" a
    identical "the rebuilt B holds the same rows"
    [ "$FAIL" = "$before" ] || { logs; return 1; }
    runtime "enable health pgduet_writer/pgduet_a"
    runtime "set server pgduet_writer/pgduet_b state ready"

    echo "  -- B is started as a standby"
    t0="$(ms)"
    docker exec -u postgres "$B" sh -c 'touch "$PGDATA/standby.signal"' && docker restart -t 20 "$B" >/dev/null || bad "start B as a standby"
    wait_sql "$B" || bad "B does not answer as a standby"
    for _ in $(seq 100); do [ "$($BAL body /writer "$HB")" = "no: in_recovery" ] && break; sleep 0.1; done
    says "$HB" in_recovery "a server in recovery is not offered"
    answers "only A is offered" /writer a
    stay "the clients stayed on A" "$t0" a

    touch "$WORK/clients.log.stop" "$WORK/watch.log.stop"
    # shellcheck disable=SC2086
    end $JOBS
    JOBS=''
    logs
    eq "$(cat "$WORK/serve-a.log" "$WORK/serve-b.log" | grep -c 'pgduet: stopped')" 2 "both serve processes ended on SIGTERM"
    [ -n "$HAPROXY" ] || skip_part haproxy "HAProxy itself did not run, because it is not installed. The checks above are about the nodes and serve only."
}

# ---------------------------------------------------------------- systemd
# verify_unit FILE: 0 if systemd-analyze has nothing to say about this unit. The output is left in VERIFY_OUT.
verify_unit() {
    local rc=0 only='' help='' name="${1##*/}"
    # Older analyzers lack --recursive-errors and can report unit errors with status 0.
    # Read both outputs in full. Under pipefail an early grep match can kill its producer.
    if help="$(systemd-analyze --help 2>/dev/null)" && [[ $help == *--recursive-errors* ]]; then
        only=--recursive-errors=no
    fi
    # It wants a runtime directory even where there is no user session.
    # shellcheck disable=SC2086
    VERIFY_OUT="$(XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-$WORK/runtime}" systemd-analyze --user $only verify "$1" 2>&1)" || rc=$?
    [[ $rc == 0 && $VERIFY_OUT != *"${name%.service}"* ]]
}
main_pid() { systemctl --user show -p MainPID "$UNIT" | cut -d= -f2; }

# A stand-in for psql takes the place of the nodes here: this part is about the unit.
part_systemd() {
    local out='' t='' t0='' pid='' new='' port='' before="$FAIL" conf="$WORK/pgduet.conf"
    echo "== systemd: the user unit"
    command -v systemd-analyze >/dev/null 2>&1 || { skip_part systemd "systemd is not installed here"; return 0; }
    systemd-analyze --version | head -1 | sed 's/^/  | /'
    (umask 077; mkdir -p "$WORK/runtime")
    if verify_unit "$EX/pgduet-serve.service"; then ok "systemd-analyze verify accepts the unit as shipped"; else bad "systemd-analyze verify: $VERIFY_OUT"; fi
    # The same check has to notice a unit that cannot start, or it says nothing.
    sed 's#/bin/bash#/nonexistent/bash#' $EX/pgduet-serve.service > "$WORK/pgduet-broken.service"
    if verify_unit "$WORK/pgduet-broken.service"; then bad "systemd-analyze verify did not notice a missing program"; else ok "it refuses a copy that starts a missing program"; fi
    if ! out="$(systemctl --user show-environment 2>&1)"; then
        echo "  skipped: starting the unit needs a systemd user session. It said: $(printf '%s\n' "$out" | head -1)"
        return 0
    fi
    port="$($BAL ports 1)"
    # shellcheck disable=SC2016
    printf '#!/bin/sh\n[ -e "%s/up" ] || exit 2\ncase "$(cat)" in *answered*) echo answered ;; *) echo "1|1|1|1|1|0|0" ;; esac\n' "$WORK" > "$WORK/psql"
    chmod +x "$WORK/psql"
    printf 'PGDUET_A_DSN=host=a\nPGDUET_B_DSN=host=b\nPGDUET_PSQL=%s/psql\n' "$WORK" > "$conf"
    UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
    mkdir -p "$UNIT_DIR" || { bad "create the unit directory"; return 1; }
    UNIT="$RIG.service"
    out="$($BAL fill $EX/pgduet-serve.service "$UNIT_DIR/$UNIT" "%h/pgduet/bin/pgduet=>$PWD/bin/pgduet*1" "%h/.config/pgduet.conf=>$conf*1" \
        "192.0.2.11:8432=>127.0.0.1:$port*1")" || { bad "fill in the example: $out"; return 1; }
    diff $EX/pgduet-serve.service "$UNIT_DIR/$UNIT" | sed -n "s#$PWD#CHECKOUT#; s#$WORK#.work#; s/^> */  | replaced: /p"
    if out="$(systemctl --user daemon-reload 2>&1 && systemctl --user enable --now "$UNIT" 2>&1)"; then
        ok "daemon-reload and enable --now"
    else
        bad "enable --now: $out"; return 1
    fi
    if t="$($BAL answer 20 /writer 503 "$port")"; then ok "without a database /writer is 503, $t ms after the start"; else bad "without a database: $t"; fi
    touch "$WORK/up"
    if t="$($BAL answer 20 /writer 200 "$port")"; then ok "/writer is 200 after $t ms once the database answers"; else bad "with a database: $t"; fi
    pid="$(main_pid)"; new="$pid"
    t0="$(ms)"; systemctl --user kill --signal=SIGKILL "$UNIT"
    for _ in $(seq 100); do
        new="$(main_pid)"
        [ "${new:-0}" -gt 1 ] && [ "$new" != "$pid" ] && break
        sleep 0.1
    done
    if t="$($BAL answer 20 /writer 200 "$port")" && [ "$new" != "$pid" ]; then
        t=$(( $(ms) - t0 ))
        ok "killed with SIGKILL: /writer is 200 again $t ms after the kill"
        # HAProxy asks every 2 s and takes a node out after two failures.
        if [ "$t" -lt 2000 ]; then ok "HAProxy could not see two failed checks in that time"; else bad "$t ms are enough for two failed checks"; fi
    else
        bad "after SIGKILL: $t"
    fi
    systemctl --user stop "$UNIT"
    eq "$(systemctl --user show -p ActiveState -p Result "$UNIT" | sort | tr '\n' ' ')" "ActiveState=inactive Result=success " "stop: inactive, no failure recorded"
    [ "$FAIL" = "$before" ] || journalctl --user --no-pager -o cat -n 40 -u "$UNIT" 2>&1 | sed "s#$PWD#CHECKOUT#g; s/^/  | journal: /"
    unit_remove
}

echo "pgduet routing: $(bin/pgduet version), $(uname -sm), bash $BASH_VERSION, $(python3 --version), docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo 'not running'), $(date -u +%FT%TZ)"
T_RUN="$(ms)"
for part in "$@"; do
    "part_$part" || [ "$FAIL" -gt 0 ] || bad "$part ended early"
done
echo "== result: $PASS ok, $FAIL failed, parts skipped:${SKIPPED:- none} ($(( ($(ms) - T_RUN) / 1000 )) s)"
[ "$FAIL" = 0 ] || exit 1
[ -z "$SKIPPED" ] || exit 77
