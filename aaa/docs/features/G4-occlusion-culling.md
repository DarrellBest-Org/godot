# G4 Occlusion culling

**Rating: 42 / 100.** Goal: 100. Not drawing what walls hide.

## What 100 looks like

GPU occlusion with hierarchical depth, no bake, working on destructible geometry (Unreal, Frostbite).

## Sub-features a 100 requires

- Hi-Z GPU occlusion
- No bake step
- Works when buildings break

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- City street view draws under 30% of the objects in range
- Culling under 0.5 ms

## Evidence that proves it

- Culling debug view
- Draw count table

## Where we are

- **Stock Godot 4.7.2:** CPU occluders baked with Embree.
- **Ours:** Nothing.
- **Gap to 100:** GPU culling.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R1](R1-core-renderer.md)

Next steps, in order:

1. Hi-Z culling with R1
