#!/usr/bin/env bash
# 12. No root and no superuser: the closest local stand-in for rootless Docker
# or Podman. Two extra containers run as the image's postgres user (UID 999)
# with every capability dropped and no-new-privileges, and pgduet runs as a
# database role that is not a superuser, from the precheck through init,
# writes on both nodes, conflicts, verify, ddl and teardown.
#
# Self-contained: it starts and removes its own containers (pgduet-u-a,
# pgduet-u-b), network (pgduet-u-net) and their volumes, and does not touch
# pgduet-a / pgduet-b. Run it alone with   bash test/t12_unprivileged.sh
# (KEEP=1 leaves the containers running).
. "$(dirname "$0")/lib.sh"

if [ "$PGDUET_MODE" != docker ]; then
    note "skipped: needs PGDUET_MODE=docker (it starts its own containers)"
    exit 0
fi
docker image inspect "$IMAGE" >/dev/null 2>&1 || { note "skipped: image $IMAGE is not present (this test does not pull)"; exit 0; }
docker image inspect "$IMAGE_B" >/dev/null 2>&1 || { note "skipped: image $IMAGE_B is not present (this test does not pull)"; exit 0; }

REPO="$(cd "$TEST_DIR/.." && pwd)"
UA=pgduet-u-a; UB=pgduet-u-b; UNET=pgduet-u-net; UCLI=pgduet-u-cli
# as in lib.sh: the CLI runs with the client programs of the newer node
UC="$UA"; [ "$CC" = "$CB" ] && UC="$UB"
. "$TEST_DIR/rig.sh"
pg_test_claim "$UNET" "$UA" "$UB" "$UCLI" || { fail "test rig name collision or inventory failure"; exit 1; }
[ "${KEEP:-0}" = 1 ] || trap pg_test_cleanup EXIT

rnd() { printf 't%s' "$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"; }
# Throwaway passwords: in this process's environment and the containers' only.
SUPW="$(rnd)"; DPW="$(rnd)"; APW="$(rnd)"
export SUPW DPW APW

docker network create --label "$PG_TEST_LABEL" "$UNET" >/dev/null || { fail "create network $UNET"; exit 1; }
for c in "$UA:55441:$IMAGE" "$UB:55442:$IMAGE_B"; do
    img="${c#*:*:}"; port="${c#*:}"; port="${port%%:*}"; c="${c%%:*}"
    docker run -d --label "$PG_TEST_LABEL" --name "$c" --network "$UNET" --memory 1g --pull never \
        --user postgres --cap-drop ALL --security-opt no-new-privileges \
        -p "127.0.0.1:$port:5432" \
        -e POSTGRES_PASSWORD="$SUPW" -e POSTGRES_DB=app \
        "$img" \
        -c wal_level=logical -c max_slot_wal_keep_size=1GB -c wal_retrieve_retry_interval=1s \
        >/dev/null || { fail "start $c"; exit 1; }
done
for c in "$UA" "$UB"; do
    i=0
    until PGPASSWORD="$SUPW" docker exec -e PGPASSWORD "$c" psql -h "$c" -U postgres -d app -XqAtc 'select 1' >/dev/null 2>&1; do
        i=$((i + 1)); [ "$i" -gt 120 ] && { fail "$c did not start"; docker logs "$c" 2>&1 | tail -20; exit 1; }
        sleep 0.5
    done
done

# --- the containers really run without root and without capabilities --------
for c in "$UA" "$UB"; do
    st="$(docker exec "$c" cat /proc/1/status)"
    eq "$(printf '%s\n' "$st" | awk '/^Uid:/{print $2 "/" $3}')" "999/999" "$c: postgres runs as UID 999, not root"
    eq "$(printf '%s\n' "$st" | awk '/^CapEff:/{print $2}')" "0000000000000000" "$c: no effective capabilities"
    eq "$(printf '%s\n' "$st" | awk '/^NoNewPrivs:/{print $2}')" "1" "$c: no-new-privileges is set"
done

# --- helpers: superuser (the DBA, local socket), pgduet role, application role
sa() { docker exec -i "$UA" psql -U postgres -d app -X -qAt -v ON_ERROR_STOP=1 -c "$1"; }
sb() { docker exec -i "$UB" psql -U postgres -d app -X -qAt -v ON_ERROR_STOP=1 -c "$1"; }
as_role() {  # as_role CONTAINER ROLE PWVAR "SQL"
    PGPASSWORD="${!3}" docker exec -i -e PGPASSWORD "$1" psql "host=$1 port=5432 dbname=app user=$2" -X -qAt -v ON_ERROR_STOP=1 -c "$4"
}
da() { as_role "$UA" duet DPW "$1"; }
db() { as_role "$UB" duet DPW "$1"; }
appa() { as_role "$UA" app_rw APW "$1"; }
appb() { as_role "$UB" app_rw APW "$1"; }

