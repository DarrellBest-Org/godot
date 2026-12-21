# G25 Facial animation and performance capture (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Faces that speak and emote.

## What 100 looks like

MetaHuman Animator: face and full-body capture from a single webcam in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available).

## Sub-features a 100 requires

- Facial rig
- Capture from video
- Lip sync from audio

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- A captured line plays on a face with no drift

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
