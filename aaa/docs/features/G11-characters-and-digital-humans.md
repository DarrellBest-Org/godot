# G11 Characters and digital humans

**Rating: 5 / 100.** Goal: 100. Believable people.

## What 100 looks like

MetaHuman: Creator fully in engine since [UE 5.6](https://www.unrealengine.com/en-US/news/unreal-engine-5-6-is-now-available), on Linux and macOS since [UE 5.7](https://www.unrealengine.com/news/unreal-engine-5-7-is-now-available), RigLogic open sourced in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available); NVIDIA's RTX Character Rendering 1.4.

## Sub-features a 100 requires

- Skin, eyes, teeth shading
- Strand hair
- Facial rigs (RigLogic-class)
- Body and clothing variety

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Close-up face side by side with a photo reference

## Evidence that proves it

- Face close-up sheet

## Where we are

- **Stock Godot 4.7.2:** Skinning and blend shapes.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Engine C++ and add-ons; RigLogic is MIT now.
- **Depends on:** [R12](R12-subsurface-scattering.md), [G12](G12-cloth-and-hair-simulation.md), [G25](G25-facial-animation-and-performance-capture.md)

Next steps, in order:

1. Evaluate OpenRigLogic in Godot
