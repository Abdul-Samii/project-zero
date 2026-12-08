# PROJECT ZERO — Phase 2: Intelligent Resilience

**Engineering report | Experiments v11–v23 | December 2026**

## 1. Objective

Phase 1 investigated how far a small Go/PostgreSQL service could scale with a fixed resource budget. Phase 2 investigates how that same service behaves when read traffic competes with real writes, resources become saturated, clients retry operations, and services fail.

The key question is not simply how many HTTP responses the server can send, but how many useful operations it can complete while preserving inventory correctness.

### Constraints

| Resource | Constraint |
| --- | --- |
| Combined CPU quota | At most 1 vCPU across API and DB |
| Combined memory limit | 1,024 MiB (API 384 MiB, DB 640 MiB) |
| Application replicas | One Go API, one PostgreSQL database |
| Connection budget in isolated experiments | Four pooled connections total |
| Additional cloud spending | €0; tests run locally in Docker Desktop |

The load generator, host controller, operating system and Docker VM overhead are excluded from the application resource budget. The project is an experimental prototype, not a production deployment.

## 2. Benchmark methodology

The workload evolves across experiments. Comparisons are meaningful primarily within an experiment, where the workload and other settings are kept fixed. Later dynamic tests use a 90-second read workload with a middle 30-second booking spike:

| Phase | Duration | Scheduled reads/s | Scheduled new booking operations/s |
| --- | ---: | ---: | ---: |
| Normal | 30 s | 10,000 | 0 |
| Spike | 30 s | 10,000 | 500 |
| Recovery | 30 s | 10,000 | 0 |

The integrated v23 workload adds persistent idempotency keys and deliberate replays for approximately 10% of successful new bookings. A replay is an additional HTTP request, not a new ticket purchase. Nominal totals are 900,000 reads and 15,000 new logical booking operations. k6 scheduling can produce small deviations from nominal totals. Many experiments use two trials per configuration in reversed order (A/B/B/A); this is not enough for statistical confidence. Container-local cgroup counters and host-controller events record resource pressure and quota changes. PostgreSQL counts independently check inventory conservation.

### Metric definitions

| Metric | Interpretation |
| --- | --- |
| Successful reads | HTTP 200 inventory responses passing checks |
| New booking | HTTP 201, one new persisted reservation |
| Replay | HTTP 200 with the original keyed booking response |
| Sold out | HTTP 409, a valid business outcome but not a new booking |
| Read rejection | HTTP 503 (controlled shedding/expired snapshot), not useful read throughput |
| Dropped iteration | k6 could not initiate a scheduled operation |
| P95 | 95th-percentile latency for the indicated request/status class |
| Reconciliation | Inventory and durable booking counts checked independently of HTTP responses |

Expected statuses can be excluded from k6's `http_req_failed` metric; zero unexpected failures is not equivalent to 100% availability. Reported means of P95 values are arithmetic means of trial percentiles, not pooled percentiles.

## 3. Architecture and implementation

### 3.1 Adaptive infrastructure controller

The host-based Python controller samples Linux cgroup CPU usage and throttled enforcement periods. It uses threshold confirmation, a cooldown, quota bounds and 0.10-vCPU increments. The donor quota is reduced before increasing the recipient quota. This keeps the recorded combined configured quota at or below 1 vCPU during transfers, though not necessarily exactly 1 vCPU at every intermediate update.

In v14, the original feedback policy transferred CPU from Go to PostgreSQL under a booking spike, then returned it when the workload recovered. v17 added a database-priority policy for severe DB saturation even when API capacity was also constrained, with an API floor of 0.60 vCPU for priority transfers. The integrated v23 experiment uses the priority controller; it showed inconsistent adaptation and did not reliably restore the initial allocation.

Relevant source: [`scripts/adaptive-controller.py`](../scripts/adaptive-controller.py), [`scripts/priority-controller.py`](../scripts/priority-controller.py), [`scripts/test-priority-controller.py`](../scripts/test-priority-controller.py).

### 3.2 Snapshot isolation

A mutex-based cache originally held a lock during database queries, and booking commits invalidated the cache. To reduce coupling, v16 introduced an immutable pre-serialized snapshot using Go `atomic.Pointer`. A background refresher publishes snapshots approximately every 25 ms, with a 100 ms refresh deadline. A snapshot older than 250 ms at response preparation triggers controlled HTTP 503. `X-Snapshot-Age-Ms` reports age for successful snapshot reads.

The first snapshot implementation starved because it shared the booking connection pool. v18 reserves one connection exclusively for refreshes; the other three serve transactions. No additional pooled connections are introduced. This preserves read availability without requiring strict read-after-write consistency. PostgreSQL remains the authority for writes.

### 3.3 Transaction correctness and idempotency

