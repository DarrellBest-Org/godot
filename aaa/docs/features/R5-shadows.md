# R5 Shadows

**Rating: 50 / 100.** Goal: 100. Shadows from the sun and local lights.

## What 100 looks like

Unreal's Virtual Shadow Maps (sharp at any distance, cached per page), ray-traced soft shadows in id Tech 8 and Cyberpunk 2077, contact shadows on everything.

## Sub-features a 100 requires

- Virtual or cached shadow maps for the sun
- Shadow caching for static geometry
- Ray-traced area-light soft shadows (HIGH)
- Contact shadows
- Moving objects shadowed over baked light
- Translucent and foliage shadows without aliasing

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Sun shadow texel under 2 cm within 20 m of the camera
- Under 2 ms GPU for all shadows at 1440p HIGH on RTX 3080
- No shimmer while walking (temporal metric in the harness)
- Dynamic object over baked light: shadow present, no double-darkening

## Evidence that proves it

- Close-up crops near and far
- Walk video
- GPU cost table

## Where we are

- **Stock Godot 4.7.2:** Cascaded shadow maps, PCF soft shadows, contact shadows, area-light shadows (4.7).
- **Ours:** Nothing.
- **Gap to 100:** Virtual or cached shadows, RT shadows, dynamic-over-baked.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R1](R1-core-renderer.md), [R7](R7-hardware-ray-tracing.md)

Next steps, in order:

1. Dynamic-over-baked shadow (Afterlight item 9)
2. Static shadow caching
3. Virtual shadow pages for the sun
