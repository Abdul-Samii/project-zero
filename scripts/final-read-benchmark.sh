
#!/usr/bin/env bash

set -eu

DIR="results/v10-read-validation-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"

export API_CPU=0.80
export DB_CPU=0.20
export TICKET_CACHE_TTL=1ms
export DB_MAX_CONNS=4

docker compose up -d --wait

NETWORK=$(docker inspect "$(docker compose ps -q api)" \
    --format '{{range $name, $network := .NetworkSettings.Networks}}{{println $name}}{{end}}' \
    | head -n 1)

K6_IMAGE="grafana/k6:2.4.0"

docker run --rm "$K6_IMAGE" version > "$DIR/config.txt"

for svc in api db; do
    docker inspect "$(docker compose ps -q "$svc")" \
        --format '{{.Name}} CPU={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}}' \
        >> "$DIR/config.txt"
done

docker compose logs api --tail=10 >> "$DIR/config.txt"

run_test() {
    docker run --rm -i \
        --network "$NETWORK" \
        "$K6_IMAGE" run \
        -e RATE="$1" \
        -e DURATION="$2" \
        -e PRE_VUS=600 \
        -e MAX_VUS=1000 \
        -e BASE_URL=http://api:8080 \
        - < load-tests/baseline.js
}

for TRIAL in 1 2 3 4; do

    DURATION="30s"

    if [ "$TRIAL" = "4" ]; then
        DURATION="120s"
    fi

    PREFIX="$DIR/trial-$TRIAL-$DURATION"

    echo "Trial $TRIAL — 10000 RPS for $DURATION"

    run_test 100 30s > "$PREFIX-warmup.log" 2>&1

    for svc in api db; do
        echo "=== $svc ==="
        docker compose exec -T "$svc" \
            cat /sys/fs/cgroup/cpu.stat
    done > "$PREFIX-cpu-before.txt"

    STATUS=0

    run_test 10000 "$DURATION" \
        > "$PREFIX-k6.log" 2>&1 || STATUS=$?

    echo "$STATUS" > "$PREFIX-exit-code.txt"

    for svc in api db; do
        echo "=== $svc ==="
        docker compose exec -T "$svc" \
            cat /sys/fs/cgroup/cpu.stat
    done > "$PREFIX-cpu-after.txt"

    echo "Completed: trial=$TRIAL STATUS=$STATUS"

    sleep 15

done

ZIP="$(basename "$DIR").zip"

zip -r "$ZIP" "$DIR" \
    main.go compose.yaml load-tests/baseline.js

echo "Share this file: $ZIP"
