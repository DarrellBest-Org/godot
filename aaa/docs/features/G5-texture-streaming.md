# G5 Texture streaming

**Rating: 0 / 100.** Goal: 100. Loading only the mip levels the camera needs.

**Rating basis:** Nothing in stock Godot or ours.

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
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [T13](T13-memory-and-load-budgets.md)

Next steps, in order:

1. Mip streaming prototype
