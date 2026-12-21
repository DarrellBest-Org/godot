# T15 Collaboration and version control (added 2026-12-21)

**Rating: 30 / 100.** Goal: 100. Many people and agents editing one project.

## What 100 looks like

Unreal's one-file-per-actor and [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available)'s experimental Sandboxes; Perforce at most studios.

## Sub-features a 100 requires

- One file per object
- Reviewable scene diffs
- Locking
- Sandboxes

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Two agents edit one level without a conflict

## Evidence that proves it

- Merge test

## Where we are

- **Stock Godot 4.7.2:** Text scenes.
- **Ours:** `BOARD.md` claims.
- **Gap to 100:** Scene diffs and locking.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [G6](G6-large-worlds-and-streaming.md)

Next steps, in order:

1. Stable resource ids
