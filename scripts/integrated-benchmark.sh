#!/usr/bin/env bash
set -eu
# Local PROJECT ZERO only: resets all booking records for event 1 each trial.
DIR="results/v23-integrated-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"
PID=""
export API_CPU=0.80 DB_CPU=0.20 DB_MAX_CONNS=4 TICKET_CACHE_TTL=1ms
export READ_MAX_INFLIGHT=0 TICKET_SNAPSHOT_INTERVAL=25ms SNAPSHOT_RESERVED_CONN=1 BOOKING_SQL_MODE=transaction
K6_IMAGE=grafana/k6:2.4.0
cleanup() {
    STATUS=$?
    trap - EXIT
    set +e
    if [ -n "$PID" ]; then kill -TERM "$PID" 2>/dev/null; wait "$PID"; fi
    echo "$STATUS" > "$DIR/script-exit-code.txt"
    docker compose ps -a > "$DIR/final-ps.txt" 2>&1
    docker compose logs --tail=100 api db > "$DIR/final-logs.txt" 2>&1
    ZIP="$(basename "$DIR").zip"
    zip -r "$ZIP" "$DIR" main.go compose.yaml db/021-idempotency.sql load-tests/integrated.js load-tests/baseline.js scripts/integrated-benchmark.sh scripts/integrated-reconcile.py scripts/priority-controller.py
    echo "Share this file: $ZIP (script exit=$STATUS)"
    exit "$STATUS"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

docker run --rm "$K6_IMAGE" version > "$DIR/k6-version.txt"
docker compose build api
TRIAL=0
for MODE in static adaptive adaptive static; do
    TRIAL=$((TRIAL+1))
    PREFIX="$DIR/trial-$TRIAL-$MODE"
    echo "=== Trial $TRIAL: $MODE / initial API:DB 80:20 ==="
    docker compose stop api
    docker compose up -d --wait --force-recreate db
    docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero < db/021-idempotency.sql > "$PREFIX-migration.txt"
    docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero <<'SQL'
BEGIN;
DELETE FROM bookings WHERE event_id=1;
UPDATE events SET capacity=20000,available=20000 WHERE id=1;
COMMIT;
SQL
    docker compose up -d --no-deps --force-recreate api
    READY=0
    for attempt in $(seq 1 30); do
        RESPONSE=$(curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8080/health 2>/dev/null) || RESPONSE=""
        if [ "$RESPONSE" = '{"status":"ok"}' ] && curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8080/tickets >/dev/null 2>&1; then READY=1; break; fi
        sleep 1
    done
    if [ "$READY" -ne 1 ]; then echo 'API readiness failed' >&2; exit 1; fi
    NETWORK=$(docker inspect "$(docker compose ps -q api)" --format '{{range $name, $network := .NetworkSettings.Networks}}{{println $name}}{{end}}' | head -n 1)
    for svc in api db; do
        docker inspect "$(docker compose ps -q "$svc")" --format '{{.Name}} CPU={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}} RestartCount={{.RestartCount}} OOMKilled={{.State.OOMKilled}}'
    done > "$PREFIX-config.txt"
    docker compose logs api --tail=15 >> "$PREFIX-config.txt"
    grep -F 'Ticket snapshot interval: 25ms' "$PREFIX-config.txt" >/dev/null
    grep -F 'Read admission limit: 0' "$PREFIX-config.txt" >/dev/null
    grep -F 'Database pool: MaxConns=3 total=4 reserved_snapshot=true' "$PREFIX-config.txt" >/dev/null
    grep -F 'CPU=800000000 Memory=402653184' "$PREFIX-config.txt" >/dev/null
    grep -F 'CPU=200000000 Memory=671088640' "$PREFIX-config.txt" >/dev/null
    docker run --rm -i --network "$NETWORK" "$K6_IMAGE" run -e BASE_URL=http://api:8080 -e RATE=100 -e DURATION=30s - < load-tests/baseline.js > "$PREFIX-warmup.log" 2>&1
    python3 scripts/priority-controller.py --mode "$MODE" --policy db-priority --initial-api 80 --ready "$PREFIX-ready" > "$PREFIX-controller.jsonl" 2>&1 &
    PID=$!
    for attempt in $(seq 1 30); do
        if [ -f "$PREFIX-ready" ]; then break; fi
        if ! kill -0 "$PID" 2>/dev/null; then break; fi
        sleep 1
    done
    if [ ! -f "$PREFIX-ready" ]; then echo 'Controller failed to initialize' >&2; exit 1; fi
    python3 -c 'import time; print(time.time())' > "$PREFIX-test-launch-epoch.txt"
    STATUS=0
    docker run --rm -i --network "$NETWORK" "$K6_IMAGE" run --quiet -e BASE_URL=http://api:8080 -e EXPECT_SNAPSHOT=1 - < load-tests/integrated.js > "$PREFIX-k6.log" 2>&1 || STATUS=$?
    echo "$STATUS" > "$PREFIX-exit-code.txt"
    kill -TERM "$PID" 2>/dev/null || true
    CONTROL_STATUS=0
    wait "$PID" || CONTROL_STATUS=$?
    PID=""
    echo "$CONTROL_STATUS" > "$PREFIX-controller-exit-code.txt"
    # Wait for the load generator to exit, then reconcile durable bookings.
    DB_RECORD=$(docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero -At -c '
        SELECT capacity, available,
            (SELECT COUNT(*) FROM bookings WHERE event_id=1),
            (SELECT COUNT(DISTINCT id) FROM bookings WHERE event_id=1),
            (SELECT COUNT(DISTINCT idempotency_key) FROM bookings WHERE event_id=1),
            (SELECT COUNT(*) FROM bookings WHERE event_id=1 AND idempotency_key IS NOT NULL)
        FROM events WHERE id=1;')
    printf '%s\n' "$DB_RECORD" > "$PREFIX-db-counts.txt"
    RECON_STATUS=0
    python3 scripts/integrated-reconcile.py "$PREFIX" "$DB_RECORD" > "$PREFIX-reconciliation.txt" || RECON_STATUS=$?
    echo "$RECON_STATUS" > "$PREFIX-reconciliation-exit-code.txt"
    cat "$PREFIX-reconciliation.txt"
    docker compose logs --no-color api > "$PREFIX-api-full.log"
    docker compose logs --tail=100 db > "$PREFIX-db.log"
    for svc in api db; do
        docker inspect "$(docker compose ps -q "$svc")" --format '{{.Name}} CPU={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}} RestartCount={{.RestartCount}} OOMKilled={{.State.OOMKilled}}'
    done > "$PREFIX-final-config.txt"
    echo "k6 status=$STATUS controller status=$CONTROL_STATUS reconciliation status=$RECON_STATUS"
    if [ "$CONTROL_STATUS" -ne 0 ]; then exit 1; fi
    if [ "$STATUS" -ne 0 ] && [ "$STATUS" -ne 99 ]; then exit "$STATUS"; fi
    # Preserve unsuccessful performance and reconciliation trials for diagnosis.
    sleep 15
done
