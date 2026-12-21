# T4 Lighting A/B

**Rating: 47 / 100.** Goal: 100. Seeing what each lighting feature adds and costs.

**Rating basis:** Our sky-only vs baked A/B (PR 24, merged) covers one feature. Re-scored 45 to 47 on 2026-12-21 when its PRs merged (no longer counted at 70%); the remaining gaps keep the rest of the credit out.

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

- A/B sheet

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Sky-only vs baked (PR 24, merged).
- **Gap to 100:** Coverage.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Merge PR 24
