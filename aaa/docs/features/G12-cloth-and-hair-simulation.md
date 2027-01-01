# G12 Cloth and hair simulation

**Rating: 24 / 100.** Goal: 100. Moving fabric and hair.

**Rating basis:** Fabric is drawn, not moved; hair is drawn and, with [#436](https://github.com/DarrellBest-Org/godot/pull/436), moved. `AaaHair` uses a Marschner fibre model that widens and thins strands with distance. Earlier front scalp renders were within 0.1 stops of Cycles. Merged [#431](https://github.com/DarrellBest-Org/godot/pull/431) adds up to 100,000 strands, quarter-density default and opt-in full quality for close-ups. Hair moves (`AaaHairMotion`): about 200 guides on the graphics card, wind, contact with skin and clothes, still when far away. Farther away it is drawn with fewer strands and points, and moves in every second or third frame. In a crowd it is still dear: 50 people with moving hair take 23.9 ms a frame on an RTX 3090 at 1440p, 19.5 ms without hair. No runtime cloth simulation is merged.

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

- Long hair on a running, turning character: 0 guide points in the body over 60 s (`hair_count.gd` records a body, `hair_count.py` counts: every loose guide point in every frame against the full skin of head, ears, neck and trunk, nothing left out). For eight hairstyles with loose hair, on a woman and a man, 28,299,600 points (a ninth, the bun, has none): 0 in neck and trunk, 0 in the head.
- Coat on a running character: 0 body penetrations over 60 s (harness count, to build).
- Cloth PASS-MS 1 ms or less for 4 characters.

## Evidence that proves it

- Cloth video

## Where we are

- **Stock Godot 4.7.2:** SoftBody3D.
- **Ours:** `AaaHair`, `hair.gdshader`, `cloth.gdshader` (`addons/aaa_character`): the look. `blender/character/sew.py` simulates cloth when a garment is made (see [COMMANDS](../COMMANDS.md#clothes-from-flat-patterns-sewpy)), not in the game; it merged with [#435](https://github.com/DarrellBest-Org/godot/pull/435). `AaaHairMotion`: hair in motion. Over 60 s of running and turning at 30 frames a second, 0 of 28,299,600 loose guide points of eight styles were in the body and 0 in the head, ears included. An earlier count here (70 points, at most 1.7 mm) left out points that were inside the head as combed. That counts guides. The strands drawn between them went into clothes: of the strand points near the woman's T-shirt over 2.5 s of walking, 8.4 % were inside it. Each guide now tells its strands where the cloth is, which leaves 0.4 %.
- **In review (not merged):** draft [#437](https://github.com/DarrellBest-Org/godot/pull/437) for cloth motion, with draft [#451](https://github.com/DarrellBest-Org/godot/pull/451) adding a moving coat on top.
- **Gap to 100:** Runtime cloth simulation; the crowd cost of hair ([#433](https://github.com/DarrellBest-Org/godot/issues/433)); hair that shades itself anew as it moves (now an estimate).

## How it gets built

- **Engine or add-on:** Engine C++ or GDExtension.
- **Depends on:** [G13](G13-physics.md)

Next steps, in order:

1. Resolve the remaining hair budget gates in crowds
2. Hair shape beside Cycles: SSIM is 0.64 on the scalp
3. Cloth, after G13
