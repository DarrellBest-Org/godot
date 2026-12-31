# R17 Transparency, glass and refraction (added 2026-12-21)

**Rating: 40 / 100.** Goal: 100. Glass, windows, liquids and other see-through surfaces.

**Rating basis:** Stock sorted alpha and screen-texture refraction; our glass split at import (merged) fixed one shadow bug. Built: thickness-aware refraction (Snell within 0.01 px), Beer-Lambert absorption, frosted blur, dispersion, Fresnel and procedural grime, SSIM 0.93 to 0.99 against Cycles on single panes. Two panes in a row still look wrong (needs an engine change), 50 panes in layers 0.3 m apart pop 5 times over a dolly, other transparents are not refracted through glass, no GPU numbers, not yet used in the pool.

## What 100 looks like

Order-independent transparency and rough refraction (Unreal's Substrate translucency, RT translucency in path-traced modes).

## Sub-features a 100 requires

1. Weighted blended or per-pixel linked-list OIT
2. Rough refraction with mip-blurred scene colour
3. Thin glass with dirt, cracks and condensation
4. Transparency in RT effects
5. Correct fog and volumetrics behind glass

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 0 sorting pops in a 50-pane window test over a dolly (`tests/test_glass.py`, by drawing order; built 2026-12-31).
- SSIM 0.9 or higher vs Cycles for a rough glass panel.

## Evidence that proves it

- Window grid frames

## Where we are

- **Stock Godot 4.7.2:** Sorted alpha blending, screen-texture refraction, alpha hash.
- **Ours:** Glass split on import (merged). `glass_surface.gdshader` and `water_refractive.gdshader`: refraction by
  Snell's law against the depth texture, Beer-Lambert colour, frosted blur from the screen copy's mips, dispersion,
  two-face Fresnel reflection, procedural dust, runs and cracks, and a plain-alpha fallback (`AaaGlass`). SSIM against
  Cycles 0.945 and 0.930 for rough panes (roughness 0.2 and 0.4), 0.992 clear (`tests/test_glass.py`, llvmpipe).
  50-pane dolly: 0 pops with layers 0.6 m apart (a seeded swap is caught), 5 with layers 0.3 m apart, the worst 33 of
  255 levels, because Godot sorts by the distance to each pane's centre. The criterion of 0 is not met.
  Details and limits: [COMMANDS.md](../COMMANDS.md), "Glass and refracting water".
- **Not yet:** No kit or slice but `slices/glass` uses the new materials. PASS-MS is unmeasured (no GPU).
- **Gap to 100:** OIT; glass seen through glass (two thick panes double hard edges, two deep colours mix wrongly);
  condensation; transparency in RT effects; fog in front of a pane's reflection; 0 pops in the 50-pane test.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R1](R1-core-renderer.md)

Next steps, in order:

1. Weighted blended OIT
2. A screen copy that includes the panes behind (engine), so glass refracts glass
3. The new materials in the pool and hall windows, and their PASS-MS on a real GPU
