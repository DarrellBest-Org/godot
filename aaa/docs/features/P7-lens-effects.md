# P7 Lens effects

**Rating: 45 / 100.** Goal: 100. Flares, streaks, chromatic aberration and grain.

## What 100 looks like

Physically based flares from lens and light shape, as in Unreal's convolution bloom and the Call of Duty campaign.

## Sub-features a 100 requires

- Ghosts and halos
- Anamorphic streaks
- Chromatic aberration
- Film grain
- Convolution bloom

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Under 0.3 ms total at 1080p on RTX 3080 (today +0.15 ms)

## Evidence that proves it

- Sun-in-view frames before and after

## Where we are

- **Stock Godot 4.7.2:** None (glow only).
- **Ours:** Fork `AaaLens` (PR 16, open); CONA's `LensFlareEffect`.
- **Gap to 100:** Ghosts, halos, convolution bloom in the fork.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P3](P3-tonemapping-and-grading.md)

Next steps, in order:

1. Merge PR 16
2. Ghosts and halos
