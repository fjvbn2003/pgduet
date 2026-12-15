#!/usr/bin/env bash
# Synthetic pgbench TSVs, including a warm-up that must not affect the result.
set -euo pipefail
cd "$(dirname "$0")"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
for order in none,plain,pgduet pgduet,plain,none plain,pgduet,none \
             none,pgduet,plain pgduet,none,plain plain,none,pgduet; do
    path="$dir/${order//,/-}.tsv"
    IFS=, read -r -a names <<< "$order"
    for name in "${names[@]}"; do
        case "$name" in
            none) tps=110 lag=- ;;
            plain) tps=100 lag=0.1 ;;
            pgduet) tps=90 lag=0.4 ;;
        esac
        for i in 1 2 3 4; do
            speed=$((tps + 3 - i))
            if [ "$i" = 1 ]; then speed=999; fi
            printf '%s\t%s\t%s\t1.2\t0.1\t%s\t100\n' "$name" "$i" "$speed" "$lag"
        done
    done > "$path"
done
summary=$(bash ./bench-series.sh "$dir")
[ "$(grep -c '%$' <<< "$summary")" = 7 ]
[ "$(tail -1 <<< "$summary")" = $'median\t110.00\t100.00\t90.00\t-10.00%' ]
reject() {
    local out rc=0
    out=$(bash ./bench-series.sh "$dir" 2>/dev/null) || rc=$?
    [ "$rc" != 0 ] && [ -z "$out" ] || { echo "accepted an incomplete series" >&2; exit 1; }
}
mv "$path" "$dir/old"
reject
cp "$dir/none-plain-pgduet.tsv" "$path"
reject
head -n 9 "$dir/old" >"$path"
reject
awk -F '\t' '$2 < 4' "$dir/old" >"$path"
reject
echo "offline order comparison passed"
