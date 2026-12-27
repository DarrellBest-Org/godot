# G23 UI framework (added 2026-12-21)

**Rating: 57 / 100.** Goal: 100. Menus and HUD.

**Rating basis:** Stock controls, themes and focus navigation earned 55. A repeatable navigation test adds
two points (PR #286, issue #371). It reached all 40 interactive controls on a 50-control screen, caught
seeded focus traps and verified popup focus restoration. The game UI frame budget remains unmeasured.

## What 100 looks like

Unreal's CommonUI with controller navigation and data binding.

## Sub-features a 100 requires

1. Controller navigation
2. Data binding
3. Themes
4. UI performance budget

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Every screen navigable by pad (harness `bindings` test).
- UI CPU-MS 1 ms or less.

## Evidence that proves it

- Navigation video

## Where we are

- **Stock Godot 4.7.2:** Control nodes, themes, focus navigation.
- **Ours:** `aaa ui-audit` walks focus with directional input and writes a focus map. See
  `tests/test_ui_audit.py` for the clean, faulty and 50-control menus.
- **Gap to 100:** Shared conventions, data binding, tests across actual menus and the 1 ms frame budget.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** none

Next steps, in order:

1. Exercise pad navigation across real menus and record the walkthrough.
