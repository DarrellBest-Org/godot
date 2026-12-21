# P13 Input latency (added 2026-12-21)

**Rating: 10 / 100.** Goal: 100. Time from a click to the result on screen.

**Rating basis:** Stock frame pacing and V-Sync modes only; no latency markers. CONA's Reflex is game code.

## What 100 looks like

NVIDIA Reflex and AMD Anti-Lag 2 in competitive shooters (Call of Duty, Valorant); required alongside frame generation.

## Sub-features a 100 requires

1. Latency markers through the frame (simulation, render submit, present)
2. Reflex and Anti-Lag 2 integration
3. Frame pacing and queue depth control
4. PresentMon-based measurement in the harness
5. Frame-generation latency budgets

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- LAT 40 ms or less at 60 fps without frame generation on RTX 3080 (PresentMon, to build).
- LAT 50 ms or less with 2x frame generation.

## Evidence that proves it

- Latency table per mode

## Where we are

- **Stock Godot 4.7.2:** V-Sync modes and max FPS.
- **Ours:** Nothing in the fork.
- **Gap to 100:** Markers, SDKs, measurement.

## How it gets built

- **Engine or add-on:** GDExtension and engine hooks.
- **Depends on:** [P2](P2-upscaling-and-frame-generation.md)

Next steps, in order:

1. PresentMon measurement in `--perf`
