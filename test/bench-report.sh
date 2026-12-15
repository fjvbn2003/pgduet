# shellcheck shell=bash
bench_count() {
    [[ "$1" =~ ^[1-9][0-9]{0,8}$ ]] && [ "$1" -ge "$2" ]
}

# Exactly once per mode. Reject repeated, omitted and unknown modes
# before the harness touches any database.
bench_order() {
    case "$1" in
        none,plain,pgduet|plain,pgduet,none|pgduet,none,plain|\
        none,pgduet,plain|pgduet,plain,none|plain,none,pgduet)
            printf '%s\n' "${1//,/$'\n'}" ;;
        *) return 1 ;;
    esac
}

bench_validate() {
    bench_count "${BENCH_RUNS-4}" 2 && bench_count "${BENCH_SECS-30}" 1 &&
        bench_count "${BENCH_CLIENTS-8}" 1 && bench_count "${BENCH_SCALE-10}" 1 ||
        { echo "BENCH_RUNS must be at least 2. Use positive integers for all benchmark counts." >&2; return 2; }
    bench_order "${BENCH_ORDER-none,plain,pgduet}" >/dev/null ||
        { echo "BENCH_ORDER must list none,plain,pgduet in any order, once each" >&2; return 2; }
}

# Only the time-limited, single-script mode used by bench.sh. Each field
# must occur once, including pgbench's separate failure counter.
bench_metrics() {
    LC_ALL=C awk '
        function decimal(x) { return x ~ /^[0-9]+([.][0-9]+)?$/ }
        /^number of transactions actually processed:/ { n++; done = $6 }
        /^number of failed transactions:/ { f++; failed = $5 }
        /^tps = / { t++; rate = $3 }
        /^latency average = / { a++; average = $4 }
        /^latency stddev = / { s++; stddev = $4 }
        END {
            if (n!=1 || f!=1 || t!=1 || a!=1 || s!=1 ||
                done !~ /^[1-9][0-9]*$/ || failed !~ /^0$/ ||
                !decimal(rate) || rate+0 <= 0 || !decimal(average) || !decimal(stddev))
                exit 1
            printf "%s\t%s\t%s\t%s\n", done, rate, average, stddev
        }'
}

# Verify every sample and its position before publishing the TSV. A
# partial run must never become a report, even if a tool exits zero.
bench_complete() {
    bench_order "$1" >/dev/null && bench_count "$2" 2 || return 1
    LC_ALL=C awk -F '\t' -v order="$1" -v runs="$2" '
        BEGIN { split(order, names, ",") }
        function decimal(x) { return x ~ /^[0-9]+([.][0-9]+)?$/ }
        NF != 7 || $1 != names[1 + int((NR-1)/runs)] ||
        $2 !~ /^[1-9][0-9]*$/ || $2 != 1 + (NR-1)%runs ||
        !decimal($3) || $3+0 <= 0 || !decimal($4) || !decimal($5) ||
        ($1 == "none" ? $6 != "-" : !decimal($6)) || $7 !~ /^[1-9][0-9]*$/ { bad = 1 }
        END { if (bad || NR != 3*runs) exit 1 }'
}
