# G18 Cinematics

**Rating: 30 / 100.** Goal: 100. Cutscenes, trailers and captured footage.

**Rating basis:** Stock AnimationPlayer and Movie Maker plus our recorded playtests (merged). No sequencer.

## What 100 looks like

Sequencer with Movie Render Graph (production-ready in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available)).

## Sub-features a 100 requires

1. Sequencer with shots and takes
2. Camera rigs
3. Offline renders with accumulation (P5)
4. Subtitles (G22)

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- A 30 s trailer renders at 4K from the CLI with exit code 0 (pytest).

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
