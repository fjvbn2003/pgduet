#!/usr/bin/env bash
# Long run: a steady, conflicting write load on both nodes for SOAK_MIN minutes
# (default 65) with two partitions of SOAK_PART_MIN minutes (default 5), cut with
# the firewall. Once a minute it records, per node: memory in use, root disk in
# use, pg_wal size, database size, slot lag and retained WAL, tombstones and
# conflicts. The question it answers: does anything only ever grow?
#
#   PGDUET_MODE=dsn PGDUET_TEST_DISPOSABLE=yes PGDUET_B_SH="ssh user@node-b" test/soak.sh
#   SOAK_RATE (transactions per second per node, default 200)  SOAK_CLIENTS (4)
#   SOAK_KEYS (key range both nodes write, default 20000)  SOAK_OUT (test/.soak)
. "$(dirname "$0")/lib.sh"
[ "$PGDUET_MODE" = dsn ] || { echo "soak.sh runs in dsn mode only (see lib.sh)" >&2; exit 1; }
[ -n "${PGDUET_B_SH:-}" ] || { echo "set PGDUET_B_SH" >&2; exit 1; }
RESULTS="${SOAK_RESULTS:-$TEST_DIR/.soak_checks}"

MIN="${SOAK_MIN:-65}"
PMIN="${SOAK_PART_MIN:-5}"
RATE="${SOAK_RATE:-200}"
CLIENTS="${SOAK_CLIENTS:-4}"
KEYS="${SOAK_KEYS:-20000}"
OUT="${SOAK_OUT:-$TEST_DIR/.soak}"
P1=$((MIN / 4)); P2=$((MIN * 3 / 5))
export PGCONNECT_TIMEOUT=3

reset_db soak; use_db soak; free_duet_slot
sa "CREATE TABLE sc (id int PRIMARY KEY, v int, n int NOT NULL DEFAULT 0, who int, big text);
    INSERT INTO sc (id, v) SELECT g, g FROM generate_series(1, $KEYS) g;" >/dev/null
pgduet init --all --copy-schema >/dev/null 2>&1 || { echo "init failed" >&2; exit 1; }

put_script soak.sql <<'EOF'
\set k random(1, :keys)
\set v random(1, 1000000)
\set op random(1, 100)
\if :op <= 55
UPDATE sc SET v = :v, n = n + 1, who = :node WHERE id = :k;
\elif :op <= 75
INSERT INTO sc (id, v, who) VALUES (:k, :v, :node) ON CONFLICT (id) DO UPDATE SET v = EXCLUDED.v, who = :node;
\elif :op <= 80
UPDATE sc SET big = (SELECT string_agg(md5(:v::text || g), '') FROM generate_series(1, 40) g) WHERE id = :k;
\else
DELETE FROM sc WHERE id = :k;
\endif
EOF

secs=$((MIN * 60))
tmp="$(mktemp -d "${TMPDIR:-/tmp}/pgduet-soak.XXXXXX")"
pgb a -n -f "$(script_path soak.sql)" -D node=1 -D keys="$KEYS" -c "$CLIENTS" -j 2 -R "$RATE" -T "$secs" --max-tries=20 > "$tmp/a" 2>&1 &
pa=$!
pgb b -n -f "$(script_path soak.sql)" -D node=2 -D keys="$KEYS" -c "$CLIENTS" -j 2 -R "$RATE" -T "$secs" --max-tries=20 > "$tmp/b" 2>&1 &
pb=$!

host_line() {  # memory in use (MiB), root disk in use (MiB)
    node_sh "$1" "awk '/MemTotal/ {t=\$2} /MemAvailable/ {a=\$2} END {printf \"%d\", (t - a) / 1024}' /proc/meminfo; printf ' '; df -Pm / | awk 'NR == 2 {printf \"%d\", \$3}'"
}
db_line() {  # pg_wal bytes, database bytes, slot lag, slot retained, tombstones, conflicts
    "$1" "SELECT (SELECT coalesce(sum(size), 0) FROM pg_ls_waldir()) || ' ' || pg_database_size(current_database())
        || ' ' || coalesce((SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn)::bigint FROM pg_replication_slots WHERE slot_name = 'pgduet_sub'), -1)
        || ' ' || coalesce((SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)::bigint FROM pg_replication_slots WHERE slot_name = 'pgduet_sub'), -1)
        || ' ' || (SELECT count(*) FROM pgduet.tombstone) || ' ' || (SELECT count(*) FROM pgduet.conflict_log)" 2>/dev/null || echo "- - - - - -"
}

printf 'min\tstate\tmem_a_mib\tdisk_a_mib\twal_a\tdb_a\tlag_a\tretained_a\ttomb_a\tconf_a\tmem_b_mib\tdisk_b_mib\twal_b\tdb_b\tlag_b\tretained_b\ttomb_b\tconf_b\n' > "$OUT"
start="$(date +%s)"; state=up; m=0; recs=""
while [ "$m" -le "$MIN" ]; do
    if [ "$m" = "$P1" ] || [ "$m" = "$P2" ]; then
        PGDUET_PARTITION=firewall partition; state=partitioned; pend=$((m + PMIN))
    elif [ "$state" = partitioned ] && [ "$m" = "$pend" ]; then
        PGDUET_PARTITION=firewall heal; state=healing; t0="$(date +%s)"
    fi
    if [ "$state" = healing ] && pgduet wait --timeout 1 >/dev/null 2>&1; then
        recs="$recs $(( $(date +%s) - t0 ))s"; state=up
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$m" "$state" "$(host_line a | tr ' ' '\t')" "$(db_line sa | tr ' ' '\t')" \
        "$(host_line b | tr ' ' '\t')	$(db_line sb | tr ' ' '\t')" | tee -a "$OUT"
    m=$((m + 1))
    next=$((start + m * 60)); now=$(date +%s); [ "$next" -gt "$now" ] && sleep $((next - now))
done
wait "$pa"; ra=$?; wait "$pb"; rb=$?
t0="$(date +%s)"
pgduet wait --timeout 900 >/dev/null 2>&1 || note "did not catch up within 15 minutes"
note "caught up $(( $(date +%s) - t0 )) s after the load stopped; recovery after each heal (to the next whole minute):$recs"
note "load: A $(sed -n 's/^number of transactions actually processed: \([0-9]*\).*/\1/p' "$tmp/a") tx (exit $ra), B $(sed -n 's/^number of transactions actually processed: \([0-9]*\).*/\1/p' "$tmp/b") tx (exit $rb)"
grep -h "^latency\|^tps\|failed" "$tmp/a" "$tmp/b" | sed 's/^/        /'
converged "after $MIN minutes with two partitions" 900
rm -rf "$tmp"
finish
