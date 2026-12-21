# G13 Physics

**Rating: 55 / 100.** Goal: 100. Rigid bodies, joints, ragdolls, vehicles.

**Rating basis:** Stock credit: Jolt is the default and is proven in AAA (Horizon Forbidden West). No benchmarks or vehicles from us.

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

- 5,000 active bodies at 60 Hz with physics CPU-MS 4 ms or less (benchmark, to build).

## Evidence that proves it

- Benchmark video and timings

## Where we are

- **Stock Godot 4.7.2:** Jolt is the default 3D engine.
- **Ours:** Nothing.
- **Gap to 100:** Benchmarks, vehicles.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Physics benchmark in the harness
