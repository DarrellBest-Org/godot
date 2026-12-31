# R21 Tessellation and displacement (added 2026-12-21)

**Rating: 18 / 100.** Goal: 100. Real geometric detail from displacement maps.

**Rating basis:** No stock tessellation. Parallax occlusion mapping is built (`pom.gdshaderinc`, three materials, test scene) and measured against a 2-million-triangle displaced mesh: mean error 1.1 to 2.3 of 255 vs 14.5 to 37.2 for normal mapping, at head-on, 45 and grazing views. Silhouettes and edges stay flat, no tessellation or collision relief, and no GPU numbers, so it is capped low. Unchanged on 2026-12-31 (issue #485): `aaa silhouette` now measures the outline against Cycles, and parallax mapping fails it (30 and 24 px, limit 2).

## What 100 looks like

Nanite tessellation in Unreal; Meta's compute-shader adaptive tessellation and Catmull-Clark subdivision ([SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/)).

## Sub-features a 100 requires

1. Screen-adaptive compute tessellation
2. Displacement from height maps
3. Subdivision surfaces with creases
4. Consistent shadows and collisions

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Silhouette test: displaced tile edges within 2 px of a Cycles displaced reference (`aaa silhouette`).
- PASS-MS 1 ms or less at 1440p (`aaa silhouette --cost`).

## Evidence that proves it

- Silhouette close-ups

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours (2026-12-22):** Parallax occlusion mapping, no new geometry: `addons/aaa_render/shaders/pom.gdshaderinc` (any
  height function, box or UV projection, adaptive steps, soft self-shadow, corrected depth) and three materials (cobble
  street, brick wall, gravel), see [COMMANDS.md](../COMMANDS.md#displacement-pomgdshaderinc). Against a mesh of 2 million
  triangles displaced by the same height field, mean error falls from 14.5-37.2 (normal mapping) to 1.1-2.3 8-bit steps
  at four angles (`tests/test_displacement.py`, llvmpipe).
- **Gap to 100:** All of sub-features 1 and 3 (no tessellation, no subdivision). Outlines and mesh edges stay flat, so
  `aaa silhouette` fails: at 1440p the outline is up to 30.0 px from Cycles at 15 degrees and 24.0 px at 7, the same as
  a flat tile, where a real mesh is within 1.0 px. Collisions ignore the relief; PASS-MS is unmeasured (needs a GPU).

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [G3](G3-virtual-geometry.md), [R1](R1-core-renderer.md)

Next steps, in order:

1. Compute tessellation prototype, judged by `aaa silhouette` as another mode beside `pom`
