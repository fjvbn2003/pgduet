-- pgduet: two-node active-active PostgreSQL on built-in logical replication.
-- Pure SQL / PL/pgSQL. Idempotent: safe to run again to upgrade.
--
-- Vocabulary
--   version      (pgduet_ts, pgduet_node), compared lexicographically
--   incarnation  one life of a primary key, from INSERT to DELETE;
--                identified by pgduet_born (timestamp of the INSERT)
--   tombstone    record of a DELETE; it kills every incarnation of that key
--                born at or before the tombstone timestamp
--
-- See docs/design.md for why each piece exists.

-- PostgreSQL 16 or later. Older servers have no "origin = none" for
-- subscriptions, so a change applied from the peer would be sent back to it
-- (docs/versions.md). Refuse before creating anything; the CLI runs this file in
-- one transaction, and by hand it should be run with ON_ERROR_STOP.
DO $$
BEGIN
    IF current_setting('server_version_num')::int < 160000 THEN
        RAISE EXCEPTION 'pgduet: PostgreSQL % is not supported; version 16 or later is required', current_setting('server_version')
            USING ERRCODE = 'feature_not_supported',
                  HINT = 'Subscriptions have no "origin = none" before PostgreSQL 16, so the two nodes would send each other''s changes back. See docs/versions.md.';
    END IF;
END $$;

CREATE SCHEMA IF NOT EXISTS pgduet;
REVOKE ALL ON SCHEMA pgduet FROM PUBLIC;

CREATE OR REPLACE FUNCTION pgduet.version() RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT '0.1.0'::text $$;

-- The clock every local write is stamped with. Tests replace this function to
-- simulate a node whose clock is wrong; production should leave it alone.
CREATE OR REPLACE FUNCTION pgduet.now() RETURNS timestamptz
LANGUAGE sql VOLATILE AS $$ SELECT clock_timestamp() $$;

