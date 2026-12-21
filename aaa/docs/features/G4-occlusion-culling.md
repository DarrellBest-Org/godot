# G4 Occlusion culling

**Rating: 40 / 100.** Goal: 100. Not drawing what walls hide.

**Rating basis:** Stock credit: baked CPU occluders work for static scenes. Nothing for destruction or GPU. We have built nothing.

## What 100 looks like

GPU occlusion with hierarchical depth and no bake (Unreal, Frostbite, Assassin's Creed).

## Sub-features a 100 requires

1. Two-phase Hi-Z occlusion in compute
2. No bake step
3. Works when buildings break
4. Occlusion for shadows and lights
5. Debug views

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- City street view draws 30% or fewer of in-range objects (COUNT).
- Culling PASS-MS 0.5 ms or less.

## Evidence that proves it

- Culling debug view
- Draw count table

## Where we are

- **Stock Godot 4.7.2:** CPU occluders baked with Embree.
- **Ours:** Nothing.
- **Gap to 100:** GPU culling.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R1](R1-core-renderer.md)

Next steps, in order:

1. Hi-Z culling with R1
