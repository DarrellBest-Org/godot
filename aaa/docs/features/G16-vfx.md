# G16 VFX

**Rating: 42 / 100.** Goal: 100. Particles and effects.

## What 100 looks like

Niagara in Unreal with GPU simulation and data interfaces; EmberGen-style fluid flipbooks.

## Sub-features a 100 requires

- Graph-based GPU simulation
- Flipbook tools
- Ribbons, meshes, lights from particles
- Collision with the depth buffer

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 100,000 GPU particles under 1 ms at 1440p

## Evidence that proves it

- Effect sheet video

## Where we are

- **Stock Godot 4.7.2:** GPU particles with collision, attractors, trails; 4.7 added scale and rotation controls.
- **Ours:** Nothing.
- **Gap to 100:** Graph authoring and fluids.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R22](R22-volumetric-effects.md)

Next steps, in order:

1. Fire and smoke flipbook pipeline
