# R6 Reflections

**Rating: 50 / 100.** Goal: 100. Mirror and glossy reflections on floors, water, glass and metal.

## What 100 looks like

Ray-traced reflections with screen-space and probe fallbacks, as in Cyberpunk 2077 and Unreal's Lumen reflections; planar mirrors where needed.

## Sub-features a 100 requires

- Hardware RT reflections (HIGH)
- SSR with probe fallback (MEDIUM)
- Planar reflections anywhere, oblique near plane
- Probe blending that never leaks sunlight indoors
- Rough reflections that stay stable under TAA

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Puddle mirror on any floor with geometry below it
- No sky or sun in an indoor reflection
- Under 1 ms GPU at 1440p HIGH on RTX 3080 for SSR plus probes
- RT reflections under 2 ms with a denoiser

## Evidence that proves it

- Before and after of floor puddles from the same camera
- Leak test frames
- GPU cost table

## Where we are

- **Stock Godot 4.7.2:** SSR, reflection probes (box projection), sky.
- **Ours:** `AaaPlanarReflection` for puddles (merged), with the receiver on a layer the mirror skips.
- **Gap to 100:** Oblique near plane, RT reflections, probe blending.

## How it gets built

- **Engine or add-on:** Engine C++ (oblique near plane, RT); probe tooling as an add-on.
- **Depends on:** [R7](R7-hardware-ray-tracing.md), [P11](P11-denoising.md), [T8](T8-engine-c-changes.md)

Next steps, in order:

1. Oblique near plane for Camera3D (T8)
2. Probe blending without leaks
3. RT reflections (R7)
