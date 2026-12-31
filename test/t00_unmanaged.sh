#!/usr/bin/env bash
# After t00_init. A table that a migration tool created on both nodes without
# pgduet is not replicated. status, check and verify have to say so.
. "$(dirname "$0")/lib.sh"

says() {  # says TEXT DESCRIPTION: $out contains the text
    case "$out" in *"$1"*) pass "$2" ;; *) fail "$2: $out" ;; esac
}
silent() {  # silent TEXT DESCRIPTION
    case "$out" in *"$1"*) fail "$2: $out" ;; *) pass "$2" ;; esac
}
names() { sa "SELECT (\$j\$$out\$j\$::jsonb -> '$1' -> 'unmanaged_tables') ? '$2'" 2>/dev/null; }

# t00_init left a table without a primary key on both nodes
out=$(pgduet verify 2>&1)
says "NOTE   public.nopk " "a table that init could not take is named"
sboth "DROP TABLE nopk"
out=$(pgduet verify --all-managed 2>&1); rc=$?
eq "$rc" 0 "verify --all-managed passes when every table is managed"
silent "not managed" "and names no table"
out=$(pgduet check 2>&1)
silent "not replicated" "check adds no line when every table is managed"

sboth "CREATE TABLE payments (id int PRIMARY KEY, amount int)"
sa "INSERT INTO payments VALUES (1, 100), (2, 200)" >/dev/null
sb "INSERT INTO payments VALUES (1, 999)" >/dev/null
pgduet wait --timeout 30 || fail "the pair did not catch up"
ne "$(sa 'SELECT string_agg(id || $$=$$ || amount, $$,$$) FROM payments')" "$(sb 'SELECT string_agg(id || $$=$$ || amount, $$,$$) FROM payments')" "the rows of the new table differ"

out=$(pgduet verify 2>&1); rc=$?
eq "$rc" 0 "verify keeps its exit status"
says "NOTE   public.payments  not managed (on both nodes): not replicated, not compared" "verify names the table"
out=$(pgduet verify --all-managed 2>&1); rc=$?
eq "$rc" 2 "verify --all-managed exits with status 2"
says "FAIL   public.payments " "and names the table"
out=$(pgduet verify --all-managed --allow-unmanaged public.payments 2>&1); rc=$?
eq "$rc" 0 "--allow-unmanaged accepts a table left out on purpose"
silent "public.payments" "and does not report it"
pgduet verify --all-managed --allow-unmanaged public.payment >/dev/null 2>&1
eq "$?" 2 "--allow-unmanaged takes the whole name, not a part of it"

out=$(pgduet status --no-probe 2>&1)
eq "$(grep -c 'unmanaged   1 table(s) are NOT replicated: public.payments$' <<< "$out")" 2 "status names the table on both nodes"
out=$(pgduet status --json --no-probe 2>/dev/null)
eq "$(names a public.payments)$(names b public.payments)" tt "status --json names it on both nodes"

out=$(pgduet check 2>&1); rc=$?
eq "$rc/$(grep -cx HEALTHY <<< "$out")" 0/1 "check stays healthy"
says "tables not replicated: a=1 b=1" "and counts the table for a person who reads it"
out=$(pgduet check --json 2>&1); rc=$?
eq "$rc" 0 "check --json stays healthy"
eq "$(sa "SELECT string_agg(k, ',' ORDER BY k) FROM jsonb_object_keys(\$j\$$out\$j\$::jsonb) k") $(sa "SELECT string_agg(k, ',' ORDER BY k) FROM jsonb_object_keys(\$j\$$out\$j\$::jsonb -> 'metrics') k")" \
    "healthy,metrics,nodes,reasons,schema,tool lag_bytes,retained_wal_bytes" "and keeps its fields"
if [ "$PGDUET_MODE" = docker ]; then
    sboth "CREATE ROLE unmanaged_probe NOLOGIN; GRANT USAGE ON SCHEMA pgduet TO unmanaged_probe;
           GRANT SELECT ON pgduet.node, pgduet.managed TO unmanaged_probe;"
    out=$(PGDUET_A_DSN="$PGDUET_A_DSN options='-c role=unmanaged_probe'" \
          PGDUET_B_DSN="$PGDUET_B_DSN options='-c role=unmanaged_probe'" pgduet check 2>&1)
    says "tables not replicated: a=1 b=1" "the monitoring role needs no further grant"
    sboth "DROP OWNED BY unmanaged_probe; DROP ROLE unmanaged_probe;"
fi

