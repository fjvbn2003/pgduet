#!/usr/bin/env bash
# Failure and operations scenarios on two real servers (dsn mode only).
#
#   PGDUET_MODE=dsn PGDUET_TEST_DISPOSABLE=yes PGDUET_B_SH="ssh user@node-b" test/scenarios.sh [s1 s2 ...]
#
# Every scenario runs a write load and, while something goes wrong, a probe that
# writes one row per node every half second. It records:
#   - writes each node accepted (and refused) while the event lasted
#   - recovery: seconds from the end of the event until `pgduet wait` succeeds
#   - whether `pgduet verify` finds both nodes identical afterwards
#   - conflicts logged on each node during the scenario
# Rows go to test/.scenarios (tab separated), details to stdout.
#
#   s1  the peer's PostgreSQL is killed (pg_ctl stop -m immediate) under load, then started
#   s2  the peer machine reboots under load
#   s3  long partition (SCEN_PART_MIN minutes, default 30, firewall), WAL and slot lag over time
#   s3b partition until the slot passes max_slot_wal_keep_size and is lost; detection and rebuild
#   s4  mass conflicts during a partition: same rows, same keys, delete against update
#   s5  `pgduet ddl` adds a column under load
#   s6  a transaction open for minutes, a 300,000-row insert in one transaction, large values
#   s7  the peer's clock SCEN_SKEW seconds ahead (time sync stopped, then restored)
#   s8  the peer is wiped and rebuilt from the other node (README, "Rebuilding a node")
#
# The peer (node B) needs: sudo, systemd unit PGDUET_SERVICE (postgresql-16),
# pg_ctl at PGDUET_PG_CTL, data directory PGDUET_PGDATA, nft for the firewall,
# chronyd for s7. s8 runs PGDUET_REBUILD_CMD on node B to recreate an empty server.
# An empty argument, a glob or a misspelling must never select all tests.
# Check the entire list before running even the first destructive operation.
if [ "$#" -eq 0 ]; then set -- s1 s2 s3 s3b s4 s5 s6 s7 s8; fi
for s in "$@"; do
    case "$s" in s[1-8]|s3b) ;; *) echo "unknown scenario $s" >&2; exit 1 ;; esac
done

. "$(dirname "$0")/lib.sh"
[ "$PGDUET_MODE" = dsn ] || { echo "scenarios.sh runs in dsn mode only (see lib.sh)" >&2; exit 1; }
[ -n "${PGDUET_B_SH:-}" ] || { echo "set PGDUET_B_SH (how to run a shell command on node B)" >&2; exit 1; }
RESULTS="${SCEN_RESULTS:-$TEST_DIR/.scenario_checks}"

SERVICE="${PGDUET_SERVICE:-postgresql-16}"
PG_CTL="${PGDUET_PG_CTL:-/usr/pgsql-16/bin/pg_ctl}"
PGDATA_B="${PGDUET_PGDATA:-/var/lib/pgsql/16/data}"
# How to turn node B into an empty, running server again depends on how it was
# installed, so there is no default: without it s8 is skipped.
REBUILD_CMD="${PGDUET_REBUILD_CMD:-}"
PART_MIN="${SCEN_PART_MIN:-30}"
SKEW="${SCEN_SKEW:-40}"
OUT="${SCEN_OUT:-$TEST_DIR/.scenarios}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/pgduet-scen.XXXXXX")" || exit 1
export PGCONNECT_TIMEOUT=3
[ -s "$OUT" ] || printf 'scenario\twrites_a_ok\twrites_a_failed\twrites_b_ok\twrites_b_failed\trecovery_s\tverify\tconflicts_a\tconflicts_b\tnote\n' > "$OUT"

