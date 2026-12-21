# R13 Water

**Rating: 22 / 100.** Goal: 100. Oceans, rivers, pools and puddles.

## What 100 looks like

Unreal's Water plugin and Sea of Thieves: waves, foam, caustics, refraction, shorelines and buoyancy.

## Sub-features a 100 requires

- FFT or Gerstner ocean with LOD
- Rivers with flow maps
- Foam, caustics, refraction, underwater
- Shoreline and wetness blending
- Buoyancy for physics

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Coastline at 1 km view with no tiling visible
- Water under 1.5 ms at 1440p on RTX 3080

## Evidence that proves it

- Video of coast and river
- Photo comparisons

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** The pool's water shader and planar mirror.
- **Gap to 100:** The whole system.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R6](R6-reflections.md), [G6](G6-large-worlds-and-streaming.md)

Next steps, in order:

1. Ocean shader with LOD
2. River flow maps
3. Buoyancy
