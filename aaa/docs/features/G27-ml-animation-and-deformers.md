# G27 ML animation and deformers (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Learned deformation and motion.

## What 100 looks like

Unreal's ML Deformer; learned locomotion in research and studio tools.

## Sub-features a 100 requires

- ML deformers for muscles and cloth
- Learned motion models

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Deformer matches the offline sim within tolerance

## Evidence that proves it

- Side by side

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** GDExtension.
- **Depends on:** [G10](G10-animation.md)

Next steps, in order:

1. Later
