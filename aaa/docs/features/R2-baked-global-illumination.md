# R2 Baked global illumination

**Rating: 62 / 100.** Goal: 100. Light bounced between static surfaces, computed offline and stored in lightmaps or probes.

## What 100 looks like

Path-traced bakes with many bounces, no leaks, no seams, fast enough to iterate: Frostbite's and Decima's bakers, Unreal's GPU Lightmass. Baked and moving objects are lit the same way, and lightmaps stream with the world.

## Sub-features a 100 requires

- GPU path-traced lightmapper with denoising (OIDN or equivalent)
- Directional (SH) lightmaps and probe volumes for dynamic objects
- Bake callable from script and CLI, incremental per cell
- Leak and seam detection with automatic fixes
- Lightmap streaming tied to world cells (G6)
- Instanced and MultiMesh geometry in the bake

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Every region of every reference view within 0.5 stop of a Cycles render at equal exposure (`aaa reference`)
- Pool MEDIUM bake under 30 s, HIGH under 5 min on RTX 3080
- No visible seam on any `aaa seams` marker
- A district-sized CONA cell bakes unattended from the CLI

## Evidence that proves it

- `aaa reference` evidence sheet per view, gap per region in stops
- Before and after views at MEDIUM and HIGH
- Bake time and lightmap size table

## Where we are

- **Stock Godot 4.7.2:** GPU lightmapper (`LightmapGI`), SH directional maps, lightmap probes. The bake is not script-bound.
- **Ours:** `aaa bake` drives the editor's bake from the CLI (merged). Pool MEDIUM bake in 13 s on RTX 3080 (PR 10, open). Every pool view within 1 stop of Cycles (PR 22, open).
- **Gap to 100:** Half a stop tighter, script-bound bake, MultiMesh in the bake, streaming, district scale.

## How it gets built

- **Engine or add-on:** Both: script-bound bake and streaming are engine C++; the tooling is an add-on.
- **Depends on:** [T3](T3-lighting-reference.md), [T8](T8-engine-c-changes.md), [G6](G6-large-worlds-and-streaming.md)

Next steps, in order:

1. Merge PRs 8, 10, 18, 20, 21, 22
2. Expose `LightmapGI.bake()` to script (T8)
3. Bake rubble MultiMesh pieces
4. Per-cell incremental bakes
