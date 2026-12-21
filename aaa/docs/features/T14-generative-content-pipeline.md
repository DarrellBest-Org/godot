# T14 Generative content pipeline (added 2026-12-21)

**Rating: 20 / 100.** Goal: 100. AI-generated textures, models and sounds under review.

## What 100 looks like

[Building Afterlight with Astra](https://developers.openai.com/blog/building-afterlight-with-astra); studio pipelines using image models for textures; Unreal's Procedural Vegetation Editor accepts sketches and photos ([UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available)).

## Sub-features a 100 requires

- Texture generation with seam checks
- Image-to-3D with clean-up
- Licence and provenance records
- Human review step

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Generated assets pass `aaa validate`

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
