# T11 Crash reporting and telemetry (added 2026-12-21)

**Rating: 10 / 100.** Goal: 100. Knowing when and why games crash.

## What 100 looks like

Sentry or Backtrace with symbol servers at most studios.

## Sub-features a 100 requires

- Crash dumps with symbols
- Opt-in telemetry

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- A forced crash appears with a stack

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
