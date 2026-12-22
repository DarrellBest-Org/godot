# T16 Photogrammetry and scan ingest (added 2026-12-21)

**Rating: 18 / 100.** Goal: 100. Turning photos and scans of real places and objects into game assets.

**Rating basis:** Step 1: `aaa scan-material` removes baked sun, sky and vignette from a scanned texture, checks its albedo range, makes it tile and records its licence. On three real scans relit with a known sun it removes 73% and 94% of the error on two walls and 24% on gravel. On seven scans it was not tuned on, six clean ones stay unchanged and one (roof slates) changes by 7%; on patterned surfaces the sun is often left in. No photo-to-mesh step, no retopology.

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
- **Ours:** `aaa scan-material` (de-lighting, range check, seamless tiling of all maps together, licence record).
- **Gap to 100:** Photo set to mesh and textures, retopology and LODs for scanned props, material capture, a scan-against-photo check, the splat path (R24).

## How it gets built

- **Engine or add-on:** Tools (external capture apps plus import scripts).
- **Depends on:** [T10](T10-asset-pipeline-and-interchange.md), [R10](R10-materials-and-shaders.md)

Next steps, in order:

1. Meshroom (open source) pipeline test: photo set to mesh and textures
2. Retopology and LODs for a scanned prop
3. The scan-against-photo check (SSIM 0.85)
