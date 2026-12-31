# R10 Materials and shaders

**Rating: 60 / 100.** Goal: 100. How surfaces are described and shaded.

**Rating basis:** Stock PBR and visual shaders, plus our procedural templates, Poly Haven scans and anti-tiling (merged). Geometry-driven wear (`aaa wear` volume: crevice grime, run-off from openings, rust below metal, sky-fed puddles) in every pool surface shader (PR "wear volume", 50 to 55). Worn ceramic tile with whole-tile states (chipped, cracked, broken, gone over mortar) that the wear volume drives, readable in wide shots (`aaa tile-wear`, `tile_surface.gdshaderinc`, PR "worn tile", 55 to 58). Room damage as plain functions any shader can include: broken drywall and lath with parallax depth, worn tile, torn vinyl and carpet, cracks and damp marks (PR "room damage", 58 to 60; seen on a test wall only so far). Masks are per scene at 0.1 m, not per asset; plaster still reads clean; no GPU cost measured; no layering yet.

## What 100 looks like

[UE 5.7](https://www.unrealengine.com/news/unreal-engine-5-7-is-now-available) made Substrate production-ready: layered and blended physically based slabs with custom shading. [RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities) Neural Shading 1.4 moves parts of material evaluation onto tensor cores.

## Sub-features a 100 requires

1. Layered materials: coat, sheen, subsurface, thin film, fuzz (Substrate slabs). Target: 5 layers at 0.5 ms or less extra at 1440p.
2. Material instances and parameter collections. Target: 1,000 instances share one shader (COUNT of pipelines).
3. Geometry-driven wear: curvature, AO and height masks drive dirt, rust, edge chips. Target: masks baked per asset by a tool.
4. Validated PBR library: albedo 30-240 sRGB, metal and roughness ranges. Target: 0 violations (`aaa validate`).
5. Parallax and detail normals with anti-tiling. Target: no visible repeat on a 20 m wall (SSIM check vs a non-tiled reference).
6. Shader permutation budget and warm-up (P10). Target: pipeline count 500 or less per level.
7. Neural materials as an option on tensor-core GPUs (R20).

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 0 validation violations across the library (`aaa validate`).
- Layering overhead 0.5 ms or less at 1440p (PASS-MS; `aaa material-sheet --cost`).
- SSIM 0.9 or higher vs photo references for 10 materials under matched light (`aaa material-sheet`).

## Evidence that proves it

- Material ball sheet under three lights
- Photo vs render sheet

## Where we are

- **Stock Godot 4.7.2:** StandardMaterial3D, ORMMaterial3D, visual shaders, stencil, bent normals; improved clearcoat in 4.7.
- **Ours:** Procedural PBR templates, Poly Haven materials, anti-tiling projection, geometry-driven wear volume (`aaa wear`, `AaaWearVolume`, `wear.gdshaderinc`), worn ceramic tile (`aaa tile-wear`, `tile_surface.gdshaderinc`).
- **Measured (`aaa material-sheet`, software renderer):** against photos, 0 of 10 can be judged: no licensed photo of the same surfaces is known. Against Cycles with the same maps, 3 of 10 reach 0.9 as imported and 10 of 10 with uncompressed maps, so texture compression is the loss (all 30 panels reach 0.9 with `compress/high_quality`). The cost of five layers is not measured on a GPU yet.
- **Gap to 100:** Layering, per-asset wear masks, photo-matched SSIM, cost on a GPU.

## How it gets built

- **Engine or add-on:** Add-on first; engine C++ only for new shading models.
- **Depends on:** [T6](T6-editor-and-asset-validation.md)

Next steps, in order:

1. Material checks in `aaa validate`
2. Layered shader library
3. Curvature and AO wear masks: per scene done (`aaa wear`); per-asset texel masks for close-ups still to build
