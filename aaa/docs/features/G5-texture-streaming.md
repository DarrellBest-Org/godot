# G5 Texture streaming

**Rating: 25 / 100.** Goal: 100. Loading only the mip levels the camera needs.

**Rating basis:** Step 1 (PR #83, merged into `aaa/4.7`): mip streaming within a fixed budget, background loads and
budget reporting work and are tested. In a yard of 99 4K textures, texture memory fell from 2,144 MiB to 835-1,037 MiB
with no pixel more than 4/255 off full resolution. Held at 25 because the needed mip is estimated on the CPU, there are
no virtual textures, and every number comes from software Vulkan.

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
  `rendering/textures/streaming/`.
- **Gap to 100:** GPU feedback, texture arrays and lightmaps, mip fades, virtual textures, and proof on a real GPU
  (settle time, frame cost, CONA's 4 GB target).

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [T13](T13-memory-and-load-budgets.md)

Next steps, in order:

1. GPU sampler feedback in place of the CPU estimate
2. Texture arrays, lightmaps, mip fades, evictions by GPU copy
3. Virtual textures