CREATE TABLE IF NOT EXISTS pgduet.node (
    singleton    boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    node_id      smallint NOT NULL CHECK (node_id IN (1, 2)),
    installed_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS pgduet.managed (
    rel      regclass PRIMARY KEY,
    added_at timestamptz NOT NULL DEFAULT now()
);

-- Append-only and insert-only on the wire, so two nodes deleting the same key
-- can never collide here. Each node purges its own copy.
CREATE TABLE IF NOT EXISTS pgduet.tombstone (
    tbl  text        NOT NULL,
    pk   jsonb       NOT NULL,
    ts   timestamptz NOT NULL,
    node smallint    NOT NULL
);
CREATE INDEX IF NOT EXISTS tombstone_key_idx ON pgduet.tombstone (tbl, pk, ts);
CREATE INDEX IF NOT EXISTS tombstone_ts_idx  ON pgduet.tombstone (ts);

-- A plan cached while this table fits on one page can rescan the growing
-- table for every row in a single large transaction. Prefer the key index
-- only for this lookup. Keep a fresh snapshot after any row-lock wait.
CREATE OR REPLACE FUNCTION pgduet._latest_tombstone(p_tbl text, p_pk jsonb)
RETURNS timestamptz
LANGUAGE plpgsql VOLATILE STRICT
SET search_path = pg_catalog, pg_temp
SET enable_seqscan = off
AS $fn$
DECLARE
    latest timestamptz;
BEGIN
    SELECT t.ts INTO latest
    FROM pgduet.tombstone t
    WHERE t.tbl = p_tbl AND t.pk = p_pk
    ORDER BY t.ts DESC LIMIT 1;
    RETURN latest;
END $fn$;
REVOKE ALL ON FUNCTION pgduet._latest_tombstone(text, jsonb) FROM PUBLIC;

-- 7.13 used a per-key advisory lock held to commit here. A transaction that
-- inserts or deletes many rows took one lock per row and ran out of shared
-- lock memory ("out of shared memory" at 100,000 rows), so the lock is gone;
-- the race is now closed with a row lock and a check after the insert (see
-- refresh_table). Removed from installations that had it:
DO $$
BEGIN
    IF to_regprocedure('pgduet._tombstone_apply()') IS NOT NULL THEN
        DROP TRIGGER IF EXISTS pgduet_tombstone_apply ON pgduet.tombstone;
        DROP FUNCTION pgduet._tombstone_apply();
    END IF;
    IF to_regprocedure('pgduet._key_lock(text, jsonb)') IS NOT NULL THEN
        DROP FUNCTION pgduet._key_lock(text, jsonb);
    END IF;
END $$;

-- Local only (never published). lost_row keeps the row image that did not
-- survive, so a discarded write can be recovered by hand.
CREATE TABLE IF NOT EXISTS pgduet.conflict_log (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    at          timestamptz NOT NULL DEFAULT clock_timestamp(),
    tbl         text        NOT NULL,
    pk          jsonb       NOT NULL,
    kind        text        NOT NULL,
    resolution  text        NOT NULL,
    local_ts    timestamptz,
    local_node  smallint,
    remote_ts   timestamptz,
    remote_node smallint,
    tomb_ts     timestamptz,
    lost_row    jsonb
);
CREATE INDEX IF NOT EXISTS conflict_log_at_idx ON pgduet.conflict_log (at);

-- Insert-only heartbeat. recv is deliberately left out of the publication
-- column list, so the receiving node fills it with its own clock on apply.
CREATE SEQUENCE IF NOT EXISTS pgduet.heartbeat_seq;
CREATE TABLE IF NOT EXISTS pgduet.heartbeat (
    node smallint    NOT NULL,
    seq  bigint      NOT NULL,
    ts   timestamptz NOT NULL,
    recv timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX IF NOT EXISTS heartbeat_idx ON pgduet.heartbeat (node, seq);

------------------------------------------------------------------------------
-- node identity
------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pgduet.node_id() RETURNS smallint
LANGUAGE plpgsql STABLE AS $$
DECLARE n smallint;
BEGIN
    SELECT node_id INTO n FROM pgduet.node;
    IF n IS NULL THEN
        RAISE EXCEPTION 'pgduet: node id is not set; run pgduet.set_node(1) or pgduet.set_node(2)';
    END IF;
    RETURN n;
END $$;

CREATE OR REPLACE FUNCTION pgduet.set_node(p_node integer) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE cur smallint; r record;
BEGIN
    IF p_node NOT IN (1, 2) THEN
        RAISE EXCEPTION 'pgduet: node id must be 1 or 2, got %', p_node;
    END IF;
    SELECT node_id INTO cur FROM pgduet.node;
    IF cur IS NULL THEN
        INSERT INTO pgduet.node (node_id) VALUES (p_node);
    ELSIF cur <> p_node THEN
        IF EXISTS (SELECT 1 FROM pg_subscription WHERE subname = 'pgduet_sub'
                   AND subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())) THEN
            RAISE EXCEPTION 'pgduet: cannot change node id from % to % while replication is set up', cur, p_node;
        END IF;
        UPDATE pgduet.node SET node_id = p_node;
        -- the node id is baked into the generated trigger functions
        PERFORM pgduet.forget_dropped();
        FOR r IN SELECT rel FROM pgduet.managed LOOP
            PERFORM pgduet.refresh_table(r.rel);
        END LOOP;
    END IF;
END $$;

------------------------------------------------------------------------------
-- TRUNCATE guard
------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pgduet.no_truncate() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'pgduet: TRUNCATE on managed table % is not supported', TG_TABLE_SCHEMA || '.' || TG_TABLE_NAME
        USING ERRCODE = 'feature_not_supported',
              HINT = 'TRUNCATE leaves no tombstones, so rows written concurrently on the other node would survive on one side only. Use DELETE.';
END $$;

------------------------------------------------------------------------------
-- per-table code generation
------------------------------------------------------------------------------
-- Returns the primary key columns in index order together with the SQL
-- expression used to put each one into the tombstone key.
CREATE OR REPLACE FUNCTION pgduet._pk_columns(p_rel regclass)
RETURNS TABLE (ord integer, attname name, typ oid)
LANGUAGE sql STABLE AS $$
    SELECT k.ord::integer, a.attname, a.atttypid
    FROM pg_index i
    CROSS JOIN LATERAL unnest(i.indkey::smallint[]) WITH ORDINALITY AS k(attnum, ord)
    JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
    WHERE i.indrelid = p_rel AND i.indisprimary AND k.ord <= i.indnkeyatts
    ORDER BY k.ord
$$;

CREATE OR REPLACE FUNCTION pgduet._key_expr(p_rel regclass, p_alias text) RETURNS text
LANGUAGE sql STABLE AS $$
    -- timestamptz is rendered in UTC so the key does not depend on the
    -- session's TimeZone (the apply worker and a client may differ). Other
    -- types rely on the output settings pinned on the generated functions.
    SELECT 'jsonb_build_object(' || string_agg(
               format('%L, %s', attname,
                      CASE WHEN typ = 'timestamptz'::regtype
                           THEN format('(%s.%I AT TIME ZONE ''UTC'')', p_alias, attname)
                           ELSE format('%s.%I', p_alias, attname) END),
               ', ' ORDER BY ord) || ')'
    FROM pgduet._pk_columns(p_rel)
$$;

-- search_path is pinned so that format_type() below names a type outside
-- pg_catalog with its schema: the generated code runs with this same path.
CREATE OR REPLACE FUNCTION pgduet.refresh_table(p_rel regclass) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    v_oid    oid := p_rel::oid;
    v_node   smallint := pgduet.node_id();
    v_qname  text;
    v_keynew text := pgduet._key_expr(p_rel, 'NEW');
    v_keyold text := pgduet._key_expr(p_rel, 'OLD');
    v_match  text;
    v_pknew  text;
    v_pkold  text;
    v_detoast text;
    v_lfn    text := format('pgduet.%I', 'l_' || p_rel::oid);
    v_afn    text := format('pgduet.%I', 'a_' || p_rel::oid);
    v_xfn    text := format('pgduet.%I', 'x_' || p_rel::oid);
    -- Tombstone keys, row images and the text form of large arrays must not
    -- depend on the session: a client and the apply worker may differ. The
    -- same list as VERIFY_SET in bin/pgduet.
    v_output constant text := $set$SET TimeZone = 'UTC'
SET DateStyle = 'ISO, YMD'
SET IntervalStyle = 'postgres'
SET extra_float_digits = 3
SET bytea_output = 'hex'$set$;
BEGIN
    SELECT format('%I.%I', n.nspname, c.relname) INTO v_qname
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = v_oid;

    SELECT string_agg(format('t.%I = NEW.%I', attname, attname), ' AND ' ORDER BY ord),
           string_agg(format('NEW.%I', attname), ', ' ORDER BY ord),
           string_agg(format('OLD.%I', attname), ', ' ORDER BY ord)
      INTO v_match, v_pknew, v_pkold
    FROM pgduet._pk_columns(p_rel);
    IF v_match IS NULL THEN
        RAISE EXCEPTION 'pgduet: table % has no primary key', v_qname;
    END IF;

    -- Logical replication does not resend an out-of-line (TOASTed) value that
    -- an UPDATE left unchanged; the receiver keeps its own copy. When the
    -- receiver's copy came from a write that lost a conflict, the winner's
    -- value would never arrive and the nodes would differ for good. So every
    -- local UPDATE replaces a large value by a detached copy of itself,
    -- which makes PostgreSQL store (and log) it again. Cost: a large value is
    -- rewritten on every update of its row.
    -- The copy: building a one-element array detoasts the element, for any
    -- type. A cast is not enough (text::text is a no-op that keeps the TOAST
    -- pointer). Array columns would nest, so they go through their text form.
    SELECT string_agg(format(CASE WHEN t.typsubscript = 'array_subscript_handler'::regproc
                                  THEN 'IF pg_column_size(NEW.%1$I) > 1800 THEN NEW.%1$I := NEW.%1$I::text::%2$s; END IF;'
                                  ELSE 'IF pg_column_size(NEW.%1$I) > 1800 THEN NEW.%1$I := (ARRAY[NEW.%1$I])[1]; END IF;' END,
                             a.attname, format_type(a.atttypid, a.atttypmod)), E'\n        ' ORDER BY a.attnum)
      INTO v_detoast
    FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid
    WHERE a.attrelid = p_rel AND a.attnum > 0 AND NOT a.attisdropped
      AND a.attlen = -1 AND a.attstorage IN ('x', 'e')
      AND a.attname NOT IN (SELECT attname FROM pgduet._pk_columns(p_rel));

    -- All three triggers look up a single complete primary key. The
    -- FOR KEY SHARE and FOR UPDATE plans can otherwise keep scanning the
    -- whole table for every new key in the first large INSERT after ANALYZE
    -- saw only a few rows. Prefer the index while the trigger runs, leaving
    -- the caller's settings, row locks and visibility rules intact.

    -- Local writes (fires in the default "origin" role only, so never during
    -- replication apply). SECURITY DEFINER because ordinary writers must not
    -- be able to forge tombstones; search_path is pinned for the same reason.
    EXECUTE format($gen$
CREATE OR REPLACE FUNCTION %1$s() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
SET enable_seqscan = off
%11$s
AS $body$
DECLARE
    n   timestamptz := pgduet.now();
    tts timestamptz;
BEGIN
    IF TG_OP = 'INSERT' THEN
        -- a new incarnation must outlive every tombstone this node knows of,
        -- even if the local clock is behind the node that deleted the key.
        -- If another session is deleting the row that holds this key right
        -- now, wait for it first (a row lock, which costs no shared memory),
        -- so its tombstone is visible below; a live row stays locked against
        -- deletion until this transaction ends, and the insert then meets it
        -- in the unique index as usual (7.13)
        PERFORM 1 FROM %9$s t WHERE %10$s FOR KEY SHARE;
        n := pgduet.now();
        tts := pgduet._latest_tombstone(%2$L, %3$s);
        IF tts IS NOT NULL AND n <= tts THEN
            n := tts + interval '1 microsecond';
        END IF;
        NEW.pgduet_born := n;
    ELSIF TG_OP = 'UPDATE' THEN
        IF (%5$s) IS DISTINCT FROM (%6$s) THEN
            RAISE EXCEPTION 'pgduet: changing the primary key of a row in managed table %% is not supported', %2$L
                USING ERRCODE = 'feature_not_supported',
                      HINT = 'DELETE the row and INSERT it under the new key.';
        END IF;
        IF n <= OLD.pgduet_ts THEN
            n := OLD.pgduet_ts + interval '1 microsecond';
        END IF;
        NEW.pgduet_born := OLD.pgduet_born;
        %8$s
    ELSE
        IF n <= OLD.pgduet_ts THEN
            n := OLD.pgduet_ts + interval '1 microsecond';
        END IF;
        INSERT INTO pgduet.tombstone (tbl, pk, ts, node) VALUES (%2$L, %4$s, n, %7$s);
        RETURN OLD;
    END IF;
    NEW.pgduet_ts := n;
    NEW.pgduet_node := %7$s;
    RETURN NEW;
END $body$
$gen$, v_lfn, v_qname, v_keynew, v_keyold, v_pknew, v_pkold, v_node, coalesce(v_detoast, ''), v_qname, v_match, v_output);

    -- After a local insert has passed the unique index (7.13). The row lock
    -- above cannot see a row that was inserted and deleted by replication
    -- while this insert was on its way to the index; that delete's tombstone
    -- may then be newer than this row's birth. The peer drops such an insert
    -- ("insert_dead"), so this node must drop it too. By now every delete
    -- that could matter has committed: one that came earlier made this insert
    -- wait in the unique index, one that comes later waits for this
    -- transaction and is resolved by the apply trigger.
    EXECUTE format($gen$
CREATE OR REPLACE FUNCTION %1$s() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
SET enable_seqscan = off
%6$s
AS $body$
DECLARE
    tts timestamptz;
BEGIN
    tts := pgduet._latest_tombstone(%2$L, %3$s);
    IF tts IS NOT NULL AND NEW.pgduet_born <= tts THEN
        INSERT INTO pgduet.conflict_log (tbl, pk, kind, resolution, local_ts, local_node, tomb_ts, lost_row)
        VALUES (%2$L, %3$s, 'insert_dead', 'discarded_local', NEW.pgduet_ts, NEW.pgduet_node, tts, to_jsonb(NEW));
        DELETE FROM %4$s t WHERE %5$s;
    END IF;
    RETURN NULL;
END $body$
$gen$, v_xfn, v_qname, v_keynew, v_qname, v_match, v_output);

    -- Replication apply (ENABLE REPLICA: fires only in the apply worker).
    EXECUTE format($gen$
CREATE OR REPLACE FUNCTION %1$s() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
SET enable_seqscan = off
%7$s
AS $body$
DECLARE
    o     %2$s%%ROWTYPE;
    had   boolean;
    tts   timestamptz;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF NEW.pgduet_born IS DISTINCT FROM OLD.pgduet_born THEN
            -- the change belongs to another incarnation than the one stored
            -- here; it is void if that incarnation has been deleted
            tts := pgduet._latest_tombstone(%3$L, %4$s);
            IF tts IS NOT NULL AND NEW.pgduet_born <= tts THEN
                INSERT INTO pgduet.conflict_log (tbl, pk, kind, resolution, local_ts, local_node, remote_ts, remote_node, tomb_ts, lost_row)
                VALUES (%3$L, %4$s, 'update_dead', 'kept_local', OLD.pgduet_ts, OLD.pgduet_node, NEW.pgduet_ts, NEW.pgduet_node, tts, to_jsonb(NEW));
                RETURN NULL;
            END IF;
        END IF;
        IF (NEW.pgduet_ts, NEW.pgduet_node) <= (OLD.pgduet_ts, OLD.pgduet_node) THEN
            IF (NEW.pgduet_ts, NEW.pgduet_node) < (OLD.pgduet_ts, OLD.pgduet_node) THEN
                INSERT INTO pgduet.conflict_log (tbl, pk, kind, resolution, local_ts, local_node, remote_ts, remote_node, lost_row)
                VALUES (%3$L, %4$s, 'update_stale', 'kept_local', OLD.pgduet_ts, OLD.pgduet_node, NEW.pgduet_ts, NEW.pgduet_node, to_jsonb(NEW));
            END IF;
            RETURN NULL;
        END IF;
        RETURN NEW;

    ELSIF TG_OP = 'INSERT' THEN
        -- lock first: if a local session is deleting this row right now we
        -- wait, and only then read the tombstones with a fresh snapshot
        SELECT * INTO o FROM %2$s t WHERE %6$s FOR UPDATE;
        had := FOUND;
        tts := pgduet._latest_tombstone(%3$L, %4$s);
        IF tts IS NOT NULL AND NEW.pgduet_born <= tts THEN
            INSERT INTO pgduet.conflict_log (tbl, pk, kind, resolution, remote_ts, remote_node, tomb_ts, lost_row)
            VALUES (%3$L, %4$s, 'insert_dead', 'discarded_remote', NEW.pgduet_ts, NEW.pgduet_node, tts, to_jsonb(NEW));
            RETURN NULL;
        END IF;
        IF NOT had THEN
            RETURN NEW;
        END IF;
        IF (NEW.pgduet_ts, NEW.pgduet_node) > (o.pgduet_ts, o.pgduet_node) THEN
            -- remote wins: remove the local row and let the insert proceed,
            -- which carries every column without a generated column list
            PERFORM set_config('pgduet.bypass', '1', true);
            DELETE FROM %2$s t WHERE %6$s;
            PERFORM set_config('pgduet.bypass', '', true);
            INSERT INTO pgduet.conflict_log (tbl, pk, kind, resolution, local_ts, local_node, remote_ts, remote_node, lost_row)
            VALUES (%3$L, %4$s, 'insert_exists', 'applied_remote', o.pgduet_ts, o.pgduet_node, NEW.pgduet_ts, NEW.pgduet_node, to_jsonb(o));
            RETURN NEW;
        ELSIF (NEW.pgduet_ts, NEW.pgduet_node) < (o.pgduet_ts, o.pgduet_node) THEN
            INSERT INTO pgduet.conflict_log (tbl, pk, kind, resolution, local_ts, local_node, remote_ts, remote_node, lost_row)
            VALUES (%3$L, %4$s, 'insert_exists', 'kept_local', o.pgduet_ts, o.pgduet_node, NEW.pgduet_ts, NEW.pgduet_node, to_jsonb(NEW));
        END IF;
        -- equal versions: the same row arrived twice (initial copy overlap)
        RETURN NULL;

    ELSE
        IF current_setting('pgduet.bypass', true) = '1' THEN
            RETURN OLD;
        END IF;
        tts := pgduet._latest_tombstone(%3$L, %5$s);
        IF tts IS NOT NULL AND OLD.pgduet_born > tts THEN
            -- the delete was aimed at an earlier incarnation of this key
            INSERT INTO pgduet.conflict_log (tbl, pk, kind, resolution, local_ts, local_node, tomb_ts)
            VALUES (%3$L, %5$s, 'delete_stale', 'kept_local', OLD.pgduet_ts, OLD.pgduet_node, tts);
            RETURN NULL;
        END IF;
        IF tts IS NOT NULL AND OLD.pgduet_ts > tts THEN
            -- delete wins over an update it never saw: the update is lost
            INSERT INTO pgduet.conflict_log (tbl, pk, kind, resolution, local_ts, local_node, tomb_ts, lost_row)
            VALUES (%3$L, %5$s, 'delete_over_update', 'applied_remote', OLD.pgduet_ts, OLD.pgduet_node, tts, to_jsonb(OLD));
        END IF;
        RETURN OLD;
    END IF;
END $body$
$gen$, v_afn, v_qname, v_qname, v_keynew, v_keyold, v_match, v_output);

    EXECUTE format('REVOKE ALL ON FUNCTION %s() FROM PUBLIC', v_lfn);
    EXECUTE format('REVOKE ALL ON FUNCTION %s() FROM PUBLIC', v_afn);
    EXECUTE format('REVOKE ALL ON FUNCTION %s() FROM PUBLIC', v_xfn);

    -- "zzz" so these run after any user BEFORE trigger: the stamps are final
    -- and a tombstone is written only for a delete nobody cancelled.
    EXECUTE format('CREATE OR REPLACE TRIGGER zzz_pgduet_local BEFORE INSERT OR UPDATE OR DELETE ON %s FOR EACH ROW EXECUTE FUNCTION %s()', v_qname, v_lfn);
    EXECUTE format('CREATE OR REPLACE TRIGGER zzz_pgduet_apply BEFORE INSERT OR UPDATE OR DELETE ON %s FOR EACH ROW EXECUTE FUNCTION %s()', v_qname, v_afn);
    EXECUTE format('ALTER TABLE %s ENABLE REPLICA TRIGGER zzz_pgduet_apply', v_qname);
    -- an AFTER trigger in the default role: local inserts only, never the apply worker
    EXECUTE format('CREATE OR REPLACE TRIGGER zzz_pgduet_born_check AFTER INSERT ON %s FOR EACH ROW EXECUTE FUNCTION %s()', v_qname, v_xfn);
    EXECUTE format('CREATE OR REPLACE TRIGGER pgduet_no_truncate BEFORE TRUNCATE ON %s FOR EACH STATEMENT EXECUTE FUNCTION pgduet.no_truncate()', v_qname);
END $fn$;

------------------------------------------------------------------------------
-- table registration
------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pgduet.add_table(p_rel regclass) RETURNS void
LANGUAGE plpgsql AS $fn$
DECLARE
    v_oid   oid := p_rel::oid;
    c       record;
    r       record;
    v_qname text;
    v_base  oid;
    v_t     record;
    v_list  text;
BEGIN
    PERFORM pgduet.node_id();
    SELECT cl.relkind, cl.relpersistence, cl.relispartition, cl.relreplident, n.nspname, cl.relname
      INTO c
    FROM pg_class cl JOIN pg_namespace n ON n.oid = cl.relnamespace WHERE cl.oid = v_oid;
    v_qname := format('%I.%I', c.nspname, c.relname);

    IF c.nspname IN ('pg_catalog', 'information_schema', 'pgduet') OR c.nspname LIKE 'pg\_%' THEN
        RAISE EXCEPTION 'pgduet: % is not a user table', v_qname;
    END IF;
    IF c.relkind <> 'r' OR c.relispartition THEN
        RAISE EXCEPTION 'pgduet: % is not a plain table (partitioned tables, partitions, views and foreign tables are not supported)', v_qname
            USING ERRCODE = 'feature_not_supported';
    END IF;
    IF c.relpersistence <> 'p' THEN
        RAISE EXCEPTION 'pgduet: % is unlogged or temporary and cannot be replicated', v_qname
            USING ERRCODE = 'feature_not_supported';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_inherits WHERE inhrelid = v_oid OR inhparent = v_oid) THEN
        RAISE EXCEPTION 'pgduet: % takes part in table inheritance, which is not supported', v_qname
            USING ERRCODE = 'feature_not_supported';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_index WHERE indrelid = v_oid AND indisprimary) THEN
        RAISE EXCEPTION 'pgduet: table % has no primary key', v_qname
            USING ERRCODE = 'invalid_table_definition',
                  HINT = 'Conflict handling is keyed on the primary key. Add one, then register the table.';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = v_oid AND contype = 'p' AND condeferrable) THEN
        RAISE EXCEPTION 'pgduet: the primary key of % is DEFERRABLE and cannot serve as replica identity', v_qname
            USING ERRCODE = 'feature_not_supported';
    END IF;
    IF c.relreplident <> 'd' THEN
        RAISE EXCEPTION 'pgduet: % must use REPLICA IDENTITY DEFAULT (the primary key)', v_qname
            USING ERRCODE = 'feature_not_supported';
    END IF;

    -- Key columns travel as jsonb and are compared inside functions whose
    -- search_path is pinned to pg_catalog, so their types must be built in.
    FOR r IN SELECT attname, typ FROM pgduet._pk_columns(p_rel) LOOP
        v_base := r.typ;
        LOOP
            SELECT t.typtype, t.typbasetype, t.typnamespace, t.typcategory, t.typname INTO v_t
            FROM pg_type t WHERE t.oid = v_base;
            EXIT WHEN v_t.typtype <> 'd';
            v_base := v_t.typbasetype;
        END LOOP;
        IF NOT (v_t.typtype = 'e'
                OR (v_t.typtype = 'b' AND v_t.typnamespace = 'pg_catalog'::regnamespace
                    AND v_t.typcategory NOT IN ('A', 'C', 'P', 'X')
                    AND v_t.typname NOT IN ('timetz', 'json', 'jsonb', 'xml', 'float4', 'float8', 'money'))) THEN
            RAISE EXCEPTION 'pgduet: primary key column %.% has type %, which is not supported in a key', v_qname, r.attname, format_type(r.typ, NULL)
                USING ERRCODE = 'feature_not_supported',
                      HINT = 'Supported: built-in scalar types (integers, numeric, text, varchar, uuid, date, timestamp, timestamptz, boolean, bytea, ...) and enums.';
        END IF;
    END LOOP;

    -- A constant default is a catalog-only change: existing rows are not
    -- rewritten and read back as version (2000-01-01, node 0).
    EXECUTE format(
        'ALTER TABLE %s '
        'ADD COLUMN IF NOT EXISTS pgduet_ts timestamptz NOT NULL DEFAULT ''2000-01-01 00:00:00+00'', '
        'ADD COLUMN IF NOT EXISTS pgduet_node smallint NOT NULL DEFAULT 0, '
        'ADD COLUMN IF NOT EXISTS pgduet_born timestamptz NOT NULL DEFAULT ''2000-01-01 00:00:00+00''', v_qname);
    IF (SELECT count(*) FROM pg_attribute
        WHERE attrelid = v_oid AND NOT attisdropped AND attnotnull
          AND ((attname = 'pgduet_ts' AND atttypid = 'timestamptz'::regtype)
            OR (attname = 'pgduet_born' AND atttypid = 'timestamptz'::regtype)
            OR (attname = 'pgduet_node' AND atttypid = 'smallint'::regtype))) <> 3 THEN
        RAISE EXCEPTION 'pgduet: % already has pgduet_* columns of an unexpected type', v_qname;
    END IF;

    INSERT INTO pgduet.managed (rel) VALUES (p_rel) ON CONFLICT DO NOTHING;
    PERFORM pgduet.refresh_table(p_rel);

    IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'pgduet_pub')
       AND NOT EXISTS (SELECT 1 FROM pg_publication_rel pr JOIN pg_publication p ON p.oid = pr.prpubid
                       WHERE p.pubname = 'pgduet_pub' AND pr.prrelid = v_oid) THEN
        EXECUTE format('ALTER PUBLICATION pgduet_pub ADD TABLE %s', v_qname);
    END IF;

    SELECT string_agg(i.indexrelid::regclass::text, ', ') INTO v_list
    FROM pg_index i
    WHERE i.indrelid = v_oid AND NOT i.indisprimary AND (i.indisunique OR i.indisexclusion);
    IF v_list IS NOT NULL THEN
        RAISE WARNING 'pgduet: % has unique or exclusion constraints besides the primary key (%). If the two nodes concurrently write different rows that collide on one of them, replication stops until you remove one of the rows by hand.', v_qname, v_list;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_constraint WHERE contype = 'f' AND (conrelid = v_oid OR confrelid = v_oid)) THEN
        RAISE NOTICE 'pgduet: % has foreign keys. They are not checked while replicated changes are applied, so concurrent writes can leave orphans; see pgduet.check_fk().', v_qname;
    END IF;
