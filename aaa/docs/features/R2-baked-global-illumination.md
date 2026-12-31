# R2 Baked global illumination

**Rating: 66 / 100.** Goal: 100. Light bounced between static surfaces, computed offline and stored in lightmaps or probes.

**Rating basis:** Stock lightmapper plus our CLI bake (merged), MEDIUM bakes and the within-1-stop result (PRs 10, 22, merged). Capped by no script-bound bake, no streaming and pool-only scale. Re-scored 62 to 66 on 2026-12-21 when its PRs merged (no longer counted at 70%); the remaining gaps keep the rest of the credit out.

## What 100 looks like

Path-traced bakes with many bounces, no leaks, no seams, fast enough to iterate: Unreal's GPU Lightmass, Frostbite's Flux, Decima's baker. Baked and moving objects are lit the same way, and lightmaps stream with the world.

## Sub-features a 100 requires

1. GPU path-traced lightmapper with importance sampling and denoising (GPU Lightmass with OIDN). Target: MEDIUM pool bake 30 s or less on RTX 3080 (stopwatch in `aaa bake` log).
2. Directional lightmaps (SH or ambient-dice) for normal-mapped detail. Target: STOPS gap on normal-mapped walls 0.3 or less vs Cycles.
3. Probe volumes for moving objects from the same bake (R4). Target: a moving prop and a baked wall next to it within 0.3 STOPS.
4. Script- and CLI-callable bake, incremental per cell. Target: rebake of one cell 10x faster than a full bake (stopwatch).
5. Leak and seam detection: bake-time checks at `aaa seams` markers. Target: 0 markers over 0.5 stop (LEAK).
6. Texel density control and atlas packing reports. Target: atlas fill 80% or more (COUNT from bake report).
7. Instanced and MultiMesh geometry in the bake (rubble, props). Target: rubble pieces lit within 0.5 STOPS of Cycles.
8. Lightmap streaming tied to world cells (G6). Target: lightmap VRAM 256 MB or less resident in the city (VRAM).
9. Emissive surfaces as bake light sources. Target: emissive panel lights a wall within 0.5 STOPS of Cycles.
10. Bake determinism: same inputs give byte-identical lightmaps. Target: 3 bakes identical (sha256 in pytest).

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Every region of every reference view within 0.5 stop of Cycles at equal exposure (STOPS, `acceptance` in the `aaa reference` receipt).
- FLIP mean 0.1 or less against the Cycles clay frame (FLIP, to build).
- Pool MEDIUM bake 30 s or less, HIGH 300 s or less on RTX 3080 (`aaa bake` log).
- 0 seam markers over 0.5 stop (LEAK, `aaa seams`).
- A 1 km² CONA cell bakes unattended from the CLI with exit code 0 (pytest on Thor).

## Evidence that proves it

- `aaa reference` evidence sheet per view, gap per region in stops
- Before and after at MEDIUM and HIGH
- Bake time and lightmap size table

## Where we are

- **Stock Godot 4.7.2:** GPU lightmapper (`LightmapGI`), SH directional maps, lightmap probes. The bake is not script-bound.
- **Ours:** `aaa bake` drives the editor's bake from the CLI (merged). MEDIUM bake 13 s on RTX 3080 (PR 10, merged). Every pool view within 1 stop of Cycles (PR 22, merged),
  measured with the overall brightness matched. The per-region numbers at equal exposure (#469) are still to be taken.
- **Gap to 100:** Half a stop tighter, script-bound bake, MultiMesh in the bake, streaming, district scale.

## How it gets built

- **Engine or add-on:** Both: script-bound bake and streaming in engine C++; the tooling as an add-on.
- **Depends on:** [T3](T3-lighting-reference.md), [T8](T8-engine-c-changes.md), [G6](G6-large-worlds-and-streaming.md), [R4](R4-probe-gi-volumes.md)

Next steps, in order:

1. Merge PRs 8, 10, 18, 20, 21, 22
2. Expose `LightmapGI.bake()` to script (T8)
3. Bake MultiMesh rubble
4. Per-cell incremental bakes
