# G26 Procedural content generation in the engine (added 2026-12-21)

**Rating: 10 / 100.** Goal: 100. Rules that place content in the world.

## What 100 looks like

Unreal's PCG framework, production-ready in [UE 5.7](https://www.unrealengine.com/news/unreal-engine-5-7-is-now-available), with city-street and building graphs in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available); Houdini Engine.

## Sub-features a 100 requires

- Graph-based placement
- Manual edits kept over procedural output
- GPU execution
- Spatial rules (streets, buildings)

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Dress a 1 km² district in under 1 min, deterministic

## Evidence that proves it

- Before and after district frames

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Scatter tools (`AaaDecalScatter`, rubble).
- **Gap to 100:** A graph framework.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G7](G7-procedural-assets-blender-kits.md)

Next steps, in order:

1. Rule-based scatter graph