END $fn$;

-- p_forget = false keeps the table in pgduet.managed, so that a later
-- "teardown --purge" still knows which tables carry pgduet_* columns.
DROP FUNCTION IF EXISTS pgduet.remove_table(regclass, boolean);
CREATE OR REPLACE FUNCTION pgduet.remove_table(p_rel regclass, p_drop_columns boolean DEFAULT false, p_forget boolean DEFAULT true) RETURNS void
LANGUAGE plpgsql AS $fn$
DECLARE v_qname text;
BEGIN
    SELECT format('%I.%I', n.nspname, c.relname) INTO v_qname
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = p_rel::oid;
    IF v_qname IS NULL THEN
        PERFORM pgduet.forget_dropped();
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_publication_rel pr JOIN pg_publication p ON p.oid = pr.prpubid
               WHERE p.pubname = 'pgduet_pub' AND pr.prrelid = p_rel::oid) THEN
        EXECUTE format('ALTER PUBLICATION pgduet_pub DROP TABLE %s', v_qname);
    END IF;
    EXECUTE format('DROP TRIGGER IF EXISTS zzz_pgduet_local ON %s', v_qname);
    EXECUTE format('DROP TRIGGER IF EXISTS zzz_pgduet_apply ON %s', v_qname);
    EXECUTE format('DROP TRIGGER IF EXISTS zzz_pgduet_born_check ON %s', v_qname);
    EXECUTE format('DROP TRIGGER IF EXISTS pgduet_no_truncate ON %s', v_qname);
    EXECUTE format('DROP FUNCTION IF EXISTS pgduet.%I()', 'l_' || p_rel::oid);
    EXECUTE format('DROP FUNCTION IF EXISTS pgduet.%I()', 'a_' || p_rel::oid);
    EXECUTE format('DROP FUNCTION IF EXISTS pgduet.%I()', 'x_' || p_rel::oid);
    IF p_drop_columns THEN
        EXECUTE format('ALTER TABLE %s DROP COLUMN IF EXISTS pgduet_ts, DROP COLUMN IF EXISTS pgduet_node, DROP COLUMN IF EXISTS pgduet_born', v_qname);
    END IF;
    IF p_forget OR p_drop_columns THEN
        DELETE FROM pgduet.managed WHERE rel = p_rel;
    END IF;
