# shellcheck shell=bash
# This file is sourced in a separate bash process for each test fixture.
# A fresh label binds cleanup to the objects created by that process.
pg_test_claim() {
    local network=$1 networks containers name token
    shift
    PG_TEST_LABEL=
    containers=$(docker container ls --all --format '{{.Names}}') || return 1
    networks=$(docker network ls --format '{{.Name}}') || return 1
    for name in "$@"; do
        if grep -Fqx -- "$name" <<< "$containers"; then
            echo "test container name already in use: $name. No objects removed." >&2
            return 1
        fi
    done
    if grep -Fqx -- "$network" <<< "$networks"; then
        echo "test network name already in use: $network. No objects removed." >&2
        return 1
    fi
    token=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n') || return 1
    [[ "$token" =~ ^[0-9a-f]{32}$ ]] || return 1
    PG_TEST_LABEL="io.github.fjvbn2003.pgduet.test=$token"
}

pg_test_cleanup() {
    local ids id rc=0
    [ -n "${PG_TEST_LABEL:-}" ] || return 1
    ids=$(docker container ls --quiet --all --no-trunc --filter "label=$PG_TEST_LABEL") || return 1
    for id in $ids; do
        [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 1
        docker rm -f -v "$id" >/dev/null || rc=1
    done
    ids=$(docker network ls --quiet --no-trunc --filter "label=$PG_TEST_LABEL") || return 1
    for id in $ids; do
        [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 1
        docker network rm "$id" >/dev/null || rc=1
    done
    return "$rc"
}
