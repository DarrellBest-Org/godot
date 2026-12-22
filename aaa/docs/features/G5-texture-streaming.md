# G5 Texture streaming

**Rating: 46 / 100.** Goal: 100. Loading only the mip levels the camera needs.

**Rating basis:** Steps 1 and 2 (PRs #83 and #93, merged into `aaa/4.7`): mip streaming within a fixed budget,
background loads, budget reporting and GPU feedback work and are tested. Shaders report the detail they really sample, so
a shader that magnifies its texture is now identical to full resolution (SSIM 0.739 with the estimate). In a yard of 99 4K
textures, texture memory fell from 2,144 MiB to 836-964 MiB on a walk, with no pixel in six still views more than 3/255 off
full resolution. Held at 40 because texture arrays, lightmaps and virtual textures are missing, mips change without a fade,
and every number comes from software Vulkan.

40 to 46 (2026-12-22, engine PR 115 on `aaa/4.7`, reviewed by a second agent who rebuilt and re-ran it): step 3a. Texture arrays stream like 2D textures and a drop in detail is a GPU copy (`RenderingDevice::texture_copy_mipmaps`) instead of a second file read. Eight 4-layer 4096x4096 arrays at a 128 MiB budget: 360.5 MiB with streaming off, 47.6 MiB street view and 55.6 MiB close view with GPU feedback, pixels identical (reproduced by the reviewer, also with the safe and separate render thread). Held at 46: the D3D12 copy-box change was not compiled by anyone, lightmaps and virtual textures are missing, mips still change without a fade (step 3b), no GPU timings.

## What 100 looks like

Mip streaming in every AAA engine; virtual texturing in Unreal and id Tech; neural texture compression next (R20).

## Sub-features a 100 requires

1. Mip streaming with a memory budget
2. GPU feedback for residency
3. Virtual textures for terrain and decals
4. Async upload
5. Budget reporting

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- CONA city VRAM 4 GB or less at 1440p HIGH (`--perf`).
- Mip settled within 0.5 s of a camera jump (frames counted in a harness test).

## Evidence that proves it

- Memory graph
- Blur test frames

## Where we are

- **Stock Godot 4.7.2:** None; every texture fully resident.
- **Ours:** 2D imported textures stream (Forward+ and Mobile, off by default). Settings are under
  `rendering/textures/streaming/`. Forward+ measures what it needs on the GPU; Mobile, XR and reflection probes estimate it.
- **Gap to 100:** Texture arrays and lightmaps, mip fades, virtual textures, and proof on a real GPU
  (settle time, frame cost, CONA's 4 GB target).

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [T13](T13-memory-and-load-budgets.md)

Next steps, in order:

1. Texture arrays, lightmaps, mip fades, evictions by GPU copy
2. Virtual textures
