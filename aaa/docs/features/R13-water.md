# R13 Water

**Rating: 24 / 100.** Goal: 100. Oceans, rivers, pools and puddles.

**Rating basis:** No stock water. `AaaWaterSurface` is a drop-in still or slow water body: absorption and scattering by depth,
refraction that leaves out what stands in front, 32 real gravity-capillary ripples, rain rings, caustics on receiving
materials and mirror, screen or sky reflections, each measured against its formula (`tests/test_water.py`). Sub-features
5 and 9 are built and 6 is half done (no underwater view). No ocean, rivers, foam, shorelines or buoyancy, and no GPU timing yet.

## What 100 looks like

Unreal's Water system and Sea of Thieves' ocean: FFT waves, foam, caustics, refraction, shorelines and buoyancy.

## Sub-features a 100 requires

1. FFT ocean with cascades and LOD
2. Gerstner fallback
3. River splines with flow maps
4. Foam from crest and shore distance
5. Caustics
6. Refraction and underwater fog
7. Shoreline blending and wet sand
8. Buoyancy for physics bodies
9. Planar or SSR reflections (R6)

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Water PASS-MS 1.5 ms or less at 1440p on RTX 3080.
- No visible tiling at 1 km: SSIM between two 512 px tiles 0.5 or less (`aaa compare`).
- A floating crate settles in 3 s or less (physics pytest).

## Evidence that proves it

- Coast and river video
- Photo comparisons

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** `AaaWaterSurface` (`addons/aaa_water`) with its test tank (`slices/water_test`); puddles are [R18](R18-weather-and-wet-surfaces.md).
- **Gap to 100:** Oceans, rivers, foam, shorelines, the view from below, buoyancy.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R6](R6-reflections.md), [G6](G6-large-worlds-and-streaming.md)

Next steps, in order:

1. FFT ocean
2. River splines
3. Buoyancy