END $fn$;

-- DROP TABLE takes the triggers and the publication entry with it, but not the
-- row in pgduet.managed nor the generated functions. Returns how many tables
-- were forgotten.
CREATE OR REPLACE FUNCTION pgduet.forget_dropped() RETURNS integer
LANGUAGE plpgsql AS $fn$
DECLARE v_oid oid; n integer := 0;
BEGIN
    FOR v_oid IN
        DELETE FROM pgduet.managed m
        WHERE NOT EXISTS (SELECT 1 FROM pg_class c WHERE c.oid = m.rel::oid)
        RETURNING m.rel::oid
    LOOP
        EXECUTE format('DROP FUNCTION IF EXISTS pgduet.%I(), pgduet.%I(), pgduet.%I()',
                       'l_' || v_oid, 'a_' || v_oid, 'x_' || v_oid);
        n := n + 1;
    END LOOP;
    RETURN n;
END $fn$;

-- User tables that could be managed, for "init --all" and "ddl".
CREATE OR REPLACE FUNCTION pgduet.candidate_tables()
RETURNS TABLE (qname text, has_pk boolean, managed boolean)
LANGUAGE sql STABLE AS $$
    SELECT format('%I.%I', n.nspname, c.relname),
           EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = c.oid AND i.indisprimary),
           EXISTS (SELECT 1 FROM pgduet.managed m WHERE m.rel = c.oid)
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relkind = 'r' AND c.relpersistence = 'p' AND NOT c.relispartition
      AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'pgduet')
      AND n.nspname NOT LIKE 'pg\_%'
    ORDER BY 1
