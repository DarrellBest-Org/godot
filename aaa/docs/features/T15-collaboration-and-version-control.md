# T15 Collaboration and version control (added 2026-12-21)

**Rating: 35 / 100.** Goal: 100. Many people and agents editing one project.

**Rating basis:** Text scenes in Git and issue-based coordination earned 30. Reviewable changes and three-way
merges for text scenes raise this to 35 (PR #285, issue #372). In the grove fixture, two changes account for
313 lines of raw diff. A small level split into one scene per object now shows two parallel edits merging in git
with no conflicts (issue #504). That proves the convention on three objects and adds no new capability, so the
rating stays at 35. Locking and isolated editing still need proof.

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
- Run `python -m pytest tests/test_split_level.py` from `aaa`. Two clones edit different objects of one level at the
  same time through `aaa scene edit`'s service call, git merges both branches with 0 conflicts, and Godot loads the
  level with both edits. The control has both clones edit the same lamp: git reports a conflict in that lamp's file only.
  Two objects added in parallel conflict in the level file, and the scene merge combines them for Godot to load.

## Where we are

- **Stock Godot 4.7.2:** Text scenes.
- **Ours:** GitHub Issues for ownership, review history and evidence. Use `aaa scene diff A B` to review
  node and resource changes and `aaa scene merge BASE OURS THEIRS --out RESULT` to combine edits.
  [One scene per object](../COMMANDS.md#one-scene-per-object) keeps edits to different objects in different files.
- **Gap to 100:** Binary scenes, splitting the existing levels into one file per object, adding objects in parallel
  without a manual `aaa scene merge`, locking and isolated editing.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [G6](G6-large-worlds-and-streaming.md)

Next steps, in order:

1. Stable resource ids
