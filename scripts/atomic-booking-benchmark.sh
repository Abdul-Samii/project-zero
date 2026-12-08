#!/usr/bin/env bash
set -eu

# This script resets the local PROJECT ZERO experimental inventory per trial.
DIR="results/v20-atomic-booking-$(date +%Y%m%d-%H%M%S)"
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
for SQL_MODE in transaction cte cte transaction; do
    API=80
    export BOOKING_SQL_MODE="$SQL_MODE"
    RESERVED=1
    DB=$((100 - API))
    INTERVAL=25ms
    TRIAL=$((TRIAL+1))
    MODE=static
    POLICY=legacy
    export API_CPU="0.$API" DB_CPU="0.$DB" READ_MAX_INFLIGHT=0 TICKET_SNAPSHOT_INTERVAL="$INTERVAL"
    export SNAPSHOT_RESERVED_CONN="$RESERVED"
    PREFIX="$DIR/trial-$TRIAL-$SQL_MODE"
    echo "=== Trial $TRIAL: booking_sql=$SQL_MODE reserved_snapshot=$RESERVED snapshot=$INTERVAL static=$API:$DB ==="
    docker compose stop api
    docker compose up -d --wait --force-recreate db
    docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero <<'SQL'
BEGIN;
DELETE FROM bookings WHERE event_id=1;
UPDATE events SET capacity=20000, available=20000 WHERE id=1;
COMMIT;
SQL
    docker compose up -d --no-deps --force-recreate api
    echo "Waiting for API readiness..."
    READY=0

    for attempt in $(seq 1 30); do
        RESPONSE=$(curl -fsS             --connect-timeout 2             --max-time 5             http://127.0.0.1:8080/health 2>/dev/null) || RESPONSE=""

        if [ "$RESPONSE" = '{"status":"ok"}' ]; then
            READY=1
            echo "API is ready."
            break
        fi

        sleep 1
    done

    if [ "$READY" -ne 1 ]; then
        echo "ERROR: API failed readiness check."
        docker compose ps -a
        docker compose logs --tail=100 api db
        exit 1
    fi
    NETWORK=$(docker inspect "$(docker compose ps -q api)" \
        --format '{{range $name, $network := .NetworkSettings.Networks}}{{println $name}}{{end}}' | head -n 1)
    for svc in api db; do
        docker inspect "$(docker compose ps -q "$svc")" \
            --format '{{.Name}} CPU={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}}'
    done > "$PREFIX-config.txt"
    docker compose logs api --tail=10 >> "$PREFIX-config.txt"
    grep -F "Ticket snapshot interval: $INTERVAL" "$PREFIX-config.txt" >/dev/null
    grep -F "Read admission limit: 0" "$PREFIX-config.txt" >/dev/null
    grep -F "Booking SQL mode: $SQL_MODE" "$PREFIX-config.txt" >/dev/null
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
    # Independently reconcile committed inventory and returned 201 responses.
    CREATED=$(awk '/^[[:space:]]*booking_created[.]+:/ {print $2; exit}' "$PREFIX-k6.log")
    DB_RECORD=$(docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero -At -c '
        SELECT capacity, available,
            (SELECT COUNT(*) FROM bookings WHERE event_id=1),
            (SELECT COUNT(DISTINCT id) FROM bookings WHERE event_id=1)
        FROM events WHERE id=1;')
    python3 - "$CREATED" "$DB_RECORD" > "$PREFIX-reconciliation.txt" <<'PY_CHECK'
import sys
try:
    created = int(sys.argv[1])
    capacity, available, count, distinct = map(int, sys.argv[2].split("|"))
    print(f"capacity={capacity} available={available} db_count={count} distinct_ids={distinct} http_201={created}")
    passed = capacity == 20000 and 0 <= available <= capacity and capacity - available == count == distinct == created
except (ValueError, IndexError) as exc:
    print(f"Could not reconcile: {exc}")
    passed = False
print("PASS" if passed else "FAIL")
PY_CHECK
    cat "$PREFIX-reconciliation.txt"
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
    load-tests/baseline.js scripts/priority-controller.py scripts/atomic-booking-benchmark.sh scripts/test-priority-controller.py scripts/atomic-booking-check.sh
printf 'Share this file: %s\n' "$ZIP"
