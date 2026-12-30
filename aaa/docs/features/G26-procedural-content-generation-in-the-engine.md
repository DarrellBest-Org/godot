# G26 Procedural content generation in the engine (added 2026-12-21)

**Rating: 32 / 100.** Goal: 100. Rules that place content in the world.

**Rating basis:** Step 1: `aaa_pcg`, a graph of placement rules (sources, filters, transforms, pruning, outputs) that gives the same points cell by cell as in one piece, on any run, and keeps manual edits. A made-up 1 km2 street district of 126,711 points takes 2 to 4 s and comes out byte-identical three times. No editor view, CPU only. Step 2 (25 to 28, 2026-12-26): `AaaPcgSource` dresses the tiles of an `AaaWorldStreamer` on worker threads round a moving player, equal to the graph evaluated in one go; no real district streamed yet. Step 3 (28 to 30, 2026-12-26): `AaaPcgFootprintSource` reads building outlines (walls, corners, entrances); the outlines are given by hand, not read from a scene. Step 4 (30 to 32, 2026-12-30): #302 adds deterministic spline meshes, scattering and ground conforming, with tested partial-span rebuilds, complementing the PCG streamer (#356) and footprint rules (#357) already counted in steps 2 and 3. It does not yet prove production district dressing or GPU graph execution.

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
- **Ours:** `AaaPcgGraph` with 15 node types, `AaaPcgEdits`, `AaaPcgSource` for streaming, and the earlier scatter tools (`AaaDecalScatter`, rubble fields).
- **Spline evidence (#302):** `AaaSplineMesh`, `AaaSplineScatter` and `AaaGroundFollow` add curve-based placement and local mesh rebuilds. On Thor's custom Godot 4.7.2 Mono build `ce658197e`, tested feature/integration revision `a2f3a5f90438e20229134caf5de74c70e58619a3`, `pytest -s tests/test_spline.py` passed all 11 checks. Five synthetic 1 km fence worker passes took 6.068 to 7.038 ms (50 ms target; these are worker timings, not rendered frame timings); one material used 10 draws, two used 20. Closed-loop seams are below 1 mm, and a local edit rebuilt one of five spans while keeping the others. The editor plug-in provides rebuild and ground snap controls for splines, not a PCG graph editor.
- **Native-render proof:** `spline_check.gd -- --render <png>` succeeded on the RTX PRO 6000 with Forward+. The inspected debug proof image shows the road, kerbs, fence, poles and suspended cable; the fixture reports a 0 m road span gap, 17 snapped points, 9 lamp instances and 65 posts. This is isolated debug geometry with no rendered ground surface, not production environment art.
- **Limits of this evidence:** Production scene driving, real GPU frame timing, a rendered closed-loop seam and partial-edit sequence, and curve crossings/forks remain unverified.
- **Gap to 100:** A real district dressed with it, outlines and kerbs read from the scene itself, an editor view, evaluation on the GPU.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G7](G7-procedural-assets-blender-kits.md)

Next steps, in order:

1. Building outlines and kerbs taken from the scene, for the rules that read them
2. An editor view of the graph

Native debug geometry: ![Spline proof](../images/g26-spline-native-proof.png)
