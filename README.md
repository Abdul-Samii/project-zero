# PROJECT ZERO

**Scaling intelligence, not infrastructure.**

A resource-constrained systems engineering project investigating how a ticket-booking service behaves under extreme traffic, changing workload pressure and infrastructure failures. The objective is to improve useful throughput and preserve transactional correctness without scaling out or buying additional cloud capacity.

Cloud infrastructure optimization, DevOps and reliability engineering.

## Results at a glance

| Achievement | Observed result |
| --- | --- |
| Combined API/database resource limits | **1 vCPU / 1 GiB RAM** |
| Additional cloud spending | **€0** (local Docker Desktop experiments) |
| Read-only throughput (v10) | **9,997.20 RPS** over approximately 120 seconds |
| Successful reads in that run | **1,199,663**; P95 3.96 ms; 337 dropped iterations |
| Best mixed-workload throughput (v19, trial 3) | **10,087.09 successful HTTP requests/s**; 898,407 reads + 9,473 bookings |
| Read completion during booking spike (v18) | **0.71% → 99.30%** after reserving one existing DB connection |
| Live resource adaptation (v14) | **4 CPU transfers**, then restoration to 80:20 |
| Duplicate-request test (v21) | 40 requests with one key → **1 booking** |
| Failure recovery (v22) | **49/49 logical bookings** recovered; no duplicate bookings |
| Integrated keyed workload (v23) | **17,907 new bookings + 1,793 successful replays** across four reset trials |

These are results from different experiments, not a single run. The v19 mixed-workload record is from before keyed booking load was introduced. The final v23 experiment passed database reconciliation and all phase-specific read targets, but failed booking throughput, booking latency and zero-drop thresholds. Adaptive CPU management is a prototype, not a demonstrated universal improvement.

## Architecture

```mermaid
flowchart TD
    Client[HTTP clients / k6] --> Read[GET /tickets]
    Client --> Write[POST /bookings]
    Read --> Snapshot[Atomic inventory snapshot]
    Refresh[Background refresh] --> Snapshot
    Refresh --> RP[Reserved refresh connection: 1]
    Write --> Idem[Keyed transaction / duplicate protection]
    Idem --> WP[Booking pool: 3 connections]
    RP --> DB[(PostgreSQL)]
    WP --> DB
    Controller[Host CPU controller] -. live quota updates .-> API[Go API container]
    Controller -. live quota updates .-> DB
```

PostgreSQL is the authoritative inventory store. Snapshot responses are advisory, with a 25 ms refresh interval and a 250 ms maximum age check before response preparation. The API can return HTTP 503 rather than serve an expired snapshot. Keyed bookings persist their identity in PostgreSQL so a retry can return the original booking.

**Application budget:** Go API 384 MiB + PostgreSQL 640 MiB. The integrated benchmark starts with CPU quotas of 0.80 and 0.20 vCPU. The external controller can adjust the split while maintaining a combined quota of at most 1 vCPU. The host, Docker VM, controller and load generator are outside that budget.

## Technology stack

Go · PostgreSQL 16 · pgxpool · Docker Compose · Linux cgroups · Python · k6 · Go pprof · Bash · SQL transactions · atomic pointers

## Run locally

Requirements: Docker Desktop or Docker Engine with Compose v2 and Linux cgroup v2 support, Python 3, Bash, curl and zip. The benchmark scripts use `grafana/k6:2.4.0` in the Compose network.

From the repository root, start the database, apply the idempotency migration, then start the API with the Phase 2 configuration:

```bash
export API_CPU=0.80 DB_CPU=0.20 DB_MAX_CONNS=4
export TICKET_SNAPSHOT_INTERVAL=25ms SNAPSHOT_RESERVED_CONN=1
export READ_MAX_INFLIGHT=0 TICKET_CACHE_TTL=1ms BOOKING_SQL_MODE=transaction

docker compose up -d --wait db
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U zero -d zero < db/021-idempotency.sql
docker compose up -d --build api
```

Once the API is ready:

```bash
curl -fsS http://127.0.0.1:8080/health
curl -fsS http://127.0.0.1:8080/tickets
curl -i -X POST -H 'Idempotency-Key: demo-001' http://127.0.0.1:8080/bookings
curl -i -X POST -H 'Idempotency-Key: demo-001' http://127.0.0.1:8080/bookings
```

With fresh inventory and an unused key, expect HTTP 201 followed by HTTP 200 with the same booking ID. Use a new key for a new logical operation. This local demo uses fixed credentials and has no authentication; do not expose it publicly.

## Reproduce the resilience experiments

**Warning:** these scripts delete local experimental booking records, reset inventory and may stop/recreate containers. The chaos test deliberately kills the API and stops PostgreSQL. Run only on a disposable PROJECT ZERO environment, one experiment at a time.

```bash
bash scripts/idempotency-check.sh
bash scripts/chaos-check.sh
bash scripts/integrated-benchmark.sh
```

The integrated benchmark compares fixed and adaptive CPU management under 10,000 scheduled reads/s for 90 seconds, with a 500 logical bookings/s spike for 30 seconds and deliberate duplicate replays. Historical reports and raw evidence are documented in [Phase 2 — Intelligent Resilience](docs/phase-2.md).

## Roadmap

- **Phase 1 — Performance engineering:** completed experimental work; near-10k read RPS, SQL/cache optimization and profiling.
- **Phase 2 — Intelligent resilience:** completed experimental work; live CPU quota transfers, snapshot isolation, persistent idempotency, chaos recovery and integrated validation. Booking SLOs remain unmet.
- **Phase 3 — Visualization:** interactive benchmark replay, live telemetry, demo and final publication.

## Benchmark transparency

- Useful throughput counts successful reads and new bookings separately from deliberate replays, sold-out responses and load shedding. A 503 is not a successful inventory read.
- k6 dropped iterations are scheduled operations that were not initiated, not successful requests or server-rejected requests.
- `http_req_failed` excludes status codes explicitly classified as expected by the workload, including controlled 503s where configured.
- Historical measurements span changes in application code, workload and load-generator environment; they are not isolated speedup measurements.
- The service is single-instance and not highly available. Chaos recovery was initiated by the test harness. Idempotency protects successful keyed operations in this demo, not all production failure modes.
- No additional cloud infrastructure was purchased. This does not imply zero hardware, electricity or operational cost.

See the [technical report and experiment index](docs/phase-2.md) for detailed evidence, limitations and the remaining work.
