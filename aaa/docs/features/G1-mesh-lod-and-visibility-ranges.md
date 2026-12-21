# G1 Mesh LOD and visibility ranges

**Rating: 52 / 100.** Goal: 100. Swapping simpler meshes in with distance.

**Rating basis:** Stock credit: automatic LOD at import and visibility ranges with fade work. No pop measurement, no quality control. 50 to 52 (2026-12-21): `aaa validate` warns about meshes imported without LODs (`no_lods`: the importer switch off, or a mesh's override set to Disable); the pool's 62 mesh imports all have LODs.

## What 100 looks like

Automatic LOD with error bounds and crossfades; [Unity 6.4](https://docs.unity3d.com/6000.4/Documentation/Manual/WhatsNewUnity64.html) added LOD previews and selection bars; Nanite (G3) removes discrete LODs entirely.

## Sub-features a 100 requires

1. Automatic LOD generation with screen-space error bounds (meshoptimizer, Simplygon). Target: 1 px or less error at the switch distance.
2. Dithered or alpha crossfade between LODs. Target: POP 0.02 or less on a slow dolly.
3. Per-platform LOD bias (Steam Deck). Target: triangle budget met at 800p.
4. LOD preview and selection bars in the editor.
5. Skinned-mesh LODs with bone reduction. Target: 50% fewer bones at the far LOD.
6. Shadow and RT LODs separate from the view LOD. Target: shadow PASS-MS drops 20% with shadow LODs.
7. Impostor as the last LOD (G2).
8. Pop-in metric in the harness.

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- POP 0.02 or less on the dolly route (to build).
- Triangles per frame 10 million or less at 1440p HIGH in the city (COUNT from `--perf`).
- Every imported mesh has LODs (`aaa validate`).

## Evidence that proves it

- Walk video with LOD colouring
- Pop report

## Where we are

- **Stock Godot 4.7.2:** Automatic LOD at import, visibility ranges with fade.
- **Ours:** the `no_lods` check in `aaa validate`.
- **Gap to 100:** Pop measurement, crossfades, shadow LODs.

## How it gets built

- **Engine or add-on:** Add-on and import settings.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Pop metric (POP from `aaa stability`, #40, on a dolly past an LOD switch)
