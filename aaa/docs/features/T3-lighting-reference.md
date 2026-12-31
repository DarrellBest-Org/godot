# T3 Lighting reference

**Rating: 67 / 100.** Goal: 100. Path-traced ground truth for the game's light.

**Rating basis:** Our `aaa reference` with Cycles (merged) plus fixes (PRs 18, 20, merged). It needs Blender; there is no in-engine tracer. Re-scored 65 to 67 on 2026-12-21 when its PRs merged (no longer counted at 70%); the remaining gaps keep the rest of the credit out.

## What 100 looks like

Unreal's built-in path tracer as reference.

## Sub-features a 100 requires

1. In-engine path tracer
2. Gap per region in stops
3. Clay and full material modes

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 100% of reference views report STOPS with `equal_exposure_stops` (`aaa reference`).
- Reference run 15 min or less per view on Thor.

## Evidence that proves it

- Evidence sheets

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** `aaa reference` with Cycles (merged); fixes (PRs 18, 20, merged). Each receipt
  also has the stops per region at equal exposure and a pass, fail or unavailable result against R2's 0.5 stop limit
  (#469), checked on synthetic frames; no scene has been measured with it yet.
- **Gap to 100:** In-engine tracer (R19).

## How it gets built

- **Engine or add-on:** Tools; in-engine needs R19.
- **Depends on:** [R19](R19-real-time-path-tracing.md)

Next steps, in order:

1. Merge PRs 18, 20
