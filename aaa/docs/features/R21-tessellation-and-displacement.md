# R21 Tessellation and displacement (added 2026-12-21)

**Rating: 5 / 100.** Goal: 100. Real geometric detail from displacement maps.

## What 100 looks like

Nanite tessellation in Unreal; Meta's [SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/) talk on compute-shader adaptive tessellation and Catmull-Clark subdivision.

## Sub-features a 100 requires

- Screen-adaptive tessellation
- Displacement from height maps
- Shadows and collisions consistent with displaced surfaces

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Tile floors and rubble show real silhouettes at 1 m
- Under 1 ms at 1440p

## Evidence that proves it

- Silhouette close-ups before and after

## Where we are

- **Stock Godot 4.7.2:** None (parallax occlusion mapping in materials only).
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [G3](G3-virtual-geometry.md), [R1](R1-core-renderer.md)

Next steps, in order:

1. Compute tessellation prototype