# the CLI connects as $1 with password $2; peer connection strings with or without it
cli_as() {
    local user="$1" pw="$2" peerpw="${3:-yes}" extra=""
    [ "$peerpw" = yes ] && extra=" password=$pw"
    export PGPASSWORD="$pw"
    export PGDUET_PSQL="docker exec -i -e PGPASSWORD $UC psql"
    export PGDUET_PG_DUMP="docker exec -i -e PGPASSWORD $UC pg_dump"
    export PGDUET_A_DSN="host=$UA port=5432 dbname=app user=$user"
    export PGDUET_B_DSN="host=$UB port=5432 dbname=app user=$user"
    export PGDUET_A_PEER_DSN="$PGDUET_A_DSN$extra"
    export PGDUET_B_PEER_DSN="$PGDUET_B_DSN$extra"
}
set_password() {  # set_password CONTAINER ROLE PWVAR   (the value never reaches argv)
    printf '\\getenv pw %s\nALTER ROLE %s PASSWORD :'"'"'pw'"'"';\n' "$3" "$2" \
        | docker exec -i -e "$3" "$1" psql -U postgres -d app -X -q -v ON_ERROR_STOP=1 >/dev/null
}
has() {  # has "TEXT" "NEEDLE" DESCRIPTION
    case "$1" in *"$2"*) pass "$3" ;; *) fail "$3: [$2] not in output"; printf '%s\n' "$1" | sed 's/^/        /' ;; esac
}

# --- 1. a role with nothing: the precheck names every missing grant ----------
for c in "$UA" "$UB"; do
    docker exec -i "$c" psql -U postgres -d app -X -q -c "CREATE ROLE weak LOGIN" >/dev/null
    set_password "$c" weak DPW
done
cli_as weak "$DPW" no
out="$(pgduet init --tables items 2>&1)"; rc=$?
eq "$rc" 1 "init as a role without privileges is refused"
has "$out" 'GRANT CREATE ON DATABASE app TO weak;' "the refusal gives the GRANT for CREATE on the database"
has "$out" 'GRANT pg_create_subscription TO weak;' "the refusal gives the GRANT for pg_create_subscription"
has "$out" 'ALTER ROLE weak LOGIN REPLICATION;' "the refusal gives the ALTER ROLE for REPLICATION"
has "$out" 'requires a password inside its connection string' "the refusal explains password_required"
both "SELECT to_regnamespace('pgduet') IS NULL" t "a refused init changed nothing"

# --- 2. the one-time grants, run by the DBA ----------------------------------
for c in "$UA" "$UB"; do
    out="$(docker exec -i "$c" psql -U postgres -d app -X -q -v role=duet -f - < "$REPO/sql/grants.sql" 2>&1)" \
        && pass "$c: sql/grants.sql runs" || { fail "$c: sql/grants.sql runs"; printf '%s\n' "$out" | sed 's/^/        /'; }
    docker exec -i "$c" psql -U postgres -d app -X -q -v role=duet -f - < "$REPO/sql/grants.sql" >/dev/null 2>&1 \
        && pass "$c: sql/grants.sql runs again (idempotent)" || fail "$c: sql/grants.sql runs again (idempotent)"
    set_password "$c" duet DPW
done
both "SELECT rolsuper::text || rolreplication::text || pg_has_role('duet', 'pg_create_subscription', 'USAGE')::text FROM pg_roles WHERE rolname = 'duet'" \
     "falsetruetrue" "duet: not a superuser, REPLICATION, privileges of pg_create_subscription"

# --- 3. non-superuser without a password in the peer connection string -------
cli_as duet "$DPW" no
da "CREATE TABLE items (id bigserial PRIMARY KEY, name text NOT NULL, qty int NOT NULL DEFAULT 0);
    INSERT INTO items (name, qty) SELECT 'item' || g, g FROM generate_series(1, 200) g;
    CREATE TABLE notes (id int PRIMARY KEY, body text);
    INSERT INTO notes SELECT g, 'note ' || g FROM generate_series(1, 50) g;" >/dev/null
out="$(pgduet init --tables items,notes --copy-schema 2>&1)"; rc=$?
eq "$rc" 1 "init as non-superuser without a peer password is refused"
has "$out" 'password_required' "and names password_required"
case "$out" in *"FAIL  role duet"*|*"GRANT CREATE"*) fail "a fully granted role reported missing grants: $out" ;; *) pass "the granted role passes the privilege checks" ;; esac

