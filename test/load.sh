#!/usr/bin/env bash
# Load on BOTH nodes at once: throughput, latency percentiles and replication
# lag, for several client counts and write mixes, compared across modes:
#   none             each node takes its own load, no replication at all
#   plain            built-in bidirectional logical replication (origin = none);
#                    the two nodes write disjoint keys, since plain replication
#                    cannot survive conflicts
#   pgduet           pgduet, same disjoint keys (the cost of pgduet itself)
#   pgduet_conflict  pgduet, both nodes write the SAME keys (conflicts resolved)
#
#   PGDUET_MODE=dsn PGDUET_TEST_DISPOSABLE=yes test/load.sh
#
# Needs dsn mode with PGDUET_A_SH / PGDUET_B_SH: each node runs its own pgbench
# locally as OS user postgres over the unix socket, so no client pays a network
# round trip and the client's CPU is the node's own (as an application server
# on the same host would be).
#   LOAD_MODES="none plain pgduet pgduet_conflict"  LOAD_CLIENTS="4 16 32"
#   LOAD_MIXES="update mixed"   update: 100 % UPDATE of one row by key
#                               mixed:  60 % UPDATE, 20 % INSERT, 20 % DELETE
#   LOAD_RUNS=6 (the first is a warm-up and is dropped)  LOAD_SECS=30  LOAD_ROWS=100000
#   LOAD_PGBENCH (pgbench on the nodes), LOAD_AS (prefix to run it as postgres)
#   LOAD_OUT (raw rows, default test/.load)
. "$(dirname "$0")/lib.sh"
[ "$PGDUET_MODE" = dsn ] || { echo "load.sh runs in dsn mode only (see lib.sh)" >&2; exit 1; }

MODES="${LOAD_MODES:-none plain pgduet pgduet_conflict}"
CLIENTS_LIST="${LOAD_CLIENTS:-4 16 32}"
MIXES="${LOAD_MIXES:-update mixed}"
RUNS="${LOAD_RUNS:-6}"
SECS="${LOAD_SECS:-30}"
ROWS="${LOAD_ROWS:-100000}"
PGBENCH="${LOAD_PGBENCH:-/usr/pgsql-16/bin/pgbench}"
AS="${LOAD_AS:-sudo -u postgres}"
OUT="${LOAD_OUT:-$TEST_DIR/.load}"
: > "$OUT"

# the two workloads; :node is 1 or 2, :own is 1 when each node keeps to its own keys
script_for() {
    cat <<'EOF'
\set r random(1, :rows / 2)
\if :own = 1
\set k 2 * :r - 2 + :node
\else
\set k random(1, :rows)
\endif
\set v random(1, 1000000)
EOF
    case "$1" in
        update) echo 'UPDATE kv SET v = :v WHERE id = :k;' ;;
        mixed) cat <<'EOF'
\set op random(1, 100)
\if :op <= 60
UPDATE kv SET v = :v WHERE id = :k;
\elif :op <= 80
INSERT INTO kv (v) VALUES (:v);
\else
DELETE FROM kv WHERE id = :k;
\endif
EOF
        ;;
    esac
}

setup_mode() {  # setup_mode MODE  -> database load_MODE ready on both nodes
    local db="load_$1"
    reset_db "$db"
    DB="$db"; use_db "$db"
    # no replication left over from another script may run beside the measurement
    free_duet_slot
    local ddl="CREATE TABLE kv (id bigserial PRIMARY KEY, v int NOT NULL, pad text NOT NULL DEFAULT repeat('x', 100));"
    # VACUUM runs on its own: in one -c string with the INSERT it would make the
    # whole string one transaction, fail, and leave the table empty.
    local fill="INSERT INTO kv (id, v) SELECT g, g FROM generate_series(1, $ROWS) g"
    case "$1" in
        none|plain)
            sboth "$ddl"; sa "$fill" >/dev/null; sb "$fill" >/dev/null
            # disjoint new ids, as pgduet would set them up
            sa "ALTER SEQUENCE kv_id_seq INCREMENT BY 2 RESTART WITH $((ROWS + 1))" >/dev/null
            sb "ALTER SEQUENCE kv_id_seq INCREMENT BY 2 RESTART WITH $((ROWS + 2))" >/dev/null
            if [ "$1" = plain ]; then
                sboth "CREATE PUBLICATION lr_pub FOR TABLE kv"
                sa "CREATE SUBSCRIPTION lr_sub CONNECTION '$(peer_conn b)' PUBLICATION lr_pub WITH (origin = none, copy_data = false)" >/dev/null 2>&1
                sb "CREATE SUBSCRIPTION lr_sub CONNECTION '$(peer_conn a)' PUBLICATION lr_pub WITH (origin = none, copy_data = false)" >/dev/null 2>&1
            fi ;;
        pgduet*)
            sa "$ddl" >/dev/null; sa "$fill" >/dev/null
            pgduet init --all --copy-schema >/dev/null 2>&1 || { echo "pgduet init failed" >&2; pgduet init --all --copy-schema; exit 1; }
            ;;
    esac
    sboth "VACUUM ANALYZE kv"
    # a benchmark on an empty table measures nothing: refuse to go on
    local na nb
    na="$(sa "SELECT count(*) FROM kv")"; nb="$(sb "SELECT count(*) FROM kv")"
    [ "$na" = "$ROWS" ] && [ "$nb" = "$ROWS" ] || { echo "setup of $1: kv has $na rows on A and $nb on B, expected $ROWS" >&2; exit 1; }
}

