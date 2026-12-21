# G5 Texture streaming

**Rating: 0 / 100.** Goal: 100. Loading only the mip levels the camera needs.

## What 100 looks like

Mip streaming in every AAA engine; virtual texturing in Unreal and id Tech; NVIDIA's neural texture compression next.

## Sub-features a 100 requires

- Mip streaming with a memory budget
- Virtual textures for terrain and decals
- Feedback-driven residency

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- CONA city under 4 GB VRAM at 1440p HIGH
- No blurry texture visible after 0.5 s

## Evidence that proves it

- Memory graph on the route
- Blur metric

## Where we are

- **Stock Godot 4.7.2:** None; every texture fully resident.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [T13](T13-memory-and-load-budgets.md)

Next steps, in order:

1. Mip streaming prototype
