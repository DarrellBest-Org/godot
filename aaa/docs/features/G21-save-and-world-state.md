# G21 Save and world state (added 2026-12-21)

**Rating: 40 / 100.** Goal: 100. Saving and restoring everything.

**Rating basis:** The `aaa_save` add-on: checksummed save files with backups, step-by-step migrations, world diffs by stable id and hooks for cloud copies, tested with 400 damaged files and hostile lengths. No game uses it yet, and no real level has been timed.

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
- **Ours:** `AaaSaveFile`, `AaaSaveMigrations` and `AaaWorldState` (`addons/aaa_save`).
- **Gap to 100:** A real level saved and loaded within 1 s, saving off the main thread, thumbnails, one cloud service, one game using it.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** none

Next steps, in order:

1. Save and load the pool level with the harness, timed (LOAD)
2. Saving on a worker thread, with thumbnails
3. One game using it
