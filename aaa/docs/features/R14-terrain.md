# R14 Terrain

**Rating: 8 / 100.** Goal: 100. Large outdoor ground.

**Rating basis:** No stock terrain. CONA's height field is game code, not platform. The platform clipmap is still in open [#309](https://github.com/DarrellBest-Org/godot/pull/309), held for actual visual fidelity and overall performance acceptance; rating unchanged.

## What 100 looks like

[UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) added experimental Mesh Terrain: true 3D terrain with overhangs and tunnels, nondestructive modifiers, PCG-compatible and streamed by World Partition.

## Sub-features a 100 requires

1. Height-field terrain with clipmap LOD
2. 3D mesh terrain for overhangs and tunnels
3. Layer painting with up to 16 materials
4. Holes
5. Nondestructive modifiers (splines, stamps)
6. Streaming by cell (G6)
7. PCG hooks (G26)
8. Runtime deformation for digging

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 10 km² streams with HITCH 0 frames over 25 ms on a drive (`--perf`).
- Terrain PASS-MS 2 ms or less at 1440p.
- Sculpt and paint round-trip in the editor (pytest).

## Evidence that proves it

- Flythrough video
- Hitch graph

## Where we are

- **Stock Godot 4.7.2:** None (third-party add-ons only).
- **Ours (open PR, not merged):** `AaaTerrain` implements height-field clipmap, asynchronous tile streaming, material weights,
  holes, deformation and localized collision. Exact head [`653fcb3b2a`](https://github.com/DarrellBest-Org/godot/commit/653fcb3b2a7db350fbedb0471c9a5d0ef280b422)
  passed 11 targeted headless tests; the rendering test was intentionally deselected on that revision.
  [CPU-only teleport evidence](https://github.com/DarrellBest-Org/godot/pull/309#issuecomment-8237738253)
  reports 24–26% faster synthetic high-unload terrain steps, with exact eviction membership and slot order.
  The [previous revision's native comparison](https://github.com/DarrellBest-Org/godot/pull/309#issuecomment-8213480166)
  used matched real height data and a shared contour material, not production materials or collision; although draw calls
  dropped from 42 to 1, uncapped full-frame time, triangles and VRAM were higher than the existing comparator.
  The original production shader test passed on that prior revision, not the latest head.
- **Gap to 100:** Matched steep/coastal terrain, actual production materials and visible surface error, collision parity,
  full-game route and native overall performance improvement remain open ([#384](https://github.com/DarrellBest-Org/godot/issues/384)).
  Sculpt/paint editor workflow, overhangs/tunnels and remaining catalogue capabilities are separate gaps.

## How it gets built

- **Engine or add-on:** Add-on, or a maintained add-on adopted.
- **Depends on:** [G6](G6-large-worlds-and-streaming.md), [G26](G26-procedural-content-generation-in-the-engine.md)

Next steps, in order:

1. Finish [#384](https://github.com/DarrellBest-Org/godot/issues/384): matched production material/terrain geometry/collision and actual native route comparison; hold #309 until evidence supports the owner's performance and visual requirements.
2. Verify editor sculpt/paint and remaining feature coverage, then scope the non-height-field capabilities.
