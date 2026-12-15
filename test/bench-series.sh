#!/usr/bin/env bash
# Read one TSV per ordering of the same three pgbench modes. The caller
# must supply matching workloads. No server, credentials or runtime needed.
set -euo pipefail
export LC_ALL=C
[ "$#" = 1 ] && [ -d "$1" ] || { echo "usage: bench-series.sh DIRECTORY" >&2; exit 2; }
. "$(dirname "$0")/bench-report.sh"

median() {
    sort -n | awk '{ a[NR]=$1 } END {
        if (!NR) exit 1
        if (NR%2) print a[(NR+1)/2]
        else printf "%.12f\n",(a[NR/2]+a[NR/2+1])/2
    }'
}

series() {
    local dir=$1 order file runs count='' name row value
    for order in none,plain,pgduet pgduet,plain,none plain,pgduet,none \
                 none,pgduet,plain pgduet,none,plain plain,none,pgduet; do
        file="$dir/${order//,/-}.tsv"
        [ -f "$file" ] && [ ! -L "$file" ] || { echo "missing file for $order" >&2; return 1; }
        runs=$(awk 'END {print NR/3}' < "$file") || return 1
        if ! bench_complete "$order" "$runs" < "$file" || [ "${count:-$runs}" != "$runs" ]; then
            echo "incomplete, inconsistent or out of order samples for $order" >&2
            return 1
        fi
        count=$runs
        row=$order
        for name in none plain pgduet; do
            value=$(awk -F '\t' -v m="$name" '$1==m && $2>1 { print $3 }' < "$file" | median) || return 1
            row+=$'\t'"$value"
        done
        awk -F '\t' '{ printf "%s\t%.12f\n",$0,100*($4/$3-1) }' <<< "$row" || return 1
    done
}

# Buffer the rows until every input passes. The median of the six
# differences is computed before rounding, separately from absolute TPS.
rows=$(series "$1")
aggregate=median
for c in 2 3 4 5; do
    value=$(cut -f "$c" <<< "$rows" | median)
    aggregate+=$'\t'"$value"
done
printf 'order\tnone_tps\tplain_tps\tpgduet_tps\tchange_vs_plain\n'
printf '%s\n%s\n' "$rows" "$aggregate" |
    awk -F '\t' '{printf "%s\t%.2f\t%.2f\t%.2f\t%+.2f%%\n", $1, $2, $3, $4, $5}'
