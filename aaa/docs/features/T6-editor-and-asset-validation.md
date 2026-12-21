# T6 Editor and asset validation

**Rating: 55 / 100.** Goal: 100. Catching broken assets before they ship.

## What 100 looks like

Unreal's Data Validation and asset audit tools.

## Sub-features a 100 requires

- Missing resources
- Oversize textures
- Unused files
- Meshes without LODs
- Material ranges

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Validator runs in the gate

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

1. Unused-file and no-LOD checks