now() { date +%s.%N | cut -c1-14; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN { printf "%.1f", b - a }'; }

# ---------------------------------------------------------------- setup ----
setup_app() {  # fresh database app with sc (5000 rows), probe and bulk tables, replicated
    reset_db app; use_db app; free_duet_slot
    sa "CREATE TABLE sc (id int PRIMARY KEY, v int, n int NOT NULL DEFAULT 0, who int, big text);
        CREATE TABLE probe (node int, seq bigint, ts timestamptz NOT NULL DEFAULT clock_timestamp(), PRIMARY KEY (node, seq));
        CREATE TABLE bulk (id bigint PRIMARY KEY, v int, pad text);
        INSERT INTO sc (id, v) SELECT g, g FROM generate_series(1, 5000) g;" >/dev/null
    pgduet init --all --copy-schema >/dev/null 2>&1 || { echo "init failed" >&2; pgduet init --all --copy-schema; exit 1; }
    C0A="$(sa "SELECT count(*) FROM pgduet.conflict_log")"; C0B="$(sb "SELECT count(*) FROM pgduet.conflict_log")"
}

put_script sc.sql <<'EOF'
\set k random(1, :keys)
\set v random(1, 1000000)
\set op random(1, 100)
\if :op <= 50
UPDATE sc SET v = :v, n = n + 1, who = :node WHERE id = :k;
\elif :op <= 65
INSERT INTO sc (id, v, who) VALUES (:k, :v, :node) ON CONFLICT (id) DO UPDATE SET v = EXCLUDED.v, who = :node;
\elif :op <= 75
UPDATE sc SET big = (SELECT string_agg(md5(:v::text || g), '') FROM generate_series(1, :bigk) g) WHERE id = :k;
\else
DELETE FROM sc WHERE id = :k;
\endif
EOF

# load_start SECONDS CLIENTS [KEYS] [BIG_MD5S]: the mixed load on both nodes in the background
load_start() {
    local secs="$1" c="$2" keys="${3:-5000}" bigk="${4:-80}"
    pgb a -n -f "$(script_path sc.sql)" -D node=1 -D keys="$keys" -D bigk="$bigk" -c "$c" -j 2 -T "$secs" --max-tries=20 > "$WORK/load_a" 2>&1 &
    LOAD_A=$!
    pgb b -n -f "$(script_path sc.sql)" -D node=2 -D keys="$keys" -D bigk="$bigk" -c "$c" -j 2 -T "$secs" --max-tries=20 > "$WORK/load_b" 2>&1 &
    LOAD_B=$!
}
tx() { sed -n 's/^number of transactions actually processed: \([0-9]*\).*/\1/p' "$1" | head -1; }
load_wait() {
    wait "$LOAD_A"; local ra=$?; wait "$LOAD_B"; local rb=$?
    LOAD_NOTE="load tx A $(tx "$WORK/load_a") (exit $ra), B $(tx "$WORK/load_b") (exit $rb)"
    note "$LOAD_NOTE"
}

# probe: one INSERT per node every 0.5 s; each line "epoch ok|fail"
probe_start() {
    : > "$WORK/probe_a"; : > "$WORK/probe_b"
    ( i=0; while :; do i=$((i + 1)); if sa "INSERT INTO probe (node, seq) VALUES (1, $i)" >/dev/null 2>&1; then r=ok; else r=fail; fi
        echo "$(now) $r" >> "$WORK/probe_a"; sleep 0.5; done ) &
    PROBE_A=$!
    ( i=0; while :; do i=$((i + 1)); if sb "INSERT INTO probe (node, seq) VALUES (2, $i)" >/dev/null 2>&1; then r=ok; else r=fail; fi
        echo "$(now) $r" >> "$WORK/probe_b"; sleep 0.5; done ) &
    PROBE_B=$!
}
probe_stop() { kill "$PROBE_A" "$PROBE_B" 2>/dev/null; wait "$PROBE_A" "$PROBE_B" 2>/dev/null; }
# probe_count a|b T0 T1 -> "ok failed" inside [T0, T1]
probe_count() {
    awk -v a="$2" -v b="$3" '$1 >= a && $1 <= b { if ($2 == "ok") o++; else f++ } END { printf "%d %d", o, f }' "$WORK/probe_$1"
}

# recovered T0: wait until both directions have caught up, print seconds since T0
recovered() {
    local t0="$1" i=0
    until pgduet wait --timeout 5 >/dev/null 2>&1; do
        i=$((i + 1)); [ "$i" -ge 720 ] && { echo timeout; return; }
        sleep 1
    done
    since "$t0"
}

finish_scenario() {  # finish_scenario NAME T0 T1 RECOVERY NOTE
    local v ca cb pa_ok pa_f pb_ok pb_f
    if pgduet verify --wait 600 > "$WORK/verify" 2>&1; then v=OK; pass "$1: nodes identical after recovery"
    else v=DIFF; fail "$1: nodes identical after recovery"; sed 's/^/        /' "$WORK/verify"; fi
    ca=$(( $(sa "SELECT count(*) FROM pgduet.conflict_log") - C0A ))
    cb=$(( $(sb "SELECT count(*) FROM pgduet.conflict_log") - C0B ))
    read -r pa_ok pa_f <<EOF
$(probe_count a "$2" "$3")
EOF
    read -r pb_ok pb_f <<EOF
$(probe_count b "$2" "$3")
EOF
    note "$1: during the event A accepted $pa_ok writes (refused $pa_f), B accepted $pb_ok (refused $pb_f); recovery $4 s; verify $v; conflicts A $ca, B $cb"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$pa_ok" "$pa_f" "$pb_ok" "$pb_f" "$4" "$v" "$ca" "$cb" "$5" >> "$OUT"
}

wait_b_down() {  # until node B stops answering (at most 120 s); print seconds since T0
    local t0="$1" i=0 keep="$DB"
    DB=postgres
    while sb "SELECT 1" >/dev/null 2>&1; do i=$((i + 1)); [ "$i" -ge 240 ] && { DB="$keep"; echo timeout; return; }; sleep 0.5; done
    DB="$keep"
    since "$t0"
}
wait_b_up() {  # until node B answers; print seconds since T0
    # ask the postgres database: a wiped node B (s8) has no other
    local t0="$1" i=0 keep="$DB"
    DB=postgres
    until sb "SELECT 1" >/dev/null 2>&1; do i=$((i + 1)); [ "$i" -ge 600 ] && { DB="$keep"; echo timeout; return; }; sleep 1; done
    DB="$keep"
    since "$t0"
}

# ------------------------------------------------------------ scenarios ----
s1() {
    echo "== s1: PostgreSQL on node B killed under load"
    setup_app; load_start 150 8; probe_start; sleep 20
    local t0 t1 up rec
    t0="$(now)"
    node_sh b "sudo -u postgres $PG_CTL -D $PGDATA_B stop -m immediate" >/dev/null 2>&1
    sleep 30
    node_sh b "sudo systemctl restart $SERVICE"
    t1="$(now)"; up="$(wait_b_up "$t1")"
    rec="$(recovered "$t1")"
    load_wait; probe_stop
    finish_scenario s1 "$t0" "$t1" "$rec" "B down 30 s; B answered $up s after restart; B's pgbench clients aborted when B died. $LOAD_NOTE"
}

s2() {
    echo "== s2: node B reboots under load"
    setup_app; load_start 240 8; probe_start; sleep 20
    local t0 t1 up rec
    t0="$(now)"
    node_sh b "sudo systemd-run --on-active=1 systemctl reboot" >/dev/null 2>&1
    # The window must contain the reboot: a shutdown takes several seconds to
    # reach PostgreSQL, so wait for B to go away before waiting for it to return.
    local down; down="$(wait_b_down "$t0")"
    [ "$down" = timeout ] && fail "s2: node B never went down after the reboot command"
    up="$(wait_b_up "$t0")"; t1="$(now)"
    rec="$(recovered "$t1")"
    load_wait; probe_stop
    finish_scenario s2 "$t0" "$t1" "$rec" "B stopped answering $down s after the reboot command and answered again at $up s. $LOAD_NOTE"
}

slot_line() {  # "wal_status retained_bytes lag_bytes" of slot pgduet_sub on a node
    "$1" "SELECT coalesce(max(wal_status), '-') || ' ' || coalesce(max(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn))::bigint, 0) || ' ' || coalesce(max(pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn))::bigint, 0) FROM pg_replication_slots WHERE slot_name = 'pgduet_sub'" 2>/dev/null
}
waldir() { "$1" "SELECT coalesce(sum(size), 0) FROM pg_ls_waldir()" 2>/dev/null; }

s3() {
    echo "== s3: partition of $PART_MIN minutes (firewall)"
    setup_app
    local secs=$((PART_MIN * 60 + 120)) t0 t1 rec
    # light, steady load: 100 transactions per second per node
    pgb a -n -f "$(script_path sc.sql)" -D node=1 -D keys=5000 -D bigk=20 -c 2 -j 1 -R 100 -T "$secs" --max-tries=20 > "$WORK/load_a" 2>&1 &
    LOAD_A=$!
    pgb b -n -f "$(script_path sc.sql)" -D node=2 -D keys=5000 -D bigk=20 -c 2 -j 1 -R 100 -T "$secs" --max-tries=20 > "$WORK/load_b" 2>&1 &
    LOAD_B=$!
    probe_start; sleep 30
    t0="$(now)"
    PGDUET_PARTITION=firewall partition
    printf 'min\tslot_a\tretained_a\tlag_a\tslot_b\tretained_b\tlag_b\tpg_wal_a\tpg_wal_b\n' > "$WORK/s3_timeline"
    local m=0
    while [ "$m" -lt "$PART_MIN" ]; do
        printf '%s\t%s\t%s\t%s\t%s\n' "$m" "$(slot_line sa | tr ' ' '\t')" "$(slot_line sb | tr ' ' '\t')" "$(waldir sa)" "$(waldir sb)" >> "$WORK/s3_timeline"
        sleep 60; m=$((m + 1))
    done
    printf '%s\t%s\t%s\t%s\t%s\n' "$m" "$(slot_line sa | tr ' ' '\t')" "$(slot_line sb | tr ' ' '\t')" "$(waldir sa)" "$(waldir sb)" >> "$WORK/s3_timeline"
    pgduet status --no-probe > "$WORK/s3_status" 2>&1
    PGDUET_PARTITION=firewall heal
    t1="$(now)"
    rec="$(recovered "$t1")"
    load_wait; probe_stop
    sed 's/^/  /' "$WORK/s3_timeline"; cp "$WORK/s3_timeline" "$TEST_DIR/.s3_timeline"
    echo "  status at the end of the partition:"; sed 's/^/    /' "$WORK/s3_status"
    finish_scenario s3 "$t0" "$t1" "$rec" "partition $PART_MIN min at about 100 tx/s per node; timeline in test/.s3_timeline. $LOAD_NOTE"
}

s3b() {
    echo "== s3b: slot passes max_slot_wal_keep_size during a partition"
    setup_app
    local keep_a keep_b t0 t1 st rec t2 rebuild
    keep_a="$(sa "SHOW max_slot_wal_keep_size")"; keep_b="$(sb "SHOW max_slot_wal_keep_size")"
    sboth "ALTER SYSTEM SET max_slot_wal_keep_size = '64MB'"; sboth "SELECT pg_reload_conf()"
    probe_start; sleep 2
    t0="$(now)"
    PGDUET_PARTITION=firewall partition
    # each node writes rows the other has not seen; A writes far more than 64 MB of WAL
    sb "INSERT INTO bulk SELECT g * 2, g, 'b' FROM generate_series(1, 1000) g" >/dev/null
    local i=0
    while [ "$i" -lt 8 ]; do
        sa "INSERT INTO bulk SELECT g * 2 + 1, g, repeat('a', 500) FROM generate_series($((i * 50000 + 1)), $(((i + 1) * 50000))) g" >/dev/null
        sa "CHECKPOINT" >/dev/null
        i=$((i + 1))
    done
    sa "SELECT pg_switch_wal()" >/dev/null; sa "CHECKPOINT" >/dev/null
    st="$(slot_line sa)"
    note "slot on A after about 300 MB of WAL: $st"
    case "$st" in lost*) pass "s3b: the slot on A was invalidated (wal_status lost)" ;; *) fail "s3b: the slot on A was invalidated ($st)" ;; esac
    pgduet status --no-probe > "$WORK/s3b_status" 2>&1
    if grep -q "must be rebuilt" "$WORK/s3b_status"; then pass "s3b: pgduet status says the peer must be rebuilt"
    else fail "s3b: pgduet status says the peer must be rebuilt"; fi
    # a lost slot holds no WAL; the warning once printed an empty size there
    if grep -q "holds  of WAL" "$WORK/s3b_status"; then fail "s3b: the inactive-slot warning prints a size"
    else pass "s3b: the inactive-slot warning prints a size"; fi
    sed 's/^/    /' "$WORK/s3b_status"
    PGDUET_PARTITION=firewall heal
    t1="$(now)"
    sleep 20
    if server_log b | grep -q "can no longer get changes from replication slot\|This slot has been invalidated"; then
        pass "s3b: node B's log names the invalidated slot"
    else
        fail "s3b: node B's log names the invalidated slot"
    fi
    eq "$(pgduet verify >/dev/null 2>&1; echo $?)" 2 "s3b: verify reports the difference before the rebuild"
    # the documented procedure: B's own writes reach A (that direction still works), then B is rebuilt from A
    local s; s="$(sb "SELECT pgduet.beat()")"
    wait_until 120 _peer_has a "$s" && pass "s3b: B's writes from the partition reached A" || fail "s3b: B's writes from the partition reached A"
    probe_stop
    t2="$(now)"
    rebuild_b_from_a
    rebuild="$(since "$t2")"
    sboth "ALTER SYSTEM RESET max_slot_wal_keep_size"; sboth "SELECT pg_reload_conf()"
    rec="$(recovered "$t1")"
    eq "$(sa "SELECT count(*) FROM bulk WHERE id % 2 = 0")" 1000 "s3b: B's partition rows survived the rebuild"
    C0A=0; C0B=0
    finish_scenario s3b "$t0" "$t1" "$rebuild" "recovery column = time of the rebuild (teardown, empty database, init); keep size was $keep_a/$keep_b, set to 64MB for the test"
}
_peer_has() { [ "$(s"$1" "SELECT pgduet.peer_seq() >= $2")" = t ]; }

