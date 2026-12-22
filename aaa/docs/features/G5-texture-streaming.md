# G5 Texture streaming

**Rating: 45 / 100.** Goal: 100. Loading only the mip levels the camera needs.

**Rating basis:** Steps 1, 2 and 3a (PRs #83, #93 and #115, merged into `aaa/4.7`): mip streaming within a fixed budget,
background loads, budget reporting and GPU feedback work and are tested. Shaders report the detail they really sample, so
a shader that magnifies its texture is now identical to full resolution (SSIM 0.739 with the estimate). In a yard of 99 4K
textures, texture memory fell from 2,144 MiB to 836-964 MiB on a walk, with no pixel in six still views more than 3/255 off
full resolution. Texture arrays stream too: eight 4-layer 4K arrays take 48 MiB instead of 360, with
identical pixels, and detail is dropped by a GPU copy instead of rereading the file. Held at 45 because lightmaps and
virtual textures are missing, mips change without a fade, the D3D12 path was never run, and every number comes from
software Vulkan.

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
- **Ours:** Imported 2D textures and texture arrays stream (Forward+ and Mobile, off by default). Settings are under
  `rendering/textures/streaming/`. Forward+ measures what it needs on the GPU; Mobile, XR and reflection probes estimate it.
- **Gap to 100:** Mip fades, virtual textures, lightmaps, and proof on a real GPU
  (settle time, frame cost, CONA's 4 GB target).

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [T13](T13-memory-and-load-budgets.md)

Next steps, in order:

1. Mip fades
2. Virtual textures, and lightmaps (they are imported without mipmaps today)
