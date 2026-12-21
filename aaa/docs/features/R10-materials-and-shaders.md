# R10 Materials and shaders

**Rating: 50 / 100.** Goal: 100. How surfaces are described and shaded.

## What 100 looks like

[UE 5.7](https://www.unrealengine.com/news/unreal-engine-5-7-is-now-available) made Substrate production-ready: layered and blended physically based materials with custom shading. NVIDIA's [RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities) neural shading is the next step.

## Sub-features a 100 requires

- Layered materials (coat, sheen, subsurface, thin film)
- Material instances and parameter collections
- Geometry-driven wear, dirt and edge damage
- A validated PBR library with albedo and roughness ranges checked
- Shader permutation control and shader warm-up

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Every library material passes albedo and roughness range checks
- Material layering adds under 0.5 ms at 1440p
- Side by side with photo references for 10 materials

## Evidence that proves it

- Material ball sheet under three lighting setups
- Photo vs render comparisons

## Where we are

- **Stock Godot 4.7.2:** StandardMaterial3D, ORMMaterial3D, visual shaders, stencil, bent normals; 4.7 improved clearcoat.
- **Ours:** Procedural PBR templates, scanned Poly Haven materials, anti-tiling world projection (merged).
- **Gap to 100:** Layering, wear masks, validation.

## How it gets built

- **Engine or add-on:** Add-on first (shader library); engine C++ only for new shading models.
- **Depends on:** [T6](T6-editor-and-asset-validation.md)

Next steps, in order:

1. Material validator in `aaa validate`
2. Layered material shader library
3. Wear and edge masks from curvature and AO
