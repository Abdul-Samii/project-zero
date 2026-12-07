# PROJECT ZERO — Day 1 baseline

A local ticket-booking experiment under a fixed application resource budget.

## Run

Requires Docker Desktop with Compose v2 and Python 3 for the correctness check.

```sh
docker compose up --build -d
docker compose ps
curl -s http://localhost:8080/health
curl -s http://localhost:8080/tickets
python3 scripts/check.py
```

The database begins with 1,000 tickets. The check sends 1,020 booking attempts with 32 workers. On a fresh database and without other callers, expect 1,000 HTTP 201 responses, 20 HTTP 409 responses and zero remaining tickets. The check consumes inventory. To reset **this project's local demo database and its data only**:

```sh
docker compose down -v
docker compose up -d
```

## Budget

The API is capped at 0.60 CPU and 384 MiB; PostgreSQL at 0.40 CPU and 640 MiB. These are separate quotas adding to 1 CPU and 1,024 MiB (1 GiB), not a single dynamically shared quota. Docker VM, host OS, test client and external monitoring are excluded; their overhead must be disclosed in later benchmarks. No remote cloud infrastructure is provisioned. The local credentials are intentionally demo-only and the API is bound to loopback.

## Correctness and limitations

Every successful booking decrements stock and inserts a booking record in one database transaction. Concurrent updates are serialized at the inventory row and cannot oversell the available stock. The Python check verifies this behavior in one local run; it is not a proof of all application properties or a performance benchmark.

This baseline does not yet support authentication, per-user identity, payment, idempotency, expiry or production-grade error handling. An ambiguous commit or retried client request is not yet resolved. These limitations must not be hidden in public claims. HTTP 409 sold-out responses are not successful bookings.

Future stages: use a fixed mixed workload and replenishment/reset strategy, k6 open-loop tests, profile bottlenecks, optimize, and publish comparable measurements. Freeze the workload, latency/error SLOs and resource accounting before testing.
# project-zero
