#!/usr/bin/env bash
# 6. Sequences: node A hands out odd numbers, node B even ones, also for
#    sequences that already have values and for identity columns.
. "$(dirname "$0")/lib.sh"

pgduet ddl "CREATE TABLE t6 (id bigserial PRIMARY KEY, who int);
            CREATE TABLE t6i (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, who int)" 2>/dev/null
both "SELECT seqincrement FROM pg_sequence WHERE seqrelid = 't6_id_seq'::regclass" 2 "serial sequence steps by 2 on both"
both "SELECT seqincrement FROM pg_sequence WHERE seqrelid = 't6i_id_seq'::regclass" 2 "identity sequence steps by 2 on both"

script="INSERT INTO t6 (who) VALUES (:who); INSERT INTO t6i (who) VALUES (:who);"
put_script seq.sql <<EOF
$script
EOF
pgb a -n -f "$(script_path seq.sql)" -D who=1 -c 4 -j 2 -t 500 >/dev/null 2>&1 &
pa=$!
pgb b -n -f "$(script_path seq.sql)" -D who=2 -c 4 -j 2 -t 500 >/dev/null 2>&1 &
pb=$!
wait $pa; ra=$?; wait $pb; rb=$?
eq "$ra/$rb" "0/0" "2000 concurrent inserts on each node ran without error"
converged "concurrent inserts through sequences"
both "SELECT count(*) FROM t6" 4000 "serial table: 4000 rows, none lost to a duplicate id"
both "SELECT count(*) FROM t6i" 4000 "identity table: 4000 rows, none lost to a duplicate id"
both "SELECT count(*) FROM t6 WHERE (who = 1 AND id % 2 = 0) OR (who = 2 AND id % 2 = 1)" 0 "serial: A's ids are all odd, B's all even"
both "SELECT count(*) FROM t6i WHERE (who = 1 AND id % 2 = 0) OR (who = 2 AND id % 2 = 1)" 0 "identity: A's ids are all odd, B's all even"
both "SELECT count(*) FROM pgduet.conflict_log WHERE tbl IN ('public.t6', 'public.t6i')" 0 "no insert conflicts"

# A table that already has rows and a used sequence, brought in with add-table.
pgduet ddl --no-register "CREATE TABLE t6old (id serial PRIMARY KEY, who int);
                          INSERT INTO t6old (who) SELECT 0 FROM generate_series(1, 37)" 2>/dev/null
out="$(pgduet add-table t6old 2>&1)"; rc=$?
eq "$rc" 0 "add-table accepts a table with identical existing rows"
ia="$(sa "INSERT INTO t6old (who) VALUES (1) RETURNING id")"
ib="$(sb "INSERT INTO t6old (who) VALUES (2) RETURNING id")"
eq "$ia/$ib" "39/38" "after 37 existing rows A continues at 39 (odd) and B at 38 (even)"
converged "inserts into the table added later"
both "SELECT count(*) FROM t6old" 39 "39 rows on both"

# aligning twice must not move the numbers backwards or break the parity
sa "SELECT pgduet.sequence_align('t6old_id_seq')" >/dev/null
eq "$(sa "INSERT INTO t6old (who) VALUES (1) RETURNING id")" 41 "re-aligning is harmless (next odd id is 41)"
converged "after re-align"
finish
