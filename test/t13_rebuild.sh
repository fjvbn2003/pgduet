#!/usr/bin/env bash
# 13. Rebuilding a node (README, "Rebuilding a node"): node B loses its database,
#     node A keeps working, then B is set up again from A with teardown + init.
#     Regression: teardown used to leave A's slot pgduet_sub behind (nobody
#     subscribed to it any more), so the next init refused to start and the slot
#     held WAL forever.
. "$(dirname "$0")/lib.sh"

# The slot name pgduet_sub is unique per server, not per database: take down the
# replication the earlier tests left in database app first (this test runs last).
use_db app
pgduet teardown --yes --purge >/dev/null 2>&1
reset_db rb
use_db rb
sa "CREATE TABLE rbt (id bigserial PRIMARY KEY, v text);
    INSERT INTO rbt (v) SELECT 'row' || g FROM generate_series(1, 500) g" >/dev/null
pgduet init --all --copy-schema >/dev/null 2>&1 || fail "init"
sb "UPDATE rbt SET v = 'from-b' WHERE id = 7" >/dev/null
converged "before node B is lost"

# node B loses everything. A can no longer reach the slot it used on B (its
# subscription is disabled, as an unreachable peer would leave it), and B's
# subscription goes away without telling A.
sa "ALTER SUBSCRIPTION pgduet_sub DISABLE" >/dev/null
sb "ALTER SUBSCRIPTION pgduet_sub DISABLE" >/dev/null
sb "ALTER SUBSCRIPTION pgduet_sub SET (slot_name = NONE)" >/dev/null
sb "DROP SUBSCRIPTION pgduet_sub" >/dev/null
_slot_idle() { [ "$(sb "SELECT count(*) FROM pg_replication_slots WHERE slot_name = 'pgduet_sub' AND active")" = 0 ]; }
wait_until 30 _slot_idle || note "B's slot stayed active"
sb "SELECT pg_drop_replication_slot('pgduet_sub')" >/dev/null
DB=postgres; sb "DROP DATABASE rb WITH (FORCE)" >/dev/null; sb "CREATE DATABASE rb" >/dev/null; use_db rb
eq "$(sb "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'")" 0 "B's database is empty again"
sa "INSERT INTO rbt (v) VALUES ('written while B was gone')" >/dev/null
eq "$(sa "SELECT count(*) FROM pg_replication_slots WHERE slot_name = 'pgduet_sub' AND NOT active")" 1 "A still holds the slot the lost B used"

# A different database may already use one of our object names. A missing
# registry is no proof that a similarly named publication belongs to us.
sb "CREATE PUBLICATION pgduet_pub" >/dev/null || fail "create unrelated publication"
out="$(pgduet teardown --yes --purge 2>&1)"; rc=$?
eq "$rc" 1 "teardown stops on an unrecognized publication"
eq "$(sa "SELECT count(*) FROM pg_subscription WHERE subname = 'pgduet_sub'")" 1 "A still has its subscription"
eq "$(sb "SELECT count(*) FROM pg_publication WHERE pubname = 'pgduet_pub'")" 1 "B keeps the unrelated publication"
sb "DROP PUBLICATION pgduet_pub" >/dev/null || fail "remove the fixture publication"

out="$(pgduet teardown --purge --dry-run </dev/null 2>&1)"; rc=$?
eq "$rc" 0 "preview accepts an empty replacement"
case "$out" in
    *"node b: pgduet is absent"*"node a: confirmed ID 1"*"no changes"*) pass "preview distinguishes a new B from the existing A" ;;
    *) fail "unexpected replacement preview: $out" ;;
esac
eq "$(sa "SELECT count(*) FROM pg_replication_slots WHERE slot_name = 'pgduet_sub'")" 1 "preview preserves the orphan slot"

out="$(pgduet teardown --yes --purge 2>&1)"; rc=$?
eq "$rc" 0 "teardown succeeds with one node empty"
case "$out" in *"dropped the leftover replication slot"*) pass "teardown reports the orphaned slot it dropped" ;; *) fail "teardown reports the orphaned slot: $out" ;; esac
eq "$(sa "SELECT count(*) FROM pg_replication_slots WHERE slot_name = 'pgduet_sub'")" 0 "no slot is left on A"
both "SELECT count(*) FROM pg_replication_slots WHERE slot_name = 'pgduet_sub'" 0 "no slot is left on either node"

out="$(pgduet init --all --copy-schema 2>&1)"; rc=$?
eq "$rc" 0 "init sets B up again from A"
[ "$rc" = 0 ] || printf '%s\n' "$out" | sed 's/^/        /'
both "SELECT count(*) FROM rbt" 501 "B has every row, including the one written while it was gone"
both "SELECT v FROM rbt WHERE id = 7" from-b "B's last change before it was lost had reached A and survives"
sb "UPDATE rbt SET v = 'after rebuild' WHERE id = 8" >/dev/null
sa "INSERT INTO rbt (v) VALUES ('a after rebuild')" >/dev/null
converged "after the rebuild, writes on both nodes"

pgduet teardown --yes --purge >/dev/null 2>&1
DB=postgres
sboth "DROP DATABASE rb WITH (FORCE)"
finish
