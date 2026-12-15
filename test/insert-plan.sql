-- Exercise local INSERT and replica INSERT on two freshly analyzed rows.
-- Run only inside the disposable pgduet test database. The caller installs
-- the SQL and sets a node ID. Every change in this file is rolled back.
BEGIN;
SET LOCAL enable_seqscan = on;
SET LOCAL plan_cache_mode = force_generic_plan;
CREATE TABLE public.t04c_first (id int PRIMARY KEY, v text);
INSERT INTO public.t04c_first VALUES (1, 'first'), (2, 'second');
DO $test$
DECLARE
    side text := current_setting('probe.side');
    n int := coalesce(current_setting('probe.rows', true)::int, 512);
    scans bigint;
    reads bigint;
    started timestamptz;
BEGIN
    PERFORM pgduet.add_table('public.t04c_first');
    ANALYZE public.t04c_first;
    PERFORM set_config('session_replication_role', side, true);
    SELECT idx_scan, seq_tup_read INTO STRICT scans, reads
      FROM pg_stat_xact_user_tables WHERE relid = 'public.t04c_first'::regclass;
    started := clock_timestamp();
    INSERT INTO public.t04c_first (id, v, pgduet_ts, pgduet_born, pgduet_node)
    SELECT g, 'bulk', now(), now(), 2 FROM generate_series(3, n+2) g;
    SELECT idx_scan - scans, seq_tup_read - reads INTO STRICT scans, reads
      FROM pg_stat_xact_user_tables WHERE relid = 'public.t04c_first'::regclass;
    RAISE NOTICE 'role=% inserted=% elapsed_ms=% index_scans=% sequential_rows_read=%',
      side, n, round(extract(epoch FROM clock_timestamp() - started)*1000, 3), scans, reads;
    IF current_setting('enable_seqscan') <> 'on' OR reads > 0 OR scans < n THEN
        RAISE EXCEPTION 'expected an indexed lookup per insert (%)', side;
    END IF;
    IF (SELECT count(*) FROM public.t04c_first) <> n+2 THEN
        RAISE EXCEPTION 'some new keys are missing';
    END IF;
END $test$;
ROLLBACK;
