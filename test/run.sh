#!/usr/bin/env bash
# Start two PostgreSQL containers, run every test, clean up.
#
#   test/run.sh                 all tests
#   test/run.sh t02 t05         only the tests whose file name starts with these
#   KEEP=1 test/run.sh          leave the containers running afterwards
#   BENCH=1 test/run.sh         also run test/bench.sh (several minutes)
#   RANDOM_RUNS=5 RANDOM_SECS=30  size of the randomized test (t08)
#   PGDUET_MODE=dsn test/run.sh   use two running servers instead of containers
#                                 (see lib.sh); database app is dropped and
#                                 recreated on both, nothing else is touched
#
# Docker mode uses only the postgres:16 image that is already present; pulls nothing.
set -uo pipefail
cd "$(dirname "$0")"
. ./lib.sh

if [ "$PGDUET_MODE" = docker ]; then
    IMAGE_ID="$(docker image inspect "$IMAGE" --format '{{.Id}}' 2>/dev/null)" \
        || { echo "image $IMAGE is not present locally; this script does not pull" >&2; exit 1; }
fi

cleanup() {
    [ "$PGDUET_MODE" = docker ] || return 0
    docker rm -f -v "$CA" "$CB" >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
}

start() {
    cleanup
    # a throwaway password, alive only in the containers' environment
    local pw; pw="t$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
    docker network create "$NET" >/dev/null
    local c port
    for c in "$CA:55431" "$CB:55432"; do
        port="${c#*:}"; c="${c%%:*}"
        docker run -d --name "$c" --network "$NET" --memory 1g --pull never \
            -p "127.0.0.1:$port:5432" \
            -e POSTGRES_PASSWORD="$pw" -e POSTGRES_DB=app \
            "$IMAGE" \
            -c wal_level=logical -c max_slot_wal_keep_size=1GB \
            -c wal_retrieve_retry_interval=1s -c max_wal_senders=12 -c max_replication_slots=12 \
            >/dev/null || exit 1
    done
    PGPASSWORD="$pw"; export PGPASSWORD
    use_db app
    local i
    for c in "$CA" "$CB"; do
        i=0
        # the image restarts postgres once during first-time setup: wait for TCP, not the socket
        until docker exec -e PGPASSWORD "$c" psql -h "$c" -U postgres -d app -XqAtc 'select 1' >/dev/null 2>&1; do
            i=$((i + 1)); [ "$i" -gt 120 ] && { echo "$c did not start" >&2; exit 1; }
            sleep 0.5
        done
    done
}

: > "$RESULTS"
if [ "$PGDUET_MODE" = docker ]; then
    start
    echo "image $IMAGE ($IMAGE_ID)"
else
    for d in app plain bench_none bench_plain bench_duet; do reset_db "$d"; done
    for d in plain bench_none bench_plain bench_duet; do DB=postgres; sboth "DROP DATABASE IF EXISTS $d WITH (FORCE)"; done
    use_db app
    # the slot name is per server: a setup left in another database (soak,
    # scenarios) would make t00's init refuse (seen on two VMs)
    free_duet_slot
    echo "nodes $HA, $HB (dsn mode, partition by ${PGDUET_PARTITION:-subscription})"
fi
echo "server $(sa 'show server_version')"

rc=0
for t in t[0-9]*.sh; do
    if [ $# -gt 0 ]; then
        match=0
        for want in "$@"; do case "$t" in "$want"*) match=1 ;; esac; done
        [ "$match" = 1 ] || continue
    fi
    echo
    echo "== $t"
    T_NAME="${t%.sh}" bash "./$t" || rc=1
done

if [ "${BENCH:-0}" = 1 ]; then
    echo
    echo "== bench.sh"
    bash ./bench.sh || rc=1
fi

echo
echo "== summary"
awk -F'\t' '{n[$2" "$1]++; t[$1]++} END {for (k in n) print "  " k ": " n[k] | "sort"; close("sort"); printf "  total: %d passed, %d failed\n", t["PASS"], t["FAIL"]}' "$RESULTS"
grep -q '^FAIL' "$RESULTS" && rc=1

if [ "$PGDUET_MODE" = dsn ]; then
    :
elif [ "${KEEP:-0}" = 1 ]; then
    echo "containers left running (KEEP=1)"
else
    cleanup
fi
exit $rc
