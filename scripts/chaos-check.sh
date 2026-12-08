#!/usr/bin/env bash
set -eu
# Local demo only. Deletes all event 1 bookings and resets capacity.
export API_CPU=0.80 DB_CPU=0.20 DB_MAX_CONNS=4 TICKET_CACHE_TTL=1ms
export READ_MAX_INFLIGHT=0 TICKET_SNAPSHOT_INTERVAL=25ms SNAPSHOT_RESERVED_CONN=1 BOOKING_SQL_MODE=transaction
DIR="results/v22-chaos-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"
archive() {
    STATUS=$?
    trap - EXIT
    set +e
    echo "$STATUS" > "$DIR/exit-code.txt"
    docker compose ps -a > "$DIR/final-ps.txt" 2>&1
    docker compose logs --tail=300 api db > "$DIR/container-logs.txt" 2>&1
    # Restore local services if a fault test failed. Preserve pre-cleanup evidence above.
    if [ "$STATUS" -ne 0 ]; then
        docker compose up -d --wait db > "$DIR/cleanup.log" 2>&1
        docker compose up -d --no-deps api >> "$DIR/cleanup.log" 2>&1
    fi
    ZIP="$(basename "$DIR").zip"
    zip -r "$ZIP" "$DIR" main.go compose.yaml db/021-idempotency.sql scripts/chaos-check.py scripts/chaos-check.sh
    echo "Share this file: $ZIP (exit=$STATUS)"
    exit "$STATUS"
}
trap archive EXIT
docker compose build api
docker compose stop api
docker compose up -d --wait db
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero < db/021-idempotency.sql > "$DIR/migration.txt"
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero <<'SQL'
BEGIN;
DELETE FROM bookings WHERE event_id=1;
UPDATE events SET capacity=500,available=500 WHERE id=1;
COMMIT;
SQL
docker compose up -d --no-deps --force-recreate api
for svc in api db; do
    docker inspect "$(docker compose ps -q "$svc")" --format '{{.Name}} CPU={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}}'
done > "$DIR/config.txt"
python3 scripts/chaos-check.py "$DIR"
