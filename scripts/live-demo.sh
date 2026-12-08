#!/usr/bin/env bash
set -eu
# Run only in the local PROJECT ZERO experimental repository.
DIR="results/v25-live-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"
MODE=${1:-adaptive}
case "$MODE" in static|adaptive) ;; *) echo 'Usage: live-demo.sh [static|adaptive]'; exit 2;; esac
export API_CPU=0.80 DB_CPU=0.20 DB_MAX_CONNS=4 TICKET_CACHE_TTL=1ms
export READ_MAX_INFLIGHT=0 TICKET_SNAPSHOT_INTERVAL=25ms SNAPSHOT_RESERVED_CONN=1 BOOKING_SQL_MODE=transaction LIVE_METRICS=1
CONTROL_PID='' SERVER_PID='' LOAD_NAME="zero-v25-$(date +%s)-$$"
cleanup() {
    status=$?; trap - EXIT; set +e
    docker rm -f "$LOAD_NAME" >/dev/null 2>&1
    if [ -n "$CONTROL_PID" ]; then kill -TERM "$CONTROL_PID" 2>/dev/null; wait "$CONTROL_PID"; fi
    if [ -n "$SERVER_PID" ]; then kill -TERM "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID"; fi
    docker compose ps -a > "$DIR/final-ps.txt" 2>&1
    docker compose logs --tail=100 api db > "$DIR/final-logs.txt" 2>&1
    echo "$status" > "$DIR/script-exit-code.txt"
    ZIP="$(basename "$DIR").zip"
    zip -q -r "$ZIP" "$DIR" main.go compose.yaml dashboard/live.html scripts/live-dashboard.py scripts/live-demo.sh load-tests/integrated.js scripts/priority-controller.py scripts/integrated-reconcile.py
    echo "Share this file: $ZIP"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'This resets ALL booking records for local event 1. Type RESET to continue: '
read -r CONFIRM
[ "$CONFIRM" = RESET ] || exit 1
K6_IMAGE=grafana/k6:2.4.0
docker run --rm "$K6_IMAGE" version > "$DIR/k6-version.txt"
docker compose build api
docker compose stop api
docker compose up -d --wait --force-recreate db
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero < db/021-idempotency.sql > "$DIR/migration.txt"
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero <<'SQL'
BEGIN;
DELETE FROM bookings WHERE event_id=1;
UPDATE events SET capacity=20000,available=20000 WHERE id=1;
COMMIT;
SQL
docker compose up -d --no-deps --force-recreate api
READY=0
for attempt in $(seq 1 30); do
    if curl -fsS --connect-timeout 2 --max-time 3 http://127.0.0.1:8080/demo/metrics > "$DIR/initial-metrics.json" 2>/dev/null && curl -fsS --connect-timeout 2 --max-time 3 http://127.0.0.1:8080/health >/dev/null 2>&1; then READY=1; break; fi
    sleep 1
done
[ "$READY" -eq 1 ] || { echo 'API readiness failed'; exit 1; }
NETWORK=$(docker inspect "$(docker compose ps -q api)" --format '{{range $name, $network := .NetworkSettings.Networks}}{{println $name}}{{end}}' | head -n 1)
printf '{"status":"ready","mode":"%s"}\n' "$MODE" > "$DIR/run.json"
python3 scripts/live-dashboard.py "$DIR" > "$DIR/dashboard.log" 2>&1 &
SERVER_PID=$!
sleep 1
kill -0 "$SERVER_PID" 2>/dev/null || { cat "$DIR/dashboard.log"; exit 1; }
echo 'Dashboard: http://127.0.0.1:8090'
if command -v open >/dev/null 2>&1; then open http://127.0.0.1:8090 || true; fi
printf 'Press Enter to launch the 90-second workload: '
read -r _
python3 scripts/priority-controller.py --mode "$MODE" --policy db-priority --initial-api 80 --ready "$DIR/controller-ready" > "$DIR/controller.jsonl" 2>&1 &
CONTROL_PID=$!
for attempt in $(seq 1 30); do
    [ ! -f "$DIR/controller-ready" ] || break
    kill -0 "$CONTROL_PID" 2>/dev/null || break
    sleep 1
done
[ -f "$DIR/controller-ready" ] || { echo 'Controller readiness failed'; exit 1; }
python3 - "$DIR" "$MODE" <<'PY'
import json,time,sys
from pathlib import Path
p=Path(sys.argv[1])/'run.json'; q=p.with_suffix('.tmp'); q.write_text(json.dumps({'status':'running','mode':sys.argv[2],'launch_epoch':time.time()})); q.replace(p)
PY
STATUS=0
docker run --name "$LOAD_NAME" --rm -i --network "$NETWORK" "$K6_IMAGE" run --quiet -e BASE_URL=http://api:8080 -e EXPECT_SNAPSHOT=1 - < load-tests/integrated.js > "$DIR/k6.log" 2>&1 || STATUS=$?
echo "$STATUS" > "$DIR/k6-exit-code.txt"
kill -TERM "$CONTROL_PID" 2>/dev/null || true
CONTROL_STATUS=0; wait "$CONTROL_PID" || CONTROL_STATUS=$?; CONTROL_PID=''
echo "$CONTROL_STATUS" > "$DIR/controller-exit-code.txt"
DB_RECORD=$(docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero -At -c 'SELECT capacity,available,(SELECT COUNT(*) FROM bookings WHERE event_id=1),(SELECT COUNT(DISTINCT id) FROM bookings WHERE event_id=1),(SELECT COUNT(DISTINCT idempotency_key) FROM bookings WHERE event_id=1),(SELECT COUNT(*) FROM bookings WHERE event_id=1 AND idempotency_key IS NOT NULL) FROM events WHERE id=1;')
# The existing parser expects a PREFIX-k6.log and PREFIX-db-counts.txt.
cp "$DIR/k6.log" "$DIR/final-k6.log"
printf '%s\n' "$DB_RECORD" > "$DIR/final-db-counts.txt"
RECON_STATUS=0
python3 scripts/integrated-reconcile.py "$DIR/final" "$DB_RECORD" > "$DIR/reconciliation.txt" 2>&1 || RECON_STATUS=$?
cat "$DIR/reconciliation.txt"
python3 - "$DIR" "$STATUS" "$CONTROL_STATUS" "$RECON_STATUS" <<'PY'
import json,sys,time
from pathlib import Path
p=Path(sys.argv[1])/'run.json'; d=json.loads(p.read_text()); d.update(status='finished',end_epoch=time.time(),k6_exit=int(sys.argv[2]),controller_exit=int(sys.argv[3]),reconciliation_exit=int(sys.argv[4])); q=p.with_suffix('.tmp'); q.write_text(json.dumps(d)); q.replace(p)
PY
echo "k6=$STATUS controller=$CONTROL_STATUS reconciliation=$RECON_STATUS"
echo 'Dashboard remains available until you press Enter. API and DB remain running at their last quotas.'
read -r _
[ "$CONTROL_STATUS" -eq 0 ] && [ "$RECON_STATUS" -eq 0 ] && { [ "$STATUS" -eq 0 ] || [ "$STATUS" -eq 99 ]; }
