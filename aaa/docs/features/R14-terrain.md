# R14 Terrain

**Rating: 8 / 100.** Goal: 100. Large outdoor ground.

**Rating basis:** No stock terrain. CONA's height field is game code, not platform. Nothing in the fork.

## What 100 looks like

[UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) added experimental Mesh Terrain: true 3D terrain with overhangs and tunnels, nondestructive modifiers, PCG-compatible and streamed by World Partition.

## Sub-features a 100 requires

1. Height-field terrain with clipmap LOD
2. 3D mesh terrain for overhangs and tunnels
3. Layer painting with up to 16 materials
4. Holes
5. Nondestructive modifiers (splines, stamps)
6. Streaming by cell (G6)
7. PCG hooks (G26)
8. Runtime deformation for digging

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 10 km² streams with HITCH 0 frames over 25 ms on a drive (`--perf`).
- Terrain PASS-MS 2 ms or less at 1440p.
- Sculpt and paint round-trip in the editor (pytest).

## Evidence that proves it

- Flythrough video
- Hitch graph

## Where we are

- **Stock Godot 4.7.2:** None (third-party add-ons only).
- **Ours:** Nothing.
- **Gap to 100:** The whole system.

## How it gets built

- **Engine or add-on:** Add-on, or a maintained add-on adopted.
- **Depends on:** [G6](G6-large-worlds-and-streaming.md), [G26](G26-procedural-content-generation-in-the-engine.md)

Next steps, in order:

1. Survey maintained Godot terrain add-ons
2. Decide adopt or build