# --- 4. a table owned by somebody else ----------------------------------------
cli_as duet "$DPW"
sa "CREATE TABLE not_mine (id int PRIMARY KEY)" >/dev/null
out="$(pgduet init --tables not_mine 2>&1)"; rc=$?
eq "$rc" 1 "init refuses a table the role does not own"
has "$out" 'ALTER TABLE not_mine OWNER TO duet;' "and gives the ALTER TABLE ... OWNER TO"
both "SELECT to_regnamespace('pgduet') IS NULL" t "still nothing changed"
sa "DROP TABLE not_mine" >/dev/null

# --- 5. init as a non-superuser ---------------------------------------------
out="$(pgduet init --tables items,notes --copy-schema 2>&1)"; rc=$?
eq "$rc" 0 "init --copy-schema as non-superuser duet succeeds"
[ "$rc" = 0 ] || printf '%s\n' "$out" | sed 's/^/        /'
has "$out" 'is not a superuser' "the precheck says it runs without a superuser"
both "SELECT r.rolname || ',' || r.rolsuper FROM pg_subscription s JOIN pg_roles r ON r.oid = s.subowner WHERE s.subname = 'pgduet_sub'" \
     "duet,false" "the subscription belongs to duet, not to a superuser"
both "SELECT subpasswordrequired::text || ',' || subrunasowner::text FROM pg_subscription WHERE subname = 'pgduet_sub'" \
     "true,false" "password_required stays on and run_as_owner stays off"
both "SELECT pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'pgduet'" duet "schema pgduet belongs to duet"
both "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'pgduet' AND p.prosecdef AND (pg_get_userbyid(p.proowner) <> 'duet'
            OR NOT EXISTS (SELECT 1 FROM unnest(p.proconfig) c WHERE c = 'search_path=pg_catalog, pg_temp'))" 0 \
     "every SECURITY DEFINER function belongs to duet and pins search_path"
both "SELECT count(*) FROM items" 200 "the 200 rows were copied to B"
both "SELECT count(*) FROM notes" 50 "the 50 notes were copied to B"

# --- 6. an application role with plain DML, granted through pgduet ddl ---------
for c in "$UA" "$UB"; do
    docker exec -i "$c" psql -U postgres -d app -X -q -c "CREATE ROLE app_rw LOGIN" >/dev/null
    set_password "$c" app_rw APW
done
out="$(pgduet ddl "GRANT USAGE ON SCHEMA public TO app_rw; GRANT SELECT, INSERT, UPDATE, DELETE ON items, notes TO app_rw; GRANT USAGE ON SEQUENCE items_id_seq TO app_rw" 2>&1)"; rc=$?
eq "$rc" 0 "pgduet ddl runs GRANTs on both nodes as duet"
ida="$(appa "INSERT INTO items (name) VALUES ('from-a') RETURNING id")"
idb="$(appb "INSERT INTO items (name) VALUES ('from-b') RETURNING id")"
eq "$((ida % 2))/$((idb % 2))" "1/0" "app_rw gets odd ids on A and even ids on B ($ida, $idb)"
converged "writes by the application role on both nodes"
appa "UPDATE items SET qty = 7, pgduet_ts = '2100-01-01', pgduet_node = 2 WHERE id = 3" >/dev/null
eq "$(sa "SELECT pgduet_ts < '2100-01-01' AND pgduet_node = 1 FROM items WHERE id = 3")" t "app_rw cannot forge a version"
appa "SELECT count(*) FROM pgduet.tombstone" >/dev/null 2>&1 && fail "app_rw can read pgduet.tombstone" || pass "app_rw has no access to the pgduet schema"

