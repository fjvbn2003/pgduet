#!/usr/bin/env bash
# pgbench can print partial numbers after errors. No failed run has a median.
set -eu
cd "$(dirname "$0")"
. ./bench-report.sh
sample='number of transactions actually processed: 19476
number of failed transactions: 0 (0.000%)
latency average = 4.105 ms
latency stddev = 0.620 ms
tps = 1947.673420 (without initial connection time)'
[ "$(bench_metrics <<< "$sample")" = $'19476\t1947.673420\t4.105\t0.620' ]
for broken in "" "$sample"$'\n'"$sample" \
    "${sample/transactions: 0/transactions: 1}" "${sample/: 19476/: 0}" \
    "${sample/4.105/NAN}" "${sample/1947.673420/0}" "${sample/1947.673420/1.2.3}" \
    "${sample/failed transactions/missing}" "${sample/latency stddev/missing}" \
    "${sample/tps =/missing}"; do
    if bench_metrics <<< "$broken" >/dev/null; then
        echo "accepted a failed or incomplete pgbench run" >&2
        exit 1
    fi
done
bench_count 2 2
for invalid in "" 0 1 3.2 '1+2' '-3' 09 '2;exit 1' 9999999999999999999; do
    if bench_count "$invalid" 2; then echo "accepted an invalid run count" >&2; exit 1; fi
done
for order in none,plain,pgduet plain,pgduet,none pgduet,none,plain \
             none,pgduet,plain pgduet,plain,none plain,none,pgduet; do
    [ "$(bench_order "$order" | paste -sd, -)" = "$order" ]
done
for invalid in "" none pgduet,none none,none,plain plain,pgduet,plain \
    pgduet,none,other 'none,plain,pgduet,' 'plain pgduet none' 'none,plain,pgduet;exit 1' \
    $'none,plain,pgduet\n' $'none,plain,pgduet\nplain,none,pgduet'; do
    if bench_order "$invalid" >/dev/null; then echo "accepted invalid order" >&2; exit 1; fi
done
# An invalid experiment must fail before the harness claims containers
# or enters disposable DSN mode. No server is needed for this test.
test_preflight() {
    local err rc
    rc=0
    err=$(env PGDUET_MODE=dsn BENCH=1 PGDUET_TEST_DISPOSABLE=no "$@" bash ./run.sh 2>&1) || rc=$?
    [ "$rc" = 2 ] && [[ "$err" == *"BENCH_"* ]] || {
        echo "benchmark checks did not run before setup" >&2; exit 1
    }
}
test_preflight BENCH_ORDER=pgduet,none,none
test_preflight BENCH_RUNS=1
test_preflight BENCH_SECS=-5
test_preflight BENCH_CLIENTS=bad
test_preflight BENCH_SCALE=0
results=$'pgduet\t1\t15\t4\t0.3\t1\t150\npgduet\t2\t24\t6\t1\t0.2\t240'
order=pgduet,plain,none
if bench_complete "$order" 2 <<< "$results"; then echo "accepted one mode" >&2; exit 1; fi
results+=$'\nplain\t1\t22\t4\t1\t0.1\t220\nplain\t2\t20\t4\t1\t0.1\t200'
results+=$'\nnone\t1\t50\t3\t1\t-\t500\nnone\t2\t55\t3\t1\t-\t550'
bench_complete "$order" 2 <<< "$results"
for wrong in "${results/pgduet/none}" "${results/24/0}" "${results/0.2/-}" \
    "${results/550/0}" "$results"$'\n'"$results" "${results/2/1}" \
    "${results/none/pgduet}" "${results/55/NaN}"; do
    if bench_complete "$order" 2 <<< "$wrong"; then echo "accepted an incomplete report" >&2; exit 1; fi
done
echo "offline benchmark checks passed"
