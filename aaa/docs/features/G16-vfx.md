# G16 VFX

**Rating: 40 / 100.** Goal: 100. Particles and effects.

**Rating basis:** Stock credit: GPU particles with collision, attractors and trails. No graph authoring or fluids. We have built nothing.

## What 100 looks like

Niagara with GPU simulation and data interfaces; EmberGen-style fluid flipbooks.

## Sub-features a 100 requires

1. Graph-based GPU simulation
2. Flipbook tools
3. Ribbons, meshes, lights from particles
4. Depth-buffer collision
5. Sorting and lighting

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 100,000 GPU particles at PASS-MS 1 ms or less at 1440p.

## Evidence that proves it

- Effect sheet video

## Where we are

- **Stock Godot 4.7.2:** GPUParticles3D with collision, attractors, trails; [Godot 4.7](https://godotengine.org/releases/4.7/) added 3D particle scale and rotation controls.
- **Ours:** Nothing.
- **Gap to 100:** Graph authoring and fluids.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R22](R22-volumetric-effects.md)

Next steps, in order:

1. Fire and smoke flipbook pipeline
