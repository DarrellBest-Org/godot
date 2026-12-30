# G14 Destruction

**Rating: 32 / 100.** Goal: 100. Breaking things.

**Rating basis:** Step 3 (2026-12-23): a support graph. Pieces cut off from the ground fall, overloaded ones crack loose, and `AaaStructure` drops the walls and slabs above. Re-solving after a hit takes 0.14 ms (median) for 200 pieces and 1.4 ms for 5,000. Step 2 of the destruction add-on (`aaa_destruction`): broken faces are rough concrete in the rubble kit's own material, the break throws dust and crumbs, and pieces settle onto a heap at the wall's foot. An untouched wall holds no pieces; the first hit cuts it on worker threads and 40 pieces appear about 80 ms later. Not timed on a real GPU, not networked, and only boxes and convex solids break.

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
- **Ours:** `AaaVoronoiFracture` (deterministic, closed pieces, rough cut faces that still fit their neighbours) and `AaaFractureBody` (break at a point, held pieces, dust, foot rubble, settling, caps on loose and settled pieces, expiry, `prewarm()`).
- **Gap to 100:** Real walls with openings, plaster, brick and steel inside, turning moments in the support graph, networking, light and navigation updates, sound, frame time on the reference GPU.

## How it gets built

- **Engine or add-on:** Add-on first, engine if needed.
- **Depends on:** [G13](G13-physics.md), [R3](R3-dynamic-global-illumination.md), [G19](G19-networking.md)

Next steps, in order:

1. Rough, displaced broken faces and small crumbs, so breaks look like concrete up close
2. Frame time with 200 pieces on the RTX 3080 (acceptance line 1)