$$;

------------------------------------------------------------------------------
-- publications
------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pgduet.ensure_publications() RETURNS void
LANGUAGE plpgsql AS $fn$
DECLARE r record;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'pgduet_pub') THEN
        -- no 'truncate': a replicated TRUNCATE cannot be reconciled
        CREATE PUBLICATION pgduet_pub WITH (publish = 'insert, update, delete');
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'pgduet_pub_meta') THEN
        CREATE PUBLICATION pgduet_pub_meta
            FOR TABLE pgduet.tombstone, pgduet.heartbeat (node, seq, ts)
            WITH (publish = 'insert');
    END IF;
    FOR r IN
        SELECT m.rel FROM pgduet.managed m
        WHERE NOT EXISTS (SELECT 1 FROM pg_publication_rel pr JOIN pg_publication p ON p.oid = pr.prpubid
                          WHERE p.pubname = 'pgduet_pub' AND pr.prrelid = m.rel)
    LOOP
        EXECUTE format('ALTER PUBLICATION pgduet_pub ADD TABLE %s', r.rel);
    END LOOP;
END $fn$;

------------------------------------------------------------------------------
-- sequences: node 1 hands out odd numbers, node 2 even numbers
------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pgduet.owned_sequences(p_rel regclass)
RETURNS TABLE (seq regclass, attname name)
LANGUAGE sql STABLE AS $$
    SELECT d.objid::regclass, a.attname
    FROM pg_depend d
    JOIN pg_class s ON s.oid = d.objid AND s.relkind = 'S'
    JOIN pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
    WHERE d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_class'::regclass
      AND d.refobjid = p_rel AND d.deptype IN ('a', 'i')
