# R12 Subsurface scattering

**Rating: 50 / 100.** Goal: 100. Light passing through skin, leaves, wax and marble.

**Rating basis:** AaaSkinScatter spreads light by Burley profiles in real millimetres, within 1.5% RMS of the profile in an automatic test, at any distance and with no leak across depth gaps. Blotches and freckles keep their colour: a checker of two equally bright skin colours painted with a red to green ratio 2.0 times as high in one as in the other keeps over 1.9 (1.6 before), in the same test. Against Cycles random-walk skin under the same light, bare skin scores SSIM 0.95 (cheeks and nose) and 0.99 (forehead). Four profiles. Missing: leaves (with the plants work), a check under TAA and upscalers, ray-traced SSS, and any GPU time (capped at 70 until then).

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
- **Ours:** `AaaSkinScatter` and `skin.gdshader` (`addons/aaa_character`, see [COMMANDS](../COMMANDS.md#people-addonsaaa_character)): per-pixel profiles (two skins, the white of the eye, wax), albedo kept sharp, thin parts lit from behind through the shadow map.
- **Gap to 100:** GPU cost, leaves, upscaler stability, marble and leaf profiles, ray-traced option.

## How it gets built

- **Engine or add-on:** Add-on today (a CompositorEffect on stock Godot); engine C++ for the tile-classified pass.
- **Depends on:** [G11](G11-characters-and-digital-humans.md), [R10](R10-materials-and-shaders.md)

Next steps, in order:

1. GPU times on real hardware, then the pass inside the engine on `aaa/4.7`
2. Stability under TAA and FSR 2
3. Leaf transmission (plants row)
