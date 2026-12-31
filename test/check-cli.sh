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
case "$sql" in
    *"-- ddl outcome"*)
        if [ "$1" = "host=${STUB_FAIL_NODE:-}" ]; then
            printf '%s\n' "${STUB_TAG:-}"
            exit "${STUB_STATUS:-3}"
        fi
        ;;
esac
case "$sql" in
    *'\qecho pgduet-end :QUIET :ON_ERROR_STOP :LAST_ERROR_SQLSTATE'*)
        # A successful script has to reach the trailer and still report errors.
        if [ "$1" = "host=${STUB_FINISH_NODE:-}" ]; then
            case "$STUB_FINISH" in
                short) exit 0 ;;
                quiet) echo "pgduet-end 1 1 00000"; exit 0 ;;
                ignored) echo "pgduet-end off 1 22012"; exit 0 ;;
                keepgoing) echo "pgduet-end off off 00000"; exit 0 ;;
                rollback) echo ROLLBACK ;;
                prepared) echo 'PREPARE TRANSACTION' ;;
                twice) echo 'pgduet-end off 1 00000' ;;
                value) echo '| PREPARE TRANSACTION |' ;;
                *) exit 5 ;;
            esac
        fi
        echo 'pgduet-end off 1 00000'
        exit 0 ;;
esac
case "$sql" in *"SELECT pgduet.refresh_table("*) [ "${STUB_REFRESH:-ok}" = ok ] || exit 3 ;; esac
case "$sql" in
    *"WITH expected(pubname, rel)"*) echo '1|1|1|1|1|0|0' ;;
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

# A zero exit from psql does not prove it ran the whole file or committed.
for node in a b; do
    for how in short quiet ignored keepgoing rollback prepared twice; do
        : > "$work/args"
        if out=$(STUB_FINISH_NODE=$node STUB_FINISH=$how bin/pgduet ddl "SELECT 1" 2>&1); then
            bad "ddl accepted $how on $node"
        else
            rc=$?
        fi
        same "$rc" 3 "uncertain script end ($node, $how)"
        case "$out" in
            *"rolled back there"*|*"done on both nodes"*) bad "unexpected assurance ($node, $how)" ;;
            *"pg_prepared_xacts"*) ;;
            *) bad "missing inspection advice ($node, $how): $out" ;;
        esac
        if [ "$node" = a ] && grep -q '^host=b ' "$work/args"; then bad "touched B after $how on A"; fi
    done
done
STUB_FINISH_NODE=a STUB_FINISH=value bin/pgduet ddl "SELECT 'PREPARE TRANSACTION'" 2>/dev/null ||
    bad "a query value is not a command tag"

# An absent command tag cannot prove rollback after a connection or client failure.
for node in a b; do
    for code in 1 2 3; do
        : > "$work/args"
        if out=$(STUB_FAIL_NODE=$node STUB_STATUS=$code bin/pgduet ddl "SELECT 1 -- ddl outcome" 2>&1); then
            bad "unexpected success after psql exit $code on $node"
        else
            rc=$?
        fi
        if [ "$node" = a ] && grep -q '^host=b ' "$work/args"; then bad "touched B after failure on A"; fi
        if [ "$code" = 3 ]; then
            case "$out" in *"rolled back there"*) ;; *) bad "missing rollback after SQL error on $node" ;; esac
            if [ "$node" = a ]; then same "$rc" 1 "script error on A"; else same "$rc" 3 "failure on B"; fi
        else
            same "$rc" 3 "unconfirmed outcome on $node"
            case "$out" in *"rollback could not be confirmed"*) ;; *) bad "unconfirmed outcome on $node: $out" ;; esac
        fi
    done
done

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

echo "offline psql hand-over checks passed"
