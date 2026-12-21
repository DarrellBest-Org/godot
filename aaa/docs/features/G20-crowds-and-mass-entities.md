# G20 Crowds and mass entities (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Hundreds to thousands of characters.

**Rating basis:** Nothing in stock Godot or ours.

## What 100 looks like

[UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) MetaHuman Collections (experimental): hundreds on mobile, thousands on high-end, with Mass and Nanite.

## Sub-features a 100 requires

1. ECS-style simulation
2. Vertex animation and shared animation
3. LOD from actor to instance
4. Crowd navigation (G15)

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 1,000 walkers at GPU-MS 16.6 ms or less and CPU-MS 8 ms or less on RTX 3080.

## Evidence that proves it

- Crowd video

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G10](G10-animation.md), [G15](G15-navigation-and-ai.md)

Next steps, in order:

1. Vertex animation instancing
