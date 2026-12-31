# T13 Memory and load budgets (added 2026-12-21)

**Rating: 25 / 100.** Goal: 100. Staying inside memory and loading fast.

**Rating basis:** `--perf` reports VRAM, RAM and load time, and `aaa perf-gate` holds them to a budget file per scene and
platform (#462, simulated runs only). Not proven: a budget report from the reference GPU, approved memory limits, the
hour-long soak on a real GPU (`aaa soak`, #461, is built and run on a software renderer only) and enforcement in CI.

## What 100 looks like

Budgets per platform enforced in CI.

## Sub-features a 100 requires

1. VRAM and RAM budgets
2. Load-time targets
3. Leak tests

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- LOAD 2 s or less for the pool on RTX 3080 (today 2.0 s, `--perf`).
- VRAM within the scene budget file (`aaa perf-gate`; the pool's limit is not approved yet); 0 leaks over a 1 h soak (RAM growth 1% or less, `aaa soak`).

## Evidence that proves it

- Budget report

## Where we are

- **Stock Godot 4.7.2:** Monitors.
- **Ours:** VRAM, RAM and load time in perf runs and in the gate's budgets. The pool's budget holds LOAD to 2 s.
  `aaa soak` flies and reloads a streamed city for an hour and fails on growth over 1 % in RAM, video memory or resident
  counts ([COMMANDS.md](../COMMANDS.md#memory-soak-aaa-soak)).
- **Gap to 100:** Approved VRAM and RAM limits, the native budget report, the soak on the RTX 3080, CI.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. A native budget report of the pool on the RTX 3080, then VRAM and RAM limits approved from it
2. `aaa soak` on the RTX 3080 (#461); any growth over 1 % becomes an issue of its own
