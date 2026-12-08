# v27 — Project Zero screenshot layouts

Replaces only `dashboard/live.html` from v26. The telemetry collector and Go application are unchanged. Keep v26 installed for run-history retention.

## Run

```sh
./scripts/live-demo.sh adaptive
```

This existing demo resets local experimental inventory after confirmation. Use the existing result logs instead if a new run is not needed: open `dashboard/live.html`, select Import run logs, and choose `live-samples.jsonl`, `controller.jsonl` and `run.json` together.

## Capture

Use the layout selector in the top toolbar:

- **Screenshot: all results**: compact CPU allocation, cumulative outcomes, traffic traces, verdict, recent controller events and measurement scope. Best at 1920 × 1080 or equivalent browser viewport; browser zoom can help on smaller screens. The event table remains scrollable.
- **Screenshot: performance**: larger synchronized traffic and quota plots, plus allocation, outcomes and verdict.
- **Screenshot: evidence**: allocation, outcomes, verdict, a taller controller event explorer and measurement scope. Filter or scroll the event table to the relevant recorded decisions.
- Press Escape or select Exit screenshot view to return to the full workspace.

For a completed run, select Full recorded run in the timeline selector and Follow latest before taking screenshots. Actual chart data and sampled peaks require recorded history. Without it, capture views show the missing-history notice instead of empty charts. The supplied summary is not a new experiment.

Theme: graphite navigation, neutral gray workspace, muted steel-blue API, sage database, and rust for shedding or failed thresholds. No Z emblem. No new dependencies.

Browser tests exercised the supplied summary, capture modes, log import and replay using a synthetic test fixture. The fixture is not shipped and is not benchmark evidence. Live Docker execution was not performed for this UI-only change.
