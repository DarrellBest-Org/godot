# R6 Reflections

**Rating: 56 / 100.** Goal: 100. Mirror and glossy reflections on floors, water, glass and metal.

**Rating basis:** Stock SSR and probes, plus our planar puddle mirror (merged) that clips at its plane with the fork engine's oblique near plane (PR #56). The pool now has a second mirror on the deck (sub-feature 3 shown in the scene: window, pillar and truss reflections in the deck puddles, llvmpipe LOW, no GPU numbers). Ray traced reflections (fork PR 91) fill the pixels SSR cannot resolve, shown in test rooms only: a mirror wall shows a box behind the camera that SSR misses ([off vs on](../images/rt-step2-mirror-wall-review.jpg)). The pool's own views do not change with them, there is no comparison with Cycles and no GPU timing, so sub-feature 1 is partial and worth 2 points. Probes leak sun indoors.

## What 100 looks like

Ray-traced reflections with screen-space and probe fallbacks (Cyberpunk 2077, Spider-Man 2, Lumen reflections); planar mirrors where needed; DLSS Ray Reconstruction or Ray Regeneration to denoise.

## Sub-features a 100 requires

1. Hardware RT reflections with hit lighting from the GI cache. Target: STOPS 0.5 or less vs Cycles on a mirror.
2. SSR with hierarchical tracing and probe fallback at MEDIUM. Target: PASS-MS 1 ms or less.
3. Planar reflections on any floor, with an oblique near plane (T8). Target: deck puddles correct with geometry below.
4. Box-projected probes with blending and no sun leak indoors. Target: 0 sun pixels in indoor reflections (COUNT on a test view).
5. Rough reflections stable under TAA and upscalers. Target: TSTAB 0.97 or higher.
6. Reflections of transparent objects and particles. Target: present in a test view (pytest).
7. Denoising for RT reflections (P11). Target: 1 ray per pixel looks clean (FLIP 0.1 or less vs 64 spp).
8. Water and wet-surface reflections (R13, R18).

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Reflection PASS-MS 1 ms or less (SSR plus probes) and 2 ms or less (RT plus denoise) at 1440p on RTX 3080.
- FLIP 0.1 or less vs a Cycles mirror reference (to build).
- 0 sun pixels in the indoor reflection test (COUNT).
- TSTAB 0.97 or higher on rough floors (to build).

## Evidence that proves it

- Floor puddles before and after from the same camera
- Leak test frames
- Cost table

## Where we are

- **Stock Godot 4.7.2:** SSR, reflection probes (box projection), sky.
- **Ours:** `AaaPlanarReflection` for puddles (merged), on the pool's basin floor and its deck; on the fork engine it clips at the plane with Camera3D's oblique near plane, on stock Godot the receiver must sit on a layer the mirror skips. For a game that uses it as it is (City of no Angels' streets) it follows the scene's environment as the day and weather change, keeps its own neutral exposure, and takes `mirror_layers` and `far_limit`.
- **Ours (PR 91, engine):** with `rendering/ray_tracing/enabled` and `ssr_enabled`, pixels SSR leaves uncovered trace a ray. The hit is lit by the sun (ray traced shadow) and by its lightmap, the lightmap probes or the sky, and blurred by ray length with SSR's own filter.
- **Gap to 100:** A denoiser for RT reflections (P11), STOPS against Cycles on a mirror, decals and skinned meshes in reflections, probe blending without leaks, PASS-MS and TSTAB numbers on the RTX 3080 for the two mirrors (each is a second scene render).

## How it gets built

- **Engine or add-on:** Engine C++ (oblique near plane, RT); probe tooling as an add-on.
- **Depends on:** [R7](R7-hardware-ray-tracing.md), [P11](P11-denoising.md), [T8](T8-engine-c-changes.md)

Next steps, in order:

1. Probe blending without leaks
2. RT reflections: Cycles mirror comparison, temporal denoiser, GPU cost
3. Mirror PASS-MS and TSTAB on Thor