# --- 7. conflicts, partition and heal done by the non-superuser -------------
partition_duet() {
    da "ALTER SUBSCRIPTION pgduet_sub DISABLE" >/dev/null; db "ALTER SUBSCRIPTION pgduet_sub DISABLE" >/dev/null
    wait_until 20 _worker_gone sa pgduet_sub; wait_until 20 _worker_gone sb pgduet_sub
}
heal_duet() { da "ALTER SUBSCRIPTION pgduet_sub ENABLE" >/dev/null; db "ALTER SUBSCRIPTION pgduet_sub ENABLE" >/dev/null; }
partition_duet && pass "duet stops its own subscriptions (partition)" || fail "duet stops its own subscriptions"
appa "UPDATE items SET name = 'A' WHERE id = 10" >/dev/null
appa "INSERT INTO notes VALUES (500, 'from A')" >/dev/null
appb "DELETE FROM notes WHERE id = 2" >/dev/null
sleep 0.1
appa "UPDATE notes SET body = 'A was here, after the delete on B' WHERE id = 2" >/dev/null
appb "UPDATE items SET name = 'B' WHERE id = 10" >/dev/null
appb "INSERT INTO notes VALUES (500, 'from B')" >/dev/null
heal_duet
converged "conflicts resolved with a non-superuser subscription owner"
both "SELECT name FROM items WHERE id = 10" B "update conflict: the later update wins on both nodes"
both "SELECT body FROM notes WHERE id = 500" "from B" "insert conflict: the later insert wins on both nodes"
both "SELECT count(*) FROM notes WHERE id = 2" 0 "delete against update: the delete wins on both nodes"
eq "$(sb "SELECT count(*) FROM pgduet.conflict_log WHERE kind = 'update_stale'")" 1 "B logged A's stale update"
both "SELECT count(*) > 0 FROM pgduet.conflict_log WHERE kind = 'insert_exists'" t "both nodes logged the insert conflict"
eq "$(sa "SELECT count(*) FROM pgduet.conflict_log WHERE kind = 'delete_over_update'")" 1 "A logged that the delete beat its update"

# --- 8. status, conflicts, ddl ------------------------------------------------
out="$(pgduet status 2>&1)"; rc=$?
eq "$rc" 0 "status as duet"
case "$out" in *MISSING*|*"NOT RUNNING"*|*DISABLED*) fail "status shows a problem: $out" ;; *) pass "status sees subscription, apply worker and slot" ;; esac
# PostgreSQL shows the columns of pg_stat_replication other than pid only to
# members of pg_read_all_stats, even to the role the WAL sender runs as.
sender_states() {
    local j; j="$(pgduet status --json 2>/dev/null)"
    printf '%s/%s' "$(sa "SELECT coalesce((\$j\$$j\$j\$::jsonb) #>> '{a,sender,state}', '-')")" \
                   "$(sa "SELECT coalesce((\$j\$$j\$j\$::jsonb) #>> '{b,sender,state}', '-')")"
}
eq "$(sender_states)" "-/-" "without pg_read_all_stats, status cannot see the WAL sender state (documented)"
sboth "GRANT pg_read_all_stats TO duet"
eq "$(sender_states)" "streaming/streaming" "with pg_read_all_stats, status sees the WAL sender state"
sboth "REVOKE pg_read_all_stats FROM duet"
out="$(pgduet conflicts --limit 5 2>&1)"; rc=$?
eq "$rc" 0 "conflicts as duet"
out="$(pgduet ddl "ALTER TABLE items ADD COLUMN tag text" 2>&1)"; rc=$?
eq "$rc" 0 "ddl ALTER TABLE as duet"
appa "UPDATE items SET tag = 'x' WHERE id = 1" >/dev/null
appb "UPDATE items SET tag = 'y' WHERE id = 5" >/dev/null
converged "after ddl as duet"

# --- 9. the CLI itself in a throwaway container, also without root -----------
out="$(docker run --rm --label "$PG_TEST_LABEL" --name "$UCLI" --network "$UNET" --pull never --memory 256m \
        --user postgres --cap-drop ALL --security-opt no-new-privileges \
        -v "$REPO:/pgduet:ro" \
        -e PGPASSWORD -e PGDUET_A_DSN -e PGDUET_B_DSN -e PGDUET_A_PEER_DSN -e PGDUET_B_PEER_DSN \
        --entrypoint /pgduet/bin/pgduet "$CLIENT_IMAGE" verify --wait 30 2>&1)"; rc=$?
eq "$rc" 0 "pgduet verify runs in a docker run --rm container as UID 999"
has "$out" "OK     public.items" "and compares the tables"

# --- 10. teardown as the non-superuser ---------------------------------------
out="$(pgduet teardown --yes --purge 2>&1)"; rc=$?
eq "$rc" 0 "teardown --purge as duet"
[ "$rc" = 0 ] || printf '%s\n' "$out" | sed 's/^/        /'
inspection="$(cat "$TEST_DIR/../sql/check-teardown.sql")" || exit 1
eq "$(da "$inspection")" "t|t|t|t" "duet can confirm removal on A"
eq "$(db "$inspection")" "t|t|t|t" "duet can confirm removal on B"
both "SELECT count(*) FROM pg_subscription" 0 "no subscription left"
both "SELECT count(*) FROM pg_replication_slots" 0 "no replication slot left"
both "SELECT count(*) FROM pg_publication" 0 "no publication left"
both "SELECT to_regnamespace('pgduet') IS NULL" t "schema pgduet dropped"
both "SELECT count(*) FROM information_schema.columns WHERE column_name LIKE 'pgduet\\_%'" 0 "pgduet_* columns dropped"
finish
