# G10 Animation

**Rating: 45 / 100.** Goal: 100. Moving characters.

## What 100 looks like

Motion Matching in Unreal (UE 5.4 onwards) and in For Honor and The Last of Us Part II; Control Rig Physics (Beta) and Control Rig Dynamics in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available).

## Sub-features a 100 requires

- Motion matching
- Full-body IK rigs
- Root motion tools
- Physics layered over animation
- Foot-slide tests

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Foot slide under 2 cm on the test route
- Motion matching picks a pose in under 0.2 ms per character

## Evidence that proves it

- Locomotion video
- Foot-slide report

## Where we are

- **Stock Godot 4.7.2:** AnimationTree, blend spaces, an IK set (FABRIK, CCD, Jacobian), spring bones.
- **Ours:** Nothing in the fork; CONA uses state machines and IK.
- **Gap to 100:** Motion matching, physics layering.

## How it gets built

- **Engine or add-on:** Engine C++ or GDExtension for motion matching.
- **Depends on:** [G27](G27-ml-animation-and-deformers.md)

Next steps, in order:

1. Foot-slide test
2. Motion matching GDExtension
