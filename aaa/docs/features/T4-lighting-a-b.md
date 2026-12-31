# T4 Lighting A/B

**Rating: 55 / 100.** Goal: 100. Seeing what each lighting feature adds and costs.

**Rating basis:** Our sky-only vs baked A/B (PR 24, merged) covered one feature. Re-scored 45 to 47 on 2026-12-21 when its PRs merged (no longer counted at 70%). 47 to 55 with `aaa lighting-ab` (issue #477): one command makes the sheet, and 10 of the 19 lighting features in its manifest have a switch that puts the scene back exactly. No cost has been measured on a graphics card yet, and nine features have no switch.

## What 100 looks like

Per-feature toggles with cost readouts in profiling tools.

## Sub-features a 100 requires

1. A/B for every lighting feature
2. Cost beside each

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- One command produces an A/B sheet for 100% of lighting features, with PASS-MS beside each (pytest).

## Evidence that proves it

- A/B sheet: `aaa lighting-ab` (see [COMMANDS](../COMMANDS.md#lighting-ab)); `tests/test_lighting_ab.py` makes one of a
  small baked room

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Sky-only vs baked (PR 24, merged). `aaa lighting-ab`: each feature on and off at one held exposure, with
  PASS-MS from checked native receipts, or "unavailable" and why.
- **Gap to 100:** A switch for contact shadows, planar reflections, ray tracing, sun shafts, sky light, subsurface
  scattering, light profiles, many lights and path tracing; a sheet with costs from the reference GPU.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Make the pool's sheet on the reference GPU, with costs
2. Switches for the nine features that have none
