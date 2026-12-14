#!/usr/bin/env bash
# Exercise upgrade after t00_init in the disposable databases created by run.sh.
. "$(dirname "$0")/lib.sh"

probe="$(mktemp "${TMPDIR:-/tmp}/pgduet-upgrade.XXXXXXXX")" || exit 1
trap 'rm -f "$probe"' EXIT
marker="SELECT to_regclass('pgduet.upgrade_probe') IS NOT NULL"
if [[ $(sa "$marker") != f || $(sb "$marker") != f ]]; then
    fail "requires a fresh pair without an upgrade fixture"
    finish
    exit 1
fi

printf '%s\n' 'CREATE TABLE pgduet.upgrade_probe (id int);' > "$probe"
out="$(PGDUET_SQL_FILE="$probe" pgduet upgrade --dry-run 2>&1)"; rc=$?
eq "$rc" 0 "upgrade preview accepts the intended pair"
both "$marker" f "preview leaves both databases unchanged"
sboth "DROP TABLE IF EXISTS pgduet.upgrade_probe" >/dev/null 2>&1

out="$(PGDUET_B_DSN="$PGDUET_A_DSN" PGDUET_SQL_FILE="$probe" pgduet upgrade 2>&1)"; rc=$?
eq "$rc" 1 "preflight rejects two connections to A"
both "$marker" f "a wrong second endpoint fails before writing to the first"
sboth "DROP TABLE IF EXISTS pgduet.upgrade_probe" >/dev/null 2>&1

# Refresh fails after the SQL file has run. Both must roll back on A.
cat >> "$probe" <<'SQL'
CREATE OR REPLACE FUNCTION pgduet.refresh_table(p_rel regclass) RETURNS void
LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'fixture refresh refused'; END $$;
SQL
out="$(PGDUET_SQL_FILE="$probe" pgduet upgrade 2>&1)"; rc=$?
eq "$rc" 1 "refresh failure aborts the local upgrade"
case $out in
    *"fixture refresh refused"*) pass "the fixture failed during trigger regeneration" ;;
    *) fail "the fixture never reached regeneration" ;;
esac
both "$marker" f "a trigger refresh error rolls back the preceding schema changes"
sboth "DROP TABLE IF EXISTS pgduet.upgrade_probe" >/dev/null 2>&1

# Restore the known implementation even on older versions that left a broken refresh.
pgduet upgrade >/dev/null 2>&1
eq "$?" 0 "restore the normal refresh function before testing the second node"

# A committed, B failed. This is not a distributed transaction.
cat > "$probe" <<'SQL'
CREATE TABLE pgduet.upgrade_probe (id int);
DO $$ BEGIN
    IF pgduet.node_id() = 2 THEN RAISE EXCEPTION 'fixture cannot upgrade B'; END IF;
END $$;
SQL
out="$(PGDUET_SQL_FILE="$probe" pgduet upgrade 2>&1)"; rc=$?
eq "$rc" 3 "a failure on B after A commits returns 3"
eq "$(sa "$marker")/$(sb "$marker")" t/f "only the first upgrade committed"
sboth "DROP TABLE IF EXISTS pgduet.upgrade_probe" >/dev/null 2>&1
pgduet upgrade >/dev/null 2>&1
eq "$?" 0 "the complete installation can be reapplied"
both "SELECT to_regprocedure('pgduet._latest_tombstone(text,jsonb)') IS NOT NULL" t "both nodes have the key lookup"
converged "after the upgrade fixtures"
finish
