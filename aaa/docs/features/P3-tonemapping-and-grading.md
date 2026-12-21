# P3 Tonemapping and grading

**Rating: 66 / 100.** Goal: 100. Turning the HDR frame into a picture, and grading it.

## What 100 looks like

ACES and AgX pipelines with in-editor grading (lift, gamma, gain, curves, LUTs) and HDR-aware grading, as in Unreal's post volumes and DaVinci-graded cinematics.

## Sub-features a 100 requires

- AgX and ACES
- In-editor grading controls with curves
- LUT export from DaVinci Resolve
- HDR-aware grading

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- The same grade looks matched in SDR and HDR
- Grading costs under 0.2 ms

## Evidence that proves it

- SDR and HDR side by side

## Where we are

- **Stock Godot 4.7.2:** AgX, ACES, Filmic, 3D LUT adjustment.
- **Ours:** Nothing.
- **Gap to 100:** Grading controls and HDR grading.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P8](P8-hdr-display-output.md)

Next steps, in order:

1. Curves and lift-gamma-gain compositor effect
