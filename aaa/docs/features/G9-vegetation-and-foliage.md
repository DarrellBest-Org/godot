# G9 Vegetation and foliage

**Rating: 30 / 100.** Goal: 100. Trees, plants and grass.

## What 100 looks like

[UE 5.7](https://www.unrealengine.com/news/unreal-engine-5-7-is-now-available)'s Nanite Foliage and the Procedural Vegetation Editor, extended in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available); Ghost of Tsushima's wind.

## Sub-features a 100 requires

- Foliage painting
- Wind with hierarchical bending
- LOD and impostors
- Leaf translucency
- Procedural species from presets

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- A park at 60 fps at 1440p on RTX 3080
- Wind reads as wind in video

## Evidence that proves it

- Park flythrough video

## Where we are

- **Stock Godot 4.7.2:** MultiMesh only.
- **Ours:** `AaaIvy`, `aaa leaf` (merged); impostor trees (open).
- **Gap to 100:** Wind, painting, species pipeline.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G2](G2-impostors-and-far-detail.md), [R12](R12-subsurface-scattering.md), [R18](R18-weather-and-wet-surfaces.md)

Next steps, in order:

1. Wind shader
2. Foliage painter
