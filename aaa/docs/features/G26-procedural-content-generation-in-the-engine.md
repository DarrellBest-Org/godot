# G26 Procedural content generation in the engine (added 2026-12-21)

**Rating: 5 / 100.** Goal: 100. Rules that place content in the world.

**Rating basis:** No stock PCG. Our scatter tools are single-purpose.

## What 100 looks like

Unreal's PCG framework, production-ready in [UE 5.7](https://www.unrealengine.com/news/unreal-engine-5-7-is-now-available), with city-street and building example graphs in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available); Houdini Engine.

## Sub-features a 100 requires

1. Graph-based placement
2. Manual edits kept over procedural output
3. GPU execution
4. Spatial rules (streets, buildings)
5. Determinism

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Dress a 1 km² district in 60 s or less, byte-identical across 3 runs (sha256).

## Evidence that proves it

- District before and after

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** `AaaDecalScatter` (open), rubble fields (merged).
- **Gap to 100:** A graph framework.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G7](G7-procedural-assets-blender-kits.md)

Next steps, in order:

1. Rule-based scatter graph
