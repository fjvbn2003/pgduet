#!/usr/bin/env bash
# 10. The edges of the design: what is refused, what is detected, what is only documented.
. "$(dirname "$0")/lib.sh"

expect_error() {  # expect_error NODE "SQL" "text expected in the error" DESCRIPTION
    local out
    if out="$($1 "$2" 2>&1)"; then
        fail "$4 (the statement succeeded)"
    else
        case "$out" in *"$3"*) pass "$4" ;; *) fail "$4 (error was: $out)" ;; esac
    fi
}

pgduet ddl "CREATE TABLE t10 (id int PRIMARY KEY, v text)" 2>/dev/null
sa "INSERT INTO t10 SELECT g, 'init' FROM generate_series(1, 5) g" >/dev/null
converged "seed rows"

# primary key change
expect_error sa "UPDATE t10 SET id = 50 WHERE id = 1" "changing the primary key" "an UPDATE that changes the primary key is refused"
sa "UPDATE t10 SET id = id, v = 'same-key' WHERE id = 1" >/dev/null && pass "an UPDATE that sets the key to the same value is allowed"

# TRUNCATE
expect_error sa "TRUNCATE t10" "TRUNCATE on managed table" "TRUNCATE is refused"
eq "$(sa "SELECT pubtruncate FROM pg_publication WHERE pubname = 'pgduet_pub'")" f "the publication does not publish TRUNCATE"

# the version columns cannot be forged by a writer
sa "INSERT INTO t10 (id, v, pgduet_ts, pgduet_node, pgduet_born) VALUES (60, 'forged', '2099-01-01', 2, '2099-01-01')" >/dev/null
eq "$(sa "SELECT pgduet_node || '/' || (pgduet_ts < now() + interval '1 minute') || '/' || (pgduet_born = pgduet_ts) FROM t10 WHERE id = 60")" "1/true/true" "INSERT: supplied pgduet_* values are overwritten"
sa "UPDATE t10 SET pgduet_ts = '2099-01-01', pgduet_node = 2, pgduet_born = '1999-01-01' WHERE id = 60" >/dev/null
eq "$(sa "SELECT pgduet_node || '/' || (pgduet_ts < now() + interval '1 minute') || '/' || (pgduet_born > now() - interval '1 hour') FROM t10 WHERE id = 60")" "1/true/true" "UPDATE: supplied pgduet_* values are overwritten"

# an ordinary role can write managed tables but cannot touch pgduet's own tables
sboth "DROP ROLE IF EXISTS app_rw"
sboth "CREATE ROLE app_rw"
sboth "GRANT SELECT, INSERT, UPDATE, DELETE ON t10 TO app_rw"
sa "SET ROLE app_rw; INSERT INTO t10 VALUES (70, 'by app_rw'); UPDATE t10 SET v = 'by app_rw 2' WHERE id = 70; DELETE FROM t10 WHERE id = 2" >/dev/null \
    && pass "a role with table privileges only can insert, update and delete" \
    || fail "a role with table privileges only can insert, update and delete"
expect_error sa "SET ROLE app_rw; INSERT INTO pgduet.tombstone VALUES ('public.t10', '{\"id\": 3}', now(), 1)" "permission denied" "that role cannot forge a tombstone"
expect_error sa "SET ROLE app_rw; SELECT pgduet.discard_key('t10', '{\"id\": 3}')" "permission denied" "that role cannot call pgduet functions"
converged "writes by an unprivileged role"
both "SELECT count(*) FROM t10 WHERE id = 2" 0 "its delete replicated (the tombstone was written on its behalf)"

# tables that cannot be managed
sboth "CREATE TABLE t10nopk (a int)"
out="$(pgduet add-table t10nopk 2>&1)"; rc=$?
eq "$rc" 1 "add-table refuses a table without a primary key"
case "$out" in *"no primary key"*) pass "and says why" ;; *) fail "and says why: $out" ;; esac
sboth "CREATE TABLE t10part (id int PRIMARY KEY, v text) PARTITION BY HASH (id)"
out="$(pgduet add-table t10part 2>&1)"; rc=$?
eq "$rc" 1 "add-table refuses a partitioned table"
sboth "CREATE TABLE t10arr (id int[] PRIMARY KEY)"
out="$(pgduet add-table t10arr 2>&1)"; rc=$?
eq "$rc" 1 "add-table refuses a key type it cannot handle (array)"

# a second UNIQUE constraint: no general answer, so it must at least be visible
out="$(pgduet ddl "CREATE TABLE t10u (id int PRIMARY KEY, email text UNIQUE)" 2>&1)"
case "$out" in *"unique or exclusion constraints besides the primary key"*) pass "registering a table with a second UNIQUE constraint warns" ;; *) fail "registering a table with a second UNIQUE constraint warns: $out" ;; esac
partition
sa "INSERT INTO t10u VALUES (1, 'x@example.org')" >/dev/null
sb "INSERT INTO t10u VALUES (2, 'x@example.org')" >/dev/null
heal
sleep 6
out="$(pgduet status --no-probe 2>&1)"
case "$out" in *"NOT RUNNING"*|*"apply worker has failed"*) pass "status shows that replication is stuck on the unique collision" ;; *) fail "status shows that replication is stuck: $out" ;; esac
pgduet verify >/dev/null 2>&1; eq "$?" 2 "verify reports the difference (exit status 2)"
# documented way out: delete the losing row where it was written, then discard it on the stuck node
sb "DELETE FROM t10u WHERE id = 2" >/dev/null
sa "SELECT pgduet.discard_key('t10u', '{\"id\": 2}')" >/dev/null
converged "after the documented manual resolution of the unique collision"
both "SELECT string_agg(id::text, ',') FROM t10u" 1 "the surviving row is on both nodes"

# foreign keys are not checked during apply: convergence holds, integrity may not
pgduet ddl "CREATE TABLE t10p (id int PRIMARY KEY, v text);
            CREATE TABLE t10c (id int PRIMARY KEY, pid int NOT NULL REFERENCES t10p ON DELETE CASCADE)" >/dev/null 2>&1
sa "INSERT INTO t10p VALUES (1, 'parent'), (2, 'parent'); INSERT INTO t10c VALUES (10, 1)" >/dev/null
converged "parent and child rows"
partition
sa "DELETE FROM t10p WHERE id = 1" >/dev/null                 # cascades to child 10 on A
sb "INSERT INTO t10c VALUES (11, 1)" >/dev/null               # B still sees the parent
heal
converged "parent deleted on A while B adds a child"
both "SELECT count(*) FROM t10c WHERE id = 10" 0 "the cascaded delete of the old child replicated"
both "SELECT count(*) FROM t10c WHERE id = 11" 1 "the new child exists on both nodes, without a parent"
out="$(pgduet verify --fk 2>&1)"; rc=$?
eq "$rc" 2 "verify --fk reports the orphan (exit status 2)"
case "$out" in *"1 orphan"*) pass "verify --fk names the constraint and the count" ;; *) fail "verify --fk output: $out" ;; esac
sa "DELETE FROM t10c WHERE id = 11" >/dev/null
converged "after removing the orphan"
finish
