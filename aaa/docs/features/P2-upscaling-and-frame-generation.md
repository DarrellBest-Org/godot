# P2 Upscaling and frame generation

**Rating: 40 / 100.** Goal: 100. Rendering fewer pixels and frames, reconstructed by temporal or ML upscalers.

## What 100 looks like

[DLSS 4.5](https://developer.nvidia.com/blog/nvidia-dlss-4-5-delivers-super-resolution-upgrades-and-new-dynamic-multi-frame-generation): a second-generation transformer super-resolution model and dynamic multi frame generation up to 6x. [DLSS 5 and RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities) adds a neural final pass. [AMD FSR Redstone](https://gpuopen.com/learn/amd-fsr-redstone-developers-neural-rendering/): ML upscaling and ML frame generation on RDNA 4. Intel XeSS 2.

## Sub-features a 100 requires

- DLSS super resolution, ray reconstruction and frame generation
- FSR ML upscaling and frame generation with the analytical fallback
- XeSS
- Latency reduction (Reflex, Anti-Lag 2)
- All of it on Linux where the vendor allows
- Dynamic resolution

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Each upscaler selectable at runtime with no restart
- 4K output at 60 fps on RTX 3080 in the pool with DLSS Quality
- Frame generation latency under 50 ms measured

## Evidence that proves it

- Crop sheet per upscaler at Quality and Performance
- Latency measurements

## Where we are

- **Stock Godot 4.7.2:** FSR 1, FSR 2.2, MetalFX.
- **Ours:** CONA ships DLSS, DLAA, frame generation and Reflex through a Windows-only GDExtension; the fork has none.
- **Gap to 100:** Every vendor's current ML path, in the platform, on Linux too.

## How it gets built

- **Engine or add-on:** GDExtension per vendor SDK, engine C++ hooks where needed.
- **Depends on:** [P1](P1-anti-aliasing.md), [T9](T9-platforms.md)

Next steps, in order:

1. Move CONA's DLSS extension into the platform
2. FSR 3 or Redstone
3. XeSS
