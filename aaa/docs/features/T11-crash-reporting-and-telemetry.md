# T11 Crash reporting and telemetry (added 2026-12-21)

**Rating: 30 / 100.** Goal: 100. Knowing when and why games crash.

**Rating basis:** The stock handler prints a backtrace. #294 adds 20 points for local crash recovery, a redacted preview,
explicit consent and grouping on a local collector. The acceptance criterion for named frames remains open.

## What 100 looks like

Sentry or Backtrace with symbol servers at most studios.

## Sub-features a 100 requires

1. Crash dumps with symbols
2. Opt-in telemetry

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- A forced crash reaches the collector with a symbolized stack in 60 s or less (pytest).

## Evidence that proves it

- [Collector and consent evidence](https://github.com/DarrellBest-Org/godot/issues/376) from
  `pytest -q -s tests/test_reports.py`, Godot 4.7.2, i9-14900K, Ubuntu 24.04 under WSL2, 2026-12-29.
  A forced crash reached a loopback collector in 2.87 s with consent. Refusal sent zero reports.
  All 17 main frames had addresses. None resolved to function names in the stripped build.
  Tick p95 was 0.001 ms. A batch of 100 local ingests took 372.5 ms with 0.16 MiB peak traced memory.

## Where we are

- **Stock Godot 4.7.2:** Crash handler prints a backtrace.
- **Ours:** The opt-in reporter, local queue and `aaa reports` CLI. The collector uses plain HTTP. Keep it on loopback or behind HTTPS.
- **Gap to 100:** Verify named frames with matching debug symbols and measure delivery on deployment hardware.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** none

Next steps, in order:

1. Sentry Godot SDK evaluation
