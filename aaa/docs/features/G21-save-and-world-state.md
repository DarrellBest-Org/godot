# G21 Save and world state (added 2026-12-21)

**Rating: 50 / 100.** Goal: 100. Saving and restoring everything.

**Rating basis:** The `aaa_save` add-on: checksummed save files with backups, step-by-step migrations, world diffs by stable id and hooks for cloud copies, tested with 400 damaged files and hostile lengths. #291 and #354 add ten points for measured asynchronous saves, thumbnail access,
snapshot isolation and interruption tests. The benchmark uses a synthetic world. A real level remains unmeasured.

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

- Run `pytest -q -s tests/test_save.py tests/test_save_async.py`. Eighteen tests cover the blocking and
  worker paths, queued packed arrays, cancellation, callbacks during shutdown and interrupted writes.
  The synthetic 20 MiB files were byte-identical. The main-thread target is at most 2 ms and the load
  target is 1 s. The test harness allows double these limits.
- Godot 4.7.2 headless on an i9-14900K, 2026-12-29. Three Windows runs measured main-thread peaks
  of 171.960–177.628 ms for blocking saves and 0.241–0.255 ms for asynchronous saves. Loading took
  95.4–99.9 ms. On Ubuntu 24.04 under WSL2, the same figures were 186.107 ms, 0.291 ms and 98.2 ms.
  The worker still took 175–179 ms on Windows. Only the main-thread cost falls to a fraction of a millisecond.
- [First Windows run](../images/save-20mib.png). The upper panel shows the blocking save on a 176.888 ms
  scale. The lower panel shows asynchronous work on a 4 ms scale with a 0.248 ms peak. The dashed line marks 2 ms.
- Use a single writer per destination. The interruption tests cover writes before commit. A process or filesystem
  failure between backup renames can leave a partial rotation. See [#373](https://github.com/DarrellBest-Org/godot/issues/373).

## Where we are

- **Stock Godot 4.7.2:** Resources and ConfigFile.
- **Ours:** `AaaSaveFile`, `AaaSaveMigrations` and `AaaWorldState` (`addons/aaa_save`).
- **Gap to 100:** A real level saved and loaded within 1 s, resilient backup rotation, one cloud service, one game using it.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** none

Next steps, in order:

1. Save and load the pool level with the harness, timed (LOAD)
2. Test interruption between backup renames and coordinate writers across instances
3. One game using it