Inventory is decremented only if tickets remain. The reservation and booking insertion occur in the same transaction. v20 also introduced an optional single-statement data-modifying CTE; correctness passed but speedup was inconsistent, so the explicit transaction remains the default in the integrated configuration.

For keyed requests, v21 adds a PostgreSQL-backed identity scoped to `(event_id, idempotency_key)`. A transaction-scoped advisory lock serializes competing requests for the same key; a unique partial index enforces database uniqueness. The successful booking ID and original post-booking availability are persisted. A replay returns the original response even after sellout or API recreation. Unkeyed requests retain legacy behavior. A successful keyed operation is protected against duplicate consumption under the tested conditions; this is not a general exactly-once delivery guarantee.

Relevant source: [`main.go`](../main.go), [`compose.yaml`](../compose.yaml), [`db/021-idempotency.sql`](../db/021-idempotency.sql).

## 4. Experiment history

| Version | Hypothesis / change | Measured finding | Decision |
| --- | --- | --- | --- |
| v11 | Mixed workload with 1,000 available tickets | 150,005 reads, 1,000 bookings, 2,001 sold-out responses; no drops | Correctness baseline passed; mostly sold-out traffic after inventory depletion |
| v12 | Sustain writes with 20,000 tickets | 1,733.97 combined RPS; 7,548 bookings; 262,133 drops | PostgreSQL pressure at 80:20 requires investigation |
| v13 | Compare fixed 80:20, 60:40, 40:60 splits | Mean RPS 1,506 / 7,370 / 5,472; mean bookings 6,774 / 14,622.5 / 14,748.5 | Allocation depends on workload; 60:40 provisional balance |
| v14 | Live adaptive quota transfers | 12,744 bookings vs 6,442 at fixed 80:20 and 11,950 at fixed 60:40 | Adaptation demonstrated; one trial per setting |
| v15 | Limit concurrent reads to 16 | Mean bookings 6,382 vs 11,546 unlimited; no adaptive transfers with limit | Reject fixed limiter as tested |
| v16 | Lock-free snapshot with shared pool | Mean bookings 6,722.5 vs 12,092 mutex control; only ~1% spike reads succeed | Read-path decoupling alone insufficient |
| v17 | Prioritize DB during simultaneous saturation | Mean bookings 7,321 vs 5,862; transfers restored but spike reads remain below 1% | Controller policy not sufficient; investigate pool starvation |
| v18 | Reserve refresh connection within four-connection budget | Spike read completion 0.71% → 99.30% | Retain connection isolation |
| v19 | Compare 60:40 and 80:20 with isolated pools | Mean bookings 2,941.5 → 9,432.5; best combined useful RPS 10,087.09 | Retain 80:20 as provisional static allocation |
| v20 | Atomic SQL CTE vs explicit transaction | Mean bookings 7,508.5 vs 7,158; CTE latency worse on average | Preserve both paths; no robust performance winner |
| v21 | Persistent keyed bookings | 40 same-key requests → 1 creation; 19 keyed operations replayed after recreation | Idempotency correctness passed |
| v22 | Inject API termination and DB outage; discard acknowledgement | 49/49 logical operations recovered; no duplicates | Bounded fault recovery passed |
| v23 | Integrate snapshots, pool isolation, idempotency and CPU control | 17,907 new bookings; 1,793 consistent replays; all four reconciliation checks passed | Correctness passed; booking SLOs and adaptive performance remain open |

## 5. Selected results

### 5.1 CPU adaptation: v14

| Configuration | Combined RPS | Successful bookings | Dropped iterations |
| --- | ---: | ---: | ---: |
| Fixed 80:20 | 7,112.22 | 6,442 | 274,892 |
| Fixed 60:40 | 7,339.77 | 11,950 | 253,937 |
| Adaptive from 80:20 | 8,346.10 | 12,744 | 163,829 |

In this particular run, adaptive management increased bookings by 97.83% compared with the fixed 80:20 control. The controller log shows four completed transfers (eight quota updates) with stable splits 80:20 → 70:30 → 60:40 → 70:30 → 80:20. The completed transfers occurred at controller elapsed times 36.982, 42.655, 68.238 and 74.215 seconds. No recorded intermediate total exceeded 1 vCPU. All three k6 runs still failed at least one threshold.

Evidence: [v14 results](../results/v14-adaptive-20261208-162632/).

### 5.2 Resolving pool starvation: v18

The fixed CPU split is 60:40 for both configurations in this experiment.

| Trial | Pool | Successful spike reads | New bookings |
| --- | --- | ---: | ---: |
| 1 | Shared (4) | 1,970 | 2,210 |
| 2 | Isolated (3 + 1) | 298,723 | 3,380 |
| 3 | Isolated (3 + 1) | 297,082 | 3,453 |
| 4 | Shared (4) | 2,268 | 1,767 |
| Mean, shared | | 2,119 | 1,988.5 |
| Mean, isolated | | 297,902.5 | 3,416.5 |

