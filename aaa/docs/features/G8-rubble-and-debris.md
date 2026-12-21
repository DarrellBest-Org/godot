# G8 Rubble and debris

**Rating: 50 / 100.** Goal: 100. Dense clutter on the ground.

## What 100 looks like

The Last of Us Part II and Afterlight's millions of fragments, culled and lit.

## Sub-features a 100 requires

- Millions of fragments
- Collision where it matters
- In the bake
- GPU culling

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 1 million fragments under 2 ms at 1440p on RTX 3080

## Evidence that proves it

- Close-up and wide frames
- Cost table

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** `aaa_rubble` (merged); collision (PR 23, open).
- **Gap to 100:** Bake, GPU numbers.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R2](R2-baked-global-illumination.md), [G4](G4-occlusion-culling.md)

Next steps, in order:

1. Merge PR 23
2. Rubble in the bake
