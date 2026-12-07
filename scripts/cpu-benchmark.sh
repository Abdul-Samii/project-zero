
#!/usr/bin/env bash

set -eu

DIR="results/v06-cpu-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"

export DB_MAX_CONNS=4
export TICKET_CACHE_TTL=1ms

for SPLIT in "60:40" "80:20" "85:15"; do

    API_PERCENT="${SPLIT%:*}"
    DB_PERCENT="${SPLIT#*:}"

    export API_CPU="0.$API_PERCENT"
    export DB_CPU="0.$DB_PERCENT"

    echo "================================"
    echo "API CPU=$API_CPU DB CPU=$DB_CPU"
    echo "================================"

    docker compose up -d --wait db

    docker compose up -d \
        --no-deps --force-recreate api

    curl -fsS --retry 20 --retry-connrefused \
        --retry-delay 1 http://localhost:8080/health

    for svc in api db; do
        docker inspect "$(docker compose ps -q "$svc")" \
            --format '{{.Name}} CPU={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}}'
    done > "$DIR/config-$API_PERCENT.txt"

    docker compose logs api --tail=10 \
        >> "$DIR/config-$API_PERCENT.txt"

    k6 run -e RATE=100 load-tests/baseline.js \
        > "$DIR/warmup-$API_PERCENT.log" 2>&1

    for RATE in 5000 10000; do

        PREFIX="$DIR/cpu-$API_PERCENT-rate-$RATE"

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

        echo "Completed: API=$API_CPU RATE=$RATE STATUS=$STATUS"

        sleep 15

    done

done

ZIP="$(basename "$DIR").zip"

zip -r "$ZIP" "$DIR" compose.yaml

echo "All experiments completed."
echo "Share this file: $ZIP"
