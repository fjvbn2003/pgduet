#!/usr/bin/env bash
# Cost of pgduet, measured with pgbench's simple-update workload (-N) on node A:
#   none    no replication at all
#   plain   built-in bidirectional logical replication (origin = none), nothing else
#   pgduet  the same with pgduet installed
# BENCH_ORDER sets the order of these three modes (e.g. pgduet,plain,none).
# Each mode runs BENCH_RUNS times (default 4); the first run is a warm-up and is
# dropped, the median of the rest is reported. Run after the scenario tests (or
# on fresh containers): it needs the slot name pgduet_sub to be free.
set -euo pipefail
export LC_ALL=C
. "$(dirname "$0")/bench-report.sh"

bench_validate || exit 2
RUNS="${BENCH_RUNS:-4}"
SECS="${BENCH_SECS:-30}"
CLIENTS="${BENCH_CLIENTS:-8}"
SCALE="${BENCH_SCALE:-10}"
ORDER="${BENCH_ORDER-none,plain,pgduet}"
. "$(dirname "$0")/lib.sh"
OUT="${BENCH_OUT:-$TEST_DIR/.bench}"
[ ! -d "$OUT" ] || { echo "BENCH_OUT must be a file" >&2; exit 2; }
report=$(mktemp "$OUT.XXXXXXXX")
cleanup_report() { if [ -f "$report" ]; then unlink "$report"; fi; }
trap cleanup_report EXIT
free_duet_slot   # the slot name is per server; no other replication may run beside the measurement

# pgbench_history has no primary key, which pgduet refuses (and which plain
# replication cannot UPDATE/DELETE either). Every mode gets the same key, so
# the three runs do identical work.
prepare() {  # prepare DB
    DB=postgres
    sboth "DROP DATABASE IF EXISTS $1 WITH (FORCE)"
    sa "CREATE DATABASE $1" >/dev/null
    sb "CREATE DATABASE $1" >/dev/null
    DB="$1"
    pgb a -i -q -s "$SCALE" >/dev/null 2>&1 || { echo "pgbench -i failed" >&2; exit 1; }
    sa "ALTER TABLE pgbench_history ADD COLUMN hid bigserial PRIMARY KEY" >/dev/null || exit 1
    sa "VACUUM ANALYZE" >/dev/null
}

