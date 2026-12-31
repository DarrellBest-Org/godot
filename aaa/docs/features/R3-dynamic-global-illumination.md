# R3 Dynamic global illumination

**Rating: 39 / 100.** Goal: 100. Bounce light that updates live when the sun moves, lights switch or walls are destroyed.

**Rating basis:** Stock credit only for SDFGI and VoxelGI, which leak indoors and do not handle destruction. Engine PR #37 adds ProbeGIVolume, a leak-resistant runtime-relit tier for interiors (sun, lights and walls can change; rebuild_geometry() after edits). Fork PR 134 (merged 2026-12-22, reviewed by a second agent) traces the probes on the hardware ray tracing scene ([R7](R7-hardware-ray-tracing.md)), so moving objects bounce their own colour without a rebuild ([test room](../images/rt-step5-room.jpg)). Fork PR 201 (merged 2026-12-22, reviewed by a second agent) adds a per-pixel final gather over the probes: the test room goes from 0.48 to 0.18 stops from a path traced reference made with our own tracer ([room](../images/rt-step4-room.jpg)), and the pool roof loses its leaked sky light ([pool](../images/rt-step4-pool.jpg), plants hidden). Fork PR 227 (merged 2026-12-22, reviewed by a second agent) gathers through the depth buffer where there is no ray tracing: 0.50 to 0.31 stops from the reference with sun, 0.40 to 0.24 without ([room](../images/rt-step6-room.jpg)). The reviewer's own room run gained less: 0.317 to 0.288 stops on average, 0.677 to 0.505 at the 95th percentile. An independent Cycles reference of the test room ([issue 463](https://github.com/DarrellBest-Org/godot/issues/463), [`gi_compare`](../../engine/gi_compare/README.md)) puts the ray traced gather within 0.66 stops in every region with sun and 1.39 with sky only ([sun](../images/gi-vs-cycles-sun.jpg), [sky](../images/gi-vs-cycles-sky.jpg)), so it misses the 0.5 limit for HIGH in both. Most of that is one colour fault ([issue 511](https://github.com/DarrellBest-Org/godot/issues/511)); without it the gather is within 0.15 and 0.34. One room is not the pool, so the rating stays. Capped at 39: no GPU timings, that fault, no Cycles comparison of the pool views, about 120 frames to settle after the sun goes off ([motion](../images/rt-step4-motion.jpg)), no history for moving objects, no streaming.

## What 100 looks like

Lumen in Unreal Engine 5 (screen probes over a surface cache, software or hardware ray tracing). [UE 5.6](https://www.unrealengine.com/en-US/news/unreal-engine-5-6-is-now-available) removed CPU bottlenecks in hardware-RT Lumen and targets 60 fps on current consoles; [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) added Lumen Lite (irradiance fields with probe occlusion, twice as fast as Lumen High, 60 fps on Switch 2). [Doom: The Dark Ages (id Tech 8)](https://developer.nvidia.com/blog/how-id-software-used-neural-rendering-and-path-tracing-in-doom-the-dark-ages) requires ray-traced GI and offers path tracing. [AMD FSR Redstone](https://gpuopen.com/learn/amd-fsr-redstone-developers-neural-rendering/) Radiance Caching (preview) is an ML GI cache.

## Sub-features a 100 requires

1. Tiered design: probe GI (LOW), screen probes plus radiance cache (MEDIUM), hardware RT (HIGH), path traced (R19). Each tier selectable at runtime.
2. Surface cache: low-res material and lighting cards per mesh, as Lumen does. Target: cache update 0.5 ms or less (PASS-MS).
3. Screen-space probes with importance sampling and temporal accumulation. Target: TSTAB 0.98 or higher on a static camera.
4. World-space radiance cache for off-screen bounce (Lumen's world probes, ORCA-style cache). Target: turning 180 degrees settles in 0.3 s or less (frames counted).
5. Software tracing against distance fields for GPUs without RT. Target: STOPS 1.0 or less vs Cycles on RTX 3080 with RT off.
6. Hardware ray-traced tier (R7) with hit lighting. Target: STOPS 0.5 or less vs Cycles.
7. Emissive surfaces as light sources. Target: an emissive sign lights the wall within 0.5 STOPS of Cycles.
8. Leak prevention: probe occlusion and wall thickness heuristics. Target: LEAK 0.5 stop or less through a 30 cm wall.
9. Destruction response: invalidate caches where geometry changed. Target: settled within 0.5 s after a wall breaks.
10. Denoising for the RT tier (P11). Target: TSTAB 0.97 or higher while walking.
11. ML radiance cache option where supported (Redstone, neural radiance cache). Target: same STOPS at 30% less PASS-MS.

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- STOPS 1.0 or less vs Cycles on every pool view with no bake (MEDIUM), 0.5 or less (HIGH) (`aaa reference`).
- GI PASS-MS 2.5 ms or less at 1440p HIGH on RTX 3080; 4 ms or less at 800p LOW on Steam Deck.
- TSTAB 0.98 or higher on a static camera, 0.97 or higher on the walk route (to build).
- LEAK 0.5 stop or less through a 30 cm wall marker (`aaa seams`).
- Wall-break test: GI within 0.5 STOPS of its settled value in 10 frames or fewer at 60 fps (harness scripted test).

## Evidence that proves it

- Video: sun sweep and wall destruction with GI on and off
- `aaa reference` sheet with the bake off
- Cost table on RTX 3080 and Thor

## Where we are

- **Stock Godot 4.7.2:** SDFGI (large scenes; leaks and blotches indoors) and VoxelGI (small volumes, baked voxelization). Neither uses ray tracing.
- **Ours:** `ProbeGIVolume` (PR 37), traced on the ray tracing scene (PR 134), with a per-pixel final gather, `rendering/ray_tracing/final_gather` (PR 201): one path per 2x2 pixels per frame, up to 48 frames of history, on by default when ray tracing and a volume are active. Not with MSAA, XR, SDFGI or a visible VoxelGI. Without ray tracing, `rendering/global_illumination/probe_gi/screen_space_gather` (PR 227) does the same through the depth buffer, and off-screen light comes from the probes. Bounce light follows material changes (PR 222).
- **Gap to 100:** The whole feature. CONA's destructible buildings make baked light go stale, so this matters more for us than for most games.

## How it gets built

- **Engine or add-on:** Engine C++ on `aaa/4.7`: renderer internals.
- **Depends on:** [R4](R4-probe-gi-volumes.md), [R7](R7-hardware-ray-tracing.md), [P11](P11-denoising.md), [R1](R1-core-renderer.md)

Next steps, in order:

1. Measure SDFGI and VoxelGI against `aaa reference` in the pool
2. Probe volume with runtime relight (R4) as the LOW tier
3. Screen probes and radiance cache (MEDIUM)
4. Hardware RT tier with a denoiser (R7, P11)
