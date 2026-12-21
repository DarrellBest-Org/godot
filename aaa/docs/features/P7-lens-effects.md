# P7 Lens effects

**Rating: 43 / 100.** Goal: 100. Flares, streaks, chromatic aberration and grain.

**Rating basis:** No stock lens effects; our `AaaLens` streaks, aberration and grain (PR 16, merged) measured +0.15 ms on RTX 3080. Re-scored 40 to 43 on 2026-12-21 when its PRs merged (no longer counted at 70%); the remaining gaps keep the rest of the credit out.

## What 100 looks like

Physically based flares from the lens and light shape (Unreal convolution bloom, Call of Duty campaigns).

## Sub-features a 100 requires

1. Ghosts and halos
2. Anamorphic streaks
3. Chromatic aberration
4. Film grain
5. Convolution bloom with an aperture kernel
6. Lens dirt

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Total lens PASS-MS 0.3 ms or less at 1080p on RTX 3080 (today +0.15 ms).
- No full-frame streak line: brightest streak row 10/255 or less (harness check, as in PR 16).

## Evidence that proves it

- Sun-in-view frames before and after

## Where we are

- **Stock Godot 4.7.2:** Glow only.
- **Ours:** `AaaLens` (PR 16, merged).
- **Gap to 100:** Ghosts, halos, convolution bloom.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P3](P3-tonemapping-and-grading.md)

Next steps, in order:

1. Merge PR 16
2. Ghosts and halos