# Seconds until the subscriber confirms A's post-run WAL position.
# Include the actual polling and query time in the publisher's clock.
catchup() {
    local marker result i
    marker=$(sa "SELECT pg_current_wal_lsn(), extract(epoch from clock_timestamp())")
    [[ "$marker" =~ ^[0-9A-F]+/[0-9A-F]+\|[0-9]+[.][0-9]+$ ]] || return 1
    for ((i=0; i<3000; i++)); do
        result=$(sa "SELECT round(extract(epoch from clock_timestamp()) - ${marker#*|}, 3)
            FROM pg_replication_slots WHERE slot_name = '$1' AND active
            AND confirmed_flush_lsn >= '${marker%|*}'") || return 1
        if [ -n "$result" ]; then
            [[ "$result" =~ ^[0-9]+[.][0-9]+$ ]] || return 1
            echo "$result"
            return 0
        fi
        sleep 0.1
    done
    echo "$1 failed to acknowledge the sample" >&2
    return 1
}

check_copy() {
    local accounts q
    # pgbench -N never updates tellers or branches. Compare the two
    # changing tables using just their application columns.
    q="SELECT count(*),sum(hashtextextended(row(aid,bid,abalance,filler)::text, 0))
       FROM pgbench_accounts UNION ALL
       SELECT count(*),sum(hashtextextended(row(hid,tid,bid,aid,delta,mtime,filler)::text, 0))
       FROM pgbench_history ORDER BY 1,2"
    accounts=$(sa "$q")
    [ -n "$accounts" ] && [ "$accounts" = "$(sb "$q")" ] ||
        { echo "account or history mismatch on $DB" >&2; exit 1; }
}

one_mode() {  # one_mode MODE SLOT
    local mode="$1" slot="$2" r out tps lat std cu metrics done_count total=0
    for ((r=1; r<=RUNS; r++)); do
        sa "CHECKPOINT" >/dev/null
        [ "$mode" = none ] || sb "CHECKPOINT" >/dev/null
        if ! out="$(pgb a -n -N -c "$CLIENTS" -j 4 -T "$SECS" -P "$SECS" 2>&1)" ||
           ! metrics=$(bench_metrics <<< "$out"); then
            echo "pgbench failed or returned incomplete metrics ($mode, run $r)" >&2
            echo "$out" >&2
            exit 1
        fi
        IFS=$'\t' read -r done_count tps lat std <<< "$metrics"
        total=$((total + done_count))
        cu="-"
        [ -z "$slot" ] || cu="$(catchup "$slot")"
        if [ "$(sa "SELECT count(*) FROM pgbench_history")" != "$total" ] ||
           { [ -n "$slot" ] && [ "$(sb "SELECT count(*) FROM pgbench_history")" != "$total" ]; }; then
            echo "missing or extra history on $mode after run $r" >&2
            exit 1
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$mode" "$r" "$tps" "$lat" "$std" "$cu" "$done_count" | tee -a "$report"
    done
    [ -z "$slot" ] || check_copy
}

echo "mode	run	tps	latency_ms	stddev_ms	catchup_s	transactions"

_synced() {
    local q="SELECT count(*) FROM pg_subscription_rel r JOIN pg_subscription s ON s.oid=r.srsubid
             WHERE s.subname='lr_sub' AND r.srsubstate='r'"
    [ "$(sb "$q")" = 4 ] && [ "$(sa "$q")" = 4 ]
}

run_plain() {
    prepare bench_plain
    dump_schema_a bench_plain | psql_b bench_plain >/dev/null 2>&1
    DB=bench_plain
    sb "TRUNCATE pgbench_accounts, pgbench_branches, pgbench_tellers, pgbench_history" >/dev/null
    sboth "CREATE PUBLICATION lr_pub FOR ALL TABLES"
    sb "CREATE SUBSCRIPTION lr_sub CONNECTION '$(peer_conn a)' PUBLICATION lr_pub WITH (origin = none, copy_data = true)" >/dev/null 2>&1
    sa "CREATE SUBSCRIPTION lr_sub CONNECTION '$(peer_conn b)' PUBLICATION lr_pub WITH (origin = none, copy_data = false)" >/dev/null 2>&1
    wait_until 600 _synced || { echo "initial copy incomplete" >&2; exit 1; }
    check_copy
    one_mode plain lr_sub
    sboth "DROP SUBSCRIPTION lr_sub"
}

run_pgduet() {
    prepare bench_duet
    use_db bench_duet
    pgduet init --all --copy-schema >/dev/null
    check_copy
    one_mode pgduet pgduet_sub
    pgduet verify --wait 120 --require-table public.pgbench_history --require-table public.pgbench_accounts | sed 's/^/  /'
    pgduet teardown --yes --purge >/dev/null 2>&1
}

# Collect the list before invoking clients. docker exec -i can consume
# the rest of a read loop's standard input.
IFS=, read -r -a modes <<< "$ORDER"
for mode in "${modes[@]}"; do
    case "$mode" in
        none) prepare bench_none; one_mode none "" ;;
        plain) run_plain ;;
        pgduet) run_pgduet ;;
        *) echo "invalid benchmark mode" >&2; exit 2 ;;
    esac
done

DB=postgres
for d in bench_none bench_plain bench_duet; do sboth "DROP DATABASE IF EXISTS $d WITH (FORCE)"; done

echo
bench_complete "$ORDER" "$RUNS" <"$report" ||
    { echo "incomplete benchmark report" >&2; exit 1; }
mv "$report" "$OUT"
echo "median of runs 2..$RUNS (run 1 is warm-up)"
for m in none plain pgduet; do
    for col in 3 4 6; do
        awk -F'\t' -v m="$m" -v c="$col" '$1 == m && $2 > 1 { print $c }' "$OUT" | sort -n \
            | awk '{ v[NR] = $1 } END { if (NR == 0) { printf "-\t"; exit } if (NR % 2) printf "%s\t", v[(NR + 1) / 2]; else printf "%.2f\t", (v[NR / 2] + v[NR / 2 + 1]) / 2 }'
    done | awk -v m="$m" '{ printf "  %-7s tps %s  latency %s ms  catch-up %s s\n", m, $1, $2, $3 }'
done
