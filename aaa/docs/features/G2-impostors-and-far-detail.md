# G2 Impostors and far detail

**Rating: 53 / 100.** Goal: 100. Cheap stand-ins for distant objects and districts.

**Rating basis:** Score unchanged (2026-12-31): `aaa hlod` builds one cell's proxy (one draw, baked materials, hashes that tell when it is stale), but nothing shows it at run time yet and no GPU has timed it. Before that, score unchanged (2026-12-23, last): stand-ins of the nine grown trees carry the crown's own shade on the sky, cover within 3 % of the mesh, light within 12 % with the sun in front or behind but for two trees from behind (alder +16 %, toyon +25 %) (llvmpipe). Before that, score unchanged (2026-12-23, later): stand-ins keep the leaves' own glints and the sky spreads over them, so with shinier leaves the light stays within 15 % of the mesh's on eight of nine grown trees, sun in front, at the side and behind (the oak is 18 % over in front); swaps of two new trees 0.0080 and 0.0104, budget 0.02 (llvmpipe). Before that, score unchanged (2026-12-23): through the handover a tree casts one shadow, not the mesh's and the stand-in's together (light lost on the ground was 7 to 27 % over either version's own, now within 1 % of the range between the two on seven trees), and shade density is set per species (`--shade-density`). Swaps of four new trees: worst frame pair 0.0025 to 0.0097, budget 0.02 (llvmpipe). 51 to 53 (2026-12-22): a crown stand-in lets the sun in through its leaves (`self_shadow_density`, `self_shadow_flecks`), so with sun shadows on its light is within 6 % of the full oak's with the sun in front, at the side and behind (was 7 to 27 % dark), and in front and behind within 4 % for the alder and 10 % for the sycamore; cover within 2 % at the swap (was 4 to 7 % over). Worst frame pair of the oak's swap with TAA and shadows 0.004, budget 0.02 (llvmpipe). Before that, 2026-12-22, score unchanged: `frame_focus` and `cut_spread` keep a leafy crown's gaps and grain (neighbouring-pixel contrast at the swap, stand-in over mesh: alder 0.64 to 0.82, oak 0.49 to 0.74, sycamore 0.60 to 0.79, `island_tree_01` 0.69 to 0.92; llvmpipe, five views each); brightness over the covered pixels is within 3 % of the mesh on the first three, `island_tree_01` is still 15 % dark (was 19 %). Before that: 47 to 51 (2026-12-22): scanned trees swap by a dissolve within budget, stand-ins know their leaves (tint, light through), the baker averages in linear light. No stock impostors. Our octahedral baker and impostor trees are merged (PRs 14, 15). Re-scored 40 to 44 on 2026-12-21 when its PRs merged (no longer counted at 70%); the remaining gaps keep the rest of the credit out. 44 to 47 (2026-12-21): POP at the model-to-impostor swap measured (`aaa impostor-swap`, RTX 3080, the test model as the impostor's visibility children, its bounding sphere filling the frame height at the swap): hard swap 0.0164, Godot's `self` fade 0.0144, `dependencies` crossfade 0.0148, all within the 0.02 budget; the hard swap's pop is the frame after the camera passes distance + margin (the margin is hysteresis). In the fades the worst pair is where the fade starts, when the impostor's card shadow appears.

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
- Handover on real models (2026-12-22, llvmpipe, `tree_stand_check.gd swap`): two scanned trees and a bush, two suns, LOW
  and MEDIUM distances; the worst frame pair is 0.003 SSIM beyond the same pair with the mesh all the way. The plain POP
  (median less worst pair) is not usable there: the camera's own move past thin leaves scores 0.03 to 0.05 with no swap.
  Light over coverage against the mesh: +0.04..+0.26 stops with the sun behind or beside the camera, +0.26..+0.45 against.
- HLOD proxy of one cell (2026-12-31, `aaa hlod`, llvmpipe and a 4-core cloud machine): a generic 128 m cell goes from 85,650
  triangles and 123 to 219 draws to 2,904 and 1, in about 7 s; no point of either is over 0.25 m from the other; from 500 m the
  silhouettes overlap by 0.998 or more and the light is within 0.1 stops. `aaa hlod-check` tells when a source changed. A cell of 1.88 million
  triangles takes 42 to 49 s, and 58 to 68 s until its pictures are imported and it can be shown.
- **Gap to 100:** the switch from cell to proxy and its POP, rebuilding on change by itself, GPU cost, normal maps in the proxy, city scale, the backlit stand-ins' brightness.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G1](G1-mesh-lod-and-visibility-ranges.md), [G6](G6-large-worlds-and-streaming.md)

Next steps, in order:

1. The impostor's card shadow, which appears in one frame where a fade starts
2. STOPS 0.5 for the jacaranda with the sun in front (leaf glints) and inside the shadow distance; the light's GPU cost
3. HLOD: the streamer shows the proxy past its load radius, POP of that switch, GPU time on named hardware
