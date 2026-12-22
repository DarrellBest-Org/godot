# G2 Impostors and far detail

**Rating: 47 / 100.** Goal: 100. Cheap stand-ins for distant objects and districts.

**Rating basis:** No stock impostors. Our octahedral baker and impostor trees are merged (PRs 14, 15). Re-scored 40 to 44 on 2026-12-21 when its PRs merged (no longer counted at 70%); the remaining gaps keep the rest of the credit out. 44 to 47 (2026-12-21): POP at the model-to-impostor swap measured (`aaa impostor-swap`, RTX 3080, the test model as the impostor's visibility children, its bounding sphere filling the frame height at the swap): hard swap 0.0164, Godot's `self` fade 0.0144, `dependencies` crossfade 0.0148, all within the 0.02 budget; the hard swap's pop is the frame after the camera passes distance + margin (the margin is hysteresis). In the fades the worst pair is where the fade starts, when the impostor's card shadow appears.

## What 100 looks like

World Partition HLOD in Unreal (merged proxy meshes per cell), octahedral impostors (Fortnite trees), Decima's far LODs.

## Sub-features a 100 requires

1. Octahedral impostors with depth for parallax. Target: impostor vs model SSIM 0.9 or higher at 9 views.
2. HLOD per world cell: merged, simplified proxy with baked materials. Target: 1 draw per cell beyond 500 m.
3. Automatic HLOD rebuild when a cell changes. Target: rebuild 60 s or less per cell.
4. Seamless transition to real meshes. Target: POP 0.02 or less.
5. Lighting consistency with the near scene. Target: STOPS 0.5 or less between impostor and model.
6. Impostors for destructible buildings (invalidate on break).
7. Far-city skyline view. Target: 2 km view at PASS-MS 3 ms or less.

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 1 km city view at GPU-MS 3 ms or less for far content at 1440p on RTX 3080.
- Impostor vs model SSIM 0.9 or higher (`aaa impostor compare`).
- POP 0.02 or less at the swap (`aaa impostor-swap`, built 2026-12-21: hard 0.0164, self 0.0144, dependencies 0.0148 on the test model).

## Evidence that proves it

- Model vs impostor sheet
- Far view with cost

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** `aaa impostor` (PR 14, merged); jacaranda impostor trees (PR 15, merged). Impostors shade
  themselves and light the spread of their leaves' normals (`impostor_lit.gdshader`, 2026-12-22, llvmpipe): a leafy
  test tree is within 0.33 stops of its shadowed mesh from four sun directions, 0.19 past the sun's shadow distance
  (was 0.53 and 0.95). The jacaranda is within 0.34 past the shadow distance and 0.64 inside it, but 1.0-1.5 too dark
  with the sun in front, where its leaves glint.
- **Gap to 100:** HLOD, city scale, swap POP on real models.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G1](G1-mesh-lod-and-visibility-ranges.md), [G6](G6-large-worlds-and-streaming.md)

Next steps, in order:

1. POP on real models (the pool's trees are impostor-only; a tree with its mesh), and the impostor's card shadow, which appears in one frame where a fade starts
2. STOPS 0.5 for the jacaranda with the sun in front (leaf glints) and inside the shadow distance; the light's GPU cost
3. HLOD per cell
