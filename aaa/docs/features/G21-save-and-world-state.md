# G21 Save and world state (added 2026-12-21)

**Rating: 25 / 100.** Goal: 100. Saving and restoring everything.

## What 100 looks like

Versioned saves with migrations and cloud sync in every AAA game.

## Sub-features a 100 requires

- Versioned save format
- Migrations
- World-state diffing
- Cloud save hooks

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Save and load a full level in under 1 s

## Evidence that proves it

- Round-trip test

## Where we are

- **Stock Godot 4.7.2:** Resources and ConfigFile.
- **Ours:** Nothing.
- **Gap to 100:** A framework.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** none

Next steps, in order:

1. Save add-on
