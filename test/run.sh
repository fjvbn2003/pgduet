#!/usr/bin/env bash
# Start two PostgreSQL containers, run every test, clean up.
#
#   test/run.sh                 all tests
#   test/run.sh t00_init t01 t03 t11  CLI checks with their setup (file name prefixes)
#   KEEP=1 test/run.sh          leave the containers running afterwards
#   BENCH=1 test/run.sh         also run test/bench.sh (several minutes)
#   RANDOM_RUNS=5 RANDOM_SECS=30  size of the randomized test (t08)
#   PGDUET_MODE=dsn PGDUET_TEST_DISPOSABLE=yes test/run.sh
#   Use two disposable servers (see lib.sh). The suite can drop multiple
#   databases and replication slots and change settings on both servers.
#   PGDUET_PG_VERSION=17 test/run.sh                         both nodes on postgres:17
#   PGDUET_PG_VERSION=16 PGDUET_PG_VERSION_B=17 test/run.sh  node A on 16, node B on 17
#
# Docker mode uses only images that are already present (postgres:16 unless a
# version is given); it pulls nothing. On a version pgduet does not support
# (older than 16) only t14 runs, which checks that init refuses; every other
# test is reported as skipped with the reason.
set -uo pipefail
cd "$(dirname "$0")" || exit 1
# Catch partial matches before claiming containers or resetting databases.
for want in "$@"; do
    match=0
    if [ -n "$want" ]; then
        for t in t[0-9]*.sh; do
            [ -f "$t" ] || continue
            case "$t" in "$want"*) match=1; break ;; esac
        done
    fi
    if [ "$match" != 1 ]; then echo "unknown test prefix: $want" >&2; exit 2; fi
done
if [ "${BENCH:-0}" = 1 ]; then
    . ./bench-report.sh || exit 2
    bench_validate || exit 2
fi
. ./rig.sh
if [ "${PGDUET_MODE:-docker}" = docker ]; then
    pg_test_claim pgduet-net pgduet-a pgduet-b || exit 1
    [ "${KEEP:-0}" = 1 ] || trap pg_test_cleanup EXIT
fi
. ./lib.sh

if [ "$PGDUET_MODE" = docker ]; then
    IMAGE_ID="$(docker image inspect "$IMAGE" --format '{{.Id}}' 2>/dev/null)" \
        || { echo "image $IMAGE is not present locally; this script does not pull" >&2; exit 1; }
    IMAGE_B_ID="$(docker image inspect "$IMAGE_B" --format '{{.Id}}' 2>/dev/null)" \
        || { echo "image $IMAGE_B is not present locally; this script does not pull" >&2; exit 1; }
fi

start() {
    # a throwaway password, alive only in the containers' environment
    local pw; pw="t$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
    docker network create --label "$PG_TEST_LABEL" "$NET" >/dev/null || exit 1
    local c port img
    for c in "$CA:55431:$IMAGE" "$CB:55432:$IMAGE_B"; do
        img="${c#*:*:}"; port="${c#*:}"; port="${port%%:*}"; c="${c%%:*}"
        docker run -d --label "$PG_TEST_LABEL" --name "$c" --network "$NET" --memory 1g --pull never \
            -p "127.0.0.1:$port:5432" \
            -e POSTGRES_PASSWORD="$pw" -e POSTGRES_DB=app \
            "$img" \
            -c wal_level=logical -c max_slot_wal_keep_size=1GB -c max_prepared_transactions=4 \
            -c wal_retrieve_retry_interval=1s -c max_wal_senders=12 -c max_replication_slots=12 \
            >/dev/null || exit 1
    done
    PGPASSWORD="$pw"; export PGPASSWORD
    local i
    for c in "$CA" "$CB"; do
        i=0
        # the image restarts postgres once during first-time setup: wait for TCP, not the socket
        until docker exec -e PGPASSWORD "$c" psql -h "$c" -U postgres -d app -XqAtc 'select 1' >/dev/null 2>&1; do
            i=$((i + 1)); [ "$i" -gt 120 ] && { echo "$c did not start" >&2; docker logs "$c" 2>&1 | tail -20 >&2; exit 1; }
            sleep 0.5
        done
    done
    # now that the containers exist: versions, and the client programs to use
    unset PGDUET_TEST_MAJOR_A PGDUET_TEST_MAJOR_B
    . ./lib.sh
    use_db app
}

: > "$RESULTS"
if [ "$PGDUET_MODE" = docker ]; then
    start
    echo "image A $IMAGE ($IMAGE_ID)"
    echo "image B $IMAGE_B ($IMAGE_B_ID)"
else
    for d in app plain bench_none bench_plain bench_duet; do reset_db "$d"; done
    for d in plain bench_none bench_plain bench_duet; do DB=postgres sboth "DROP DATABASE IF EXISTS $d WITH (FORCE)"; done
    use_db app
    # the slot name is per server: a setup left in another database (soak,
    # scenarios) would make t00's init refuse (seen on two VMs)
    free_duet_slot
    echo "nodes $HA, $HB (dsn mode, partition by ${PGDUET_PARTITION:-subscription})"
fi
echo "server A $(sa 'show server_version'), server B $(sb 'show server_version')"
export PGDUET_TEST_MAJOR_A PGDUET_TEST_MAJOR_B

rc=0
for t in t[0-9]*.sh; do
    if [ $# -gt 0 ]; then
        match=0
        for want in "$@"; do case "$t" in "$want"*) match=1 ;; esac; done
        [ "$match" = 1 ] || continue
    fi
    echo
    echo "== $t"
    # Every test but t14 starts from a working init, which a version older than
    # 16 cannot have (no origin = none; docs/versions.md). t14 checks the refusal.
    if ! pg_ge "$PG_SUPPORTED_MIN" && [ "$t" != t14_versions.sh ]; then
        T_NAME="${t%.sh}" skip "whole file" "needs a working init; pgduet refuses PostgreSQL $(pg_min) because it has no origin = none"
        continue
    fi
    T_NAME="${t%.sh}" bash "./$t" || rc=1
done

if [ "${BENCH:-0}" = 1 ]; then
    echo
    echo "== bench.sh"
    bash ./bench.sh || rc=1
fi

echo
echo "== summary"
awk -F'\t' '{n[$2" "$1]++; t[$1]++} END {for (k in n) print "  " k ": " n[k] | "sort"; close("sort"); printf "  total: %d passed, %d failed, %d skipped\n", t["PASS"], t["FAIL"], t["SKIP"]}' "$RESULTS"
if grep -q '^SKIP' "$RESULTS"; then
    echo "  skipped checks and why:"
    awk -F'\t' '$1 == "SKIP" {printf "    %s: %s -- %s\n", $2, $3, $4}' "$RESULTS"
fi
grep -q '^FAIL' "$RESULTS" && rc=1

if [ "$PGDUET_MODE" = dsn ]; then
    :
elif [ "${KEEP:-0}" = 1 ]; then
    echo "containers left running (KEEP=1)"
else
    trap - EXIT
    pg_test_cleanup || rc=1
fi
exit $rc