# README "Rebuilding a node": node A keeps its data, node B starts empty
rebuild_b_from_a() {
    local keep="$DB"
    # teardown needs to reach the database on both nodes: a wiped B gets an empty one first
    DB=postgres
    [ "$(sb "SELECT count(*) FROM pg_database WHERE datname = '$keep'")" = 1 ] || sb "CREATE DATABASE $keep" >/dev/null
    DB="$keep"
    pgduet teardown --yes --purge > "$WORK/teardown" 2>&1 || { fail "rebuild: teardown"; cat "$WORK/teardown"; }
    DB=postgres; sb "DROP DATABASE IF EXISTS $keep WITH (FORCE)" >/dev/null; sb "CREATE DATABASE $keep" >/dev/null; DB="$keep"
    if pgduet init --all --copy-schema > "$WORK/init" 2>&1; then pass "rebuild: init copied A to the empty B"
    else fail "rebuild: init copied A to the empty B"; sed 's/^/        /' "$WORK/init"; fi
}

s4() {
    echo "== s4: mass conflicts during a partition"
    setup_app
    sa "INSERT INTO bulk SELECT g, g, 'base' FROM generate_series(1, 100000) g" >/dev/null
    pgduet wait --timeout 300 >/dev/null || note "initial rows slow to replicate"
    probe_start; sleep 2
    local t0 t1 rec
    t0="$(now)"
    partition
    # same rows updated on both; delete on A against update on B; same new keys inserted on both
    sa "UPDATE bulk SET v = v + 1, pad = 'A' WHERE id % 3 = 0" >/dev/null && pass "s4: A took 33,333 updates while partitioned" || fail "s4: A updates"
    sb "UPDATE bulk SET v = v + 2, pad = 'B' WHERE id % 3 = 0" >/dev/null && pass "s4: B took the same 33,333 updates while partitioned" || fail "s4: B updates"
    sa "DELETE FROM bulk WHERE id % 5 = 0" >/dev/null
    sb "UPDATE bulk SET pad = 'B-upd' WHERE id % 5 = 0" >/dev/null
    sb "DELETE FROM bulk WHERE id % 7 = 0" >/dev/null
    sa "UPDATE bulk SET pad = 'A-upd' WHERE id % 7 = 0" >/dev/null
    sa "INSERT INTO bulk SELECT g, 1, 'A-new' FROM generate_series(100001, 120000) g" >/dev/null
    sb "INSERT INTO bulk SELECT g, 2, 'B-new' FROM generate_series(100001, 120000) g" >/dev/null
    sleep 2
    t1="$(now)"
    heal
    rec="$(recovered "$t1")"
    probe_stop
    note "rows after: A $(sa "SELECT count(*) FROM bulk"), B $(sb "SELECT count(*) FROM bulk")"
    finish_scenario s4 "$t0" "$t1" "$rec" "about 33k same-row updates, 20k delete-vs-update, 14k update-vs-delete, 20k same-key inserts on each side"
}

