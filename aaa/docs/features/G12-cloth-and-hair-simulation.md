# G12 Cloth and hair simulation

**Rating: 10 / 100.** Goal: 100. Moving fabric and hair.

**Rating basis:** Strands and fabric are drawn, not moved in the merged feature: `AaaHair` uses a Marschner fibre model that widens and thins them with distance. Earlier front scalp renders were within 0.1 stops of Cycles. Merged [#431](https://github.com/DarrellBest-Org/godot/pull/431) adds up to 100,000 strands, quarter-density default and opt-in full quality for close-ups. No runtime strand/cloth simulation is merged; rating unchanged.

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
- **Ours:** `AaaHair`, `hair.gdshader`, `cloth.gdshader` (`addons/aaa_character`): the look only. `blender/character/sew.py` simulates cloth when a garment is made (see [COMMANDS](../COMMANDS.md#clothes-from-flat-patterns-sewpy)), not in the game; it merged with [#435](https://github.com/DarrellBest-Org/godot/pull/435).
- **In review (not merged):** [#436](https://github.com/DarrellBest-Org/godot/pull/436) guide-hair motion, and the stacked draft [#437](https://github.com/DarrellBest-Org/godot/pull/437) for cloth motion, with draft [#451](https://github.com/DarrellBest-Org/godot/pull/451) adding a moving coat on top.
- **Gap to 100:** Runtime strand and cloth simulation, collision, wind and actual distance LOD/crowd cost ([#432](https://github.com/DarrellBest-Org/godot/issues/432), [#433](https://github.com/DarrellBest-Org/godot/issues/433)).

## How it gets built

- **Engine or add-on:** Engine C++ or GDExtension.
- **Depends on:** [G13](G13-physics.md)

Next steps, in order:

1. Resolve the remaining hair runtime budget gates; then verify drafted strand motion on the GPU (guide hairs, wind, head movement).
2. Hair shape beside Cycles: SSIM is 0.64 on the scalp
3. Cloth, after G13
