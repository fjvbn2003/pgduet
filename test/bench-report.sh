# shellcheck shell=bash
bench_count() {
    [[ "$1" =~ ^[1-9][0-9]{0,8}$ ]] && [ "$1" -ge "$2" ]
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