Against 300,000 nominal scheduled spike reads per trial, the completion ratio increased from 0.71% to 99.30%, approximately **140.6×** more successful reads. Both isolated trials passed phase-specific read targets. Booking throughput remained low, and all four trials missed overall performance targets.

Evidence: [v18 results](../results/v18-pool-20261208-174302/).

### 5.3 Best pre-idempotency mixed workload: v19

Trial 3 at 80:20 recorded 898,407 successful reads and 9,473 successful bookings (907,880 useful HTTP requests; 10,087.09 RPS). Read P95 during the spike was 5.05 ms; booking P95 was 794.13 ms. There were no intentional read rejections or unexpected HTTP failures, but 7,124 dropped iterations. The benchmark did not meet the booking target or zero-drop target. This record predates keyed booking load.

Evidence: [v19 results](../results/v19-isolated-cpu-20261208-175906/).

### 5.4 Persistent idempotency: v21

40 requests using the same key returned one HTTP 201 and 39 HTTP 200 replays, all with the same booking ID. The 20-ticket experiment ended with 20 actual bookings, 19 distinct keyed bookings and one legacy booking. All 19 keyed operations were successfully replayed after API recreation. Invalid keys were rejected and sellout did not prevent successful replay. Test exit code: 0.

Evidence: [v21 results](../results/v21-idempotency-20261208-190825/).

### 5.5 Failure recovery: v22

| Fault | Measured outcome |
| --- | --- |
| Client discards acknowledgement | Original booking recovered using the same key |
| API SIGKILL | 24/24 affected logical operations eventually completed with retries |
| PostgreSQL shutdown | 24/24 affected logical operations eventually completed; API reconnected without recreation |
| Recovery after restoration starts | API ~0.595 s; DB/API readiness ~3.956 s |
| Final database | Capacity 500; available 451; 49 unique logical bookings |

Recovery times exclude the deliberate approximately five-second outage hold before restoration. The service is unavailable during some failures, and retry attempts failed before eventual recovery. Service restoration was initiated by the test harness, not autonomous repair. Test exit code: 0.

Evidence: [v22 results](../results/v22-chaos-20261208-191451/).

## 6. Final integrated validation: v23

Four controlled trials start at 80:20 with four total DB connections, a 25 ms snapshot refresh interval, the read limiter disabled and persistent keyed transactions. Each resets inventory to 20,000. Static trials collect controller telemetry without quota changes; adaptive trials use the DB-priority policy. All measurements below are from the JSON summaries and reconciliation reports.

| Trial | CPU mode | Successful reads | New bookings | Replays | Booking P95 (ms) | Dropped booking iterations |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | Static | 896,462 | 4,252 | 426 | 1,797 | 10,749 |
| 2 | Adaptive | 893,375 | 4,417 | 442 | 2,336 | 10,584 |
| 3 | Adaptive | 893,451 | 4,785 | 479 | 2,685 | 10,227 |
| 4 | Static | 887,945 | 4,453 | 446 | 1,777 | 10,547 |

| Verification | Result |
| --- | --- |
| Total successful new bookings across independent trials | 17,907 |
| Total successful replays | 1,793 of 1,793 attempted |
| Duplicate keyed bookings, replay mismatches, overselling | 0 |
| Read targets (each phase ≥270,000 reads and successful-read P95 <200 ms) | All four trials passed |
| Booking target (≥15,000 per trial) | All failed |
| Successful booking P95 <500 ms | All failed |
| Replay count ≥1,500 per trial | All failed (replays depend on new booking successes) |
| Zero dropped iterations | All failed |
| PostgreSQL reconciliation | All passed |

Adaptive mean bookings: 4,601 vs static 4,352.5 (+5.71%). Mean booking P95: 2,510.69 ms adaptive vs 1,786.89 ms static (+40.51%). The adaptive controller made no transfers in trial 2 and five in trial 3, finishing trial 3 at 70:30 rather than 80:20. This is not sufficient evidence of a stable end-to-end benefit. The final keyed workload completes approximately 30% of its nominal new booking target, despite maintaining read performance. No trial passed the complete performance threshold set.

Evidence: [v23 results](../results/v23-integrated-20261208-192009/). Each trial includes a k6 JSON summary, controller JSONL telemetry, configuration, separate exit codes and a database reconciliation report.

## 7. Reproduction and evidence

Run from the repository root using Docker Compose v2 and the prerequisites in the [README](../README.md). These are local-only destructive test scripts: they reset inventory, delete experimental booking records and may stop containers. Do not run against live data.

