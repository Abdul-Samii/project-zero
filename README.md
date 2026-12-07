
# PROJECT ZERO

### Scaling intelligence, not infrastructure.

Can a ticket-booking system approach 10,000 requests per second
with just 1 vCPU, 1 GiB of RAM and no additional cloud spending?

PROJECT ZERO is an experimental systems engineering project
exploring performance, resource efficiency and intelligent
resilience under extreme traffic.

## Current Results

| Metric | Result |
|---|---:|
| Highest observed throughput | 9,998.78 RPS |
| Successful reads in one test | 1,199,663 |
| Continuous benchmark duration | 120 seconds |
| P95 latency during 120s test | 3.96 ms |
| HTTP failures during 120s test | 0 |
| Dropped iterations during 120s test | 337 |
| CPU budget | 1 vCPU |
| Memory budget | 1 GiB |
| Additional cloud spending | €0 |

## Performance Evolution

| Optimization | Observed RPS |
|---|---:|
| Original implementation | 1,336 |
| SQL optimization | 3,334 |
| Connection pool tuning | 3,539 |
| In-memory caching | 7,750 |
| CPU redistribution | 8,606 |
| Pre-serialized JSON caching | 9,020 |
| Load generator investigation | 9,544 |
| Docker network benchmarking | 9,984 |
| Final read validation | 9,998 |

## Technology Stack

- Go
- PostgreSQL
- Docker and Docker Compose
- k6
- pgxpool
- Go pprof
- Linux cgroups

## Architecture

    Incoming Traffic
           |
           v
        Go API
    0.80 vCPU / 384 MiB
           |
    In-Memory JSON Cache
    TTL + Request Coalescing
           |
           v
       PostgreSQL
    0.20 vCPU / 640 MiB

PostgreSQL remains the authoritative source of inventory.
Bookings use database transactions to prevent overselling.

## Getting Started

Requirements: Docker with Compose v2.

    API_CPU=0.80 DB_CPU=0.20 docker compose up -d --build

Verify the application:

    curl http://localhost:8080/health
    curl http://localhost:8080/tickets

## Benchmarking

Benchmark scripts are available in scripts/.
k6 workloads are available in load-tests/.
Experimental evidence is stored in results/.

## Project Roadmap

### Phase 1 - Performance Engineering

- [x] Resource-constrained architecture
- [x] Baseline benchmarking
- [x] SQL optimization
- [x] Connection pool tuning
- [x] CPU profiling
- [x] In-memory caching
- [x] CPU budget redistribution
- [x] Pre-serialized response caching
- [x] Network bottleneck investigation
- [x] One million successful reads in a single test
- [x] Near-10,000 RPS validation

### Phase 2 - Intelligent Resilience

- [ ] Concurrent read/write workloads
- [ ] Adaptive CPU allocation
- [ ] Intelligent admission control
- [ ] Backpressure and overload protection
- [ ] Booking idempotency
- [ ] Automatic overload recovery
- [ ] Failure injection experiments

### Phase 3 - Visualization

- [ ] Real-time observability dashboard
- [ ] Interactive traffic simulation
- [ ] Live resilience demonstration

## Benchmark Transparency

All benchmarks were conducted locally using Docker Desktop.

The combined API and database resource limits are 1 vCPU
and 1 GiB RAM. Host OS, Docker VM overhead and load-generator
resources are excluded from this budget.

Current throughput results measure cached inventory reads,
not successful booking transactions.

The final 10,000 RPS offered-load experiments did not pass
the strict zero-dropped-iterations threshold.

Historical throughput measurements include changes to both
application code and benchmarking conditions. They should
not be interpreted as isolated application speedups.

The application currently uses demo-only database credentials
and is not intended for production deployment.

## Engineering Philosophy

Measure before optimizing.
Eliminate unnecessary computation.
Protect correctness under pressure.
Scale intelligence before infrastructure.

## Status

Phase 1 completed. Phase 2 in development.
