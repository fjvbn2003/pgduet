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
echo "offline benchmark checks passed"
