
#!/usr/bin/env bash

set -eu

DIR="results/v05-cache-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"

for TTL in 0s 1ms 10ms 50ms 100ms; do

    echo "================================"
    echo "Testing cache TTL=$TTL"
    echo "================================"

    DB_MAX_CONNS=4 TICKET_CACHE_TTL=$TTL \
        docker compose up -d --no-deps --force-recreate api

    curl -fsS --retry 20 --retry-connrefused \
        --retry-delay 1 http://localhost:8080/health

    docker compose logs api --tail=10 \
        > "$DIR/config-$TTL.txt"

    echo "Warming up..."

    k6 run -e RATE=100 load-tests/baseline.js \
        > "$DIR/warmup-$TTL.log" 2>&1

    for RATE in 5000 10000; do

        PREFIX="$DIR/ttl-$TTL-rate-$RATE"

        echo "Testing TTL=$TTL at $RATE RPS"

        for svc in api db; do
            echo "=== $svc ==="
            docker compose exec -T "$svc" \
                cat /sys/fs/cgroup/cpu.stat
        done > "$PREFIX-cpu-before.txt"

        STATUS=0

        k6 run -e RATE=$RATE load-tests/baseline.js \
            > "$PREFIX-k6.log" 2>&1 || STATUS=$?

        echo "$STATUS" > "$PREFIX-exit-code.txt"

        for svc in api db; do
            echo "=== $svc ==="
            docker compose exec -T "$svc" \
                cat /sys/fs/cgroup/cpu.stat
        done > "$PREFIX-cpu-after.txt"

        echo "Completed: TTL=$TTL RATE=$RATE STATUS=$STATUS"

        sleep 15

    done

done

ZIP="$(basename "$DIR").zip"

zip -r "$ZIP" "$DIR" main.go compose.yaml

echo "================================"
echo "All benchmarks completed."
echo "Share this file: $ZIP"
echo "================================"