$$;

-- Highest number this node may already have handed out or stored.
CREATE OR REPLACE FUNCTION pgduet.sequence_floor(p_seq regclass) RETURNS bigint
LANGUAGE plpgsql AS $fn$
DECLARE v_last bigint; v_called boolean; v_inc bigint; v_max bigint; v_floor bigint; r record;
BEGIN
    EXECUTE format('SELECT last_value, is_called FROM %s', p_seq) INTO v_last, v_called;
    SELECT seqincrement INTO v_inc FROM pg_sequence WHERE seqrelid = p_seq;
    v_floor := CASE WHEN v_called THEN v_last ELSE v_last - v_inc END;
    FOR r IN
        SELECT d.refobjid::regclass AS rel, a.attname
        FROM pg_depend d JOIN pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
        WHERE d.classid = 'pg_class'::regclass AND d.objid = p_seq
          AND d.refclassid = 'pg_class'::regclass AND d.deptype IN ('a', 'i')
          AND a.atttypid IN ('int2'::regtype, 'int4'::regtype, 'int8'::regtype)
    LOOP
        EXECUTE format('SELECT max(%I) FROM %s', r.attname, r.rel) INTO v_max;
        v_floor := greatest(v_floor, coalesce(v_max, v_floor));
    END LOOP;
    RETURN v_floor;
END $fn$;

CREATE OR REPLACE FUNCTION pgduet.sequence_align(p_seq regclass, p_floor bigint DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql AS $fn$
DECLARE
    v_node smallint := pgduet.node_id();
    s      record;
    v_next bigint;
BEGIN
    SELECT seqincrement, seqmax, seqcycle INTO s FROM pg_sequence WHERE seqrelid = p_seq;
    IF s.seqincrement NOT IN (1, 2) THEN
        RAISE EXCEPTION 'pgduet: sequence % has INCREMENT BY %; only 1 (or an already aligned 2) is supported', p_seq, s.seqincrement
            USING ERRCODE = 'feature_not_supported';
    END IF;
    IF s.seqcycle THEN
        RAISE EXCEPTION 'pgduet: sequence % uses CYCLE, which defeats the odd/even split', p_seq
            USING ERRCODE = 'feature_not_supported';
    END IF;
    -- ALTER SEQUENCE locks out nextval() in other sessions until commit, so
    -- the read of last_value below cannot race with them
    EXECUTE format('ALTER SEQUENCE %s INCREMENT BY 2', p_seq);
    v_next := greatest(pgduet.sequence_floor(p_seq), coalesce(p_floor, 0), 0) + 1;
    IF v_next % 2 <> v_node % 2 THEN
        v_next := v_next + 1;
    END IF;
    IF v_next > s.seqmax THEN
        RAISE EXCEPTION 'pgduet: sequence % has no room left below its MAXVALUE', p_seq;
    END IF;
    PERFORM setval(p_seq, v_next, false);
    RETURN v_next;
END $fn$;

------------------------------------------------------------------------------
-- heartbeat
------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pgduet.beat() RETURNS bigint
LANGUAGE plpgsql AS $fn$
DECLARE v_node smallint := pgduet.node_id(); v_seq bigint := nextval('pgduet.heartbeat_seq');
BEGIN
    INSERT INTO pgduet.heartbeat (node, seq, ts) VALUES (v_node, v_seq, clock_timestamp());
    DELETE FROM pgduet.heartbeat WHERE recv < clock_timestamp() - interval '1 day';
    RETURN v_seq;
END $fn$;

CREATE OR REPLACE FUNCTION pgduet.peer_seq() RETURNS bigint
LANGUAGE sql STABLE AS $$
    SELECT coalesce(max(seq), 0) FROM pgduet.heartbeat WHERE node <> (SELECT node_id FROM pgduet.node)
$$;

------------------------------------------------------------------------------
-- housekeeping
------------------------------------------------------------------------------
-- Tombstones must outlive the longest time the two nodes can be apart;
-- a purged tombstone can no longer stop a stale row from coming back.
CREATE OR REPLACE FUNCTION pgduet.purge_tombstones(p_retention interval DEFAULT '7 days') RETURNS bigint
LANGUAGE plpgsql AS $fn$
DECLARE n bigint;
BEGIN
    IF NOT isfinite(p_retention) OR p_retention < interval '0' OR now() - p_retention > now() THEN
        RAISE EXCEPTION 'pgduet: retention must be finite and nonnegative';
    END IF;
    DELETE FROM pgduet.tombstone WHERE ts < clock_timestamp() - p_retention;
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $fn$;

-- Escape hatch for an apply worker that is stuck on an incoming INSERT it can
-- never apply (a collision on a secondary unique constraint). Run it on the
-- stuck node AFTER deleting that row on the node that wrote it: the incoming
-- insert is then treated as already deleted and replication moves on.
-- p_pk is the primary key as jsonb, e.g. '{"id": 42}'.
CREATE OR REPLACE FUNCTION pgduet.discard_key(p_rel regclass, p_pk jsonb) RETURNS void
LANGUAGE plpgsql AS $fn$
DECLARE v_qname text; v_cols text[]; v_keys text[];
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pgduet.managed WHERE rel = p_rel) THEN
        RAISE EXCEPTION 'pgduet: % is not a managed table', p_rel;
    END IF;
    SELECT array_agg(attname::text ORDER BY attname) INTO v_cols FROM pgduet._pk_columns(p_rel);
    SELECT array_agg(k ORDER BY k) INTO v_keys FROM jsonb_object_keys(p_pk) k;
    IF v_cols IS DISTINCT FROM v_keys THEN
        RAISE EXCEPTION 'pgduet: the key must have exactly the primary key columns %', v_cols;
    END IF;
    SELECT format('%I.%I', n.nspname, c.relname) INTO v_qname
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = p_rel::oid;
    INSERT INTO pgduet.tombstone (tbl, pk, ts, node) VALUES (v_qname, p_pk, pgduet.now(), pgduet.node_id());
