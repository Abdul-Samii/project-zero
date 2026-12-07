
#!/usr/bin/env bash

set -eu

mkdir -p results/pool

for CONNS in 10 1 2 4 8 16; do

    echo "================================"
    echo "Testing DB_MAX_CONNS=$CONNS"
    echo "================================"

    DB_MAX_CONNS=$CONNS docker compose up \
        -d --no-deps --force-recreate api

    for attempt in $(seq 1 30); do
        if curl -fsS http://localhost:8080/health >/dev/null; then
            break
        fi
        sleep 1
    done

    curl -fsS http://localhost:8080/health >/dev/null

    echo "Warming up..."

    k6 run -e RATE=100 load-tests/baseline.js \
        > "results/pool/warmup-$CONNS.log" 2>&1

    for svc in api db; do
        echo "=== $svc ==="
        docker compose exec -T "$svc" \
            cat /sys/fs/cgroup/cpu.stat
    done > "results/pool/cpu-before-$CONNS.txt"

    echo "Running benchmark..."

    k6 run -e RATE=3000 load-tests/baseline.js \
        > "results/pool/pool-$CONNS.log" 2>&1 \
        || echo "Benchmark thresholds crossed"

    for svc in api db; do
        echo "=== $svc ==="
        docker compose exec -T "$svc" \
            cat /sys/fs/cgroup/cpu.stat
    done > "results/pool/cpu-after-$CONNS.txt"

    echo "Experiment completed: $CONNS connections"

    sleep 15

done

echo "All experiments completed."
echo "Results available in results/pool/"
