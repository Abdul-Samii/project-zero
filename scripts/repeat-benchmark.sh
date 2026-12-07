
#!/usr/bin/env bash

set -eu

DIR="results/v03-repeat-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"

TRIAL=0

for CONNS in 4 8 4 8 4 8; do
    TRIAL=$((TRIAL + 1))
    PREFIX="$DIR/trial-$TRIAL-pool-$CONNS"

    echo "Testing pool=$CONNS, trial=$TRIAL"

    DB_MAX_CONNS=$CONNS docker compose up \
        -d --no-deps --force-recreate api

    curl -fsS --retry 20 --retry-connrefused \
        --retry-delay 1 \
        http://localhost:8080/health

    docker compose logs api --tail=10 \
        > "$PREFIX-config.txt"

    k6 run -e RATE=100 load-tests/baseline.js \
        > "$PREFIX-warmup.log" 2>&1

    for svc in api db; do
        echo "=== $svc ==="
        docker compose exec -T "$svc" \
            cat /sys/fs/cgroup/cpu.stat
    done > "$PREFIX-cpu-before.txt"

    STATUS=0

    k6 run -e RATE=3000 load-tests/baseline.js \
        > "$PREFIX-k6.log" 2>&1 || STATUS=$?

    echo "$STATUS" > "$PREFIX-exit-code.txt"

    for svc in api db; do
        echo "=== $svc ==="
        docker compose exec -T "$svc" \
            cat /sys/fs/cgroup/cpu.stat
    done > "$PREFIX-cpu-after.txt"

    echo "Trial $TRIAL completed. Exit code: $STATUS"

    sleep 15
done

zip -r "$(basename "$DIR").zip" "$DIR"

echo "Experiments completed."
