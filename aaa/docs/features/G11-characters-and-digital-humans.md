# G11 Characters and digital humans

**Rating: 43 / 100.** Goal: 100. Believable people.

**Rating basis:** Two kinds of head from one repeatable pipeline. One is built from a CC BY scan: skin (R12), refracting eyes, strand hair, beard, brows and lashes, knit cloth. The face scores SSIM 0.91 against a path-traced render of the same head under the same light. It blinks, looks around, smiles and opens its mouth (55 expressions, checked beside the path tracer), and its skin wrinkles where an expression squeezes it. The open mouth shows a tongue, gums and enamel, lit through the lips as the path tracer lights them. The others are made up from a small JSON file (bones, age, skin tone, freckles, hair, beard, eyes) and need no credit: seven examples aged 22 to 68. Four of them, beside the path tracer: SSIM 0.93 to 0.97 on cheek and nose, 0.83 to 0.93 over the frame, where hair is the weak part (grey hairs stand out too much, long hair lacks its rim light, red brows come out brown). Measured beside five portrait photos, their cheeks now vary at 0.1 to 1.6 mm nearly as much as real ones do (light 1.1 to 2.4 %, red 0.9 to 2.0 %; photos 1.0 to 3.4 % and 1.0 to 2.4 %); nose, ears, sockets and lips have their own colour. Judged at arm's length in sun, shade and by flashlight, from the front, side and back, on two bodies of another game, beside that game's scanned faces: upper lids cover 2 mm of the iris and fold above the lashes, the whites are shaded, cheeks can be lean and lips thin, and no half of a face mirrors the other. Eyes lie in the shade of the brow, mouths rest level, with corners and a line that rises and falls, and the shade the head throws on its own sockets, nose and jaw holds without a lamp. Beards and stubble fade out up the cheek, clipped hair fades out at the nape, and skin under an open sky shows no blotches. Weakest now: where a talking mouth folds beside its corner a pale crease shows, dark hair turns grey straight in front of a lamp, and the wet line of the eye is flat. Their lashes are still shorter and sparser than a real person's, and a white beard goes bluish in shade. Made-up heads fit bodies that already exist: the neck ends on a ring measured on the body, in its skin colour, and bends with its neck bone; checked on three bodies at rest and turned 40 degrees, where the join is hard to find; its sheen and mottling now fade there too, and a body drawn by another shader can say how strongly it reflects lights. Whole bodies are built from measurements now, with generated skin details including folds, veins, nails and pores in the merged body pipeline. Hair is darker and redder at the roots, and lit from the side it is open to; 30 haircuts are settings files. Long hair does not move in the merged feature. Native body and single-head hair measurements now exist; the complete dressed-crowd budget and photo-reference likeness remain unverified.

## What 100 looks like

