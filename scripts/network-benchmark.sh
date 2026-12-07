
#!/usr/bin/env bash

set -eu

DIR="results/v09-network-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"

export API_CPU=0.80
export DB_CPU=0.20
export TICKET_CACHE_TTL=1ms
export DB_MAX_CONNS=4

docker compose up -d --wait

NETWORK=$(docker inspect "$(docker compose ps -q api)" \
    --format '{{range $name, $network := .NetworkSettings.Networks}}{{println $name}}{{end}}' \
    | head -n 1)

K6_VERSION=$(k6 version | awk '{print $2}' | sed 's/^v//')
K6_IMAGE="grafana/k6:$K6_VERSION"

docker pull "$K6_IMAGE"

echo "Docker network: $NETWORK" > "$DIR/config.txt"
k6 version >> "$DIR/config.txt"
docker run --rm "$K6_IMAGE" version >> "$DIR/config.txt"

for svc in api db; do
    docker inspect "$(docker compose ps -q "$svc")" \
        --format '{{.Name}} CPU={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}}' \
        >> "$DIR/config.txt"
done

docker compose logs api --tail=10 >> "$DIR/config.txt"

run_test() {
    local MODE="$1"
    local RATE="$2"

    if [ "$MODE" = "host" ]; then

        k6 run \
            -e RATE="$RATE" \
            -e PRE_VUS=300 \
            -e MAX_VUS=1000 \
            -e BASE_URL=http://127.0.0.1:8080 \
            load-tests/baseline.js

    else

        docker run --rm -i \
            --network "$NETWORK" \
            "$K6_IMAGE" run \
            -e RATE="$RATE" \
            -e PRE_VUS=300 \
            -e MAX_VUS=1000 \
            -e BASE_URL=http://api:8080 \
            - < load-tests/baseline.js

    fi
}

TRIAL=0

for MODE in host docker docker host; do

    TRIAL=$((TRIAL + 1))
    PREFIX="$DIR/trial-$TRIAL-$MODE"

    echo "Testing network mode: $MODE"

    run_test "$MODE" 100 \
        > "$PREFIX-warmup.log" 2>&1

    for svc in api db; do
        echo "=== $svc ==="
        docker compose exec -T "$svc" \
            cat /sys/fs/cgroup/cpu.stat
    done > "$PREFIX-cpu-before.txt"

    STATUS=0

    run_test "$MODE" 10000 \
        > "$PREFIX-k6.log" 2>&1 || STATUS=$?

    echo "$STATUS" > "$PREFIX-exit-code.txt"

    for svc in api db; do
        echo "=== $svc ==="
        docker compose exec -T "$svc" \
            cat /sys/fs/cgroup/cpu.stat
    done > "$PREFIX-cpu-after.txt"

    docker compose logs --tail=100 api db \
        > "$PREFIX-container-logs.txt"

    echo "Completed: $MODE STATUS=$STATUS"

    sleep 15

done

ZIP="$(basename "$DIR").zip"

zip -r "$ZIP" "$DIR" load-tests/baseline.js

echo "All experiments completed."
echo "Share this file: $ZIP"
