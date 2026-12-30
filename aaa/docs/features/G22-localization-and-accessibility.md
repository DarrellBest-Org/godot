# G22 Localization and accessibility (added 2026-12-21)

**Rating: 51 / 100.** Goal: 100. Every language and every player.

**Rating basis:** TranslationServer, text layout and AccessKit earned 45. The UI audit detects clipped labels
under pseudo-localization and missing accessible names in the test menus (PR #286, issue #371). These
checks raised the rating to 47. Timed subtitles, directional sound captions and layout checks
add four points (#371). A screen reader walkthrough of real menus is still needed.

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

- Target 0.1 ms per update with four rows on a 2,000-cue track and no idle processing.
- Pseudo-loc pass: 0 overflowing labels (harness screenshot check, to build).
- Every UI screen reachable by screen reader (pytest).

## Evidence that proves it

- From `aaa/`, run `pytest -q tests/test_subtitles.py` with `AAA_KEEP_PICTURES` set to an
  output directory. Check four visible rows and wrapping in both sizes at
  [720p small](../images/subtitles_1280x720_small.png), [720p large](../images/subtitles_1280x720_large.png),
  [800p small](../images/subtitles_1280x800_small.png) and [800p large](../images/subtitles_1280x800_large.png).
  Inspect Arabic, Hebrew and English together at [720p](../images/subtitles_1280x720_rtl.png) and
  [800p](../images/subtitles_1280x800_rtl.png).
  Measure median and p95 for steady cues, live arrows and transitions separately.

## Where we are

- **Stock Godot 4.7.2:** TranslationServer, text server, AccessKit screen reader.
- **Ours:** `aaa ui-audit res://menu.tscn` expands labels and checks accessible names. Run
  `python -m pytest -s tests/test_ui_audit.py` from `aaa` to reproduce the seeded cases.
- **Gap to 100:** Caption transitions under load, options, coverage of real screens and checks with assistive technology.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G23](G23-ui-framework.md)

Next steps, in order:

1. Profile caption transitions on reference devices and verify the screen reader workflow.
