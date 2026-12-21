# G23 UI framework (added 2026-12-21)

**Rating: 60 / 100.** Goal: 100. Menus and HUD.

## What 100 looks like

Unreal's CommonUI with controller navigation and data binding.

## Sub-features a 100 requires

- Controller navigation
- Data binding
- Themes
- Performance

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Every screen navigable by pad

## Evidence that proves it

- Navigation video

## Where we are

- **Stock Godot 4.7.2:** Control nodes, themes, focus navigation.
- **Ours:** Nothing.
- **Gap to 100:** Framework conventions.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** none

Next steps, in order:

1. Pad navigation test in the harness
