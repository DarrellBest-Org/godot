# G7 Procedural assets (Blender kits)

**Rating: 64 / 100.** Goal: 100. Seeded kits that build models outside the engine.

**Rating basis:** Five seeded kits (pool, rubble, and the civic hall's shell, gallery and props: 39 modules with real
plaster thickness, broken rims, joints and rounded edges) on one shared library, byte-identical per seed, with
triangle budgets and material slots checked by test. `aaa kit gate` exports every kit three times and fails on a
changed byte, a malformed model or a validation error (both acceptance criteria below). No LOD or UV checks and no
rigged parts yet.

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

- Every kit export passes `aaa validate` (`aaa kit gate`; pytest runs it on the pool and hall kits).
- Byte-identical across 3 runs (sha256, `aaa kit gate`).

## Evidence that proves it

- Kit preview sheets

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Five seeded kits. `arch_core.py` holds what an architectural kit needs: swept mouldings, lathed and worn
  solids, plaster coats with holes and rims, colliders. The import keeps the slots in `aaa/assets/probe_lit_slots`
  (carved stone, ironwork) out of the lightmap: 104k baked triangles in the pool, not 643k.
- **Gap to 100:** LOD and UV checks, rigged parts, a preview sheet command.

## How it gets built

- **Engine or add-on:** Add-on and tools.
- **Depends on:** [T10](T10-asset-pipeline-and-interchange.md)

Next steps, in order:

1. Keep mesh LODs when the import splits a piece: `kit_post_import.gd` rebuilds the parts (glass, fine detail) from
   their full-detail arrays, so the split pieces have none
2. UV and overlap checks for each piece, a preview sheet command
