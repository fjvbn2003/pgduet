#!/usr/bin/env bash
# Test the test harness without either Docker or PostgreSQL.
set -eu
cd "$(dirname "$0")"
export PGDUET_MODE=dsn PGDUET_TEST_A_HOST=a.invalid PGDUET_TEST_B_HOST=b.invalid
export PGDUET_TEST_MAJOR_A=16 PGDUET_TEST_MAJOR_B=16 PGDUET_PSQL=false
export PGDUET_TEST_RESULTS
PGDUET_TEST_RESULTS=$(mktemp)
trap 'rm -f "$PGDUET_TEST_RESULTS"' EXIT

unset PGDUET_TEST_DISPOSABLE
if out=$(bash -c '. ./lib.sh' 2>&1) || [[ "$out" != *PGDUET_TEST_DISPOSABLE* ]]; then
    echo "dsn mode must require disposable test servers" >&2
    exit 1
fi
for typo in t00_misspelled ''; do
    if out=$(PGDUET_MODE=invalid bash ./run.sh t00 "$typo" 2>&1) || [[ "$out" != *"unknown test"* ]]; then
        echo "all test selections must be validated before accessing the pair" >&2
        exit 1
    fi
done

export PGDUET_TEST_DISPOSABLE=yes
. ./lib.sh
# In Bash 3.2 a JSON path in a command substitution used to expand into
# three empty arguments. Comparing the first two counted a false pass.
eq '' '' '' f "must not pass" >/dev/null
ne a b "must not pass" extra >/dev/null
both '' '' '' f "must not pass" >/dev/null
pass '' >/dev/null
[ "$T_FAILS" = 4 ] && [ "$(grep -c '^FAIL' "$RESULTS")" = 4 ] || exit 1
eq 'f' 'f' 'well formed comparison' >/dev/null
[ "$(grep -c '^PASS' "$RESULTS")" = 1 ]
echo "offline test harness checks passed"