END $fn$;

CREATE OR REPLACE FUNCTION pgduet.purge_conflicts(p_retention interval DEFAULT '30 days') RETURNS bigint
LANGUAGE plpgsql AS $fn$
DECLARE n bigint;
BEGIN
    IF NOT isfinite(p_retention) OR p_retention < interval '0' OR now() - p_retention > now() THEN
        RAISE EXCEPTION 'pgduet: retention must be finite and nonnegative';
    END IF;
    DELETE FROM pgduet.conflict_log WHERE at < clock_timestamp() - p_retention;
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $fn$;

------------------------------------------------------------------------------
-- verification helpers
------------------------------------------------------------------------------
-- Order-independent content hash: the sum of a 60-bit slice of each row's md5.
-- Columns are listed by name so the result does not depend on column order.
-- Run it with the same TimeZone/DateStyle/extra_float_digits on both nodes.
CREATE OR REPLACE FUNCTION pgduet._row_expr(p_rel regclass, p_alias text) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT 'md5(ROW(' || string_agg(format('%s.%I', p_alias, attname), ', ' ORDER BY attname) || ')::text)'
    FROM pg_attribute WHERE attrelid = p_rel AND attnum > 0 AND NOT attisdropped
$$;

CREATE OR REPLACE FUNCTION pgduet.table_hash(p_rel regclass, OUT n bigint, OUT hash text)
LANGUAGE plpgsql AS $fn$
BEGIN
    EXECUTE format(
        'SELECT count(*), coalesce(sum((''x'' || left(%s, 15))::bit(60)::bigint), 0)::text FROM %s t',
        pgduet._row_expr(p_rel, 't'), p_rel) INTO n, hash;
END $fn$;

CREATE OR REPLACE FUNCTION pgduet.table_rows(p_rel regclass)
RETURNS TABLE (pk text, hash text)
LANGUAGE plpgsql AS $fn$
BEGIN
    RETURN QUERY EXECUTE format('SELECT %s::text, %s FROM %s t',
        pgduet._key_expr(p_rel, 't'), pgduet._row_expr(p_rel, 't'), p_rel);
END $fn$;

-- Rows of managed tables whose foreign key points at nothing.
CREATE OR REPLACE FUNCTION pgduet.check_fk()
RETURNS TABLE (constraint_name text, child text, parent text, orphans bigint)
LANGUAGE plpgsql AS $fn$
DECLARE r record; v_cond text; v_notnull text;
BEGIN
    FOR r IN
        SELECT c.oid, c.conname, c.conrelid::regclass AS child, c.confrelid::regclass AS parent, c.conkey, c.confkey,
               c.conrelid, c.confrelid
        FROM pg_constraint c
        WHERE c.contype = 'f'
          AND (c.conrelid IN (SELECT rel FROM pgduet.managed) OR c.confrelid IN (SELECT rel FROM pgduet.managed))
    LOOP
        SELECT string_agg(format('p.%I = c.%I', pa.attname, ca.attname), ' AND '),
               string_agg(format('c.%I IS NOT NULL', ca.attname), ' AND ')
          INTO v_cond, v_notnull
        FROM unnest(r.conkey, r.confkey) AS k(ck, pk)
        JOIN pg_attribute ca ON ca.attrelid = r.conrelid AND ca.attnum = k.ck
        JOIN pg_attribute pa ON pa.attrelid = r.confrelid AND pa.attnum = k.pk;
        constraint_name := r.conname; child := r.child::text; parent := r.parent::text;
        EXECUTE format('SELECT count(*) FROM %s c WHERE %s AND NOT EXISTS (SELECT 1 FROM %s p WHERE %s)',
                       r.child, v_notnull, r.parent, v_cond) INTO orphans;
        RETURN NEXT;
    END LOOP;
END $fn$;

------------------------------------------------------------------------------
-- status
------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pgduet.status() RETURNS jsonb
LANGUAGE plpgsql AS $fn$
DECLARE
    v_node  smallint;
    v_sub   jsonb;
    v_slot  jsonb;
    v_send  jsonb;
    v_hb    jsonb;
    v_conf  jsonb;
    v_tomb  jsonb;
    v_warn  text[] := '{}';
    v_keep  text := current_setting('max_slot_wal_keep_size');
    v_keepb bigint := pg_size_bytes(current_setting('max_slot_wal_keep_size'));
    -- PostgreSQL 18 and later; NULL before
    v_idle  text := current_setting('idle_replication_slot_timeout', true);
