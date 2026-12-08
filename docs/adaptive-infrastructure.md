# Adaptive Infrastructure & Resilience

## What I built

- A feedback controller that redistributes CPU quotas between the API and PostgreSQL without restarts.
- Lock-free inventory snapshots with a 250 ms maximum age check before response preparation.
- One reserved refresh connection and three booking connections.
- Atomic SQL booking path and persistent idempotency keys.
- Failure tests for API termination, database downtime and discarded acknowledgements.

## Results

- v14: four CPU transfers, followed by recovery to 80:20.
- v18: spike read completion rose from 0.71% to 99.30% with connection isolation.
- v19: 10,087 useful requests/s in the best mixed trial, before keyed bookings.
- v22: 49/49 logical bookings recovered; no duplicates in the failure test.
- v23: 17,907 new bookings and 1,793 consistent replays across four trials; booking targets remained unmet and adaptive control was not consistently faster.

Earlier detailed experiment notes remain in the Git history.
