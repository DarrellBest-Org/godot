# T10 Asset pipeline and interchange (added 2026-12-21)

**Rating: 50 / 100.** Goal: 100. Getting assets in from every tool.

**Rating basis:** Stock glTF, FBX and texture formats; our Poly Haven manifest records licences. No USD.

## What 100 looks like

USD-based pipelines (Pixar, NVIDIA Omniverse, Unreal Interchange), glTF everywhere.

## Sub-features a 100 requires

1. USD import
2. glTF and FBX
3. Texture compression per platform
4. Provenance and licence tracking

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- A reference USD scene imports with 100% of meshes and materials (pytest count).
- Import round-trip SSIM 0.95 or higher vs the source render (`aaa compare`).

## Evidence that proves it

- Import report

## Where we are

- **Stock Godot 4.7.2:** glTF, FBX, Basis, KTX.
- **Ours:** Poly Haven manifest with licences (merged).
- **Gap to 100:** USD.

## How it gets built

- **Engine or add-on:** GDExtension.
- **Depends on:** none

Next steps, in order:

1. USD importer survey
