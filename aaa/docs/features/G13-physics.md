# G13 Physics

**Rating: 60 / 100.** Goal: 100. Rigid bodies, joints, ragdolls, vehicles.

**Rating basis:** 55 points for the built-in Jolt integration and 5 for the reproducible five-scene benchmark with active counts, step timings and a debug recording. The 4 ms target remains open.

## What 100 looks like

Chaos in Unreal and Havok; Jolt itself shipped in Horizon Forbidden West.

## Sub-features a 100 requires

1. Benchmarks at AAA counts
2. Vehicles
3. Physics-driven animation
4. Deterministic mode
5. Debris pooling

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 5,000 active bodies at 60 Hz with physics CPU-MS 4 ms or less (`aaa physics-bench`).

## Evidence that proves it

- Benchmark video and timings

## Where we are

- **Stock Godot 4.7.2:** Jolt is the default 3D engine.
- **Ours:** `aaa physics-bench` measures falling boxes, a wall, ragdolls, characters and ray queries.
  It reports median, p95 and worst step time. The 60 Hz box gate checks the unrounded median and p95
  and requires the requested load at both awake-count samples.
- **Measured on 2026-12-29:** Windows, Intel Core i9-14900K, process affinity 0xffff, Godot 4.7.2 stable,
  Jolt Physics. The host was shared. Run `aaa physics-bench --scene falling_boxes --count 5000 --steps 120 --warmup-steps 15 --seed 42`.
  All 5,000 bodies were awake. Median 5.871 ms, p95 6.711 ms, maximum 7.32 ms. The gate failed as expected.
  The interval from the first physics callback to the process callback excludes the preceding sync and query flush.
  Record the movement separately with `--record 30`. Movie frames can group physics ticks, so their timing does not qualify for a verdict.
- **Gap to 100:** The 4 ms target, reference hardware verification, vehicles, animation, determinism and pooling.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Profile the 5,000-body scene on reference hardware and compare both physics backends.