s5() {
    echo "== s5: pgduet ddl adds a column under load"
    setup_app; load_start 90 8; probe_start; sleep 20
    local t0 t1 rec
    t0="$(now)"
    if pgduet ddl "ALTER TABLE sc ADD COLUMN extra text NOT NULL DEFAULT 'none'" > "$WORK/ddl" 2>&1; then pass "s5: ddl under load succeeded on both"
    else fail "s5: ddl under load"; sed 's/^/        /' "$WORK/ddl"; fi
    t1="$(now)"
    note "ddl took $(since "$t0") s"
    # keys above the load's range: the load deletes and re-inserts its own keys,
    # which would put the default back
    sa "INSERT INTO sc (id, v, extra) VALUES (900001, 1, 'set-on-a')" >/dev/null
    sb "INSERT INTO sc (id, v, extra) VALUES (900002, 2, 'set-on-b')" >/dev/null
    # recovery is measured while the load still runs, as in s1 and s2
    rec="$(recovered "$t1")"
    load_wait
    probe_stop
    both "SELECT extra FROM sc WHERE id = 900001" set-on-a "s5: the new column replicates A to B"
    both "SELECT extra FROM sc WHERE id = 900002" set-on-b "s5: the new column replicates B to A"
    note "apply errors: A $(sa "SELECT apply_error_count FROM pg_stat_subscription_stats WHERE subname = 'pgduet_sub'"), B $(sb "SELECT apply_error_count FROM pg_stat_subscription_stats WHERE subname = 'pgduet_sub'")"
    finish_scenario s5 "$t0" "$t1" "$rec" "ALTER TABLE ADD COLUMN NOT NULL DEFAULT through pgduet ddl while 8 clients per node wrote. $LOAD_NOTE"
}

