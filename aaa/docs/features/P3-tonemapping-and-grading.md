# P3 Tonemapping and grading

**Rating: 60 / 100.** Goal: 100. Turning the HDR frame into a picture, and grading it.

**Rating basis:** Stock credit: AgX, ACES, Filmic and 3D LUTs are good. No in-editor grading. We have built nothing.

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
- **Ours:** Nothing.
- **Gap to 100:** Grading controls, volumes and HDR grading.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P8](P8-hdr-display-output.md)

Next steps, in order:

1. Curves and lift-gamma-gain compositor effect