BEGIN
    SELECT node_id INTO v_node FROM pgduet.node;

    SELECT jsonb_build_object(
               'name', s.subname, 'enabled', s.subenabled, 'origin', s.suborigin,
               'streaming', CASE s.substream::text WHEN 'f' THEN 'off' WHEN 't' THEN 'on' WHEN 'p' THEN 'parallel' ELSE s.substream::text END,
               'worker_pid', st.pid, 'received_lsn', st.received_lsn, 'latest_end_lsn', st.latest_end_lsn,
               'last_msg_receipt_time', st.last_msg_receipt_time,
               'tables_not_ready', (SELECT count(*) FROM pg_subscription_rel r WHERE r.srsubid = s.oid AND r.srsubstate <> 'r'),
               'stats', to_jsonb(ss) - 'subid' - 'subname')
      INTO v_sub
    FROM pg_subscription s
    LEFT JOIN pg_stat_subscription st ON st.subid = s.oid AND st.relid IS NULL AND st.leader_pid IS NULL
    LEFT JOIN pg_stat_subscription_stats ss ON ss.subid = s.oid
    WHERE s.subname = 'pgduet_sub'
      AND s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database());

    SELECT jsonb_build_object(
               'name', slot_name, 'active', active, 'wal_status', wal_status, 'safe_wal_size', safe_wal_size,
               'restart_lsn', restart_lsn, 'confirmed_flush_lsn', confirmed_flush_lsn,
               'retained_wal_bytes', pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn),
               'lag_bytes', pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn))
           -- Columns that newer versions added (inactive_since, invalidation_reason
           -- and failover in 17). They are read from the row as jsonb, so the same
           -- function body works where they do not exist; a key appears only when
           -- the server has the column and it is set.
           || jsonb_strip_nulls(jsonb_build_object(
               'inactive_since', r.j->'inactive_since', 'invalidation_reason', r.j->'invalidation_reason',
               'conflicting', r.j->'conflicting', 'failover', r.j->'failover'))
      INTO v_slot
    FROM pg_replication_slots sl, LATERAL (SELECT to_jsonb(sl) AS j) r
    WHERE sl.slot_name = 'pgduet_sub' AND sl.database = current_database();

    SELECT jsonb_build_object(
               'state', state, 'sent_lsn', sent_lsn, 'replay_lsn', replay_lsn,
               'write_lag_ms', round((extract(epoch FROM write_lag) * 1000)::numeric, 3),
               'flush_lag_ms', round((extract(epoch FROM flush_lag) * 1000)::numeric, 3),
               'replay_lag_ms', round((extract(epoch FROM replay_lag) * 1000)::numeric, 3))
      INTO v_send
    FROM pg_stat_replication
    WHERE application_name = 'pgduet_sub'
      AND pid = (SELECT active_pid FROM pg_replication_slots WHERE slot_name = 'pgduet_sub');

    SELECT jsonb_build_object(
               'seq', seq, 'sent_at', ts, 'received_at', recv,
               'delay_ms', round((extract(epoch FROM recv - ts) * 1000)::numeric, 3),
               'age_s', round(extract(epoch FROM clock_timestamp() - recv)::numeric, 3))
      INTO v_hb
    FROM pgduet.heartbeat WHERE node <> v_node ORDER BY seq DESC LIMIT 1;

    SELECT jsonb_build_object(
               'total', count(*),
               'last_24h', count(*) FILTER (WHERE at > clock_timestamp() - interval '24 hours'),
               'last_at', max(at),
               'by_kind', coalesce((SELECT jsonb_object_agg(kind, c) FROM (SELECT kind, count(*) AS c FROM pgduet.conflict_log GROUP BY kind) k), '{}'::jsonb))
      INTO v_conf
    FROM pgduet.conflict_log;

    SELECT jsonb_build_object('count', count(*), 'oldest', min(ts)) INTO v_tomb FROM pgduet.tombstone;

    IF v_sub IS NULL THEN
        v_warn := v_warn || 'no subscription pgduet_sub: this node receives nothing from its peer'::text;
    ELSE
        IF NOT (v_sub->>'enabled')::boolean THEN
            v_warn := v_warn || 'subscription pgduet_sub is disabled: changes from the peer are not applied and pile up there'::text;
        ELSIF v_sub->>'worker_pid' IS NULL THEN
            v_warn := v_warn || 'subscription pgduet_sub is enabled but no apply worker is running: check the server log (a conflict on a secondary unique constraint, a missing column or an unreachable peer stops it)'::text;
        END IF;
        IF (v_sub->>'tables_not_ready')::int > 0 THEN
            v_warn := v_warn || format('%s table(s) are still in initial synchronisation', v_sub->>'tables_not_ready');
        END IF;
        IF v_sub->>'streaming' <> 'off' THEN
            v_warn := v_warn || format('subscription pgduet_sub uses streaming = %s; pgduet is only tested with streaming = off (ALTER SUBSCRIPTION pgduet_sub SET (streaming = off))', v_sub->>'streaming');
        END IF;
        IF coalesce((v_sub->'stats'->>'apply_error_count')::bigint, 0) > 0 THEN
            v_warn := v_warn || format('apply worker has failed %s time(s) since statistics were last reset (cumulative; a retry after a concurrent local insert also counts)', v_sub->'stats'->>'apply_error_count');
        END IF;
    END IF;
    IF v_slot IS NULL THEN
        v_warn := v_warn || 'no replication slot pgduet_sub: the peer is not subscribed to this node'::text;
    ELSE
        IF NOT (v_slot->>'active')::boolean THEN
            -- a lost slot holds no WAL (restart_lsn is NULL): say so, not "holds  of WAL"
            v_warn := v_warn || format('replication slot is inactive and holds %s of WAL', coalesce(pg_size_pretty((v_slot->>'retained_wal_bytes')::numeric), 'no'));
        END IF;
        IF v_slot->>'invalidation_reason' IS NOT NULL THEN
            v_warn := v_warn || format('replication slot was invalidated (%s): the peer cannot continue from it and must be rebuilt', v_slot->>'invalidation_reason');
        END IF;
        IF v_slot->>'wal_status' IN ('unreserved', 'lost') THEN
            v_warn := v_warn || format('replication slot wal_status is %s: the peer has fallen too far behind and must be rebuilt', v_slot->>'wal_status');
        END IF;
        IF v_keepb > 0 AND (v_slot->>'retained_wal_bytes')::numeric > v_keepb * 0.5 THEN
            v_warn := v_warn || format('replication slot holds %s of WAL, more than half of max_slot_wal_keep_size (%s)', pg_size_pretty((v_slot->>'retained_wal_bytes')::numeric), v_keep);
        END IF;
    END IF;
    IF v_keepb < 0 THEN
        v_warn := v_warn || 'max_slot_wal_keep_size is -1 (unlimited): while the peer is unreachable WAL accumulates until the disk is full'::text;
    END IF;
    IF v_idle IS NOT NULL AND v_idle <> '0' THEN
        v_warn := v_warn || format('idle_replication_slot_timeout is %s: when the peer stays away longer than that, its slot is invalidated at the next checkpoint and the peer must be rebuilt', v_idle);
    END IF;
    IF (v_conf->>'last_24h')::bigint > 0 THEN
        v_warn := v_warn || format('%s conflict(s) resolved in the last 24 hours; each one means a write was discarded (see pgduet conflicts)', v_conf->>'last_24h');
    END IF;
    IF current_setting('default_transaction_isolation') <> 'read committed' THEN
        v_warn := v_warn || 'default_transaction_isolation is not read committed; pgduet is only tested with read committed'::text;
    END IF;

    RETURN jsonb_build_object(
        'node_id', v_node,
        'pgduet_version', pgduet.version(),
        'server_version', current_setting('server_version'),
        'server_version_num', current_setting('server_version_num')::int,
        'database', current_database(),
        'now', clock_timestamp(),
        'managed_tables', (SELECT count(*) FROM pgduet.managed),
        'subscription', v_sub,
        'slot', v_slot,
        'sender', v_send,
        'peer_heartbeat', v_hb,
        'conflicts', v_conf,
        'tombstones', v_tomb,
        'settings', jsonb_build_object('max_slot_wal_keep_size', v_keep, 'wal_level', current_setting('wal_level'))
                    -- effective_wal_level is 19 and later, idle_replication_slot_timeout 18 and later
                    || jsonb_strip_nulls(jsonb_build_object(
                           'effective_wal_level', current_setting('effective_wal_level', true),
                           'idle_replication_slot_timeout', v_idle)),
        'warnings', to_jsonb(v_warn));
END $fn$;
