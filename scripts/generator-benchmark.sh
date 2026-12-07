
#!/usr/bin/env bash

set -eu

DIR="results/v08-generator-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"

export API_CPU=0.80
export DB_CPU=0.20
export TICKET_CACHE_TTL=1ms
export DB_MAX_CONNS=4

docker compose up -d --wait

for svc in api db; do
    docker inspect "$(docker compose ps -q "$svc")" \
        --format '{{.Name}} CPU={{.HostConfig.NanoCpus}} Memory={{.HostConfig.Memory}}'
done > "$DIR/config.txt"

docker compose logs api --tail=10 >> "$DIR/config.txt"

ulimit -n > "$DIR/file-descriptor-limit.txt"

for VUS in 300:1000 1000:1000 2000:2000; do

    PRE="${VUS%:*}"
    MAX="${VUS#*:}"

    PREFIX="$DIR/pre-$PRE-max-$MAX"

    echo "Testing PRE_VUS=$PRE MAX_VUS=$MAX"

    k6 run -e RATE=100 load-tests/baseline.js \
        > "$PREFIX-warmup.log" 2>&1

    for svc in api db; do
        echo "=== $svc ==="
        docker compose exec -T "$svc" \
            cat /sys/fs/cgroup/cpu.stat
    done > "$PREFIX-cpu-before.txt"

    STATUS=0

    k6 run \
        -e RATE=10000 \
        -e PRE_VUS="$PRE" \
        -e MAX_VUS="$MAX" \
        load-tests/baseline.js \
        > "$PREFIX-k6.log" 2>&1 || STATUS=$?

    echo "$STATUS" > "$PREFIX-exit-code.txt"

    for svc in api db; do
        echo "=== $svc ==="
        docker compose exec -T "$svc" \
            cat /sys/fs/cgroup/cpu.stat
    done > "$PREFIX-cpu-after.txt"

    docker compose logs --tail=100 api db \
        > "$PREFIX-container-logs.txt"

    docker inspect "$(docker compose ps -q api)" \
        --format 'Restarts={{.RestartCount}} OOMKilled={{.State.OOMKilled}}' \
        > "$PREFIX-container-state.txt"

    echo "Completed: $VUS STATUS=$STATUS"

    sleep 15

done

ZIP="$(basename "$DIR").zip"

zip -r "$ZIP" "$DIR" load-tests/baseline.js

echo "Share this file: $ZIP"
