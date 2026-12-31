#!/usr/bin/env bash
# What the CLI hands to psql, checked with a stand-in for psql: no server needed.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -f "$work/psql" "$work/args" "$work/sql"; rmdir "$work"' EXIT
cat > "$work/psql" <<'STUB'
#!/usr/bin/env bash
sql=$(cat)
printf '%s\n' "$*" >> "$STUB_DIR/args"
printf '%s\n' "$sql" >> "$STUB_DIR/sql"
case "$sql" in *"SELECT pgduet.refresh_table("*) [ "${STUB_REFRESH:-ok}" = ok ] || exit 3 ;; esac
case "$sql" in
    *"WITH expected(pubname, rel)"*) echo '1|1|1|1|1|0|0' ;;
    *"WITH unmanaged AS ("*)
        if [ "$1" = host=b ] && [ "${STUB_UNMANAGED:-}" = error ]; then exit 3; fi
        case "$sql" in *"SELECT count(*) FROM unmanaged"*) echo "${STUB_COUNT:-0}"; exit 0 ;; esac
        case "${STUB_UNMANAGED:-}" in
            '') ;;
            many) for i in 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31; do printf 'A\tpublic.m%s\n' "$i"; done ;;
            *) if [ "$1" = host=a ]; then printf 'A\tpublic.a|b\nA\tpublic.half\nA\tpublic.payments\n'
               else printf 'B\tpublic.Late\nB\tpublic.payments\n'; fi ;;
        esac ;;
    *"ISOLATION LEVEL REPEATABLE READ"*)
        shape=1111111111111111111111111111111111111111111111111111111111111111
        echo "public.acct|$shape|1|7"
        if [ "$1" = host=b ] && [ -n "${STUB_UNMANAGED:-}" ]; then echo "public.half|$shape|0|0"; fi ;;
    *"WITH login AS ("*)
        row='1|0|0|0|11111111111111111111111111111111'
        case " $* " in
            *" drain=true "*)
                if [ "$1" = host=b ]; then
                    case "${STUB_DRAIN:-}" in
                        missing) echo "$row"; exit 0 ;;
                        short) echo "$row|0"; exit 0 ;;
                        extra) echo "$row|0|0|0"; exit 0 ;;
                        unknown) echo "$row|0|2"; exit 0 ;;
                        junk) echo "$row|0|0"; echo unexpected; exit 0 ;;
                        error) echo "$row|0|0"; exit 3 ;;
                        both) echo "$row|1|1"; exit 0 ;;
                    esac
                fi
                echo "$row|0|0" ;;
            *) echo "$row" ;;
        esac ;;
    *"AS installed "*)
        if [ "$1" = host=b ]; then
            case "${STUB_TEARDOWN:-}" in
                second-unreachable) exit 3 ;;
                second-wrong) echo wrong_node; exit 0 ;;
                second-read-only) echo read_only; exit 0 ;;
                second-collision) echo conflict; exit 0 ;;
                second-subscription) echo foreign_subscription; exit 0 ;;
            esac
        fi
        case "${STUB_TEARDOWN:-}" in
            schema-error) echo empty; exit 3 ;;
            schema-empty) exit 0 ;;
            schema-bad) echo unknown ;;
            empty) echo empty ;;
            *) echo installed ;;
        esac ;;
    *"FROM pg_replication_slots"*)
        case "${STUB_TEARDOWN:-}" in
            slot-error) exit 3 ;;
            slot-active) echo active ;;
            slot-bad) echo unknown ;;
            drop-error) echo inactive ;;
            *) echo absent ;;
        esac ;;
    *"SELECT pg_drop_replication_slot("*) exit 3 ;;
esac
STUB
chmod +x "$work/psql"
export STUB_DIR="$work" PGDUET_PSQL="$work/psql"
bad() { printf '%s\n' "$1" >&2; exit 1; }
same() { [ "$1" = "$2" ] || bad "$3: expected [$2], got [$1]"; }

# ddl: the SQL is in on both nodes, but the triggers could not be regenerated
export PGDUET_A_DSN=host=a PGDUET_B_DSN=host=b
bin/pgduet ddl "SELECT 1" 2>/dev/null || bad "ddl must succeed when every step does"
if out=$(STUB_REFRESH=fail bin/pgduet ddl "SELECT 1" 2>&1); then bad "ddl must not exit 0 when trigger regeneration failed"; else rc=$?; fi
same "$rc" 1 "exit status of ddl after a failed regeneration"
case "$out" in *"do not run it again"*) ;; *) bad "ddl must say that the SQL itself is in place: $out" ;; esac

