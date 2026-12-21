# G21 Save and world state (added 2026-12-21)

**Rating: 20 / 100.** Goal: 100. Saving and restoring everything.

**Rating basis:** Stock resources and ConfigFile only; no framework. Nothing built.

## What 100 looks like

Versioned saves with migrations and cloud sync in every AAA game.

## Sub-features a 100 requires

1. Versioned save format
2. Migrations with tests
3. World-state diffing
4. Cloud save hooks

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Save and load a full level in 1 s or less (LOAD).
- Every format version loads after migration (pytest).

## Evidence that proves it

- Round-trip test report

## Where we are

- **Stock Godot 4.7.2:** Resources and ConfigFile.
- **Ours:** Nothing.
- **Gap to 100:** A framework.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** none

Next steps, in order:

1. Save add-on