```bash
# Current Phase 2 correctness and integration checks
bash scripts/idempotency-check.sh
bash scripts/chaos-check.sh
bash scripts/integrated-benchmark.sh
```

The earlier scripts below provide the experimental history. Some depend on the exact historical `main.go`, Compose settings and k6 workload captured with the corresponding run; use the relevant historical source/commit or archived source snapshot for like-for-like reproduction. Running older scripts against the latest implementation does not guarantee a historical result. Retain the raw results even when a threshold fails.

| Version | Script | Recorded evidence |
| --- | --- | --- |
| v11 | [`mixed-benchmark.sh`](../scripts/mixed-benchmark.sh) | [`v11-mixed-20261208-154402`](../results/v11-mixed-20261208-154402/) |
| v12 | [`overload-benchmark.sh`](../scripts/overload-benchmark.sh) | [`v12-overload-20261208-160836`](../results/v12-overload-20261208-160836/) |
| v13 | [`transactional-cpu-benchmark.sh`](../scripts/transactional-cpu-benchmark.sh) | [`v13-transactional-cpu-20261208-161221`](../results/v13-transactional-cpu-20261208-161221/) |
| v14 | [`adaptive-benchmark.sh`](../scripts/adaptive-benchmark.sh) | [`v14-adaptive-20261208-162632`](../results/v14-adaptive-20261208-162632/) |
| v15 | [`admission-benchmark.sh`](../scripts/admission-benchmark.sh) | [`v15-admission-20261208-164000`](../results/v15-admission-20261208-164000/) |
| v16 | [`snapshot-benchmark.sh`](../scripts/snapshot-benchmark.sh) | [`v16-snapshot-20261208-165753`](../results/v16-snapshot-20261208-165753/) |
| v17 | [`priority-benchmark.sh`](../scripts/priority-benchmark.sh) | [`v17-priority-20261208-172555`](../results/v17-priority-20261208-172555/) |
| v18 | [`pool-benchmark.sh`](../scripts/pool-benchmark.sh) | [`v18-pool-20261208-174302`](../results/v18-pool-20261208-174302/) |
| v19 | [`isolated-cpu-benchmark.sh`](../scripts/isolated-cpu-benchmark.sh) | [`v19-isolated-cpu-20261208-175906`](../results/v19-isolated-cpu-20261208-175906/) |
| v20 | [`atomic-booking-benchmark.sh`](../scripts/atomic-booking-benchmark.sh) | [`v20-atomic-booking-20261208-184437`](../results/v20-atomic-booking-20261208-184437/) |
| v21 | [`idempotency-check.sh`](../scripts/idempotency-check.sh) | [`v21-idempotency-20261208-190825`](../results/v21-idempotency-20261208-190825/) |
| v22 | [`chaos-check.sh`](../scripts/chaos-check.sh) | [`v22-chaos-20261208-191451`](../results/v22-chaos-20261208-191451/) |
| v23 | [`integrated-benchmark.sh`](../scripts/integrated-benchmark.sh) | [`v23-integrated-20261208-192009`](../results/v23-integrated-20261208-192009/) |

## 8. Lessons and limitations

1. A fixed quota split can waste CPU while another container is throttled. Live redistribution can help some workloads, but a CPU-only policy may fail when both services are busy.
2. A fast error response is not useful throughput. The v15 limiter reduced generator drops while also reducing successful bookings and reads.
3. Lock-free read access does not eliminate dependency on a shared database pool. Reserved refresh capacity was the most decisive availability improvement.
4. Fewer SQL statements do not automatically yield a reproducible throughput gain. The v20 data show substantial trial-to-trial variability.
5. Correctness and availability are distinct. Idempotent retries and inventory conservation passed the observed tests; the system still experiences downtime and misses write SLOs.
6. Production hardening remains out of scope: authentication, tenant-scoped idempotency keys and payload binding, payment handling, security controls, durable retry policy, observability and redundant service deployment. Demo keys are scoped to one event, and unkeyed requests can still create duplicate logical operations.
7. Future experiments should measure controller overhead, booking pool wait and lock contention, run more repetitions with fixed seeds/conditions, and validate booking-aware resource control and end-to-end latency. The current controller runs outside the two-container budget, uses privileged host Docker access, and is not a general autonomous self-healing platform.

## 9. Milestone status

Phase 2 is complete as an **experimental investigation**, not as a claim that every engineering target has been achieved. The evidence supports transactional integrity, isolated snapshot refreshes, successful keyed replays, bounded fault recovery and live CPU reallocation. Integrated booking performance, controlled overload admission and stable adaptive improvements remain open engineering work.

Phase 3 will visualize these recorded experiments and make their outcomes reproducible and understandable to technical readers. The recorded dashboard is deliberately separate from this Phase 2 milestone.
