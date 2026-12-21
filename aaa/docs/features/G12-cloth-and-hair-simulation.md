# G12 Cloth and hair simulation

**Rating: 8 / 100.** Goal: 100. Moving fabric and hair.

**Rating basis:** Stock SoftBody3D only. Nothing built.

## What 100 looks like

Chaos Cloth (production-ready in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available)) and strand hair simulation.

## Sub-features a 100 requires

1. GPU cloth with self-collision
2. Strand hair with collision
3. Wind interaction
4. LOD

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Coat on a running character: 0 body penetrations over 60 s (harness count, to build).
- Cloth PASS-MS 1 ms or less for 4 characters.

## Evidence that proves it

- Cloth video

## Where we are

- **Stock Godot 4.7.2:** SoftBody3D.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Engine C++ or GDExtension.
- **Depends on:** [G13](G13-physics.md)

Next steps, in order:

1. After G13
