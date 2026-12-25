#!/usr/bin/env bash
# 5. Deletes against inserts: no resurrection, and a later re-insert is allowed.
. "$(dirname "$0")/lib.sh"

pgduet ddl "CREATE TABLE t5 (id int PRIMARY KEY, v text)" 2>/dev/null
sa "INSERT INTO t5 SELECT g, 'init' FROM generate_series(1, 5) g" >/dev/null
converged "seed rows"

# (a) B inserts a key; A then inserts and deletes the same key. B's row is older
#     than A's delete, so it must not come back on A.
partition
sb "INSERT INTO t5 VALUES (100, 'B-early')" >/dev/null
sleep 0.1
sa "INSERT INTO t5 VALUES (100, 'A-mid'); DELETE FROM t5 WHERE id = 100" >/dev/null
heal
converged "(a) delete against an earlier insert from the other node"
both "SELECT count(*) FROM t5 WHERE id = 100" 0 "(a) the key stays deleted on both"
eq "$(conflicts_a public.t5 insert_dead)" 1 "(a) A discarded the stale insert and logged it"

# (b) Plain re-insert after a delete has replicated.
sa "DELETE FROM t5 WHERE id = 1" >/dev/null
converged "(b) delete"
sb "INSERT INTO t5 VALUES (1, 'reborn-on-B')" >/dev/null
converged "(b) re-insert on the other node"
both "SELECT v FROM t5 WHERE id = 1" "reborn-on-B" "(b) the re-inserted row exists on both"

# (c) The hole in the two-column design: A deletes and re-inserts a key while B,
#     apart, updates the old row at a LATER time. B's update belongs to the
#     deleted incarnation and must lose on both nodes.
partition
sa "DELETE FROM t5 WHERE id = 2; INSERT INTO t5 VALUES (2, 'A-new-incarnation')" >/dev/null
sleep 0.1
sb "UPDATE t5 SET v = 'B-stale-but-later' WHERE id = 2" >/dev/null
heal
converged "(c) re-insert on A against a later update of the old row on B"
both "SELECT v FROM t5 WHERE id = 2" "A-new-incarnation" "(c) the new incarnation won on both"
eq "$(conflicts_a public.t5 update_dead)" 1 "(c) A discarded the update of the dead incarnation"

# (d) A inserts and deletes a key; B, apart, inserts the same key later. B's row
#     was born after the delete and must survive on both.
partition
sa "INSERT INTO t5 VALUES (200, 'A-shortlived'); DELETE FROM t5 WHERE id = 200" >/dev/null
sleep 0.1
sb "INSERT INTO t5 VALUES (200, 'B-born-later')" >/dev/null
heal
converged "(d) delete against a later insert from the other node"
both "SELECT v FROM t5 WHERE id = 200" "B-born-later" "(d) the later-born row survives on both"

# (e) delete, insert, delete, insert of one key in a single transaction
sa "BEGIN; DELETE FROM t5 WHERE id = 3; INSERT INTO t5 VALUES (3, 'x1'); DELETE FROM t5 WHERE id = 3; INSERT INTO t5 VALUES (3, 'x2'); COMMIT" >/dev/null
converged "(e) delete and re-insert repeatedly in one transaction"
both "SELECT v FROM t5 WHERE id = 3" "x2" "(e) the last insert is what both hold"

# (f) both nodes delete and re-insert the same key while apart
partition
sa "DELETE FROM t5 WHERE id = 4; INSERT INTO t5 VALUES (4, 'A-again')" >/dev/null
sleep 0.1
sb "DELETE FROM t5 WHERE id = 4; INSERT INTO t5 VALUES (4, 'B-again')" >/dev/null
heal
converged "(f) both nodes delete and re-insert the same key"
both "SELECT v FROM t5 WHERE id = 4" "B-again" "(f) the later incarnation won on both"

# (g) a primary key of type timestamptz, written from sessions in different time zones
pgduet ddl "CREATE TABLE t5z (at timestamptz PRIMARY KEY, v text)" 2>/dev/null
partition
sb "SET TimeZone = 'America/New_York'; INSERT INTO t5z VALUES ('2026-01-01 00:00:00+00', 'B-early')" >/dev/null
sleep 0.1
sa "SET TimeZone = 'Asia/Seoul'; INSERT INTO t5z VALUES ('2026-01-01 09:00:00+09', 'A-mid'); DELETE FROM t5z" >/dev/null
heal
converged "(g) timestamptz key, sessions in different time zones"
both "SELECT count(*) FROM t5z" 0 "(g) the tombstone matched the key regardless of TimeZone"

# (h) purge
n="$(sa "SELECT count(*) FROM pgduet.tombstone")"
out="$(pgduet purge --tombstones '1 hour' 2>&1)"
eq "$(sa "SELECT count(*) FROM pgduet.tombstone")" "$n" "(h) purge keeps tombstones younger than the retention"
out="$(pgduet purge --tombstones '0 seconds' 2>&1)"
both "SELECT count(*) FROM pgduet.tombstone" 0 "(h) purge removes tombstones past the retention on both nodes"

# (i) Keys whose text form follows a session setting. The apply worker runs with
#     the server's defaults; the application's login has its own.
app="SET bytea_output = 'escape'; SET IntervalStyle = 'iso_8601'; SET TimeZone = 'Asia/Seoul'; SET DateStyle = 'SQL, DMY';"
pgduet ddl "CREATE DOMAIN utc_at AS timestamptz;
            CREATE TABLE t5b (k bytea PRIMARY KEY, v text);
            CREATE TABLE t5i (k interval PRIMARY KEY, v text);
            CREATE TABLE t5d (k utc_at PRIMARY KEY, v text)" 2>/dev/null
t5_rows() {
    printf '%s' "INSERT INTO t5b VALUES (decode('01ff', 'hex'), '$1'); INSERT INTO t5i VALUES ('1 day 02:00', '$1');
                 INSERT INTO t5d VALUES ('2026-01-01 00:00:00+00', '$1')"
}
sa "$app $(t5_rows old)" >/dev/null
converged "(i) seed rows"
partition
sa "$app DELETE FROM t5b; DELETE FROM t5i; DELETE FROM t5d" >/dev/null
sleep 0.1
sb "$app DELETE FROM t5b; DELETE FROM t5i; DELETE FROM t5d; $(t5_rows reborn)" >/dev/null
heal
converged "(i) bytea, interval and domain keys, sessions with their own output settings"
for t in t5b t5i t5d; do
    both "SELECT v FROM $t" reborn "(i) $t: the row inserted after the delete survives on both"
    eq "$(conflicts_b "public.$t" delete_stale)" 1 "(i) $t: B matched A's tombstone and logged the stale delete"
done
finish
