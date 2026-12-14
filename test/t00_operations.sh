#!/usr/bin/env bash
# A bulk mismatch must still exit 2. Purge previews must leave both nodes untouched.
. "$(dirname "$0")/lib.sh"

PGDUET_PARTITION=subscription partition
sa "INSERT INTO acct(id, owner) SELECT -g, 'bulk' FROM generate_series(1,5000) AS g" >/dev/null
scratch=$(mktemp -d)
out=$(TMPDIR="$scratch" pgduet verify --diff 2>&1); rc=$?
eq "$rc" 2 "a large mismatch is a difference, even after the first 20 keys"
eq "$(printf '%s\n' "$out" | grep -c 'only or different on A:')" 20 "the diff is bounded"
rmdir "$scratch" 2>/dev/null && pass "no private row lists left behind" || fail "diff leaked temporary files"
PGDUET_PARTITION=subscription heal
pgduet wait --timeout 60 || fail "sync bulk insert"
sa "DELETE FROM acct WHERE id < 0" >/dev/null
pgduet wait --timeout 60 || fail "sync bulk delete"

sa "INSERT INTO pgduet.conflict_log(tbl,pk,kind,resolution) VALUES ('preview','{}','fixture','fixture')" >/dev/null
before=$(sa "SELECT count(*) FROM pgduet.heartbeat")
out=$(pgduet purge --tombstones '0 seconds' --conflicts '0 seconds' --dry-run 2>&1); rc=$?
eq "$rc" 0 "purge supports a read-only preview"
case "$out" in *"node a"*"5000 tombstone"*"1 conflict"*"node b"*"5000 tombstone"*) pass "preview covers both nodes" ;; *) fail "preview counts: $out" ;; esac
eq "$(sa "SELECT count(*) FROM pgduet.heartbeat")" "$before" "preview sends no heartbeat"
both "SELECT count(*) FROM pgduet.tombstone" 5000 "preview leaves tombstones intact"
pgduet purge --force --conflicts '-1 day' >/dev/null 2>&1; eq "$?" 1 "negative retention refused even with --force"
eq "$(sa "SELECT count(*) FROM pgduet.conflict_log WHERE tbl = 'preview'")" 1 "invalid retention cannot destroy the audit trail"
sa "SELECT pgduet.purge_conflicts('-1 hour')" >/dev/null 2>&1; ne "$?" 0 "the SQL function also refuses negative retention"
pgduet purge --tombstones '0 seconds' --conflicts '0 seconds' >/dev/null 2>&1 || fail "explicit zero retention"
both "SELECT count(*) FROM pgduet.tombstone" 0 "the real purge runs after catch-up"
finish
