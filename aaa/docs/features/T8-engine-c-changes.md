# T8 Engine (C++) changes

**Rating: 3 / 100.** Goal: 100. Patches on `aaa/4.7` where stock Godot cannot do the job.

## What 100 looks like

Every AAA studio carries engine changes.

## Sub-features a 100 requires

- Script-bound lightmap bake
- Oblique near plane
- Froxel fog resolution
- Upstream what is general

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Each patch has a test and a before/after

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
