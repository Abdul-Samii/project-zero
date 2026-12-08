#!/usr/bin/env bash
set -eu
# LOCAL DEMO ONLY: deletes bookings for event 1 and resets its inventory.
export API_CPU=0.80 DB_CPU=0.20 DB_MAX_CONNS=4 TICKET_CACHE_TTL=1ms
export READ_MAX_INFLIGHT=0 TICKET_SNAPSHOT_INTERVAL=25ms SNAPSHOT_RESERVED_CONN=1 BOOKING_SQL_MODE=transaction
DIR="results/v21-idempotency-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"
archive() {
    STATUS=$?
    trap - EXIT
    set +e
    echo "$STATUS" > "$DIR/exit-code.txt"
    docker compose logs --tail=100 api db > "$DIR/container-logs.txt" 2>&1
    ZIP="$(basename "$DIR").zip"
    zip -r "$ZIP" "$DIR" main.go compose.yaml db/021-idempotency.sql scripts/idempotency-check.py scripts/idempotency-check.sh
    echo "Share this file: $ZIP (exit=$STATUS)"
    exit "$STATUS"
}
trap archive EXIT
ready() {
    for attempt in $(seq 1 30); do
        RESPONSE=$(curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8080/health 2>/dev/null) || RESPONSE=""
        if [ "$RESPONSE" = '{"status":"ok"}' ]; then return 0; fi
        sleep 1
    done
    docker compose ps -a
    docker compose logs --tail=100 api db
    return 1
}
verify() {
    RECORD=$(docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero -At -c '
        SELECT capacity, available,
            (SELECT COUNT(*) FROM bookings WHERE event_id=1),
            (SELECT COUNT(DISTINCT idempotency_key) FROM bookings WHERE event_id=1),
            (SELECT COUNT(*) FROM bookings WHERE event_id=1 AND idempotency_key IS NULL)
        FROM events WHERE id=1;')
    printf '%s\n' "$RECORD" > "$DIR/$1-db.txt"
    test "$RECORD" = '20|0|20|19|1'
    echo "$1: Database reconciliation PASS ($RECORD)"
}
docker compose build api
docker compose stop api
docker compose up -d --wait db
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero < db/021-idempotency.sql > "$DIR/migration.txt"
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero <<'SQL'
BEGIN;
DELETE FROM bookings WHERE event_id=1;
UPDATE events SET capacity=20,available=20 WHERE id=1;
COMMIT;
SQL
docker compose up -d --no-deps --force-recreate api
ready
for svc in api db; do
    docker inspect "$(docker compose ps -q "$svc")" --format '{{.Name}} CPU={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}}'
done > "$DIR/config.txt"
python3 scripts/idempotency-check.py before "$DIR"
verify before-restart
docker compose up -d --no-deps --force-recreate api
ready
python3 scripts/idempotency-check.py after "$DIR"
verify after-restart
echo 'All idempotency checks passed. Local inventory is sold out.'