# The preview asks both databases. Even --yes must not turn it into a purge.
for args in '--dry-run' '--purge --dry-run' '--dry-run --yes --purge'; do
    : > "$work/sql"
    # shellcheck disable=SC2086
    out="$(bin/pgduet teardown $args </dev/null 2>&1)" || bad "preview failed for $args: $out"
    same "$(grep -c '^BEGIN READ ONLY;' "$work/sql")" 2 "one read-only preview on each node"
    if grep -Eq 'DROP |ALTER |pg_drop_replication_slot|remove_table' "$work/sql"; then
        bad "teardown preview changed a node"
    fi
    case "$out" in *"node a"*"node b"*"no changes"*) ;; *) bad "incomplete preview: $out" ;; esac
done
if STUB_TEARDOWN=second-wrong bin/pgduet teardown --dry-run </dev/null >/dev/null 2>&1; then
    bad "the preview must reject a wrong peer"
fi

# Resolve both node identities before either subscription can be dropped.
for failure in second-unreachable second-wrong second-read-only second-collision second-subscription; do
    : > "$work/sql"
    if out=$(STUB_TEARDOWN="$failure" bin/pgduet teardown --yes --purge 2>&1); then
        bad "teardown accepted $failure"
    else
        same "$?" 1 "exit status of teardown for $failure"
    fi
    case "$out" in *"node b"*) ;; *) bad "teardown must identify node b: $out" ;; esac
    if [ "$failure" = second-subscription ]; then
        case "$out" in *"pgduet_sub"*"slot"*"publication"*) ;; *) bad "name the subscription settings to inspect: $out" ;; esac
    fi
    if grep -Eq 'DROP |ALTER |pg_drop_replication_slot|remove_table' "$work/sql"; then
        bad "teardown sent a change before confirming both endpoints"
    fi
done

# An empty replacement database is valid. A failed inspection is not proof
# that an old slot or the pgduet schema is absent.
for failure in schema-error schema-empty schema-bad slot-error slot-bad slot-active drop-error; do
    : > "$work/sql"
    if out=$(STUB_TEARDOWN="$failure" bin/pgduet teardown --yes --purge 2>&1); then
        bad "teardown reported success after $failure"
    else
        same "$?" 1 "exit status of teardown after $failure"
    fi
    case "$out" in *"node a"*) ;; *) bad "teardown must name the affected node: $out" ;; esac
    if grep -Eq 'DROP PUBLICATION|remove_table|DROP SCHEMA' "$work/sql"; then
        bad "teardown continued after $failure"
    fi
done
: > "$work/sql"
STUB_TEARDOWN=empty bin/pgduet teardown --yes --purge 2>/dev/null || bad "teardown of empty databases must be safe to repeat"

if grep -Eq 'DROP |ALTER |pg_drop_replication_slot|remove_table' "$work/sql"; then bad "empty endpoints must see no changes"; fi

# The functions of the CLI without running a command.
eval "$(sed '$d' bin/pgduet)"

# the password of the peer connection string travels on stdin, never as an argument
: > "$work/args"; : > "$work/sql"
export PGDUET_A_PEER_DSN="host=a user=duet password='s3cr3t \\'q\\\\'"
export PGDUET_B_PEER_DSN="postgresql://duet:s3cr3t@b/app"
create_subscription b false
create_subscription a true
if grep -q s3cr3t "$work/args"; then bad "the peer password is on the psql command line"; fi
grep -q 's3cr3t' "$work/sql" || bad "the connection string never reached psql"
# psql reads \\ and \' inside single quotes as \ and '
grep -Fq "\\set conn 'host=a user=duet password=\\'s3cr3t \\\\\\'q\\\\\\\\\\' connect_timeout=10" "$work/sql" ||
    bad "wrong quoting: $(grep set "$work/sql")"
same "$(psql_quoted $'a\nb')" "'a\\nb'" "a line break must stay inside the quoted argument"

