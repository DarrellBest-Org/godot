# T16 Photogrammetry and scan ingest (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Turning photos and scans of real places and objects into game assets.

**Rating basis:** Nothing in stock Godot or ours.

## What 100 looks like

Quixel Megascans and Fab (scanned assets at scale), RealityScan (Epic) for capture, Gaussian-splat captures (R24); studios scan props, materials and locations.

## Sub-features a 100 requires

1. Photo set to mesh and textures (RealityScan, Meshroom)
2. De-lighting of scanned albedo
3. Retopology and LODs
4. Material scanning (albedo, normal, roughness)
5. Licence and location records
6. Splat capture path (R24)

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- A scanned prop passes `aaa validate` with albedo de-lit (albedo range check 0 violations).
- Scan vs photo SSIM 0.85 or higher under matched light (`aaa compare`).

## Evidence that proves it

- Photo vs asset sheet

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Tools (external capture apps plus import scripts).
- **Depends on:** [T10](T10-asset-pipeline-and-interchange.md), [R10](R10-materials-and-shaders.md)

Next steps, in order:

1. Meshroom (open source) pipeline test
