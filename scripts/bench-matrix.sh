#!/bin/sh
# Runs the lifecycle benchmark for each vCPU and memory setting in the plan,
# plus the -debug kernel at the default size. Results go to benchmarks/.
set -eu
cd "$(dirname "$0")/.."
BIN="${BIN:-.build/out/Products/Debug/sandbox-spike}"
RUNS="${RUNS:-20}"
for cpus in 1 2; do
    for memory in 1024 2048 4096; do
        "$BIN" bench --runs "$RUNS" --cpus "$cpus" --memory "$memory"
    done
done
"$BIN" bench --runs "$RUNS" --cpus 2 --memory 1024 --debug-kernel
