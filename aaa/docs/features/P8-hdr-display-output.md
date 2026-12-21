# P8 HDR display output

**Rating: 30 / 100.** Goal: 100. Driving HDR10 displays.

**Rating basis:** Stock HDR output arrived in 4.7; nothing tested by us.

## What 100 looks like

HDR10 with paper-white and peak calibration and HDR UI (every current console AAA game).

## Sub-features a 100 requires

1. HDR10 output
2. Calibration screen
3. HDR-correct UI compositing
4. Grading in HDR (P3)
5. Fallback to SDR

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Verified on one HDR monitor on Windows and on Linux Wayland: peak nits measured within 10% of the setting (colorimeter or display OSD).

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
