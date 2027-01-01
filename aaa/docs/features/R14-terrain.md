# R14 Terrain

**Rating: 34 / 100.** Goal: 100. Large outdoor ground.

**Rating basis:** No stock terrain. `AaaTerrain` (`addons/aaa_terrain`) is a height field: a geometry clipmap the engine culls patch by patch, tiles
streamed on worker threads, holes, digging and stamps with undo, eight blended layers or a game's own ground shader, terrains side by side, and
collision near bodies (`tests/test_terrain.py`). Sub-features 1, 4, 6 and 8 are built and 3 is half done. Measured on the RTX PRO 6000 against City of No Angels' own
terrain on its real ground ([results](../../tests/terrain_matched/city-2026-12-31/README.md)): closer to the true height, no slower, no frame over 25 ms on the terrain alone. No 3D mesh
terrain, no modifiers that stay editable, no PCG hooks, no brushes in the editor, and nothing measured on the RTX 3080.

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
- **Ours:** `addons/aaa_terrain`, the example `slices/terrain/terrain.tscn`, and the comparison with City's terrain in `tests/terrain_matched`.
- **Gap to 100:** Overhangs and tunnels, editable modifiers, 16 layers, PCG hooks, brushes in the editor.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G6](G6-large-worlds-and-streaming.md), [G26](G26-procedural-content-generation-in-the-engine.md)

Next steps, in order:

1. Brushes in the editor for sculpting, painting and holes, over the calls that are there, with a round-trip test
2. Splines and stamps kept as modifiers
3. Hooks for PCG (G26)
4. A pass time on the RTX 3080
