# G13 Physics

**Rating: 58 / 100.** Goal: 100. Rigid bodies, joints, ragdolls, vehicles.

## What 100 looks like

Chaos in Unreal, Havok in many AAA titles; Jolt itself shipped in Horizon Forbidden West.

## Sub-features a 100 requires

- Jolt at AAA object counts
- Vehicles
- Physics-driven animation
- Deterministic option for networking

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 5,000 active bodies at 60 Hz in under 4 ms CPU

## Evidence that proves it

- Stress test video and timings

## Where we are

- **Stock Godot 4.7.2:** Jolt is the default 3D engine.
- **Ours:** Nothing.
- **Gap to 100:** Benchmarks, vehicles.

## How it gets built

- **Engine or add-on:** Add-on for tests.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Physics benchmark in the harness
