# P6 Motion blur

**Rating: 25 / 100.** Goal: 100. Blur from camera and object motion.

**Rating basis:** No stock motion blur. CONA's effect is game code. Nothing in the fork.

## What 100 looks like

Per-object motion blur correct under upscalers (Unreal, Call of Duty).

## Sub-features a 100 requires

1. Per-object and camera blur from velocity
2. Tile max and neighbour max passes
3. Correct under DLSS and FSR
4. Presets

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- No edge ghosting: GHOST 2 px or less (to build).
- PASS-MS 0.5 ms or less at 1440p.

## Evidence that proves it

- Pan video before and after

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing in the fork.
- **Gap to 100:** A game-agnostic version.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P2](P2-upscaling-and-frame-generation.md)

Next steps, in order:

1. Port CONA's effect
