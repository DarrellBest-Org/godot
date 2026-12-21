# T9 Platforms

**Rating: 55 / 100.** Goal: 100. Where games run.

## What 100 looks like

Windows, Linux, Steam Deck verified; macOS for tools.

## Sub-features a 100 requires

- Windows and Linux
- Steam Deck checks
- HDR checks

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Pool runs at 30 fps on Steam Deck

## Evidence that proves it

- Deck capture

## Where we are

- **Stock Godot 4.7.2:** Windows, Linux, macOS.
- **Ours:** Platform runs on Linux and Windows (PR 7, merged).
- **Gap to 100:** Deck.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Deck run
