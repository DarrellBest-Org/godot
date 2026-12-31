# G12 Cloth and hair simulation

**Rating: 10 / 100.** Goal: 100. Moving fabric and hair.

**Rating basis:** Strands and fabric are drawn, not moved: `AaaHair` renders 72,000 strands with a Marschner fibre model that widens and thins them with distance. From the front, scalp hair is within 0.1 stops of Cycles. No simulation yet.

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
- **Ours:** `AaaHair`, `hair.gdshader`, `cloth.gdshader` (`addons/aaa_character`): the look only. `blender/character/sew.py` simulates cloth when a garment is made (see [COMMANDS](../COMMANDS.md#clothes-from-flat-patterns-sewpy)), not in the game.
- **Gap to 100:** All motion: strand and cloth simulation, collision, wind.

## How it gets built

- **Engine or add-on:** Engine C++ or GDExtension.
- **Depends on:** [G13](G13-physics.md)

Next steps, in order:

1. Strand motion on the GPU: guide hairs, wind, head movement
2. Hair shape beside Cycles: SSIM is 0.64 on the scalp
3. Cloth, after G13
