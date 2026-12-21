# R11 Decals

**Rating: 55 / 100.** Goal: 100. Projected detail: stains, cracks, graffiti, posters, blood.

## What 100 looks like

Deferred and mesh decals that blend normals and roughness, scattered by tools, thousands on screen (Unreal's DBuffer decals, The Last of Us Part II).

## Sub-features a 100 requires

- Normal and roughness blending
- Mesh decals
- Scatter tool
- Decal atlases and streaming
- Decals on moving and destructible objects

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 1,000 decals on screen under 1 ms at 1440p on RTX 3080
- No stretching on corners (seam test)
- Decal set matched to photo references

## Evidence that proves it

- Before and after of a dressed room
- Cost table

## Where we are

- **Stock Godot 4.7.2:** Clustered `Decal` nodes.
- **Ours:** `aaa decal` graffiti (merged); stains, cracks and `AaaDecalScatter` (PR 13, open); stained glass claimed (PR 28).
- **Gap to 100:** Mesh decals, atlases, posters from sourced art.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R10](R10-materials-and-shaders.md)

Next steps, in order:

1. Merge PR 13
2. Mesh decals
3. Sourced poster art
