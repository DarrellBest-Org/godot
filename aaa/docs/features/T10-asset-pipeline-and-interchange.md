# T10 Asset pipeline and interchange (added 2026-12-21)

**Rating: 50 / 100.** Goal: 100. Getting assets in from every tool.

**Rating basis:** USD scenes import with every mesh and UsdPreviewSurface material, counted in the engine, and look like
their source (SSIM 0.986 on the reference scene, llvmpipe); stock glTF, FBX and texture formats; licences recorded for
Poly Haven downloads and USD imports. The rating stays at 50 until someone other than the author has run the USD import
on a real GPU. Not yet: MaterialX, subdivision, skins and animation from USD, and compression checked per platform.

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

- A reference USD scene imports with 100% of meshes and materials (pytest count). **Measured:** 17 of 17 and 11 of 11,
  each once and nothing besides, `tests/test_usd.py`.
- Import round-trip SSIM 0.95 or higher vs the source render (`aaa usd-compare`). **Measured:** 0.986, llvmpipe. The
  worst of 64 tiles must also keep 0.8, because a whole-picture 0.95 lets one lost object through.

## Evidence that proves it

- Import report (`<model>.usd.json`, written by `aaa usd-import`)

## Where we are

- **Stock Godot 4.7.2:** glTF, FBX, Basis, KTX.
- **Ours:** Poly Haven manifest with licences; `aaa usd-import` and `aaa usd-compare` (USD to glTF through Pixar's
  `usd-core`).
- **Gap to 100:** MaterialX materials (`usd-core` cannot open `.mtlx`), subdivision surfaces, skeletons and animation,
  lights, EXR and UDIM textures; texture compression per platform.

## How it gets built

- **Engine or add-on:** Tools (see DECISIONS.md, "USD comes in as glTF").
- **Depends on:** none

Next steps, in order:

1. MaterialX: read `standard_surface` and `open_pbr_surface` networks as glTF materials (the public chess set needs it)
2. Skeletons, blend shapes and animation
3. Texture compression per platform, checked in an export
