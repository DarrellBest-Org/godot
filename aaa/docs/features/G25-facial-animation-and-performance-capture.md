# G25 Facial animation and performance capture (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Faces that speak and emote.

**Rating basis:** Nothing in stock Godot or ours.

## What 100 looks like

MetaHuman Animator: face and full-body capture from a single webcam ([UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available)).

## Sub-features a 100 requires

1. Facial rig (G11)
2. Capture from a single webcam or phone video
3. Lip sync from audio with visemes
4. Retargeting captured performance to any face rig
5. Eye and blink models
6. Cleanup tools in the animation editor

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Lip-sync error 2 frames or less vs hand-keyed reference visemes (to build).

## Evidence that proves it

- Capture vs result video

## Where we are

- **Stock Godot 4.7.2:** Blend shapes only.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Add-on and tools.
- **Depends on:** [G11](G11-characters-and-digital-humans.md)

Next steps, in order:

1. Audio-driven lip sync
