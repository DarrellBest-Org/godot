# T6 Editor and asset validation

**Rating: 62 / 100.** Goal: 100. Catching broken assets before they ship.

**Rating basis:** Our `aaa validate` (merged) checks missing resources and oversize textures; meshes without
LODs (#51), unused assets (#54) and material ranges for scene and resource materials (#55), all warnings, are in
review: every sub-feature has a first check.

## What 100 looks like

Unreal's Data Validation and asset audit tools.

## Sub-features a 100 requires

1. Missing resources
2. Oversize textures
3. Unused files
4. Meshes without LODs
5. Material ranges

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- `aaa validate` runs in the gate with 0 errors on master (pytest).
- Seeded defects of each kind are caught (100% of the seeded set).

## Evidence that proves it

- Report

## Where we are

- **Stock Godot 4.7.2:** Import pipeline.
- **Ours:** `aaa validate` (merged).
- **Gap to 100:** More checks.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** none

Next steps, in order:

1. Material ranges in textures too (albedo maps' brightness), and in our own shaders' parameters
2. Validate on save in the editor (an add-on), as Unreal's Data Validation does
