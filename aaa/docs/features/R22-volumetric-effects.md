# R22 Volumetric effects (added 2026-12-21)

**Rating: 5 / 100.** Goal: 100. Smoke, fire and dust as lit volumes.

**Rating basis:** Stock fog volumes only. Nothing built.

## What 100 looks like

IO Interactive's Smolder in 007 First Light ([SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/)); sparse volumes and flipbooks in Unreal's Niagara.

## Sub-features a 100 requires

1. Sparse volume rendering (VDB-style)
2. Lit and self-shadowed smoke
3. Fire emission into GI
4. Artist authoring like other VFX
5. Flipbook fallback

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Burning car at GPU-MS 16.6 ms or less at 1440p on RTX 3080.
- Smoke shadow on the ground present (pytest frame diff).

## Evidence that proves it

- Fire and smoke video

## Where we are

- **Stock Godot 4.7.2:** Fog volumes only.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [G16](G16-vfx.md), [R8](R8-volumetric-fog-and-light-shafts.md)

Next steps, in order:

1. After R8
