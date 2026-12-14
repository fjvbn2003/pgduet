#!/usr/bin/env bash
# Measure the replica DELETE trigger in a single throwaway server.
# Usage: test/tombstone-plan.sh [16|17|18|19] [rows]
# Does not start a subscription or connect to an existing database.
set -euo pipefail
cd "$(dirname "$0")/.."
major=${1-16}
rows=${2-9000}
if [[ $# -gt 2 || ! $major =~ ^1[6789]$ || ! $rows =~ ^[1-9][0-9]{2,4}$ ]]; then
    echo 'expected a major version (16-19) and 100 to 99999 rows' >&2
    exit 2
fi

pw=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
[[ $pw =~ ^[0-9a-f]{48}$ ]] || exit 1
cid=$(POSTGRES_PASSWORD=$pw docker run -d --network none --pull never --memory 800m \
    -e POSTGRES_PASSWORD "postgres:$major")
[[ $cid =~ ^[0-9a-f]{64}$ ]] || exit 1
trap 'docker rm -f -v "$cid" >/dev/null' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in {1..90}; do
    if docker exec "$cid" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1; then break; fi
    sleep 0.5
done
docker exec "$cid" pg_isready -h 127.0.0.1 -U postgres >/dev/null
docker inspect --format 'image={{.Image}}' "$cid"

# The tombstone table fits on one page at plan time, then grows in the
# same transaction as the deletes. Count rows read, independent of timing.
{
    cat sql/pgduet.sql
    echo
    cat <<'SQL'
SELECT version();
SELECT pgduet.set_node(1);
CREATE TABLE t04c_big(id int PRIMARY KEY, v text);
INSERT INTO t04c_big SELECT g, 'big' FROM generate_series(1, :rows) g;
SELECT pgduet.add_table('public.t04c_big');
INSERT INTO pgduet.tombstone
 SELECT 'public.t1', jsonb_build_object('id',g), clock_timestamp(), 1
 FROM generate_series(1,44) g;
ANALYZE pgduet.tombstone;
ANALYZE t04c_big;
SET statement_timeout = '90s';
SET session_replication_role = replica;
BEGIN;
SET LOCAL probe.rows = :'rows';
DO $test$
DECLARE
    started timestamptz := clock_timestamp();
    elapsed numeric;
    n int := current_setting('probe.rows')::int;
    scans bigint;
    reads bigint;
BEGIN
    FOR i IN 1..n LOOP
        INSERT INTO pgduet.tombstone VALUES
            ('public.t04c_big', jsonb_build_object('id',i), clock_timestamp(), 2);
        DELETE FROM t04c_big WHERE id = i;
    END LOOP;
    elapsed := round(extract(epoch FROM clock_timestamp() - started)*1000, 3);
    SELECT idx_scan, seq_tup_read INTO STRICT scans, reads
      FROM pg_stat_xact_user_tables WHERE relid = 'pgduet.tombstone'::regclass;
    RAISE NOTICE 'deleted=% elapsed_ms=% index_scans=% sequential_rows_read=%', n, elapsed, scans, reads;
    IF EXISTS(SELECT FROM t04c_big) OR (SELECT count(*) FROM pgduet.tombstone) <> 44 + n THEN
        RAISE EXCEPTION 'unexpected row counts';
    END IF;
    IF scans < n OR reads > 0 THEN
        RAISE EXCEPTION 'expected one indexed tombstone lookup per row';
    END IF;
END
$test$;
ROLLBACK;
SQL
} | docker exec -i "$cid" psql -XqAt -v ON_ERROR_STOP=1 -v rows="$rows" -U postgres
