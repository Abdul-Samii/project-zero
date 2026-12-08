# Live Observability

## What I built

- Live telemetry for CPU allocation, utilization, inventory reads and bookings.
- Separate counters for replays, HTTP 503 shedding and other outcomes.
- Synchronized traffic charts, controller events and historical replay.
- Final database reconciliation and k6 threshold status in the dashboard.

## Latest demonstrated run

- CPU split changed from 80:20 to 60:40 and returned to 80:20.
- 869,372 successful inventory read outcomes; sampled peak of 10,203 reads/s.
- 4,330 new booking outcomes, 433 replays and 16,101 refused reads (503).
- Database reconciliation passed; controller exit 0; k6 exit 99 (thresholds missed, not a crash).

![CPU allocation under booking pressure](images/project-zero-adaptive-infrastructure.png)

## Measurement scope

- Handler outcomes are server-side, not confirmed client delivery; rates are sampled counter deltas.
- The 1 vCPU / 1 GiB limit covers API and DB only; the host collector, controller, Docker VM and load generator are excluded. Instrumentation adds overhead.
