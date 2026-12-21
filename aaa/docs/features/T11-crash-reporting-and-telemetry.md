# T11 Crash reporting and telemetry (added 2026-12-21)

**Rating: 10 / 100.** Goal: 100. Knowing when and why games crash.

**Rating basis:** Stock crash handler prints a backtrace; no collection.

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

- Report link

## Where we are

- **Stock Godot 4.7.2:** Crash handler prints a backtrace.
- **Ours:** Nothing.
- **Gap to 100:** Collection.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** none

Next steps, in order:

1. Sentry Godot SDK evaluation
