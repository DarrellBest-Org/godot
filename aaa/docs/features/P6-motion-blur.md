# P6 Motion blur

**Rating: 35 / 100.** Goal: 100. Blur from camera and object motion.

## What 100 looks like

Per-object motion blur correct under upscalers, as in Unreal and Call of Duty.

## Sub-features a 100 requires

- Per-object and camera blur
- Correct under DLSS and FSR
- Quality presets

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- No ghosting at screen edges
- Under 0.5 ms at 1440p

## Evidence that proves it

- Pan video before and after

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** CONA's `MotionBlurEffect` (not in the fork).
- **Gap to 100:** A game-agnostic version.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P2](P2-upscaling-and-frame-generation.md)

Next steps, in order:

1. Port CONA's effect to `addons/aaa_render`
