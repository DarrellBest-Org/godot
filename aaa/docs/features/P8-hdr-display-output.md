# P8 HDR display output

**Rating: 35 / 100.** Goal: 100. Driving HDR10 displays.

## What 100 looks like

HDR10 with paper-white and peak calibration screens, HDR UI, as in every current console AAA game.

## Sub-features a 100 requires

- HDR10 output
- Calibration screen
- HDR-correct UI
- Grading in HDR

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Verified on one HDR monitor on Windows and Linux (Wayland)

## Evidence that proves it

- Photos of the HDR screen, calibration steps

## Where we are

- **Stock Godot 4.7.2:** [Godot 4.7](https://godotengine.org/releases/4.7/) added HDR output on Windows, macOS, iOS, visionOS and Linux Wayland.
- **Ours:** Not tested.
- **Gap to 100:** Testing, calibration, UI.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P3](P3-tonemapping-and-grading.md), [G23](G23-ui-framework.md)

Next steps, in order:

1. Test on an HDR display
