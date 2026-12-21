# R12 Subsurface scattering

**Rating: 25 / 100.** Goal: 100. Light passing through skin, leaves, wax and marble.

## What 100 looks like

Burley-profile SSS with transmission, as in Unreal's MetaHumans and Sony's character renderers; DLSS 5 in NBA 2K27 now enhances skin scattering as a final neural pass.

## Sub-features a 100 requires

- Profile-based SSS (Burley)
- Thin translucency for leaves and ears
- Correct with upscalers and TAA

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Skin close-up matches a photo reference
- Under 0.5 ms at 1440p for a close-up character

## Evidence that proves it

- Skin and leaf side by sides

## Where we are

- **Stock Godot 4.7.2:** Basic screen-space SSS and transmittance in BaseMaterial3D.
- **Ours:** Nothing.
- **Gap to 100:** Profiles, quality, transmission.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [G11](G11-characters-and-digital-humans.md), [R10](R10-materials-and-shaders.md)

Next steps, in order:

1. Burley profile pass
2. Leaf translucency in the foliage shader
