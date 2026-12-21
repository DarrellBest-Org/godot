# R20 Neural rendering (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Machine-learned parts of the renderer: textures, materials, caches and final-image passes.

**Rating basis:** Nothing exists in stock or ours; the hardware is not in our loop.

## What 100 looks like

[RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities): Neural Texture Compression 0.10 beta, Neural Shading 1.4, and DLSS 5 (announced for fall 2026, RTX 50 Series only), a final neural pass guided by the engine's buffers, shown in NBA 2K27. [AMD FSR Redstone](https://gpuopen.com/learn/amd-fsr-redstone-developers-neural-rendering/) Radiance Caching is in preview.

## Sub-features a 100 requires

1. Neural texture compression with BC fallback
2. Neural materials
3. ML radiance cache
4. DLSS 5-class final pass with engine masks
5. Vendor-neutral fallbacks

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Texture VRAM cut 4x or more with SSIM 0.98 or higher on the material sheet (`aaa compare`).
- Every neural path has a fallback with the same SSIM threshold on GPUs without tensor cores.

## Evidence that proves it

- Memory table and material sheet

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing.
- **Gap to 100:** Everything; needs RTX 40/50 (DLSS 5: RTX 50 only) or RX 9000 hardware we do not have.

## How it gets built

- **Engine or add-on:** Engine C++ plus vendor SDKs.
- **Depends on:** [R1](R1-core-renderer.md), [G5](G5-texture-streaming.md), [P2](P2-upscaling-and-frame-generation.md)

Next steps, in order:

1. Check vendor SDK licences and Linux support first
