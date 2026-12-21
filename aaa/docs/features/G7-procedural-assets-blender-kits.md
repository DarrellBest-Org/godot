# G7 Procedural assets (Blender kits)

**Rating: 55 / 100.** Goal: 100. Seeded kits that build models outside the engine.

**Rating basis:** Our seeded Blender kit (merged), byte-identical per seed; only one kit.

## What 100 looks like

Houdini Engine pipelines (Insomniac, Ubisoft); Unreal's Procedural Vegetation Editor.

## Sub-features a 100 requires

1. Many kits
2. UV, LOD and collision checks
3. Rigging
4. Byte-identical per seed
5. Preview sheets

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Every kit export passes `aaa validate` (pytest).
- Byte-identical across 3 runs (sha256).

## Evidence that proves it

- Kit preview sheets

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** One seeded Blender kit to GLB (merged).
- **Gap to 100:** More kits and checks.

## How it gets built

- **Engine or add-on:** Add-on and tools.
- **Depends on:** [T10](T10-asset-pipeline-and-interchange.md)

Next steps, in order:

1. Second kit
