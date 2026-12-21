# G27 ML animation and deformers (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Learned deformation and motion.

**Rating basis:** Nothing in stock Godot or ours.

## What 100 looks like

Unreal's ML Deformer; learned locomotion in studio tools.

## Sub-features a 100 requires

1. ML deformers trained on offline muscle and cloth sims
2. Training pipeline from DCC sims
3. Learned motion models (locomotion priors)
4. Runtime inference on GPU or CPU with a budget
5. Fallback to linear skinning

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Deformer vertex error 2 mm or less vs the offline sim (pytest).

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
