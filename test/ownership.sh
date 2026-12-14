#!/usr/bin/env bash
# No Docker needed. Simulate an unrelated container, a pre-existing network,
# a failed inventory request and replacement of a fixed name during cleanup.
set -eu
cd "$(dirname "$0")"
. ./rig.sh
trace=$(mktemp)
trap 'rm -f "$trace"' EXIT
ours=$(printf 'a%.0s' {1..64})
ours_net=$(printf 'b%.0s' {1..64})
docker() {
    printf '%s\n' "$*" >> "$trace"
    case "$*" in
        'container ls '*--filter*) [[ $* == *"label=$PG_TEST_LABEL"* ]] || return 1; echo "$ours" ;;
        'network ls '*--filter*) [[ $* == *"label=$PG_TEST_LABEL"* ]] || return 1; echo "$ours_net" ;;
        'container ls '*) [ "$case_name" != failed ] || return 1
            if [ "$case_name" = occupied ]; then echo pgduet-a; else echo unrelated; fi ;;
        'network ls '*) if [ "$case_name" = network ]; then echo pgduet-net; else echo other; fi ;;
        "rm -f -v $ours"|"network rm $ours_net") ;;
        *) echo "unexpected docker call" >&2; return 1 ;;
    esac
}
for case_name in occupied failed network; do
    if pg_test_claim pgduet-net pgduet-a pgduet-b 2>/dev/null; then echo "must stop on $case_name"; exit 1; fi
done
if grep -qE '(^| )rm ' "$trace"; then exit 1; fi
case_name=clean
pg_test_claim pgduet-net pgduet-a pgduet-b
first=$PG_TEST_LABEL
pg_test_claim pgduet-net pgduet-a pgduet-b
[ "$first" != "$PG_TEST_LABEL" ]
pg_test_cleanup
grep -qx "rm -f -v $ours" "$trace"
grep -qx "network rm $ours_net" "$trace"
if grep -qE 'rm .*pgduet' "$trace"; then echo 'cleanup by name is unsafe'; exit 1; fi
echo 'Container ownership guards passed'
