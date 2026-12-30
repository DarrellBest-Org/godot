# G13 Physics

**Rating: 65 / 100.** Goal: 100. Rigid bodies, joints, ragdolls, vehicles.

**Rating basis:** 55 points for the built-in Jolt integration, 5 for the reproducible five-scene benchmark with active counts, step timings and a debug recording, and 5 for the tested raycast-vehicle add-on and its repeatable acceleration, braking and sleep checks. The general 4 ms physics target remains open.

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
- Vehicle acceleration, braking, contact and sleep traces, plus an in-game handling comparison on the reference hardware.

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
- **Vehicle evidence (PR #298, 2026-12-30):** eight tests passed on Thor using custom Godot 4.7.2 Mono
  (engine `ce658197e`, integrated code `28d7c1475862`). The Jolt raycast vehicle accelerated from 0 to 100 km/h
  in 5.32 s (analytical target 5.29 s), and stopped in 37.17 m from 100.18 km/h (analytical target for that
  initial speed 36.73 m). Single-vehicle integration median/p95: 0.030/0.056 ms; 40-vehicle integration
  median/p95: 0.534/0.895 ms. Asleep: no integration steps and 0 ms. The 30 and 144 Hz test reports
  5.97 and 6.15 m/s respectively, with finite results; it is not a cross-rate braking test. Identical-run
  telemetry matched in the local fixture, not proof of cross-platform or network determinism.
- **Gap to 100:** The 4 ms general physics target, real-game vehicle handling and rendered whole-frame
  performance on the reference hardware, physics-driven animation, deterministic mode and debris pooling.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Profile the 5,000-body scene on reference hardware and compare both physics backends.
2. Measure vehicle handling and whole-frame performance in representative rendered environments, including different surfaces and braking at multiple physics rates.

### Cross-rate braking and native visual proof

30, 60 and 144 Hz at actual start speeds 100.25, 100.18 and 100.02 km/h: braking distances 37.64, 37.17 and 36.81 m, respectively (2.24% spread relative to 60 Hz). Stop thresholds <0.72 km/h. All positions finite. Level-plane test, not production tire/road certification. Actual RTX native 60 Hz movie: [debug vehicle braking](../images/g13-vehicle-braking-proof.mp4), labeled speed/primitive body, 37.17 m. Reproduce with `godot --headless --path game --script res://addons/aaa_vehicle/vehicle_brake_check.gd -- 30` (also 60 and 144), or capture with `--fixed-fps 60 --write-movie FILE.avi` and `-- 60 visual`.
