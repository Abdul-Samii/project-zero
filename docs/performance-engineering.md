# Performance Engineering

## What I changed

- Removed an expensive inventory count query.
- Tuned PostgreSQL connection pooling.
- Used Go pprof to investigate CPU overhead.
- Cached and pre-serialized inventory responses.
- Moved k6 into the Docker network to reduce load-generation bottlenecks.

## Results

- 1,199,663 successful reads in 120 seconds (v10).
- 9,997.20 requests/s, P95 latency of 3.96 ms and zero HTTP failures in that run.
- 337 dropped iterations; the strict benchmark did not pass.
- This was a read-only test, not booking throughput.
