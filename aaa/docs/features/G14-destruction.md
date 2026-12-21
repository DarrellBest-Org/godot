# G14 Destruction

**Rating: 12 / 100.** Goal: 100. Breaking things.

## What 100 looks like

Chaos Destruction with Dataflow (production-ready in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available)); Battlefield's Frostbite destruction; The Finals' server-side destruction.

## Sub-features a 100 requires

- Pre-fractured and runtime fracture
- Chunk physics and debris
- Networked destruction
- Lighting that updates (R3)

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- A wall breaks into 200 chunks at 60 fps
- Two clients see the same result

## Evidence that proves it

- Destruction video from two clients

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing in the fork; CONA has block destruction in its sim.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Add-on first, engine if needed.
- **Depends on:** [G13](G13-physics.md), [R3](R3-dynamic-global-illumination.md), [G19](G19-networking.md)

Next steps, in order:

1. Fracture tool (Voronoi) as an add-on
