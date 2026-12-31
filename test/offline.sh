#!/usr/bin/env bash
# Invalid input must be rejected before invoking psql, on every supported bash.
set -eu
cd "$(dirname "$0")/.."
export PGDUET_A_DSN=unused PGDUET_B_DSN=unused PGDUET_PSQL=false
rejections=0
reject() {
    local message="$1" out
    shift
    if out=$(bin/pgduet "$@" 2>&1) || [[ $out != *"$message"* ]]; then
        printf 'expected rejection (%s), got %s\n' "$message" "$out" >&2
        exit 1
    fi
    rejections=$((rejections + 1))
}
reject "invalid table name" conflicts --table $'public.acct\nanother'
reject "invalid table name" add-table $'\npublic.acct'
reject "must be a number" conflicts --limit $'1\n2'
reject "must be a number" wait --timeout $'30\n'
reject "must be a number" verify --wait '1 day'
reject "upgrade takes" upgrade --dryrun
reject "upgrade takes" upgrade --dry-run --dry-run
reject "schema.table" verify --require-table acct
reject "schema.table" verify --require-table 'public.acct;'
reject "schema.table" verify --require-table ''
reject "--wait must be" verify --wait ''
reject "--allow-unmanaged needs" verify --allow-unmanaged acct
reject "--allow-unmanaged needs" verify --allow-unmanaged $'public.acct\npublic.orders'
unset PGDUET_A_DSN PGDUET_B_DSN
reject "--check-drain needs" check --check-drain
reject "--check-drain needs" check --check-drain --writer none
reject "--check-drain needs" check --check-drain --app-role shop --writer a
reject "--check-drain needs" check --app-role shop --writer b --check-drain
reject "--check-drain needs" check --check-drain --node a --app-role shop --writer none
reject "duplicate --check-drain" check --check-drain --app-role shop --writer none --check-drain
bin/pgduet check --help >/dev/null
if out=$(bin/pgduet --config /dev/null check --json); then exit 1; else rc=$?; fi
case "$rc $out" in
    '1 '*'"healthy":false'*'a_unconfigured'*'b_unconfigured'*) ;;
    *) echo "unconfigured probes must fail without opening a default connection" >&2; exit 1 ;;
esac
echo "$rejections invalid inputs rejected. Help and unconfigured checks passed."
test/ownership.sh
bash test/assertions.sh
bash test/check-benchmark.sh
bash test/check-series.sh
bash test/check-scenarios.sh
bash test/check-cli.sh

# The recorded example and "pgduet serve" are optional for Bash-only installations.
if command -v python3 >/dev/null 2>&1; then
    python3 -B test/test_replay.py
    python3 -B test/test_drain.py
    python3 -B test/test_serve.py
    python3 -B test/test_routing_examples.py
fi
