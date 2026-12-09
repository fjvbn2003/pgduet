#!/usr/bin/env bash
# 4. One node deletes a row, the other updates it: the row is gone on both.
. "$(dirname "$0")/lib.sh"

pgduet ddl "CREATE TABLE t4 (id int PRIMARY KEY, v text)" 2>/dev/null
sa "INSERT INTO t4 SELECT g, 'init' FROM generate_series(1, 6) g" >/dev/null
converged "seed rows"
partition
sa "DELETE FROM t4 WHERE id = 1" >/dev/null       # delete first, update later
sleep 0.1
sb "UPDATE t4 SET v = 'B-after-delete' WHERE id = 1" >/dev/null
sb "UPDATE t4 SET v = 'B-before-delete' WHERE id = 2" >/dev/null   # update first, delete later
sleep 0.1
sa "DELETE FROM t4 WHERE id = 2" >/dev/null
sa "DELETE FROM t4 WHERE id = 3" >/dev/null       # both delete
sb "DELETE FROM t4 WHERE id = 3" >/dev/null
heal
converged "delete on one node, update on the other"
both "SELECT count(*) FROM t4 WHERE id IN (1, 2, 3)" 0 "rows 1, 2 and 3 are gone on both"
both "SELECT count(*) FROM t4" 3 "the untouched rows remain"
eq "$(conflicts_b public.t4 delete_over_update)" 1 "B logged the update that the delete overrode (row 1)"
eq "$(sb "SELECT lost_row->>'v' FROM pgduet.conflict_log WHERE tbl = 'public.t4' AND kind = 'delete_over_update'")" "B-after-delete" "the lost update can be read back from the log"
both "SELECT count(*) FROM pgduet.tombstone WHERE tbl = 'public.t4'" 4 "both nodes hold all four tombstones"
finish
