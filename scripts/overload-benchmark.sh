
#!/usr/bin/env bash

set -eu

DIR="results/v12-overload-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"

export API_CPU=0.80
export DB_CPU=0.20
export DB_MAX_CONNS=4
export TICKET_CACHE_TTL=1ms

docker compose up -d --wait db
docker compose stop api

# Reset LOCAL experimental inventory.
docker compose exec -T db psql \
    -v ON_ERROR_STOP=1 -U zero -d zero <<'SQL'
BEGIN;
DELETE FROM bookings WHERE event_id = 1;
UPDATE events SET capacity = 20000, available = 20000 WHERE id = 1;
COMMIT;
SQL

docker compose up -d --no-deps --force-recreate api

curl -fsS --retry 20 --retry-connrefused \
    --retry-delay 1 http://localhost:8080/health

NETWORK=$(docker inspect "$(docker compose ps -q api)" \
    --format '{{range $name, $network := .NetworkSettings.Networks}}{{println $name}}{{end}}' \
    | head -n 1)

K6_IMAGE="grafana/k6:2.4.0"

verify_inventory() {
    docker compose exec -T db psql \
        -v ON_ERROR_STOP=1 -U zero -d zero -c "
        SELECT
            capacity,
            available,
            capacity - available AS calculated_booked,
            (SELECT COUNT(*) FROM bookings
             WHERE event_id = 1) AS actual_booked
        FROM events WHERE id = 1;
        "
}

capture_cpu() {
    for svc in api db; do
        echo "=== $svc ==="
        docker compose exec -T "$svc" \
            cat /sys/fs/cgroup/cpu.stat
    done
}

for svc in api db; do
    docker inspect "$(docker compose ps -q "$svc")" \
        --format '{{.Name}} CPU={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}}'
done > "$DIR/config.txt"

docker compose logs api --tail=10 >> "$DIR/config.txt"

verify_inventory > "$DIR/inventory-before.txt"

echo "Warming up..."

docker run --rm -i \
    --network "$NETWORK" \
    "$K6_IMAGE" run \
    -e BASE_URL=http://api:8080 \
    -e RATE=100 \
    -e DURATION=30s \
    - < load-tests/baseline.js \
    > "$DIR/warmup.log" 2>&1

capture_cpu > "$DIR/cpu-before.txt"

echo "Starting mixed workload..."

STATUS=0

docker run --rm -i \
    --network "$NETWORK" \
    "$K6_IMAGE" run \
    -e BASE_URL=http://api:8080 \
    - < load-tests/overload.js \
    > "$DIR/k6.log" 2>&1 || STATUS=$?

echo "$STATUS" > "$DIR/exit-code.txt"

capture_cpu > "$DIR/cpu-after.txt"

verify_inventory > "$DIR/inventory-after.txt"

docker compose logs --tail=200 api db \
    > "$DIR/container-logs.txt"

curl -fsS http://localhost:8080/tickets \
    > "$DIR/final-api-response.json"

cat "$DIR/inventory-after.txt"
tail -80 "$DIR/k6.log"

ZIP="$(basename "$DIR").zip"

zip -r "$ZIP" "$DIR" \
    main.go compose.yaml load-tests/overload.js

echo "================================"
echo "Benchmark exit code: $STATUS"
echo "Share this file: $ZIP"
echo "================================"
