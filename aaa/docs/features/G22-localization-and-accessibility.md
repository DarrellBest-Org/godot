# G22 Localization and accessibility (added 2026-12-21)

**Rating: 47 / 100.** Goal: 100. Every language and every player.

**Rating basis:** TranslationServer, text layout and AccessKit earned 45. The UI audit detects clipped labels
under pseudo-localization and missing accessible names in the test menus (PR #286, issue #371). These
checks raise the rating to 47. A screen reader walkthrough of real menus is still needed.

## What 100 looks like

The Last of Us Part II's 60+ accessibility options; full localization pipelines.

## Sub-features a 100 requires

1. String tables and pseudo-localization
2. Subtitles with speaker names
3. Screen reader
4. Remapping and colour-blind modes

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Pseudo-loc pass: 0 overflowing labels (harness screenshot check, to build).
- Every UI screen reachable by screen reader (pytest).

## Evidence that proves it

- Screenshots

## Where we are

- **Stock Godot 4.7.2:** TranslationServer, text server, AccessKit screen reader.
- **Ours:** `aaa ui-audit res://menu.tscn` expands labels and checks accessible names. Run
  `python -m pytest -s tests/test_ui_audit.py` from `aaa` to reproduce the seeded cases.
- **Gap to 100:** Subtitles, options, coverage of real screens and checks with assistive technology.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G23](G23-ui-framework.md)

Next steps, in order:

1. Subtitle system
