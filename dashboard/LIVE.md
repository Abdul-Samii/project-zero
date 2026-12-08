# PROJECT ZERO — Live observability (v25)

From the existing Phase 2 repository root:

```bash
chmod +x scripts/live-demo.sh
./scripts/live-demo.sh adaptive
```

This demo deliberately resets **all local event 1 bookings** and restores 20,000 tickets. It rebuilds and recreates the local containers. Never run against production or concurrently with other experiments. Type `RESET` only if you intend to reset the data. The dashboard opens at http://127.0.0.1:8090; press Enter in the terminal to start the existing 90-second integrated k6 workload. When it finishes, inspect the final reconciliation and press Enter again to close the collector and package the evidence. The API and database remain running with their last quotas. Use `./scripts/live-demo.sh static` for a separate fixed-quota run; no simultaneous test instances.

## Data sources

- Optional `LIVE_METRICS=1` enables server-side counters for GET /tickets and POST /bookings. Counters track handler response status, not confirmed network delivery. New bookings, replays, intentional read shedding, sold-out responses and other outcomes are separate. The metrics endpoint is not included in those counters.
- The existing priority controller writes real cgroup samples and verified quota updates into a JSONL file. The dashboard shows the latest reported allocation and quota-relative utilization with sample age. The configured memory limits are 384 MiB and 640 MiB.
- A localhost-only Python collector polls the API and reads the controller log approximately once per second; its rate calculations reset across API instances or missing samples. The browser has no control endpoints. It never generates synthetic numbers.
- The existing k6 workload runs in the Compose network. At the end, k6 thresholds and independently queried PostgreSQL counts are reconciled by the Phase 2 parser. Exit 99 indicates failed thresholds, not a successful benchmark. The live chart does not infer dropped iterations or client-observed latency.
- Evidence: `results/v25-live-*/live-samples.jsonl`, controller JSONL, k6 log/summary, DB counts and reconciliation. The script packages the run into a ZIP at exit.

## Scope

The 1 vCPU / 1 GiB budget is for the two application containers. The host collector, controller, Docker VM and load generator are excluded. Instrumentation has additional overhead; compare live runs only with equally instrumented controls. No guaranteed quota transfer or performance improvement is implied. Nominal phase timing is measured from the script's k6 launch, not an exact generator-side event. Do not expose the demo endpoints publicly; there is no authentication. The recorded v24 dashboard remains separate at `dashboard/index.html`.
