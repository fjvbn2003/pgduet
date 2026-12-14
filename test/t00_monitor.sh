#!/usr/bin/env bash
# After t00_init. A scrape must never create heartbeats or hide a broken direction.
. "$(dirname "$0")/lib.sh"

field() { sa "SELECT \$j\$$out\$j\$::jsonb #>> '{$1}'" 2>/dev/null; }
beats() { sa 'SELECT count(*) FROM pgduet.heartbeat'; }
before=$(beats)
out=$(pgduet check --json); rc=$?
eq "$rc" 0 "check accepts a connected pair"
eq "$(field healthy)" true "check reports healthy JSON"
eq "$(field nodes,b)" true "node B answered the probe"
eq "$(field schema)" 1 "check output is versioned"
eq "$(field reasons)" '[]' "no active faults"
eq "$(sa "SELECT (\$j\$$out\$j\$::jsonb #>> '{metrics,lag_bytes}')::numeric >= 0" 2>/dev/null)" t "check reports WAL lag"
out=$(pgduet check --prometheus)
case "$out" in *'duet_healthy{tool="pgduet"} 1'*) pass "healthy Prometheus sample" ;; *) fail "missing healthy sample" ;; esac
case "$out" in *'# HELP duet_healthy '*'# TYPE duet_healthy gauge'*) pass "Prometheus metadata" ;; *) fail "missing Prometheus metadata" ;; esac
eq "$(beats)" "$before" "scrapes never send a heartbeat"

# Exercise the documented read-only grants on disposable databases only.
if [ "$PGDUET_MODE" = docker ]; then
    sboth "CREATE ROLE pgduet_probe NOLOGIN; GRANT USAGE ON SCHEMA pgduet TO pgduet_probe;
           GRANT SELECT ON pgduet.node, pgduet.managed TO pgduet_probe;"
    out=$(PGDUET_A_DSN="$PGDUET_A_DSN options='-c role=pgduet_probe'" \
          PGDUET_B_DSN="$PGDUET_B_DSN options='-c role=pgduet_probe'" pgduet check --json); rc=$?
    eq "$rc/$(field healthy)" 0/true "monitoring runs with read-only metadata grants"
    both "SELECT has_table_privilege('pgduet_probe', 'public.acct', 'SELECT')" f "monitor cannot read application rows"
    both "SELECT has_table_privilege('pgduet_probe', 'pgduet.heartbeat', 'INSERT')" f "monitor cannot write heartbeats"
    sboth "DROP OWNED BY pgduet_probe; DROP ROLE pgduet_probe;"
fi

out=$(PGDUET_B_DSN="$PGDUET_A_DSN" pgduet check --json); rc=$?
eq "$rc" 1 "two connections to A are not a pair"
case "$(field reasons)" in *node_identity*) pass "duplicate endpoint is diagnosed" ;; *) fail "wrong endpoint: $out" ;; esac
out=$(PGDUET_B_DSN="host=127.0.0.1 port=1 dbname=never_print_me connect_timeout=2" pgduet check --json 2>&1); rc=$?
eq "$rc" 1 "a connection failure is degraded"
eq "$(field nodes,a)/$(field nodes,b)" true/false "partial failure preserves the good node"
case "$out" in *never_print_me*) fail "check leaked connection details" ;; *) pass "no connection details" ;; esac
pgduet check --max-lag-bytes -1 >/dev/null 2>&1; ne "$?" 0 "negative thresholds are refused"
pgduet check --json --prometheus >/dev/null 2>&1; ne "$?" 0 "formats are mutually exclusive"

# Quiet periods must not hide a stopped direction or disabled row reconciliation.
sa "ALTER PUBLICATION pgduet_pub DROP TABLE acct"
out=$(pgduet check --json); rc=$?
eq "$rc" 1 "a managed table missing from its publication is degraded"
case "$(field reasons)" in *a_publication*) pass "the broken publication is identified" ;; *) fail "missing publication fault: $out" ;; esac
sa "ALTER PUBLICATION pgduet_pub ADD TABLE acct"
sa "ALTER PUBLICATION pgduet_pub SET (publish='insert, update, delete, truncate')"
pgduet check >/dev/null; eq "$?" 1 "publishing TRUNCATE is unsafe"
sa "ALTER PUBLICATION pgduet_pub SET (publish='insert, update, delete')"
sb "ALTER TABLE acct DISABLE TRIGGER zzz_pgduet_apply"
out=$(pgduet check --json); rc=$?
eq "$rc" 1 "disabled reconciliation is degraded"
case "$(field reasons)" in *b_triggers*) pass "the affected node's triggers are identified" ;; *) fail "missing trigger fault: $out" ;; esac
sb "ALTER TABLE acct ENABLE REPLICA TRIGGER zzz_pgduet_apply"
pgduet check >/dev/null; eq "$?" 0 "restored reconciliation is healthy"

PGDUET_PARTITION=subscription partition
out=$(pgduet check --json); rc=$?
eq "$rc/$(field healthy)" 1/false "disabled subscriptions fail even though both endpoints respond"
case "$(field reasons)" in *subscription*) pass "subscription fault is actionable" ;; *) fail "missing subscription fault: $out" ;; esac
out=$(pgduet check --prometheus); rc=$?
case "$rc $out" in '1 '*'duet_healthy{tool="pgduet"} 0'*) pass "degraded probe still emits metrics" ;; *) fail "missing degraded sample" ;; esac
PGDUET_PARTITION=subscription heal
pgduet wait --timeout 30 && pgduet check && pass "check recovers after subscriptions resume" || fail "recovery"
finish