s6() {
    echo "== s6: long transaction, 300,000-row transaction, large values"
    setup_app; load_start 240 4 5000 200; probe_start; sleep 10
    local t0 t1 rec
    t0="$(now)"
    # a transaction on A that holds 1000 updated rows for 3 minutes
    sa "BEGIN; UPDATE sc SET v = -1, who = 1 WHERE id BETWEEN 1 AND 1000; SELECT pg_sleep(180); COMMIT;" > "$WORK/longtx" 2>&1 &
    local lp=$!
    sleep 20
    local b0; b0="$(now)"
    sb "INSERT INTO bulk SELECT g, g, repeat('x', 200) FROM generate_series(1, 300000) g" >/dev/null && pass "s6: B committed 300,000 rows in one transaction under load" || fail "s6: big insert on B"
    note "B's 300,000-row transaction took $(since "$b0") s"
    wait "$lp" && pass "s6: A's 3-minute transaction committed" || fail "s6: A's long transaction: $(cat "$WORK/longtx")"
    t1="$(now)"
    rec="$(recovered "$t1")"
    load_wait
    probe_stop
    both "SELECT count(*) FROM bulk" 300000 "s6: the 300,000 rows reached A"
    finish_scenario s6 "$t0" "$t1" "$rec" "4 clients per node with about 6 kB values in 10 % of transactions. $LOAD_NOTE"
}

