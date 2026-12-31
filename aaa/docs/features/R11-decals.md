# R11 Decals

**Rating: 64 / 100.** Goal: 100. Projected detail: stains, cracks, graffiti, posters, blood.

**Rating basis:** Stock clustered decals plus our graffiti generator, stains, cracks and `AaaDecalScatter` (all merged, 2026-12-21; 32 decals in the pool, close-up before/after in PR 13). Raised 55 to 58 when PR 13 merged and stopped counting at 70%. Still no mesh decals, atlases or a measured 1,000-decal cost, so no more credit. Raised 58 to 61 on 2026-12-21 for PR 28 only (stained glass: glass, bake and one projected emissive patch that hides with its sun). Held down by: no mesh decals or atlases, a patch that ignores mullion shadows, and no measured 1,000-decal cost. 61 to 64 (2026-12-21): posters and signs (`aaa poster`, paper and enamel, aged, our own text in the fork's OFL font, so sourced and licensed), four in the pool, with a flat normal and their own roughness so they cover the tile under them (sub-feature 6; sub-feature 1 in part). Still 64 after issue #482 (2026-12-31): the scatter keeps off corners, edges and steps, and `aaa decal-gate` holds two of the three criteria (0 stretched on ten named seams, same sha256 in 3 runs). No more credit until there is an RTX 3080 time for 1,000 decals; the pool also still scatters without the seam check.

## What 100 looks like

Deferred decals that blend normals and roughness (Unreal DBuffer), mesh decals, scatter tools (The Last of Us Part II's dense set dressing).

## Sub-features a 100 requires

1. Normal and roughness blending per channel. Target: decal normals visible under grazing light (SSIM vs reference).
2. Mesh decals for edges and trims. Target: available as a node (pytest).
3. Scatter tool with rules (slope, height, AO). Target: deterministic per seed (sha256).
4. Atlases and streaming. Target: 1,000 decals using 4 atlases or fewer (COUNT).
5. Decals on moving and destructible objects.
6. Sourced posters and signage with licences.

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 1,000 decals on screen at PASS-MS 1 ms or less at 1440p on RTX 3080 (`aaa decal-gate --cost`).
- 0 stretched decals on seam markers (`aaa decal-gate`).
- Scatter output identical across 3 runs (sha256).

## Evidence that proves it

- Dressed room before and after
- Cost table

## Where we are

- **Stock Godot 4.7.2:** Clustered `Decal` nodes.
- **Ours:** `aaa decal` graffiti (merged); stains, cracks and `AaaDecalScatter` (PR 13, merged); stained glass (PR 28, merged); seam check and cost gate (`aaa decal-gate`).
- **Gap to 100:** Mesh decals, atlases, per-channel normal blending under grazing light measured, 1,000-decal cost.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R10](R10-materials-and-shaders.md)

Next steps, in order:

1. Run `aaa decal-gate --cost` on the RTX 3080
2. Mesh decals
3. Poster variety: pictograms and photos on posters (only text and a wave motif now)
