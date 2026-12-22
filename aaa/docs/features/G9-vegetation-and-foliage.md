# G9 Vegetation and foliage

**Rating: 46 / 100.** Goal: 100. Trees, plants and grass.

**Rating basis:** `aaa_foliage`: climbers grown over the scene's own faces (`AaaVine`), leaf litter, weeds and moss placed by light and water (`AaaGroundCover`), tree stands (`AaaTreeStand`), a leaf shader with light through the blade and a gust-and-flutter wind, and tools that make leaf atlases and light models from scans. 32 to 46 on 2026-12-22. Held back by: nothing timed on a real GPU, wind has no branch hierarchy, no painting, no bending under a player.

## What 100 looks like

[UE 5.7](https://www.unrealengine.com/news/unreal-engine-5-7-is-now-available) Nanite Foliage and the Procedural Vegetation Editor, extended in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available); Ghost of Tsushima's wind.

## Sub-features a 100 requires

1. Foliage painting
2. Wind with hierarchical bending
3. LOD and impostors
4. Leaf translucency (R12)
5. Procedural species from presets
6. Interaction (bending under players)

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Park scene at GPU-MS 16.6 ms or less at 1440p on RTX 3080.
- Wind motion: per-branch phase variance above a threshold in a harness probe (to build).

## Evidence that proves it

- Park flythrough

## Where we are

- **Stock Godot 4.7.2:** MultiMesh only.
- **Ours:** `aaa_foliage` (`AaaVine`, `AaaGroundCover`, `AaaTreeStand`, `leaf.gdshader`), `aaa leaf-atlas`, `aaa foliage-reduce`; impostor trees (PR 15, merged).
- **Gap to 100:** GPU timings of the pool and a park, branch-level wind and its probe, painting, interaction, more species (natives of the game's own region).

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G2](G2-impostors-and-far-detail.md), [R12](R12-subsurface-scattering.md), [R18](R18-weather-and-wet-surfaces.md)

Next steps, in order:

1. Time the pool's plants on a real GPU and set LODs from it
2. Branch-level wind with the phase-variance probe
3. Foliage painter