# What counts, and what does not. Names are data: one of these holds a line break,
# another a tab in its place. Both print the same, so they share one line.
tab=$'\t'
sboth 'CREATE TABLE "Odd|
FAKE" (id int); CREATE TABLE "Odd|'"$tab"'FAKE" (id int);
       CREATE TABLE parts (id int PRIMARY KEY) PARTITION BY RANGE (id);
       CREATE TABLE parts_1 PARTITION OF parts FOR VALUES FROM (0) TO (10);
       CREATE UNLOGGED TABLE scratch (id int PRIMARY KEY);
       CREATE TABLE ext_owned (id int PRIMARY KEY);
       ALTER EXTENSION plpgsql ADD TABLE ext_owned'
sb "CREATE TABLE b_only (id int PRIMARY KEY)" >/dev/null
out=$(pgduet verify 2>/dev/null); rc=$?
eq "$rc" 0 "verify still exits 0"
eq "$(grep '^NOTE' <<< "$out" | LC_ALL=C sort)" \
'NOTE   public."Odd|?FAKE"  not managed (on both nodes): not replicated, not compared
NOTE   public.b_only  not managed (exists on B only): not replicated, not compared
NOTE   public.parts  not managed (on both nodes): not replicated, not compared
NOTE   public.payments  not managed (on both nodes): not replicated, not compared' \
    "quoted names, partitioned tables and one-sided tables are named; partitions, unlogged tables and tables of an extension are not"
pgduet verify --all-managed --allow-unmanaged public.payments --allow-unmanaged public.parts --allow-unmanaged public.b_only \
    --allow-unmanaged 'public."Odd|?FAKE"' >/dev/null 2>&1
eq "$?" 0 "every printed name can be allowed"
sboth 'ALTER EXTENSION plpgsql DROP TABLE ext_owned; DROP TABLE ext_owned, scratch, parts, "Odd|
FAKE", "Odd|'"$tab"'FAKE"'
sb "DROP TABLE b_only" >/dev/null

# A name that the client encoding cannot hold is reported like any other.
sboth 'CREATE TABLE "주문" (id int)'
for cmd in verify "status --no-probe"; do
    # shellcheck disable=SC2086
    out=$(PGCLIENTENCODING=LATIN1 PGDUET_PSQL="${PGDUET_PSQL/ -e / -e PGCLIENTENCODING -e }" pgduet $cmd 2>/dev/null); rc=$?
    lines=2; [ "$cmd" != verify ] || lines=1
    eq "$rc/$(grep -c 'public."주문"' <<< "$out")" "0/$lines" "$cmd names a table that the client encoding cannot hold"
done
sboth 'DROP TABLE "주문"'

# Managed on one node only: the comparison reports it, once.
sa "SELECT pgduet.add_table('payments')" >/dev/null
out=$(pgduet verify --all-managed 2>/dev/null); rc=$?
eq "$rc/$(grep -c 'public.payments' <<< "$out")" 2/1 "a table that one node manages has a single line"
says "DIFF   public.payments  managed only on A" "which says where it is managed"
sa "SELECT pgduet.remove_table('payments', true)" >/dev/null

# The way out: equal rows, then add-table.
sb "DELETE FROM payments; INSERT INTO payments VALUES (1, 100), (2, 200)" >/dev/null
pgduet add-table payments 2>/dev/null
eq "$?" 0 "add-table takes the table over"
sa "INSERT INTO payments VALUES (3, 300)" >/dev/null
out=$(pgduet verify --wait 30 --all-managed 2>&1); rc=$?
eq "$rc" 0 "then every table is managed"
says "OK     public.payments  3 rows" "and its rows are compared"
both "SELECT amount FROM payments WHERE id = 3" 300 "and replicated"

# A long list must not fill the screen.
sboth "DO \$\$ BEGIN FOR i IN 10..34 LOOP EXECUTE format('CREATE TABLE many_%s (id int PRIMARY KEY)', i); END LOOP; END \$\$"
out=$(pgduet status --no-probe 2>&1)
says "25 table(s) are NOT replicated: public.many_10, " "status counts a long list"
says "public.many_19 and 15 more (status --json has every name)" "and shortens it"
out=$(pgduet status --json --no-probe 2>/dev/null)
eq "$(names a public.many_34)" t "status --json has the last name too"
sboth "DO \$\$ BEGIN FOR i IN 10..34 LOOP EXECUTE format('DROP TABLE many_%s', i); END LOOP; END \$\$"
pgduet ddl "DROP TABLE payments" 2>/dev/null || fail "drop the test table"
converged "after the table is gone"
finish
