# P3 Tonemapping and grading

**Rating: 66 / 100.** Goal: 100. Turning the HDR frame into a picture, and grading it.

**Rating basis:** Stock credit: AgX, ACES, Filmic and 3D LUTs are good. `AaaGrade` adds grading on the HDR frame (white
balance, contrast, and exposure, tint and saturation for shadows, midtones and highlights) and edge-following local
exposure, each control tested. The pool's contrast now comes
from the grade alone, which no longer cuts dark tones to black (near black in seven views 6 to 16 % before, 1.5 to 6.5 %
after; score unchanged). No curves, Resolve round trip, grade volumes or GPU timing yet.

## What 100 looks like

ACES and AgX pipelines with in-editor grading (lift, gamma, gain, curves, LUTs) and HDR-aware grading (Unreal post volumes, DaVinci-graded cinematics).

## Sub-features a 100 requires

1. AgX and ACES output transforms
2. Lift, gamma, gain, saturation, curves per channel
3. LUT import from DaVinci Resolve
4. HDR-aware grading with paper-white
5. Grade volumes blended by location
6. Exposure-locked grading previews

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- LUT round-trip from Resolve within delta-E 1 on a colour chart (to build).
- Grading PASS-MS 0.2 ms or less.

## Evidence that proves it

- SDR and HDR side by side
- Colour chart check

## Where we are

- **Stock Godot 4.7.2:** AgX, ACES, Filmic, 3D LUT adjustment.
- **Ours:** `AaaGrade` (`addons/aaa_render/grade.gd`), used in the pool. See [COMMANDS.md](../COMMANDS.md).
- **Gap to 100:** Curves, LUT round trip, grade volumes, HDR output side by side, PASS-MS on a real GPU.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P8](P8-hdr-display-output.md)

Next steps, in order:

1. PASS-MS of `AaaGrade` on a real GPU (budget 0.2 ms)
2. Grade volumes blended by location
3. Curves, and a LUT round trip through Resolve measured on a colour chart
