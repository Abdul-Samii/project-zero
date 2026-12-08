#!/usr/bin/env bash
set -eu

# This script resets the local PROJECT ZERO experimental inventory per trial.
DIR="results/v19-isolated-cpu-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"
export DB_MAX_CONNS=4 TICKET_CACHE_TTL=1ms
K6_IMAGE="grafana/k6:2.4.0"
PID=""
cleanup() {
    if [ -n "$PID" ]; then
        kill -TERM "$PID" 2>/dev/null || true
        wait "$PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

docker run --rm "$K6_IMAGE" version > "$DIR/k6-version.txt"
docker compose build api

inventory() {
    docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero -c '
        SELECT capacity, available, capacity-available AS calculated_booked,
            (SELECT COUNT(*) FROM bookings WHERE event_id=1) AS actual_booked
        FROM events WHERE id=1;'
}

TRIAL=0
for API in 60 80 80 60; do
    RESERVED=1
    DB=$((100 - API))
    INTERVAL=25ms
    TRIAL=$((TRIAL+1))
    MODE=static
    POLICY=legacy
    export API_CPU="0.$API" DB_CPU="0.$DB" READ_MAX_INFLIGHT=0 TICKET_SNAPSHOT_INTERVAL="$INTERVAL"
    export SNAPSHOT_RESERVED_CONN="$RESERVED"
    PREFIX="$DIR/trial-$TRIAL-api-$API-db-$DB"
    echo "=== Trial $TRIAL: reserved_snapshot=$RESERVED snapshot=$INTERVAL static=$API:$DB ==="
    docker compose stop api
    docker compose up -d --wait --force-recreate db
    docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero <<'SQL'
BEGIN;
DELETE FROM bookings WHERE event_id=1;
UPDATE events SET capacity=20000, available=20000 WHERE id=1;
COMMIT;
SQL
    docker compose up -d --no-deps --force-recreate api
    curl -fsS --retry 20 --retry-connrefused --retry-delay 1 http://localhost:8080/health
    NETWORK=$(docker inspect "$(docker compose ps -q api)" \
        --format '{{range $name, $network := .NetworkSettings.Networks}}{{println $name}}{{end}}' | head -n 1)
    for svc in api db; do
        docker inspect "$(docker compose ps -q "$svc")" \
            --format '{{.Name}} CPU={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}}'
    done > "$PREFIX-config.txt"
    docker compose logs api --tail=10 >> "$PREFIX-config.txt"
    grep -F "Ticket snapshot interval: $INTERVAL" "$PREFIX-config.txt" >/dev/null
    grep -F "Read admission limit: 0" "$PREFIX-config.txt" >/dev/null
    grep -F 'Database pool: MaxConns=3 total=4 reserved_snapshot=true' "$PREFIX-config.txt" >/dev/null
    grep -F "CPU=$((API * 10000000)) Memory=402653184" "$PREFIX-config.txt" >/dev/null
    grep -F "CPU=$((DB * 10000000)) Memory=671088640" "$PREFIX-config.txt" >/dev/null
    inventory > "$PREFIX-inventory-before.txt"
    docker run --rm -i --network "$NETWORK" "$K6_IMAGE" run \
        -e BASE_URL=http://api:8080 -e RATE=100 -e DURATION=30s \
        - < load-tests/baseline.js > "$PREFIX-warmup.log" 2>&1
    python3 scripts/priority-controller.py --mode "$MODE" --policy "$POLICY" --initial-api "$API" \
        --ready "$PREFIX-ready" > "$PREFIX-controller.jsonl" 2>&1 &
    PID=$!
    for attempt in $(seq 1 30); do
        if [ -f "$PREFIX-ready" ]; then break; fi
        if ! kill -0 "$PID" 2>/dev/null; then break; fi
        sleep 1
    done
    if [ ! -f "$PREFIX-ready" ]; then
        cat "$PREFIX-controller.jsonl"
        echo 'Controller initialization failed; stopping experiment.' >&2
        exit 1
    fi
    python3 -c 'import time; print(time.time())' > "$PREFIX-test-launch-epoch.txt"
    STATUS=0
    EXPECT=0
    if [ "$INTERVAL" != 0s ]; then EXPECT=1; fi
    docker run --rm -i --network "$NETWORK" "$K6_IMAGE" run \
        -e BASE_URL=http://api:8080 -e EXPECT_SNAPSHOT="$EXPECT" - < load-tests/priority.js \
        > "$PREFIX-k6.log" 2>&1 || STATUS=$?
    echo "$STATUS" > "$PREFIX-exit-code.txt"
    kill -TERM "$PID" 2>/dev/null || true
    CONTROL_STATUS=0
    wait "$PID" || CONTROL_STATUS=$?
    PID=""
    echo "$CONTROL_STATUS" > "$PREFIX-controller-exit-code.txt"
    inventory > "$PREFIX-inventory-after.txt"
    docker compose logs --no-color api > "$PREFIX-api-full.log"
    docker compose logs --tail=100 db > "$PREFIX-db.log"
    for svc in api db; do
        docker inspect "$(docker compose ps -q "$svc")" \
            --format '{{.Name}} CPU={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}} RestartCount={{.RestartCount}} OOMKilled={{.State.OOMKilled}}'
    done > "$PREFIX-final-config.txt"
    cat "$PREFIX-inventory-after.txt"
    echo "k6 status=$STATUS controller status=$CONTROL_STATUS"
    if [ "$CONTROL_STATUS" -ne 0 ]; then
        echo "Controller failure: trial invalid; inspect logs before continuing." >&2
        break
    fi
    sleep 15
done
ZIP="$(basename "$DIR").zip"
zip -r "$ZIP" "$DIR" main.go compose.yaml load-tests/priority.js \
    load-tests/baseline.js scripts/priority-controller.py scripts/isolated-cpu-benchmark.sh scripts/test-priority-controller.py
printf 'Share this file: %s\n' "$ZIP"
