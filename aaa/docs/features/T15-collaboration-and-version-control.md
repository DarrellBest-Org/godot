# T15 Collaboration and version control (added 2026-12-21)

**Rating: 30 / 100.** Goal: 100. Many people and agents editing one project.

**Rating basis:** Text scenes in git plus issue-based coordination. Scene diffs and locking remain open.

## What 100 looks like

Unreal's one-file-per-actor and [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available)'s experimental Sandboxes; Perforce at most studios.

## Sub-features a 100 requires

1. One file per object
2. Reviewable scene diffs
3. Locking
4. Sandboxes

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Two agents edit one level in parallel with 0 merge conflicts (pytest on one-file-per-object scenes).

## Evidence that proves it

- Merge test

## Where we are

- **Stock Godot 4.7.2:** Text scenes.
- **Ours:** GitHub Issues for ownership, review history and evidence.
- **Gap to 100:** Scene diffs and locking.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [G6](G6-large-worlds-and-streaming.md)

Next steps, in order:

1. Stable resource ids
