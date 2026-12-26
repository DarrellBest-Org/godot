# G9 Vegetation and foliage

**Rating: 59 / 100.** Goal: 100. Trees, plants and grass.

**Rating basis:** `aaa_foliage`: climbers grown over the scene's own faces (`AaaVine`), leaf litter, weeds and moss placed by light and water (`AaaGroundCover`), tree stands (`AaaTreeStand`), a leaf shader with light through the blade and a gust-and-flutter wind, and tools that make leaf atlases and light models from scans. 32 to 46 on 2026-12-22. 46 to 50 (2026-12-22): trees hand over to lit stand-ins at a distance set by their size (worst frame pair 0.003 beyond the camera's own move, budget 0.02), and plant density, tree distance and plant shadows follow `AaaQuality` (pool view 2 on LOW: visible triangles 8.06 to 4.29 M, shadow triangles 13.5 to 4.5 M; HIGH unchanged). 50 to 54 (2026-12-22): trees of species nobody has scanned, grown from a recipe (`aaa grow-tree`: branches compete for light, bark from scans, leaves cut from photographs of the species); white alder, coast live oak and western sycamore, each with its distance version. Stand-ins keep a crown's gaps and grain (see [G2](G2-impostors-and-far-detail.md)). 54 to 55 (2026-12-22): sprigs no longer fill in with distance and read as big leaves; a far card draws the share its leaves cover (`cut_spread`: 24.4 % drawn for 24.2 % leaf, was 54 %). 55 to 56 (2026-12-23): four more species, three of them street size (toyon, western redbud, blue elderberry, 5 to 7 m, 16,000 to 21,000 triangles) and Fremont cottonwood, each seed another tree. 56 to 57 (2026-12-23): the grown trees' leaves shine as a waxed leaf does (specular 0.25 to 0.5, roughness 0.62 to 0.45, glints that spread with distance), and hollyleaf cherry and Southern California black walnut, nine species in all. 57 to 59 (2026-12-23): crowns have a dark inside (each vertex knows how much sky the crown hides from it) and no milky cards on the shaded side, near and far, and the five street trees are as full as photographs (2 to 4 % open sky inside, was 10 to 16) for about the same triangles; the four big trees have about a third fewer. Held back by: no flowers or fruit, nothing timed on a real GPU, wind has no branch hierarchy, no painting, no bending under a player.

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
- **Ours:** `aaa_foliage` (`AaaVine`, `AaaGroundCover`, `AaaTreeStand`, `leaf.gdshader`), `aaa leaf-atlas`, `aaa foliage-reduce`, `aaa grow-tree` and nine California natives; impostor trees (PR 15, merged), distance versions and density per preset (`far_models`, `AaaQuality`).
- **Gap to 100:** stand-ins 0.3 to 0.45 stops bright with the sun behind them, and flat when LOW swaps close by (seen through the pool's clear panes), GPU timings of the pool and a park, branch-level wind and its probe, painting, interaction, more species (Fremont cottonwood, California bay laurel and toyon next), several trees of each and dead ones, bark scanned from the species themselves.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G2](G2-impostors-and-far-detail.md), [R12](R12-subsurface-scattering.md), [R18](R18-weather-and-wet-surfaces.md)

Next steps, in order:

1. Time the pool's plants on a real GPU and set LODs from it
2. Branch-level wind with the phase-variance probe
3. Foliage painter
