#!/usr/bin/env bash
# 8. Randomized load. Both nodes insert, update, upsert and delete over the same
#    small key range at the same time, with one partition in the middle. After
#    replication catches up the two nodes must hold exactly the same rows.
#    rnd2.big holds ~2.5 kB values that are stored out of line (TOAST).
#    RANDOM_RUNS (default 5) runs with different seeds, RANDOM_SECS (default 30) each.
. "$(dirname "$0")/lib.sh"

RUNS="${RANDOM_RUNS:-5}"
SECS="${RANDOM_SECS:-30}"
KEYS="${RANDOM_KEYS:-200}"
CLIENTS="${RANDOM_CLIENTS:-4}"
SEED0="${RANDOM_SEED:-1000}"

if [ "$(sa "SELECT to_regclass('rnd') IS NULL")" = t ]; then
    pgduet ddl "CREATE TABLE rnd (id int PRIMARY KEY, v int, n int NOT NULL DEFAULT 0, who int);
                CREATE TABLE rnd2 (a int, b text, v int, big text, PRIMARY KEY (a, b))" 2>/dev/null
fi

put_script rnd.sql <<'EOF'
\set k random(1, :keys)
\set v random(1, 1000000)
\set op random(1, 100)
\set tb random(1, 4)
\if :tb = 1
\if :op <= 30
INSERT INTO rnd2 (a, b, v) VALUES (:k % 20, 'k' || (:k % 7), :v) ON CONFLICT DO NOTHING;
\elif :op <= 60
UPDATE rnd2 SET v = :v WHERE a = :k % 20 AND b = 'k' || (:k % 7);
\elif :op <= 75
UPDATE rnd2 SET big = (SELECT string_agg(md5(:v::text || g), '') FROM generate_series(1, 80) g) WHERE a = :k % 20 AND b = 'k' || (:k % 7);
\else
DELETE FROM rnd2 WHERE a = :k % 20 AND b = 'k' || (:k % 7);
\endif
\elif :op <= 25
INSERT INTO rnd (id, v, who) VALUES (:k, :v, :node) ON CONFLICT DO NOTHING;
\elif :op <= 35
INSERT INTO rnd (id, v, who) VALUES (:k, :v, :node) ON CONFLICT (id) DO UPDATE SET v = EXCLUDED.v, n = rnd.n + 1, who = :node;
\elif :op <= 75
UPDATE rnd SET v = :v, n = n + 1, who = :node WHERE id = :k;
\elif :op <= 90
DELETE FROM rnd WHERE id = :k;
\elif :op <= 95
BEGIN;
UPDATE rnd SET v = :v WHERE id = :k;
UPDATE rnd SET n = n + 1 WHERE id = :k;
COMMIT;
\else
BEGIN;
DELETE FROM rnd WHERE id = :k;
INSERT INTO rnd (id, v, who) VALUES (:k, :v, :node) ON CONFLICT DO NOTHING;
UPDATE rnd SET n = n + 1 WHERE id = :k;
COMMIT;
\endif
EOF

tx() { printf '%s\n' "$1" | sed -n 's/^number of transactions actually processed: \([0-9]*\).*/\1/p'; }
failed() { printf '%s\n' "$1" | sed -n 's/^number of failed transactions: \([0-9]*\).*/\1/p'; }
kinds="SELECT coalesce(string_agg(kind || '=' || c, ' ' ORDER BY kind), 'none') FROM (SELECT kind, count(*) c FROM pgduet.conflict_log WHERE id > %s AND tbl IN ('public.rnd', 'public.rnd2') GROUP BY kind) x"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/pgduet-rnd.XXXXXX")"
run=1
while [ "$run" -le "$RUNS" ]; do
    seed=$((SEED0 + run))
    ca0="$(sa "SELECT coalesce(max(id), 0) FROM pgduet.conflict_log")"
    cb0="$(sb "SELECT coalesce(max(id), 0) FROM pgduet.conflict_log")"
    pgb a -n -f "$(script_path rnd.sql)" -D node=1 -D keys="$KEYS" \
        -c "$CLIENTS" -j 2 -T "$SECS" --random-seed="$seed" --max-tries=20 > "$tmp/a" 2>&1 &
    pa=$!
    pgb b -n -f "$(script_path rnd.sql)" -D node=2 -D keys="$KEYS" \
        -c "$CLIENTS" -j 2 -T "$SECS" --random-seed="$((seed + 500000))" --max-tries=20 > "$tmp/b" 2>&1 &
    pb=$!
    sleep "$((SECS / 4))"
    partition
    sleep "$((SECS / 3))"
    heal
    wait $pa; ra=$?; wait $pb; rb=$?
    oa="$(cat "$tmp/a")"; ob="$(cat "$tmp/b")"
    if [ "$ra/$rb" != "0/0" ]; then
        fail "run $run (seed $seed): pgbench failed ($ra/$rb)"
        tail -5 "$tmp/a" "$tmp/b" | sed 's/^/        /'
    fi
    converged "run $run (seed $seed): $(tx "$oa") tx on A, $(tx "$ob") tx on B, failed $(failed "$oa")/$(failed "$ob")" 180
    # shellcheck disable=SC2059
    note "run $run: rows rnd=$(sa 'SELECT count(*) FROM rnd') rnd2=$(sa 'SELECT count(*) FROM rnd2'); conflicts on A: $(sa "$(printf "$kinds" "$ca0")"); on B: $(sb "$(printf "$kinds" "$cb0")")"
    eq "$(sa "SELECT count(*) FROM pg_stat_subscription WHERE subname = 'pgduet_sub' AND pid IS NOT NULL")/$(sb "SELECT count(*) FROM pg_stat_subscription WHERE subname = 'pgduet_sub' AND pid IS NOT NULL")" "1/1" "run $run: both apply workers are alive"
    run=$((run + 1))
done
rm -f "$tmp/a" "$tmp/b"; rmdir "$tmp"
note "apply worker restarts so far (a retry after a local insert raced an incoming one counts): A=$(sa "SELECT apply_error_count FROM pg_stat_subscription_stats WHERE subname = 'pgduet_sub'") B=$(sb "SELECT apply_error_count FROM pg_stat_subscription_stats WHERE subname = 'pgduet_sub'")"
finish