slot_of() { case "$1" in none) echo "" ;; plain) echo lr_sub ;; *) echo pgduet_sub ;; esac; }
lag_bytes() {  # lag_bytes sa|sb SLOT: WAL the peer has not confirmed yet
    $1 "SELECT coalesce(max(pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn))::bigint, 0) FROM pg_replication_slots WHERE slot_name = '$2'" 2>/dev/null || echo 0
}
catchup() {  # seconds until both peers confirmed everything written before now
    local slot="$1" la lb i=0
    la="$(sa "SELECT pg_current_wal_lsn()")"; lb="$(sb "SELECT pg_current_wal_lsn()")"
    until [ "$(sa "SELECT coalesce(bool_and(confirmed_flush_lsn >= '$la'), false) FROM pg_replication_slots WHERE slot_name = '$slot'")" = t ] \
       && [ "$(sb "SELECT coalesce(bool_and(confirmed_flush_lsn >= '$lb'), false) FROM pg_replication_slots WHERE slot_name = '$slot'")" = t ]; do
        i=$((i + 1)); [ "$i" -ge 6000 ] && { echo timeout; return; }
        sleep 0.1
    done
    awk -v n="$i" 'BEGIN { printf "%.1f", n / 10 }'
}

# node_bench NODE MIX CLIENTS OWN SEED: pgbench on the node itself; prints
# "tps p50 p95 p99 failed" (latencies in ms, from the per-transaction log)
node_bench() {
    local n="$1" num; case "$1" in a) num=1 ;; b) num=2 ;; esac
    script_for "$2" | node_sh "$n" "$AS tee /tmp/pgduet-load.sql >/dev/null"
    node_sh "$n" "cd /tmp && $AS rm -f /tmp/pgduet-lat.* && $AS $PGBENCH -n -f /tmp/pgduet-load.sql -D node=$num -D rows=$ROWS -D own=$4 \
        -c $3 -j 2 -T $SECS --random-seed=$5 --max-tries=10 -l --log-prefix=/tmp/pgduet-lat $DB > /tmp/pgduet-out.\$\$ 2>&1; rc=\$?;
        tps=\$(sed -n 's/^tps = \([0-9.]*\) .*/\1/p' /tmp/pgduet-out.\$\$); failed=\$(sed -n 's/^number of failed transactions: \([0-9]*\).*/\1/p' /tmp/pgduet-out.\$\$)
        [ \$rc = 0 ] || tail -3 /tmp/pgduet-out.\$\$ >&2; rm -f /tmp/pgduet-out.\$\$
        $AS cat /tmp/pgduet-lat.* | awk '{print \$3}' | sort -n | awk -v tps=\"\$tps\" -v f=\"\${failed:-0}\" '{v[NR]=\$1} END {if (!NR) {print tps, \"-\", \"-\", \"-\", f; exit} printf \"%s %.2f %.2f %.2f %s\n\", tps, v[int(NR*0.50)+1]/1000, v[int(NR*0.95)+1]/1000, v[int(NR*0.99)+1]/1000, f}';
        $AS rm -f /tmp/pgduet-lat.*"
}

