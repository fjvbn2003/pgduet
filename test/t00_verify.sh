#!/usr/bin/env bash
# The row hash must never authorize a comparison with no coverage.
. "$(dirname "$0")/lib.sh"
if [ "$PGDUET_MODE" != docker ]; then
    echo "  SKIP  verification fixture requires disposable containers"
    exit 0
fi

# Keep these tests independent of the connection strings and contents of real deployments.
pgduet verify >/dev/null 2>&1
eq "$?" 0 "compare a healthy pair"
pgduet verify --require-table public.acct >/dev/null 2>&1
eq "$?" 0 "a required table is present on both sides"
out=$(pgduet verify --require-table public.acct --require-table public.orders 2>&1); rc=$?
case "$rc $out" in
    "1 "*"public.orders"*) pass "a second absent table cannot pass because another is present" ;;
    *) fail "missing expected table: $rc $out" ;;
esac
(PGDUET_B_DSN=$PGDUET_A_DSN pgduet verify) >/dev/null 2>&1
eq "$?" 1 "same endpoint twice is not a comparison"
(
    left=$PGDUET_A_DSN
    right=$PGDUET_B_DSN
    PGDUET_A_DSN=$right PGDUET_B_DSN=$left pgduet verify
) >/dev/null 2>&1
eq "$?" 1 "a reversed pair cannot satisfy the expected identities"

sboth "CREATE ROLE verify_reader NOLOGIN;
       GRANT USAGE ON SCHEMA pgduet TO verify_reader;
       GRANT SELECT ON ALL TABLES IN SCHEMA pgduet TO verify_reader;
       GRANT SELECT ON public.acct TO verify_reader;"
reader() {
    PGDUET_PSQL="docker exec -i -e PGPASSWORD -e PGOPTIONS=-crole=verify_reader $CC psql" pgduet verify "$@"
}
reader >/dev/null 2>&1
eq "$?" 0 "an unfiltered reader with SELECT can compare data"
sboth "ALTER TABLE public.acct ENABLE ROW LEVEL SECURITY"
eq "$(sa 'SET ROLE verify_reader; SELECT count(*) FROM public.acct')" 0 "policy hides every row from this reader"
reader --diff --fk >/dev/null 2>&1
eq "$?" 1 "matching empty RLS projections cannot pass verification"
sboth "ALTER TABLE public.acct DISABLE ROW LEVEL SECURITY;
       DROP OWNED BY verify_reader; DROP ROLE verify_reader;"

sb "ALTER TABLE public.acct ALTER COLUMN note TYPE varchar(72)" >/dev/null
eq "$(sb "SELECT format_type(atttypid, atttypmod) FROM pg_attribute
          WHERE attrelid='public.acct'::regclass AND attname='note'")" "character varying(72)" "text values still match across a type change"
pgduet verify >/dev/null 2>&1
eq "$?" 2 "the same row text in different column types is a difference"
sb "ALTER TABLE public.acct ALTER COLUMN note TYPE text" >/dev/null

# t00_init owns the two disposable databases. Preserve registration timestamps.
sboth "CREATE TABLE verify_saved AS TABLE pgduet.managed; DELETE FROM pgduet.managed"
pgduet verify >/dev/null 2>&1
eq "$?" 1 "two empty managed lists cannot pass verification"
sboth "INSERT INTO pgduet.managed SELECT * FROM verify_saved; DROP TABLE verify_saved"
pgduet verify --fk >/dev/null 2>&1
eq "$?" 0 "the restored scope verifies"
# A restored sequence may reuse a number that is already visible at its peer.
pgduet wait --timeout 30 || fail "heartbeat fixture did not catch up"
before=$(sa 'SELECT count(*) FROM pgduet.heartbeat')
(PGDUET_B_DSN=$PGDUET_A_DSN pgduet verify --wait 1) >/dev/null 2>&1
eq "$?" 1 "verify --wait refuses the same endpoint twice"
eq "$(sa 'SELECT count(*) FROM pgduet.heartbeat')" "$before" "a wrong pair cannot issue a heartbeat"
PGDUET_PARTITION=subscription partition
both 'SELECT pgduet.peer_seq() >= 1' t "both nodes retain old responses"
sboth "SELECT setval('pgduet.heartbeat_seq', 1, false)"
pgduet wait --timeout 1 >/dev/null 2>&1
eq "$?" 1 "an old receipt with the same number cannot pass while disconnected"
PGDUET_PARTITION=subscription heal
pgduet wait --timeout 30 >/dev/null 2>&1
eq "$?" 0 "current heartbeats pass even after a sequence reset"
finish