MetaHuman: Creator in engine since [UE 5.6](https://www.unrealengine.com/en-US/news/unreal-engine-5-6-is-now-available), on Linux and macOS since [UE 5.7](https://www.unrealengine.com/news/unreal-engine-5-7-is-now-available); RigLogic and DNA open-sourced under MIT in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available). [RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities) RTX Character Rendering 1.4 for hair.

## Sub-features a 100 requires

1. Skin shading (R12)
2. Eyes (refraction, caustics)
3. Teeth and tongue
4. Strand or card hair (G12)
5. RigLogic-class facial rig
6. Body and clothing variety

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Face crop SSIM 0.85 or higher vs a photo reference under matched light (`aaa compare`).
- Close-up character at PASS-MS 2 ms or less at 1440p.

## Evidence that proves it

- Face sheet

## Where we are

- **Stock Godot 4.7.2:** Skinning and blend shapes.
- **Ours:** `AaaHead` and `blender/character/` (see [COMMANDS](../COMMANDS.md#people-addonsaaa_character)): a photogrammetry head refitted to ICT-FaceKit topology, its photo unlit, hair grown where the photo has hair. Slice: `slices/portrait/`. The kit's 55 expressions, scaled to this head's eyes, move skin, teeth, tears and hair through one 4.6 MB rig; gaze with lids, idle life. On `aaa/4.7`: `PoseDriver3D` (issue 400) sets corrective blend shapes from the pose of a bone (a test elbow [without](../images/pose-driver-without.png) and [with](../images/pose-driver-with.png) it); the bodies that `build_body.py` makes have 36 of them (`bending.py`) for shoulders, elbows, wrists, hips, knees and ankles, and their suit follows. `AaaCollarbones` moves their shoulders along with raised and hanging arms, `AaaForearms` shares out the turn of a hand along the forearm, and `AaaSolidBody` keeps the arms out of the trunk, the head and the legs, and swings a hanging upper arm out of the side of the chest, by 10 degrees at most. `AaaWardrobe` puts clothes, hair and other parts on any body by the names of their bones, takes them off again and leaves out the skin they cover ([picture](../images/worn-parts.png): the body, dressed, and what is left of it). `AaaBodySliders` changes the shape of the body, what it wears and its bones together ([picture](../images/body-sliders.png): short, as built, tall, wide). `AaaSkinLook` gives each character a skin tone of its own; changing one of two people from the same scene leaves the other as it was. `build_body.py` makes a woman or a man from measurements, on the mean and spread of 6,068 measured people, with shoulders as high and hands and wrists as wide as the survey has them, with sliders, a skeleton that plays Godot's humanoid animations, a plain suit and a neck that our heads end on. `sex` in a person's file makes the face a woman's or a man's, as far apart as in a survey of 3,997 people (`sexes.py`). Bones, tendons and muscles show through the skin by how lean and strong somebody is (`anatomy.py`), and the skin itself is painted by place with folds, veins, nails and pores (`body_skin.py`); `AaaBody` loads one in a call. MakeHuman's mesh and shapes (CC0) are fetched, not stored here. A haircut is a JSON file (`blender/character/cuts/`, read by `haircut.py`): areas of the scalp, each with a direction, a length (also down to the brow, chin or shoulder) and a texture, so a new cut needs no code. Up to 100,000 strands and 13 MB a head. Every point of a strand knows how much light reaches it through the hair and from which side, worked out when the hair is grown; hair that moves would need it worked out in the engine.
- **Merged body and hair evidence:** [#416](https://github.com/DarrellBest-Org/godot/pull/416) (master
  [`1a7d6c1c`](https://github.com/DarrellBest-Org/godot/commit/1a7d6c1c9c3fd18c7a89a672d7a651e523423a43))
  demonstrated 50 people in the plain suit at about 12.5 ms on RTX 3090/i9-9900K. Body-only LOD counts
  are approximately 50k/25k/11k/3.5k triangles; the total with plain head differs as stated below.
  Native limb solving [#439](https://github.com/DarrellBest-Org/godot/pull/439) and far-arm correction
  [#441](https://github.com/DarrellBest-Org/godot/pull/441) are merged. Static hair [#431](https://github.com/DarrellBest-Org/godot/pull/431)
  merged at [`a71a5ecf`](https://github.com/DarrellBest-Org/godot/commit/a71a5ecfe660da693aaa23cc8cfd996bf5fb7ab5).
  [Author measurements](https://github.com/DarrellBest-Org/godot/issues/391#issuecomment-8231883692) at 1440p on RTX 3090
  compare all strands with the quarter-density default: about 160 to 40 MB per head, 1.8–2.0 to 0.4–0.5 s synchronous build,
  2.4–2.6M to 0.6–0.7M mesh triangles. Full-density hair is opt-in for close-ups. These are single-head results;
  dynamic hair LOD and actual crowd budget remain in [#433](https://github.com/DarrellBest-Org/godot/issues/433).
  Static sewing [#435](https://github.com/DarrellBest-Org/godot/pull/435) merged at
  [`e4525aa6`](https://github.com/DarrellBest-Org/godot/commit/e4525aa6ea6069632367be0b776e7baa9c0551b9) after the garment mesh
  retention found in review was fixed and [independently retested](https://github.com/DarrellBest-Org/godot/pull/435#issuecomment-8245148858).
  Remaining fit faults stay in [#434](https://github.com/DarrellBest-Org/godot/issues/434); moving cloth/hair is not merged.
- **Gap to 100:** Bent fingers and spine measured (looked at only, no fault seen), arms that avoid each other and other people, cloth that swings, a tongue that moves, motion vectors for the moving face, hair that moves, lighter versions of real heads, hair and sewn clothes (bodies have four: 70,000, 35,000, 15,500 and 5,000 triangles with their plain head, by size on the screen), 50 people nearby with hair and sewn clothes within a frame of 16.7 ms (in the plain suit they take 12.5 ms on an RTX 3090 and an i9-9900K, nearly all of it on the processor; `aaa body-bench` measures it).

## How it gets built

- **Engine or add-on:** Engine C++ and add-ons; RigLogic is MIT.
- **Depends on:** [R12](R12-subsurface-scattering.md), [G12](G12-cloth-and-hair-simulation.md), [G25](G25-facial-animation-and-performance-capture.md)

Next steps, in order:

1. Motion vectors for the moving face, GPU time
2. Hair closer to the path tracer; dressed-crowd budget ([#433](https://github.com/DarrellBest-Org/godot/issues/433))
3. Evaluate OpenRigLogic in Godot
