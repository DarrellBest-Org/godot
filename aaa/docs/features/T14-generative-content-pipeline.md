# T14 Generative content pipeline (added 2026-12-21)

**Rating: 20 / 100.** Goal: 100. AI-generated textures, models and sounds under review.

**Rating basis:** Our procedural decal and leaf generators; no image or 3D models in the pipeline.

## What 100 looks like

[Building Afterlight with Astra](https://developers.openai.com/blog/building-afterlight-with-astra); studio pipelines using image models for textures; Unreal's Procedural Vegetation Editor accepts sketches and photos ([UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available)).

## Sub-features a 100 requires

1. Texture generation with seam checks
2. Image-to-3D with clean-up
3. Licence and provenance records
4. Human review step

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 100% of generated assets pass `aaa validate` and carry a provenance record (pytest).
- Generated textures tile with SSIM 0.9 or higher across seams (`aaa seams`).

## Evidence that proves it

- Generated vs source sheets

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** `aaa decal`, `aaa leaf` procedural generators.
- **Gap to 100:** Image and 3D models.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T6](T6-editor-and-asset-validation.md)

Next steps, in order:

1. Texture generation with seam checks
