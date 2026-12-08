# PROJECT ZERO

**Scaling intelligence, not infrastructure.**

I built a ticket-booking system to see how far I could push 1 vCPU and 1 GiB of RAM without adding infrastructure.

## Results

- 1.2 million successful reads in a two-minute test.
- 10,087 successful requests/s in the best mixed-workload test (before keyed bookings).
- Read completion during a booking spike improved from 0.71% to 99.30% by reserving one existing DB connection.
- CPU quotas adjusted at runtime without restarting containers.
- 49/49 logical bookings recovered in failure tests without duplicates.
- €0 in additional cloud spending; all tests ran locally.

These are separate experiments. The integrated booking targets are still unmet.

## Live dashboard

![Completed adaptive run showing CPU allocation, traffic and reconciliation](docs/images/project-zero-results.png)

[CPU redistribution during the same run](docs/images/project-zero-adaptive-infrastructure.png)

## Run locally

Requires Docker Compose v2, Python 3, Bash, curl and zip; Linux cgroup v2 is required for CPU telemetry. Run on a disposable local environment only: the demo resets event 1 bookings after confirmation.

```bash
bash scripts/live-demo.sh adaptive
```

Open [localhost:8090](http://127.0.0.1:8090). Use `static` instead of `adaptive` for a fixed-quota comparison.

## Documentation

[Performance Engineering](docs/performance-engineering.md) · [Adaptive Infrastructure & Resilience](docs/adaptive-infrastructure.md) · [Live Observability](docs/live-observability.md) · [Run locally](docs/run.md)

**Stack:** Go, PostgreSQL, Docker, Linux cgroups, Python, k6 and JavaScript.
