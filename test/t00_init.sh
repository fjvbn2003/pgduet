#!/usr/bin/env bash
# init: precheck, refusal of tables without a primary key, schema copy,
# initial data copy from the node that has data, sequence alignment.
. "$(dirname "$0")/lib.sh"

sa "CREATE TABLE acct (id bigserial PRIMARY KEY, owner text NOT NULL, balance numeric NOT NULL DEFAULT 0, note text);
    INSERT INTO acct (owner, balance) SELECT 'owner' || g, g FROM generate_series(1, 1000) g;
    CREATE TABLE nopk (a int, b text);
    INSERT INTO nopk VALUES (1, 'x');" >/dev/null

out="$(pgduet init --all --copy-schema 2>&1)"; rc=$?
eq "$rc" 1 "init --all refuses when a table has no primary key"
case "$out" in *public.nopk*) pass "the refusal names the table" ;; *) fail "the refusal names the table: $out" ;; esac
eq "$(sa "SELECT to_regnamespace('pgduet') IS NULL")" t "a refused init changed nothing on A"
eq "$(sb "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'")" 0 "a refused init changed nothing on B"

out="$(pgduet init --tables 'acct; DROP TABLE acct' 2>&1)"; rc=$?
eq "$rc" 1 "init rejects a table name that is not a plain identifier"

out="$(pgduet init --tables acct --copy-schema 2>&1)"; rc=$?
eq "$rc" 0 "init --tables acct --copy-schema succeeds"
[ "$rc" = 0 ] || printf '%s\n' "$out"
case "$out" in *"WARNING"*"origin"*) fail "initial copy raised the origin warning" ;; *) pass "initial copy did not raise the copy_data/origin warning" ;; esac

both "SELECT count(*) FROM acct" 1000 "the 1000 existing rows were copied to B"
both "SELECT count(*) FROM acct WHERE pgduet_node = 0" 1000 "pre-existing rows carry the base version (node 0)"
eq "$(sa "SELECT suborigin FROM pg_subscription WHERE subname = 'pgduet_sub'")" none "subscription on A uses origin = none"
eq "$(sb "SELECT suborigin FROM pg_subscription WHERE subname = 'pgduet_sub'")" none "subscription on B uses origin = none"
# a peer that vanishes mid-connect (machine reboot) must not stall replication
# for the kernel's TCP timeout (docs/scenarios.md, s2)
both "SELECT subconninfo ~ 'connect_timeout=' AND subconninfo ~ 'keepalives_idle=' FROM pg_subscription WHERE subname = 'pgduet_sub'" t "subscriptions connect with a timeout and TCP keepalives"
eq "$(sa "SELECT count(*) FROM pg_publication_tables WHERE pubname = 'pgduet_pub' AND tablename = 'nopk'")" 0 "the table without a key is not published"

ida="$(sa "INSERT INTO acct (owner) VALUES ('new-a') RETURNING id")"
idb="$(sb "INSERT INTO acct (owner) VALUES ('new-b') RETURNING id")"
eq "$((ida % 2))" 1 "node A hands out an odd id after existing data ($ida)"
eq "$((idb % 2))" 0 "node B hands out an even id after existing data ($idb)"
[ "$ida" -gt 1000 ] && [ "$idb" -gt 1000 ] && pass "new ids are above the copied ones" || fail "new ids are above the copied ones ($ida, $idb)"

sb "UPDATE acct SET balance = balance + 1 WHERE id = 10" >/dev/null
sa "UPDATE acct SET note = 'from a' WHERE id = 20" >/dev/null
converged "writes on both nodes after init"
both "SELECT balance::text || ',' || pgduet_node FROM acct WHERE id = 10" "11,2" "an update made on B reached A with B's stamp"
both "SELECT count(*) FROM acct" 1002 "row count after init writes"

out="$(pgduet init --tables acct 2>&1)"; rc=$?
eq "$rc" 1 "a second init is refused (already set up)"
finish
