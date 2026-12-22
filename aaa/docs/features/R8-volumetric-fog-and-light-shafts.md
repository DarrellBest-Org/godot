# R8 Volumetric fog and light shafts

**Rating: 58 / 100.** Goal: 100. Light visible in the air: shafts, haze, halos around lamps.

**Rating basis:** Stock froxel fog plus our screen-space sun shafts (merged). Shafts step at low froxel resolution. Multiple scattering approximation built in the fork engine (`Environment.volumetric_fog_multiple_scattering`, the single scattering term plus two octaves; strength 0 bit identical to stock 4.7.2; at strength 1 the shadowed fog in the test scene keeps 59 % of its open-air brightness, llvmpipe); not yet compared to a Cycles volume, no GPU cost numbers.

## What 100 looks like

Froxel volumetric fog with temporal reprojection (Frostbite, Red Dead Redemption 2); [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) adds experimental multiple scattering for volumetric and local fog. IO Interactive's Smolder ([SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/)) renders volumetric effects at scale.

## Sub-features a 100 requires

1. Froxel grid resolution scaling (e.g. 160x90x128 at HIGH). Target: no visible stepping (SSIM 0.97 or higher vs a 4x resolution reference).
2. Temporal reprojection with jittered samples. Target: TSTAB 0.98 or higher.
3. Multiple scattering approximation. Target: halo falloff within 20% of a Cycles volume reference.
4. Shadowed shafts from every light, not just the sun. Target: 16 shadowed fog lights at PASS-MS 1 ms or less.
5. Local fog volumes with 3D noise and wind. Target: PASS-MS 0.3 ms or less per volume.
6. Fog lit by GI (R3) and probes. Target: STOPS 0.5 or less vs Cycles in fog.
7. Screen-space shafts for the sun disc (ours). Target: kept as the LOW path.
8. Height fog and atmosphere tie-in (R9). Distance haze from the sky's own air: `AaaSkyHaze` (`aaa_sky`).

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Volumetric PASS-MS 1 ms or less at 1440p HIGH on RTX 3080.
- TSTAB 0.98 or higher on a static camera (to build).
- Shaft contrast within 25% of the Afterlight cover at matched exposure (`aaa compare --mode look`).

## Evidence that proves it

- Shaft crops before and after
- Camera-motion video
- Cost table

## Where we are

- **Stock Godot 4.7.2:** Froxel volumetric fog, FogVolume nodes.
- **Ours:** `AaaSunShafts` screen-space shafts and starburst (merged).
- **Gap to 100:** Resolution, reprojection, halo falloff checked against a Cycles volume, PASS-MS cost on the RTX 3080, local shafts.

## How it gets built

- **Engine or add-on:** Engine C++ for froxel changes; add-on for the screen-space path.
- **Depends on:** [R1](R1-core-renderer.md), [T8](T8-engine-c-changes.md)

Next steps, in order:

1. Froxel resolution and reprojection (T8)
2. Check the multiple scattering halo against Cycles and measure its cost
3. GI-lit fog
