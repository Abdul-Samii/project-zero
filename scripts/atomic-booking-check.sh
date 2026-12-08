#!/usr/bin/env bash
set -eu
# LOCAL DEMO ONLY: deletes test bookings and resets event 1.
export API_CPU=0.80 DB_CPU=0.20 DB_MAX_CONNS=4 TICKET_CACHE_TTL=1ms
export READ_MAX_INFLIGHT=0 TICKET_SNAPSHOT_INTERVAL=25ms SNAPSHOT_RESERVED_CONN=1
DIR="results/v20-correctness-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"
docker compose build api
for MODE in transaction cte; do
    export BOOKING_SQL_MODE="$MODE"
    docker compose stop api
    docker compose up -d --wait db
    docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero <<'SQL'
BEGIN;
DELETE FROM bookings WHERE event_id=1;
UPDATE events SET capacity=20, available=20 WHERE id=1;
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
    docker compose logs api --tail=20 | grep -F "Booking SQL mode: $MODE" >/dev/null
    python3 - "$DIR/$MODE-http.json" <<'PY_CHECK'
import json
import sys
import urllib.request
import urllib.error
from concurrent.futures import ThreadPoolExecutor
from collections import Counter

def attempt(_):
    req = urllib.request.Request("http://127.0.0.1:8080/bookings", data=b"", method="POST")
    try:
        with urllib.request.urlopen(req, timeout=15) as response:
            return response.status, json.load(response)
    except urllib.error.HTTPError as error:
        return error.code, json.load(error)

with ThreadPoolExecutor(max_workers=16) as executor:
    outcomes = list(executor.map(attempt, range(40)))

with open(sys.argv[1], "w") as out:
    json.dump(outcomes, out, indent=2)
counts = Counter(status for status, _ in outcomes)
bookings = [data for status, data in outcomes if status == 201]
assert counts == {201: 20, 409: 20}, counts
assert len({d["booking_id"] for d in bookings}) == 20
assert {d["available"] for d in bookings} == set(range(20))
assert all(d["error"] == "sold out" for status, d in outcomes if status == 409)
print(f"HTTP correctness: PASS {dict(counts)}; 20 unique booking IDs")
PY_CHECK
    RECORD=$(docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero -At -c '
        SELECT capacity, available,
            (SELECT COUNT(*) FROM bookings WHERE event_id=1),
            (SELECT COUNT(DISTINCT id) FROM bookings WHERE event_id=1)
        FROM events WHERE id=1;')
    printf '%s\n' "$RECORD" > "$DIR/$MODE-db.txt"
    test "$RECORD" = '20|0|20|20'
    echo "$MODE: Database reconciliation PASS"
done
echo "Correctness logs: $DIR"
echo "Local test inventory is now sold out; benchmark resets to 20000."
