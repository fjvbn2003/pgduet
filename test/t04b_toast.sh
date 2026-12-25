#!/usr/bin/env bash
# 4b. Large (TOASTed) values. Logical replication does not resend a TOASTed
#     column that an UPDATE left unchanged; the receiver keeps whatever it has.
#     If the receiver's value is from a write that lost the conflict, the
#     winner's value never arrives. The local trigger must make the winner
#     carry every column.
. "$(dirname "$0")/lib.sh"

pgduet ddl "CREATE TABLE t12 (id int PRIMARY KEY, small text, big text, doc jsonb, arr text[])" 2>/dev/null
# ~22 kB of hex digits: compressible only about 2:1, so it is stored out of line
big="(SELECT string_agg(md5(random()::text), '') FROM generate_series(1, 700))"
sa "INSERT INTO t12 SELECT g, 'init', $big, jsonb_build_object('blob', $big), ARRAY[$big, $big] FROM generate_series(1, 4) g" >/dev/null
converged "seed rows with large values"
eq "$(sa "SELECT pg_relation_size(reltoastrelid) > 0 FROM pg_class WHERE oid = 't12'::regclass")" t "the large values are stored out of line (TOAST)"

# (a) A rewrites the large column; B, later, changes only a small column
partition
sa "UPDATE t12 SET big = 'A-' || $big WHERE id = 1" >/dev/null
sa "UPDATE t12 SET doc = jsonb_build_object('blob', 'A-' || $big) WHERE id = 3" >/dev/null
sa "UPDATE t12 SET arr = ARRAY['A-' || $big] WHERE id = 4" >/dev/null
sleep 0.1
sb "UPDATE t12 SET small = 'B-later' WHERE id = 4" >/dev/null
sb "UPDATE t12 SET small = 'B-later' WHERE id = 1" >/dev/null
sb "UPDATE t12 SET small = 'B-later' WHERE id = 3" >/dev/null
# (b) B rewrites the large column; A, later, changes only a small column
sb "UPDATE t12 SET big = 'B-' || $big WHERE id = 2" >/dev/null
sleep 0.1
sa "UPDATE t12 SET small = 'A-later' WHERE id = 2" >/dev/null
heal
converged "large column changed on one node, small column later on the other"
both "SELECT small || '/' || left(big, 2) FROM t12 WHERE id = 1" "B-later/$(sb "SELECT left(big, 2) FROM t12 WHERE id = 1")" "(a) row 1 is B's whole row on both"
both "SELECT left(big, 2) = 'A-' FROM t12 WHERE id = 1" f "(a) A's large value lost along with the rest of A's row"
both "SELECT (doc->>'blob') LIKE 'A-%' FROM t12 WHERE id = 3" f "(a) the same for a jsonb column"
both "SELECT arr[1] LIKE 'A-%' FROM t12 WHERE id = 4" f "(a) the same for an array column"
both "SELECT small || '/' || (left(big, 2) = 'B-') FROM t12 WHERE id = 2" "A-later/false" "(b) row 2 is A's whole row on both"

# (c) without a conflict, updates of a small column still replicate normally
sa "UPDATE t12 SET small = 'plain' WHERE id = 4" >/dev/null
la="$(sa "SELECT pg_current_wal_lsn()")"
sa "UPDATE t12 SET small = 'plain2' WHERE id = 4" >/dev/null
note "WAL written by one update of a row carrying ~90 kB of large values (22 kB text, 22 kB jsonb, 45 kB array): $(sa "SELECT pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), '$la'))")"
converged "update of a small column without a conflict"
both "SELECT small FROM t12 WHERE id = 4" plain2 "(c) the plain updates arrived"

# (d) Array columns are rebuilt through their text form. That must work for a
#     type outside pg_catalog and must not depend on the session's settings.
pgduet ddl "CREATE TYPE mood AS ENUM ('ok', 'sad');
            CREATE TABLE t12a (id int PRIMARY KEY, n int, moods mood[], f4 float4[], f8 float8[], days date[])" 2>/dev/null
sa "INSERT INTO t12a SELECT 1, 0, array_agg(CASE WHEN random() < 0.5 THEN 'ok' ELSE 'sad' END::mood), array_agg(random()::float4),
           array_agg(random()), array_agg(date '2026-01-02' + (random() * 9000)::int) FROM generate_series(1, 3000);
    CREATE TABLE t12a_before AS SELECT * FROM t12a" >/dev/null
sa "UPDATE t12a SET moods = moods || 'ok'::mood" >/dev/null 2>&1; eq "$?" 0 "(d) a large array of an enum can be updated"
sa "SET extra_float_digits = 0; SET DateStyle = 'SQL, YMD'; UPDATE t12a SET n = 1" >/dev/null 2>&1
eq "$?" 0 "(d) a session with another DateStyle can update a row with a large date array"
eq "$(sa "SELECT t.n = 1 AND t.f4 = b.f4 AND t.f8 = b.f8 AND t.days = b.days FROM t12a t, t12a_before b")" t \
    "(d) updating another column leaves float and date arrays exactly as they were"
sa "DROP TABLE t12a_before" >/dev/null
converged "large arrays"
finish
