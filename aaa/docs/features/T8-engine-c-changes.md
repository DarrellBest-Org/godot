# T8 Engine (C++) changes

**Rating: 10 / 100.** Goal: 100. Patches on `aaa/4.7` where stock Godot cannot do the job.

**Rating basis:** The branch exists and is approved; first patch merged on `aaa/4.7` (PR #37, ProbeGIVolume) with doctests; no GPU-verified engine patch yet.

## What 100 looks like

Every AAA studio carries engine changes.

## Sub-features a 100 requires

1. Script-bound lightmap bake
2. Oblique near plane
3. Froxel fog resolution
4. Upstream what is general

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Each patch has a failing-then-passing test and a before and after picture (PR checklist).
- The engine builds on all 3 platforms after each patch (T7).

## Evidence that proves it

- PRs with pictures

## Where we are

- **Stock Godot 4.7.2:** n/a.
- **Ours:** Branch exists; no patch yet.
- **Gap to 100:** First patches.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [T7](T7-engine-builds-and-releases.md)

Next steps, in order:

1. Script-bound bake
