# G2 Impostors and far detail

**Rating: 40 / 100.** Goal: 100. Cheap stand-ins for distant objects and districts.

## What 100 looks like

Hierarchical LOD for whole districts (Unreal World Partition HLOD), octahedral impostors for trees and props.

## Sub-features a 100 requires

- Octahedral impostors
- HLOD per world cell
- Seamless transition to real meshes

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 1 km view of the city under 3 ms GPU at 1440p on RTX 3080
- Impostor vs model difference under the compare threshold

## Evidence that proves it

- Model vs impostor sheet
- Far-view frame and cost

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** `aaa impostor` octahedral baker (PR 14, open); jacaranda impostor trees (PR 15, open).
- **Gap to 100:** HLOD, city scale.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G1](G1-mesh-lod-and-visibility-ranges.md), [G6](G6-large-worlds-and-streaming.md)

Next steps, in order:

1. Merge PRs 14, 15
2. HLOD per cell
