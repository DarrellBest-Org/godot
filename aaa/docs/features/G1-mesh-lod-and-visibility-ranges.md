# G1 Mesh LOD and visibility ranges

**Rating: 55 / 100.** Goal: 100. Swapping simpler meshes in with distance.

## What 100 looks like

Automatic LOD with crossfades and quality checks; [Unity 6.4](https://docs.unity3d.com/6000.4/Documentation/Manual/WhatsNewUnity64.html) added LOD previews and selection bars in the editor.

## Sub-features a 100 requires

- Automatic LOD generation with error bounds
- Crossfade without pops
- LOD preview in the editor
- Pop-in measurement

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- No pop visible at 1440p on the walk route (pop metric in the harness)
- Triangle budget per view met

## Evidence that proves it

- Walk video with LOD colouring
- Pop metric report

## Where we are

- **Stock Godot 4.7.2:** Automatic LOD at import, visibility ranges with fade.
- **Ours:** Nothing.
- **Gap to 100:** Pop measurement, crossfade quality.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Pop-in metric in the harness
