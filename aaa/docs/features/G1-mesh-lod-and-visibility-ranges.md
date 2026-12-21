# G1 Mesh LOD and visibility ranges

**Rating: 53 / 100.** Goal: 100. Swapping simpler meshes in with distance.

**Rating basis:** Stock credit: automatic LOD at import and visibility ranges with fade work. Ours: `aaa lod-pop` (in review) measures each automatic LOD switch's POP on a dolly against the same frames at full detail; the Poly Haven barrel's one switch costs 0.00036, well inside 0.02.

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
- **Ours:** `aaa lod-pop` (in review): switches found by the triangles drawn, each scored against full detail.
- **Gap to 100:** Pop on the dolly route through a whole level, crossfades, shadow LODs.

## How it gets built

- **Engine or add-on:** Add-on and import settings.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. `aaa lod-pop` over the pool's LOD meshes, all of them, in the gate
2. No-LOD check in `aaa validate`