run_cell() {  # run_cell MODE MIX CLIENTS RUN
    local mode="$1" mix="$2" c="$3" r="$4" own=1 slot la lb ma=0 mb=0 sampler ra rb cu
    [ "$mode" = pgduet_conflict ] && own=0
    slot="$(slot_of "$mode")"
    sa "CHECKPOINT" >/dev/null; sb "CHECKPOINT" >/dev/null
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/pgduet-load.XXXXXX")"
    if [ -n "$slot" ]; then
        ( while :; do echo "$(lag_bytes sa "$slot") $(lag_bytes sb "$slot")"; sleep 1; done ) > "$tmp/lag" &
        sampler=$!
    fi
    node_bench a "$mix" "$c" "$own" "$((r * 100 + 1))" > "$tmp/a" &
    ra=$!
    node_bench b "$mix" "$c" "$own" "$((r * 100 + 2))" > "$tmp/b" &
    rb=$!
    wait "$ra"; wait "$rb"
    if [ -n "$slot" ]; then
        kill "$sampler" 2>/dev/null; wait "$sampler" 2>/dev/null
        ma="$(awk 'BEGIN{m=0} $1>m{m=$1} END{print m}' "$tmp/lag")"
        mb="$(awk 'BEGIN{m=0} $2>m{m=$2} END{print m}' "$tmp/lag")"
        cu="$(catchup "$slot")"
    else
        ma="-"; mb="-"; cu="-"
    fi
    read -r tpa p50a p95a p99a fa < "$tmp/a"
    read -r tpb p50b p95b p99b fb < "$tmp/b"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$mode" "$mix" "$c" "$r" "$tpa" "$tpb" "$p50a" "$p95a" "$p99a" "$p50b" "$p95b" "$p99b" "$ma" "$mb" "$cu" "$fa/$fb" | tee -a "$OUT"
    rm -rf "$tmp"
}

check_mode() {  # are the two nodes the same after the mode's runs?
    case "$1" in
        none) echo "  (no replication; not compared)" ;;
        plain)
            local q="SELECT count(*) || ' rows, ' || md5(coalesce(string_agg(id || ':' || v, ',' ORDER BY id), '')) FROM kv"
            local ha hb; ha="$(sa "$q")"; hb="$(sb "$q")"
            if [ "$ha" = "$hb" ]; then echo "  plain: nodes identical ($ha)"; else echo "  plain: nodes DIFFER (A $ha / B $hb)"; fi ;;
        *)
            pgduet verify --wait 300 | sed 's/^/  /'
            echo "  conflicts logged: A $(sa "SELECT count(*) FROM pgduet.conflict_log") B $(sb "SELECT count(*) FROM pgduet.conflict_log")" ;;
    esac
}

echo "mode	mix	clients	run	tps_a	tps_b	p50_a	p95_a	p99_a	p50_b	p95_b	p99_b	maxlag_a	maxlag_b	catchup_s	failed"
for mode in $MODES; do
    setup_mode "$mode"
    for mix in $MIXES; do
        for c in $CLIENTS_LIST; do
            r=1
            while [ "$r" -le "$RUNS" ]; do run_cell "$mode" "$mix" "$c" "$r"; r=$((r + 1)); done
        done
    done
    check_mode "$mode"
    [ "$mode" = none ] || [ "$mode" = plain ] || pgduet teardown --yes --purge >/dev/null 2>&1
    reset_db "load_$mode"; DB=postgres; sboth "DROP DATABASE IF EXISTS load_$mode WITH (FORCE)"
done

echo
echo "median of runs 2..$RUNS (run 1 is warm-up); latency = mean of the two nodes"
awk -F'\t' '$4 > 1 { k = $1 "\t" $2 "\t" $3; n[k]++; i = n[k];
        tps[k, i] = $5 + $6; p50[k, i] = ($7 + $10) / 2; p95[k, i] = ($8 + $11) / 2; p99[k, i] = ($9 + $12) / 2;
        lag[k, i] = ($13 > $14 ? $13 : $14); cu[k, i] = $15; if (!(k in seen)) { seen[k] = 1; order[++m] = k } }
    function med(a, k, c,   i, j, t, v) { for (i = 1; i <= c; i++) v[i] = a[k, i] + 0;
        for (i = 1; i <= c; i++) for (j = i + 1; j <= c; j++) if (v[j] < v[i]) { t = v[i]; v[i] = v[j]; v[j] = t }
        return (c % 2) ? v[(c + 1) / 2] : (v[c / 2] + v[c / 2 + 1]) / 2 }
    END { printf "  %-16s %-7s %7s %10s %8s %8s %8s %12s %9s\n", "mode", "mix", "clients", "tps(A+B)", "p50 ms", "p95 ms", "p99 ms", "max lag B", "catchup s";
        for (x = 1; x <= m; x++) { k = order[x]; split(k, f, "\t");
            printf "  %-16s %-7s %7s %10.0f %8.2f %8.2f %8.2f %12.0f %9s\n", f[1], f[2], f[3], med(tps, k, n[k]), med(p50, k, n[k]), med(p95, k, n[k]), med(p99, k, n[k]), med(lag, k, n[k]), (f[1] == "none" ? "-" : med(cu, k, n[k])) } }' "$OUT"
