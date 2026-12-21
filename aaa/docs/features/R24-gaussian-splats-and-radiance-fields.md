# R24 Gaussian splats and radiance fields (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Rendering scanned scenes as 3D Gaussian splats or neural radiance fields.

**Rating basis:** Not in stock Godot or ours.

## What 100 looks like

3D Gaussian splatting (SIGGRAPH 2023) is in Unreal plugins, Unity packages and capture apps; used for scanned backdrops and previsualization.

## Sub-features a 100 requires

1. Splat import (PLY)
2. Sorted or stochastic splat rendering
3. Relighting and integration with meshes
4. LOD and streaming
5. Conversion of splats to meshes for collision

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- A 3 million splat scan at GPU-MS 8 ms or less at 1440p on RTX 3080.
- Splat backdrop matches its capture photos at SSIM 0.85 or higher (`aaa compare`).

## Evidence that proves it

- Scan vs photo sheet

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Add-on (compute) first.
- **Depends on:** [T16](T16-photogrammetry-and-scan-ingest.md)

Next steps, in order:

1. Splat renderer add-on
