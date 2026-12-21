# R8 Volumetric fog and light shafts

**Rating: 55 / 100.** Goal: 100. Light visible in the air: shafts, haze, halos around lamps.

## What 100 looks like

High-resolution froxel fog with temporal reprojection; [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) adds experimental multiple scattering for volumetric and local fog (Fog Screen Space Scattering). Red Dead Redemption 2 and Decima set the look.

## Sub-features a 100 requires

- Froxel resolution scaling and temporal reprojection
- Multiple scattering
- Shafts from every shadowed light
- Local fog volumes with noise
- Fog lit by GI

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- No visible stepping in shafts at 1440p
- Under 1 ms GPU at 1440p HIGH on RTX 3080
- Shafts within the pool match the Afterlight cover's contrast (side by side)

## Evidence that proves it

- Shaft close-ups before and after
- Video under camera motion
- GPU cost

## Where we are

- **Stock Godot 4.7.2:** Froxel volumetric fog, FogVolume nodes.
- **Ours:** `AaaSunShafts` screen-space shafts and a lens starburst (merged).
- **Gap to 100:** Resolution, reprojection, multiple scattering.

## How it gets built

- **Engine or add-on:** Engine C++ for the froxel changes.
- **Depends on:** [R1](R1-core-renderer.md), [T8](T8-engine-c-changes.md)

Next steps, in order:

1. Froxel resolution and reprojection (T8)
2. Multiple scattering
3. GI-lit fog