# connection string defaults: both forms libpq accepts, without overriding the user
more='connect_timeout=10 keepalives_idle=30 keepalives_interval=10 keepalives_count=3'
name='application_name=pgduet_sub'
rest="${more#* }"
more_uri="$(printf '%s' "$more" | tr ' ' '&')"
rest_uri="$(printf '%s' "$rest" | tr ' ' '&')"
same "$(sub_conn 'host=b user=u')" "host=b user=u $more $name" "key=value form"
same "$(sub_conn 'host=b connect_timeout=3')" "host=b connect_timeout=3 $rest $name" "key=value form with a timeout"
same "$(sub_conn 'postgresql://u:p@b/app')" "postgresql://u:p@b/app?$more_uri&$name" "URI"
same "$(sub_conn 'postgres://b?')" "postgres://b?$more_uri&$name" "URI with an empty parameter list"
same "$(sub_conn 'postgres://u:p?x@b/app')" "postgres://u:p?x@b/app?$more_uri&$name" "URI with a question mark in the password"
same "$(sub_conn 'postgres://b/app?user=u@x')" "postgres://b/app?user=u@x&$more_uri&$name" "URI with an @ in a parameter"
same "$(sub_conn 'postgres://b/app?sslmode=require&connect_timeout=3')" \
     "postgres://b/app?sslmode=require&connect_timeout=3&$rest_uri&$name" "URI with parameters"
same "$(dsn_has_password 'postgresql://u@b/app?sslmode=require&password=x')" t "password as a URI parameter"
same "$(dsn_has_password 'postgresql://u@b/app?sslpassword=x')" f "sslpassword is not the login password"
# An older or partial reply cannot prove the pool has drained.
export PGDUET_A_DSN=host=a PGDUET_B_DSN=host=b
check_drain() {
    bin/pgduet --config /dev/null check --app-role shop --writer none --check-drain
}
same "$(check_drain)" $'HEALTHY\nlag_bytes=0 retained_wal_bytes=0' "both logins drained"
for reply in missing short extra unknown junk error both; do
    if out=$(STUB_DRAIN="$reply" check_drain); then bad "drain accepted $reply"; else rc=$?; fi
    same "$rc" 1 "drain status for $reply"
    reason=b_drain_check
    if [ "$reply" = both ]; then reason="b_app_sessions b_prepared_transactions"; fi
    same "$out" "DEGRADED $reason"$'\nlag_bytes=0 retained_wal_bytes=0' "drain reason for $reply"
done

# Tables that pgduet does not manage. A name can hold the separator of the inventory.
report() { rc=0; out=$(bin/pgduet --config /dev/null "$@" 2>/dev/null) || rc=$?; }
row='not replicated, not compared'
report verify
same "$rc $out" '0 OK     public.acct  1 rows, hash 7' "every table is managed"
export STUB_UNMANAGED=some
report verify
same "$rc" 2 "public.half is managed on B only"
same "$(grep '^NOTE' <<< "$out")" "NOTE   public.a|b  not managed (exists on A only): $row
NOTE   public.payments  not managed (on both nodes): $row
NOTE   public.Late  not managed (exists on B only): $row" "every other table that is not managed is named once"
same "$(grep -c 'public.half' <<< "$out")" 1 "public.half has its DIFF line only"
export STUB_UNMANAGED=many
report verify
same "$rc $(grep -c '^NOTE' <<< "$out") $(tail -1 <<< "$out")" '2 21 NOTE   and 2 more (--all-managed prints every name)' "a long list is cut"
report verify --all-managed --allow-unmanaged public.m10
same "$rc $(grep -c '^FAIL' <<< "$out")" '2 21' "but complete with --all-managed"
export STUB_UNMANAGED=error
report verify
same "$rc $out" '1 ' "a list that cannot be read is an error, not an empty list"
report check
same "$rc $out" $'0 HEALTHY\nlag_bytes=0 retained_wal_bytes=0\ntables not replicated: b=unknown (names: pgduet status)' "check says so and stays healthy"
unset STUB_UNMANAGED
export STUB_COUNT=3
report check
same "$rc $out" $'0 HEALTHY\nlag_bytes=0 retained_wal_bytes=0\ntables not replicated: a=3 b=3 (names: pgduet status)' "check counts them"
for format in --json --prometheus; do
    report check "$format"
    case "$out" in *replicated:*) bad "check $format must keep its fields" ;; esac
done

echo "offline psql hand-over checks passed"
