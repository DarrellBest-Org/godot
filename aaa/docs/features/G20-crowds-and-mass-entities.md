# G20 Crowds and mass entities (added 2026-12-21)

**Rating: 5 / 100.** Goal: 100. Hundreds to thousands of characters.

## What 100 looks like

[UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) MetaHuman Collections: hundreds of MetaHumans on mobile and thousands on high-end, with Mass and Nanite.

## Sub-features a 100 requires

- ECS-style simulation
- Animation sharing and vertex animation
- LOD from actor to instance

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 1,000 walkers at 60 fps on RTX 3080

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