s7() {
    echo "== s7: node B's clock $SKEW s ahead"
    setup_app
    node_sh b "sudo systemctl stop chronyd && sudo date -s @\$(( \$(date +%s) + $SKEW ))" >/dev/null
    local skew; skew="$(awk -v a="$(sa "SELECT extract(epoch FROM clock_timestamp())")" -v b="$(sb "SELECT extract(epoch FROM clock_timestamp())")" 'BEGIN { printf "%.1f", b - a }')"
    note "measured skew B - A: $skew s"
    load_start 60 4 200; probe_start; sleep 10
    local t0 t1 rec
    t0="$(now)"
    partition
    sa "UPDATE sc SET v = 111 WHERE id = 4999" >/dev/null
    sleep 2
    sb "UPDATE sc SET v = 222 WHERE id = 4999" >/dev/null
    sleep 2
    sa "UPDATE sc SET v = 333 WHERE id = 4999" >/dev/null   # later in real time, but B's stamp is ahead
    heal
    t1="$(now)"
    rec="$(recovered "$t1")"
    load_wait
    probe_stop
    both "SELECT v FROM sc WHERE id = 4999" 222 "s7: both nodes keep the write with the newest stamp (B's, $SKEW s ahead), not the last in real time"
    # chronyd needs a reachable time source before makestep does anything, so
    # step until the clocks agree (a makestep right after the start left B 39 s ahead)
    node_sh b "sudo systemctl start chronyd" >/dev/null 2>&1
    local i=0 after
    while :; do
        node_sh b "sudo chronyc -a makestep" >/dev/null 2>&1; sleep 2
        after="$(awk -v a="$(sa "SELECT extract(epoch FROM clock_timestamp())")" -v b="$(sb "SELECT extract(epoch FROM clock_timestamp())")" 'BEGIN { printf "%.1f", b - a }')"
        awk -v d="$after" 'BEGIN { exit !(d < 1 && d > -1) }' && break
        i=$((i + 1)); [ "$i" -ge 30 ] && break
    done
    note "skew after restoring time sync: $after s"
    awk -v d="$after" 'BEGIN { exit !(d < 1 && d > -1) }' && pass "s7: time sync restored" || fail "s7: time sync restored (B still $after s off)"
    finish_scenario s7 "$t0" "$t1" "$rec" "measured skew $skew s; contended load on 200 keys. $LOAD_NOTE"
}

