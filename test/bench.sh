#!/usr/bin/env bash
# Cost of pgduet, measured with pgbench's simple-update workload (-N) on node A:
#   none    no replication at all
#   plain   built-in bidirectional logical replication (origin = none), nothing else
#   pgduet  the same with pgduet installed
# Each mode runs BENCH_RUNS times (default 4); the first run is a warm-up and is
# dropped, the median of the rest is reported. Run after the scenario tests (or
# on fresh containers): it needs the slot name pgduet_sub to be free.
. "$(dirname "$0")/lib.sh"

RUNS="${BENCH_RUNS:-4}"
SECS="${BENCH_SECS:-30}"
CLIENTS="${BENCH_CLIENTS:-8}"
SCALE="${BENCH_SCALE:-10}"
OUT="${BENCH_OUT:-$TEST_DIR/.bench}"
: > "$OUT"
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

catchup() {  # seconds until B has confirmed everything A wrote, slot $1
    local lsn i=0
    lsn="$(sa "SELECT pg_current_wal_lsn()")"
    while [ "$(sa "SELECT coalesce(confirmed_flush_lsn >= '$lsn', false) FROM pg_replication_slots WHERE slot_name = '$1'")" != t ]; do
        i=$((i + 1)); [ "$i" -ge 3000 ] && { echo "timeout"; return; }
        sleep 0.1
    done
    awk -v n="$i" 'BEGIN { printf "%.1f", n / 10 }'
}

one_mode() {  # one_mode MODE SLOT
    local mode="$1" slot="$2" r out tps lat std cu
    r=1
    while [ "$r" -le "$RUNS" ]; do
        sa "CHECKPOINT" >/dev/null; [ "$mode" = none ] || sb "CHECKPOINT" >/dev/null
        out="$(pgb a -n -N -c "$CLIENTS" -j 4 -T "$SECS" -P "$SECS" 2>&1)"
        tps="$(printf '%s\n' "$out" | sed -n 's/^tps = \([0-9.]*\) .*/\1/p')"
        lat="$(printf '%s\n' "$out" | sed -n 's/^latency average = \([0-9.]*\) ms.*/\1/p')"
        std="$(printf '%s\n' "$out" | sed -n 's/^latency stddev = \([0-9.]*\) ms.*/\1/p')"
        cu="-"; [ -z "$slot" ] || cu="$(catchup "$slot")"
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$mode" "$r" "$tps" "$lat" "$std" "$cu" | tee -a "$OUT"
        r=$((r + 1))
    done
}

echo "mode	run	tps	latency_ms	stddev_ms	catchup_s"

# (a) no replication
prepare bench_none
one_mode none ""

# (b) plain bidirectional logical replication
prepare bench_plain
dump_schema_a bench_plain | psql_b bench_plain >/dev/null 2>&1
DB=bench_plain
sb "TRUNCATE pgbench_accounts, pgbench_branches, pgbench_tellers, pgbench_history" >/dev/null
sboth "CREATE PUBLICATION lr_pub FOR ALL TABLES"
sb "CREATE SUBSCRIPTION lr_sub CONNECTION '$(peer_conn a)' PUBLICATION lr_pub WITH (origin = none, copy_data = true)" >/dev/null 2>&1
_synced() { [ "$(sb "SELECT count(*) FROM pg_subscription_rel WHERE srsubstate <> 'r'")" = 0 ]; }
wait_until 600 _synced || echo "initial copy slow"
sa "CREATE SUBSCRIPTION lr_sub CONNECTION '$(peer_conn b)' PUBLICATION lr_pub WITH (origin = none, copy_data = false)" >/dev/null 2>&1
one_mode plain lr_sub
sboth "DROP SUBSCRIPTION lr_sub"

# (c) pgduet
prepare bench_duet
use_db bench_duet
pgduet init --all --copy-schema >/dev/null 2>&1 || { echo "pgduet init failed" >&2; pgduet init --all --copy-schema; exit 1; }
one_mode pgduet pgduet_sub
pgduet verify --wait 120 | sed 's/^/  /'
pgduet teardown --yes --purge >/dev/null 2>&1

DB=postgres
for d in bench_none bench_plain bench_duet; do sboth "DROP DATABASE IF EXISTS $d WITH (FORCE)"; done

echo
echo "median of runs 2..$RUNS (run 1 is warm-up)"
for m in none plain pgduet; do
    for col in 3 4 6; do
        awk -F'\t' -v m="$m" -v c="$col" '$1 == m && $2 > 1 { print $c }' "$OUT" | sort -n \
            | awk '{ v[NR] = $1 } END { if (NR == 0) { printf "-\t"; exit } if (NR % 2) printf "%s\t", v[(NR + 1) / 2]; else printf "%.2f\t", (v[NR / 2] + v[NR / 2 + 1]) / 2 }'
    done | awk -v m="$m" '{ printf "  %-7s tps %s  latency %s ms  catch-up %s s\n", m, $1, $2, $3 }'
done
