# P2 Upscaling and frame generation

**Rating: 35 / 100.** Goal: 100. Rendering fewer pixels and frames, reconstructed by temporal or ML upscalers.

**Rating basis:** Stock FSR 1, FSR 2.2 and MetalFX. CONA's Windows-only DLSS extension counts for little here because the fork has none of it. No frame generation on Linux.

## What 100 looks like

[DLSS 4.5](https://developer.nvidia.com/blog/nvidia-dlss-4-5-delivers-super-resolution-upgrades-and-new-dynamic-multi-frame-generation): a second-generation transformer super-resolution model, available since January 2026; dynamic multi frame generation and a 6x mode were announced for spring 2026 through Streamline. [DLSS 5 and RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities): DLSS 5 neural rendering, RTX 50 Series only, announced for fall 2026. [AMD FSR Redstone](https://gpuopen.com/learn/amd-fsr-redstone-developers-neural-rendering/): ML upscaling, ML frame generation and Ray Regeneration on RDNA 4 with analytical fallbacks. Sony PSSR on PS5 Pro.

## Sub-features a 100 requires

1. DLSS super resolution through Streamline, with presets. Target: FLIP 0.08 or less vs native at Quality.
2. DLSS Ray Reconstruction replacing our denoisers when active. Target: TSTAB 0.97 or higher in RT reflections.
3. DLSS frame generation and multi frame generation with Reflex (P13). Target: LAT 50 ms or less with 2x frame generation at 60 fps base.
4. FSR ML upscaling and frame generation on RDNA 4, analytical FSR 3 elsewhere. Target: same FLIP target on AMD.
5. Intel XeSS 2. Target: same FLIP target on Intel Arc.
6. Vendor-neutral path (P1's TSR-class upscaler) on every GPU and on the Steam Deck. Target: 800p LOW at 30 fps on Steam Deck.
7. Runtime switching between upscalers with no restart. Target: switch in 1 frame (pytest).
8. Linux support wherever the vendor SDK allows (DLSS on Vulkan has Linux builds; check per SDK). Target: DLSS on Thor.
9. Dynamic resolution driving the upscaler input (P9). Target: GPU-MS p95 within 5% of the target.
10. Correct motion vectors for every object, particle and UI layer. Target: GHOST 2 px or less with each upscaler.
11. Licence and redistribution records for each SDK.

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Each upscaler selectable at runtime (pytest).
- FLIP 0.08 or less vs native for DLSS, FSR and XeSS at Quality (to build).
- 4K output, GPU-MS 16.6 ms or less with DLSS Quality on RTX 3080 in the pool (`--perf`).
- LAT 50 ms or less with frame generation (to build with PresentMon).

## Evidence that proves it

- Crop sheet per upscaler at Quality and Performance
- Latency table

## Where we are

- **Stock Godot 4.7.2:** FSR 1, FSR 2.2, MetalFX.
- **Ours:** CONA ships DLSS, DLAA, frame generation and Reflex through a Windows-only GDExtension; the fork has none.
- **Gap to 100:** Every vendor's current path, in the platform, on Linux too.

## How it gets built

- **Engine or add-on:** GDExtension per vendor SDK, engine C++ hooks for motion vectors and resource access.
- **Depends on:** [P1](P1-anti-aliasing.md), [P13](P13-input-latency.md), [T9](T9-platforms.md)

Next steps, in order:

1. Move CONA's DLSS extension into the platform
2. FSR 3 or FSR ML
3. XeSS
4. Linux builds