s8() {
    echo "== s8: node B wiped and rebuilt from node A"
    [ -n "$REBUILD_CMD" ] || { note "s8 skipped: set PGDUET_REBUILD_CMD"; return 0; }
    setup_app
    sa "INSERT INTO bulk SELECT g, g, repeat('r', 100) FROM generate_series(1, 200000) g" >/dev/null
    pgduet wait --timeout 300 >/dev/null || note "initial rows slow to replicate"
    # only node A takes writes from here on (B is gone)
    pgb a -n -f "$(script_path sc.sql)" -D node=1 -D keys=5000 -D bigk=20 -c 4 -j 2 -T 150 --max-tries=20 > "$WORK/load_a" 2>&1 &
    LOAD_A=$!
    probe_start; sleep 10
    local t0 t1 rec
    t0="$(now)"
    node_sh b "$REBUILD_CMD" > "$WORK/rebuild" 2>&1 || { fail "s8: wiping node B"; tail -5 "$WORK/rebuild"; }
    local up; up="$(wait_b_up "$t0")"
    note "node B is an empty server again after $up s"
    # README: write only to node A until init has finished; the probe on B
    # would otherwise put rows into B's new tables and init would refuse
    kill "$PROBE_B" 2>/dev/null
    rebuild_b_from_a
    t1="$(now)"
    rec="$(recovered "$t1")"
    wait "$LOAD_A"; LOAD_NOTE="load tx A $(tx "$WORK/load_a")"
    probe_stop
    C0A=0; C0B=0
    finish_scenario s8 "$t0" "$t1" "$rec" "B wiped (data directory removed, new cluster) while A kept writing; the whole rebuild took $(since "$t0") s. $LOAD_NOTE"
}

for s in "$@"; do
    T_NAME="scenario-$s" "$s"
    echo
done
rm -rf "$WORK"
echo "== summary ($OUT)"
column -t -s "$(printf '\t')" "$OUT" 2>/dev/null || cat "$OUT"
finish
