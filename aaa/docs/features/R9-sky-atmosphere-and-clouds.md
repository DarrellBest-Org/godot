# R9 Sky, atmosphere and clouds

**Rating: 25 / 100.** Goal: 100. The sky, sun, atmosphere and clouds.

**Rating basis:** Stock physical sky shader only; no clouds. We have built nothing.

## What 100 looks like

Physical atmosphere with time of day and volumetric clouds that cast shadows (Horizon Forbidden West's Nubis, Microsoft Flight Simulator, Unreal's Sky Atmosphere and Volumetric Cloud).

## Sub-features a 100 requires

1. Precomputed atmospheric scattering (Rayleigh, Mie, ozone). Target: sky within 1 STOPS of a photo at matching sun angle.
2. Volumetric clouds with ray marching and temporal upsampling (Nubis). Target: PASS-MS 1 ms or less at 1440p.
3. Cloud shadows on the ground. Target: present and moving (pytest frame diff).
4. Time-of-day rig with sun, moon, stars. Target: 24 h cycle with POP 0.02 or less.
5. Weather states driving clouds (R18).
6. Sky lighting into GI and reflections. Target: probe update 1 s or less after a change.

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Clouds PASS-MS 1 ms or less at 1440p on RTX 3080.
- POP 0.02 or less across a full day cycle (to build).
- STOPS 1.0 or less vs a sky photo (`aaa compare`).

## Evidence that proves it

- Day-cycle time-lapse
- Photo vs render side by side

## Where we are

- **Stock Godot 4.7.2:** Physical and procedural sky shaders, panoramas.
- **Ours:** Nothing.
- **Gap to 100:** Clouds, time of day, weather link.

## How it gets built

- **Engine or add-on:** Add-on (sky shader and compute) first.
- **Depends on:** [R3](R3-dynamic-global-illumination.md), [R18](R18-weather-and-wet-surfaces.md)

Next steps, in order:

1. Volumetric cloud compute shader
2. Time-of-day rig
3. Cloud shadows
