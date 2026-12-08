# Run locally

## Live demo

```bash
bash scripts/live-demo.sh adaptive
```

- Type `RESET` only if you intend to delete local event 1 bookings.
- Open http://127.0.0.1:8090 and press Enter in the terminal to start the test.
- The workload schedules 10,000 reads/s for 90 seconds and 500 booking operations/s during the middle 30 seconds, plus replays.
- Inspect the results before pressing Enter again to close the collector.
- Use `bash scripts/live-demo.sh static` for a fixed CPU split; run one test at a time.

## Replay and correctness

- Open `dashboard/index.html` for the recorded benchmark dashboard.
- In `dashboard/live.html`, import a run's `live-samples.jsonl`, `controller.jsonl` and `run.json` for historical replay.

```bash
bash scripts/idempotency-check.sh
bash scripts/chaos-check.sh
```

Both tests reset local inventory; the chaos test also stops containers. This is a local prototype without authentication. Do not expose it publicly.
