# T9 Platforms

**Rating: 55 / 100.** Goal: 100. Where games run.

**Rating basis:** The platform runs on Linux and Windows (merged); no Steam Deck run.

## What 100 looks like

Windows, Linux, Steam Deck verified; macOS for tools.

## Sub-features a 100 requires

1. Windows and Linux
2. Steam Deck checks
3. HDR checks

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Pool at 800p LOW: GPU-MS 33 ms or less on Steam Deck (`--perf`).
- The platform test suite passes on Linux and Windows (pytest).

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
