# G12 Cloth and hair simulation

**Rating: 36 / 100.** Goal: 100. Moving fabric and hair.

**Rating basis:** `AaaHair` renders 72,000 strands with a Marschner fibre model that widens and thins them with distance. From the front, scalp hair is within 0.1 stops of Cycles. Hair moves (`AaaHairMotion`): about 200 guides on the graphics card, wind, contact with skin and clothes, still when far away. So do clothes that `sew.py` made (`AaaClothMotion`): a net of about a thousand points. The cost of both on a real graphics card is unmeasured, and cloth does not touch itself or other clothes in motion, but for the two sides of a slit, which stay in their order. A T-shirt and a knee-length coat were tried.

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

- Long hair on a running, turning character: 0 guide points in the body over 60 s (`tests/test_hair_motion.py` counts them on a ball; on a body by hand so far).
- Coat on a running character: 0 body penetrations over 60 s (harness count, to build).
- Cloth PASS-MS 1 ms or less for 4 characters.

## Evidence that proves it

- Cloth video

## Where we are

- **Stock Godot 4.7.2:** SoftBody3D.
- **Ours:** `AaaHair`, `hair.gdshader`, `cloth.gdshader` (`addons/aaa_character`): the look. `AaaHairMotion`: hair in motion. Over 60 s of running and turning at 30 frames a second, 0 (bun) to 0.003 % (ringlets) of the guide points of six styles on the woman were in the body, and 0.018 % (long) and 0.046 % (locs) on the man, at most 11 mm deep. `blender/character/sew.py` simulates cloth when a garment is made (see [COMMANDS](../COMMANDS.md#clothes-from-flat-patterns-sewpy)), and `AaaClothMotion` moves it in the game. Hands and forearms push it. `garments/coat.json` is a tailored wool coat with lapels, lining, vent and buttons, that hangs from the hips. Its fronts keep their order: walking, one got at most 1.2 mm into the other, and 7.2 mm at the vent. Deep in a crouch its tail still cuts up to 16 mm into the lower leg. It takes 4.9 ms (woman) and 5.2 ms (man) of an RTX 3090 each frame, far from the 1 ms for four. Over 60 s of running and turning made by hand from a few joint angles, none of its points was in the woman's or the man's body or suit. In recorded human movement (25.6 s each of standing, walking, running, turning and crouching) up to 5 in 100,000 were, at most 2.5 mm deep, and in the run a few were in a hand, at most 10 mm deep.
- **Gap to 100:** Cloth that touches itself anywhere but at a slit; trousers; the cost of a coat; the last hair and cloth points in the body; hair that shades itself anew as it moves (now an estimate); the cost of hair and cloth motion on real hardware.

## How it gets built

- **Engine or add-on:** Engine C++ or GDExtension.
- **Depends on:** [G13](G13-physics.md)

Next steps, in order:

1. Time hair and cloth motion on a real graphics card, and get the last guide points out of the body
2. Hair shape beside Cycles: SSIM is 0.64 on the scalp
3. Cloth that touches itself: the fronts of the coat
