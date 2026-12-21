# G22 Localization and accessibility (added 2026-12-21)

**Rating: 50 / 100.** Goal: 100. Every language and every player.

## What 100 looks like

The Last of Us Part II's 60+ accessibility options; full localization pipelines.

## Sub-features a 100 requires

- String tables and pseudo-localization
- Subtitles with speaker names
- Screen reader
- Remapping, colour-blind modes

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Pseudo-loc pass with no overflow

## Evidence that proves it

- Screenshots

## Where we are

- **Stock Godot 4.7.2:** TranslationServer, text server, AccessKit screen reader.
- **Ours:** Nothing.
- **Gap to 100:** Subtitle and options framework.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G23](G23-ui-framework.md)

Next steps, in order:

1. Subtitle system
