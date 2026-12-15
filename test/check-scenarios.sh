#!/usr/bin/env bash
# Reject ambiguous destructive scenario requests before reading server settings.
set -eu
cd "$(dirname "$0")"
export PGDUET_MODE=offline-invalid
expect_rejection() {
    local required=$1 message
    shift
    if message=$(bash ./scenarios.sh "$@" 2>&1) || [[ $message != *"$required"* ]]; then
        printf 'missing rejection (%s), got %s\n' "$required" "$message" >&2
        exit 1
    fi
}
expect_rejection 'unknown scenario' ''
expect_rejection 'unknown scenario' 's1 s2'
expect_rejection 'unknown scenario' s3b s1 bad
expect_rejection 'unknown scenario' 's*'
expect_rejection 'unknown scenario' 's3b '
expect_rejection 'PGDUET_MODE must be' s3b s1 s4
expect_rejection 'PGDUET_MODE must be'
echo "offline scenario selection passed"
