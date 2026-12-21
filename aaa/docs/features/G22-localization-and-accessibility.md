# G22 Localization and accessibility (added 2026-12-21)

**Rating: 45 / 100.** Goal: 100. Every language and every player.

**Rating basis:** Stock credit: TranslationServer, text server and an AccessKit screen reader. No subtitle or options framework. We have built nothing.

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
- **Ours:** Nothing.
- **Gap to 100:** Subtitles and options.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G23](G23-ui-framework.md)

Next steps, in order:

1. Subtitle system
