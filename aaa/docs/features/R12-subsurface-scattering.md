# R12 Subsurface scattering

**Rating: 20 / 100.** Goal: 100. Light passing through skin, leaves, wax and marble.

**Rating basis:** Stock credit only (basic screen-space SSS): we have built nothing for it yet.

## What 100 looks like

Burley-profile SSS with transmission (Unreal's MetaHumans); DLSS 5 in NBA 2K27 enhances skin scattering as a final neural pass on RTX 50 GPUs.

## Sub-features a 100 requires

1. Burley diffusion profiles per material
2. Transmission for ears, leaves, thin objects
3. Separable screen-space pass that holds up under upscalers
4. Ray-traced SSS option
5. Profile library (skin types, wax, marble, leaves)

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Skin crop SSIM 0.9 or higher vs a Cycles SSS render (`aaa compare`).
- PASS-MS 0.5 ms or less for a close-up character at 1440p.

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
2. Leaf transmission
