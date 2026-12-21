# G15 Navigation and AI

**Rating: 38 / 100.** Goal: 100. How non-player characters move and decide.

## What 100 looks like

Behaviour trees, State Trees and Smart Objects in Unreal; perception systems in The Last of Us.

## Sub-features a 100 requires

- Behaviour trees or state trees
- Perception (sight, hearing)
- Smart objects
- Debug views

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 100 agents pathing under 2 ms CPU

## Evidence that proves it

- Debug view video

## Where we are

- **Stock Godot 4.7.2:** NavigationServer, agents, avoidance.
- **Ours:** Nothing.
- **Gap to 100:** Decision and perception layers.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G20](G20-crowds-and-mass-entities.md)

Next steps, in order:

1. Perception add-on
