# R9 Sky, atmosphere and clouds

**Rating: 30 / 100.** Goal: 100. The sky, sun, atmosphere and clouds.

## What 100 looks like

Physical atmosphere with time of day and volumetric clouds that cast shadows, as in Horizon Forbidden West and Microsoft Flight Simulator.

## Sub-features a 100 requires

- Physically based atmosphere (Rayleigh, Mie, ozone)
- Volumetric clouds with shadows on the ground
- Time-of-day rig with sun, moon and stars
- Weather states driving clouds and lighting
- Sky lighting fed to GI and reflections

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Full day cycle with no pops
- Clouds under 1 ms at 1440p on RTX 3080
- Sky within 1 stop of a photo reference at matching sun angle

## Evidence that proves it

- Day-cycle time-lapse video
- Photo vs render side by side

## Where we are

- **Stock Godot 4.7.2:** Physical and procedural sky shaders, panoramas. No volumetric clouds.
- **Ours:** Nothing.
- **Gap to 100:** Clouds, time of day, weather link.

## How it gets built

- **Engine or add-on:** Add-on (sky shader and compute) first; engine only if shadows need it.
- **Depends on:** [R3](R3-dynamic-global-illumination.md), [R18](R18-weather-and-wet-surfaces.md)

Next steps, in order:

1. Volumetric clouds compute shader
2. Time-of-day rig
3. Cloud shadows
