# R21 Tessellation and displacement (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Real geometric detail from displacement maps.

**Rating basis:** No stock tessellation (parallax in materials only). Nothing built.

## What 100 looks like

Nanite tessellation in Unreal; Meta's compute-shader adaptive tessellation and Catmull-Clark subdivision ([SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/)).

## Sub-features a 100 requires

1. Screen-adaptive compute tessellation
2. Displacement from height maps
3. Subdivision surfaces with creases
4. Consistent shadows and collisions

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Silhouette test: displaced tile edges within 2 px of a Cycles displaced reference (`aaa compare`).
- PASS-MS 1 ms or less at 1440p.

## Evidence that proves it

- Silhouette close-ups

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [G3](G3-virtual-geometry.md), [R1](R1-core-renderer.md)

Next steps, in order:

1. Compute tessellation prototype
