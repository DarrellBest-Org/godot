# R22 Volumetric effects (added 2026-12-21)

**Rating: 10 / 100.** Goal: 100. Smoke, fire and dust rendered as lit volumes.

## What 100 looks like

IO Interactive's [SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/) Smolder framework in 007 First Light; EmberGen-style flipbooks and sparse volumes in Unreal's Niagara.

## Sub-features a 100 requires

- Sparse volume rendering
- Lit and shadowed smoke
- Artist authoring like any other VFX
- Flipbook fallback

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- A burning car at 60 fps at 1440p on RTX 3080
- Smoke shadows the ground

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
