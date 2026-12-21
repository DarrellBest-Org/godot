# G7 Procedural assets (Blender kits)

**Rating: 55 / 100.** Goal: 100. Seeded kits that build models outside the engine.

## What 100 looks like

Houdini Engine pipelines in Ubisoft and Insomniac productions; Unreal's Procedural Vegetation Editor.

## Sub-features a 100 requires

- Many kits
- UV, LOD and collision checks
- Rigging
- Byte-identical per seed

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Every kit export passes `aaa validate`
- Byte-identical across 3 runs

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
2. Checks
