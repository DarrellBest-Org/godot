# R14 Terrain

**Rating: 12 / 100.** Goal: 100. Large outdoor ground.

## What 100 looks like

[UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) added experimental Mesh Terrain: true 3D terrain with overhangs and tunnels, nondestructive modifiers, PCG-compatible and streamed by World Partition.

## Sub-features a 100 requires

- Height and 3D mesh terrain
- Layers and material blending
- Holes and tunnels
- LOD and streaming
- In-editor sculpt and paint
- PCG hooks

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 10 km² streams with no hitch over 2 ms
- Sculpt and paint in the editor
- Terrain under 2 ms GPU at 1440p

## Evidence that proves it

- Flythrough video
- Streaming hitch graph

## Where we are

- **Stock Godot 4.7.2:** None (third-party add-ons only).
- **Ours:** Nothing in the fork; CONA has its own height field and voxel ground.
- **Gap to 100:** The whole system.

## How it gets built

- **Engine or add-on:** Add-on, or a maintained third-party add-on adopted.
- **Depends on:** [G6](G6-large-worlds-and-streaming.md), [G26](G26-procedural-content-generation-in-the-engine.md)

Next steps, in order:

1. Survey maintained Godot terrain add-ons
2. Decide adopt or build
