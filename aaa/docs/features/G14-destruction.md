# G14 Destruction

**Rating: 18 / 100.** Goal: 100. Breaking things.

**Rating basis:** Step 1 of the destruction add-on (`aaa_destruction`): Voronoi fracture of boxes and convex solids, clipped off the main thread, and a wall that breaks into rigid pieces round the hit while the rest stands. Not timed on a real GPU, not networked.

## What 100 looks like

Chaos Destruction with Dataflow (production-ready in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available)); Frostbite's Battlefield destruction; The Finals' server-side destruction.

## Sub-features a 100 requires

1. Pre-fractured and runtime Voronoi fracture
2. Chunk physics and debris pooling
3. Networked destruction
4. Lighting update (R3)
5. Navigation update (G15)
6. Audio and VFX hooks

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- A wall breaks into 200 chunks at GPU-MS 16.6 ms or less.
- Two clients agree on chunk positions within 5 cm (net test).

## Evidence that proves it

- Two-client destruction video

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** `AaaVoronoiFracture` (deterministic, closed convex pieces, pieces small near the hit) and `AaaFractureBody` (break at a point, held pieces, live-piece cap, expiry).
- **Gap to 100:** Rough detail on broken faces, a support graph so undercut parts fall, networking, light and navigation updates, sound and dust, frame time on the reference GPU.

## How it gets built

- **Engine or add-on:** Add-on first, engine if needed.
- **Depends on:** [G13](G13-physics.md), [R3](R3-dynamic-global-illumination.md), [G19](G19-networking.md)

Next steps, in order:

1. Rough, displaced broken faces and small crumbs, so breaks look like concrete up close
2. A support graph: pieces cut off from the ground fall
3. Frame time with 200 pieces on the RTX 3080 (acceptance line 1)
