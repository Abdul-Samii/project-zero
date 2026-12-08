
#!/usr/bin/env bash

set -eu

DIR="results/v13-transactional-cpu-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"

export DB_MAX_CONNS=4
export TICKET_CACHE_TTL=1ms

K6_IMAGE="grafana/k6:2.4.0"

capture_cpu() {
    for svc in api db; do
        echo "=== $svc ==="
        docker compose exec -T "$svc" \
            cat /sys/fs/cgroup/cpu.stat
    done
}

verify_inventory() {
    docker compose exec -T db psql \
        -v ON_ERROR_STOP=1 -U zero -d zero -c "
        SELECT capacity, available,
            capacity - available AS calculated_booked,
            (SELECT COUNT(*) FROM bookings
             WHERE event_id = 1) AS actual_booked
        FROM events WHERE id = 1;
        "
}

TRIAL=0

for SPLIT in 80:20 60:40 40:60 40:60 60:40 80:20; do

    TRIAL=$((TRIAL + 1))

    API_PERCENT="${SPLIT%:*}"
    DB_PERCENT="${SPLIT#*:}"

    export API_CPU="0.$API_PERCENT"
    export DB_CPU="0.$DB_PERCENT"

    PREFIX="$DIR/trial-$TRIAL-$API_PERCENT-$DB_PERCENT"

    echo "================================"
    echo "Trial $TRIAL: API=$API_CPU DB=$DB_CPU"
    echo "================================"

    docker compose stop api
    docker compose up -d --wait db

    # Reset LOCAL experimental data only.
    docker compose exec -T db psql \
        -v ON_ERROR_STOP=1 -U zero -d zero <<'SQL'
BEGIN;
DELETE FROM bookings WHERE event_id = 1;
UPDATE events
SET capacity = 20000, available = 20000
WHERE id = 1;
COMMIT;
SQL

    docker compose up -d \
        --no-deps --force-recreate api

    curl -fsS --retry 20 --retry-connrefused \
        --retry-delay 1 \
        http://localhost:8080/health

    NETWORK=$(docker inspect "$(docker compose ps -q api)" \
        --format '{{range $name, $network := .NetworkSettings.Networks}}{{println $name}}{{end}}' \
        | head -n 1)

    for svc in api db; do
        docker inspect "$(docker compose ps -q "$svc")" \
            --format '{{.Name}} CPU={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}}'
    done > "$PREFIX-config.txt"

    docker compose logs api --tail=10 \
        >> "$PREFIX-config.txt"

    verify_inventory > "$PREFIX-inventory-before.txt"

    echo "Warming up..."

    docker run --rm -i \
        --network "$NETWORK" \
        "$K6_IMAGE" run \
        -e BASE_URL=http://api:8080 \
        -e RATE=100 \
        -e DURATION=30s \
        - < load-tests/baseline.js \
        > "$PREFIX-warmup.log" 2>&1

    capture_cpu > "$PREFIX-cpu-before.txt"

    echo "Starting overload benchmark..."

    STATUS=0

    docker run --rm -i \
        --network "$NETWORK" \
        "$K6_IMAGE" run \
        -e BASE_URL=http://api:8080 \
        - < load-tests/overload.js \
        > "$PREFIX-k6.log" 2>&1 || STATUS=$?

    echo "$STATUS" > "$PREFIX-exit-code.txt"

    capture_cpu > "$PREFIX-cpu-after.txt"

    verify_inventory > "$PREFIX-inventory-after.txt"

    docker compose logs --tail=100 api db \
        > "$PREFIX-container-logs.txt"

    cat "$PREFIX-inventory-after.txt"

    echo "Completed: $SPLIT STATUS=$STATUS"

    sleep 15

done

ZIP="$(basename "$DIR").zip"

zip -r "$ZIP" "$DIR" \
    main.go compose.yaml \
    load-tests/overload.js \
    load-tests/baseline.js \
    scripts/transactional-cpu-benchmark.sh

echo "All experiments completed."
echo "Share this file: $ZIP"
