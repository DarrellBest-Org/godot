# G18 Cinematics

**Rating: 30 / 100.** Goal: 100. Cutscenes, trailers and captured footage.

## What 100 looks like

Sequencer with Movie Render Graph (production-ready in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available)).

## Sub-features a 100 requires

- Sequencer with shots and takes
- Camera rigs
- Offline high-quality render with accumulation

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- A 30 s trailer rendered at 4K from the CLI

## Evidence that proves it

- The trailer

## Where we are

- **Stock Godot 4.7.2:** AnimationPlayer tracks, Movie Maker capture.
- **Ours:** `playtest --record` (merged).
- **Gap to 100:** Sequencer.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P5](P5-depth-of-field.md)

Next steps, in order:

1. Camera path tool
