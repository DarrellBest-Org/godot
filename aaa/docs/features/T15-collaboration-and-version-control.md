# T15 Collaboration and version control (added 2026-12-21)

**Rating: 35 / 100.** Goal: 100. Many people and agents editing one project.

**Rating basis:** Text scenes in Git and issue-based coordination earned 30. Reviewable changes and three-way
merges for text scenes raise this to 35 (PR #285, issue #372). In the grove fixture, two changes account for
313 lines of raw diff. Separate objects, locking and isolated editing still need proof.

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

- Run `python -m pytest -s tests/test_scene_diff.py` from `aaa`. The tests merge independent edits to
  the pool scene, report conflicts on the same property and load the merged fixtures in Godot.

## Where we are

- **Stock Godot 4.7.2:** Text scenes.
- **Ours:** GitHub Issues for ownership, review history and evidence. Use `aaa scene diff A B` to review
  node and resource changes and `aaa scene merge BASE OURS THEIRS --out RESULT` to combine edits.
- **Gap to 100:** Binary scenes, one file per object, locking and isolated editing.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [G6](G6-large-worlds-and-streaming.md)

Next steps, in order:

1. Stable resource ids
