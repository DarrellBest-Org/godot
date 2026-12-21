# G1 Mesh LOD and visibility ranges

**Rating: 57 / 100.** Goal: 100. Swapping simpler meshes in with distance.

**Rating basis:** Stock credit: automatic LOD at import and visibility ranges with fade work. Ours: `aaa lod-pop` measures each automatic LOD switch's POP on a dolly against the same frames at full detail; the Poly Haven barrel's one switch costs 0.00033, well inside 0.02. 53 to 57 (2026-12-21): `aaa lod-gate` runs it over every model with automatic LODs under the folders given and fails over budget. All 62 of the pool's (35 kit pieces, 27 Poly Haven models) pass on an RTX 3080: 27 switch LOD (1 to 18 switches), the worst switch costs 0.00211 (the old tyre), and 35 never switch within 24 radii. The wooden ladder is already at half its triangles at 1.8 radii, and its frame differs from full detail in 1 pixel by more than 8/255: the 1 px error threshold holds.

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

- POP 0.02 or less at each LOD switch on a dolly (`aaa lod-pop`, `worst_switch_drop`).
- POP 0.02 or less on the dolly route through a level (to build).
- Triangles per frame 10 million or less at 1440p HIGH in the city (COUNT from `--perf`).
- Every imported mesh has LODs (`aaa validate`).

## Evidence that proves it

- Walk video with LOD colouring
- Pop report

## Where we are

- **Stock Godot 4.7.2:** Automatic LOD at import, visibility ranges with fade.
- **Ours:** `aaa lod-pop` (switches found by the triangles drawn, each scored against full detail), `aaa lod-gate` (every LOD model under folders, against the 0.02 budget; the pool's 62 pass) and the `no_lods` check in `aaa validate`.
- **Gap to 100:** Pop on the dolly route through a whole level, crossfades, shadow LODs.

## How it gets built

- **Engine or add-on:** Add-on and import settings.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. `aaa lod-pop` over the pool's LOD meshes, all of them, in the gate (done: `aaa lod-gate`)
2. POP on the dolly route through a whole level (the camera path's fly-through, `playtest --camera-path`)
