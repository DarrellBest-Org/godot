# G15 Navigation and AI

**Rating: 46 / 100.** Goal: 100. How characters move and decide.

**Rating basis:** Stock credit: NavigationServer, agents and avoidance. Step 1 (2026-12-23): `aaa_ai`, state trees that many characters share, with utility choice, checks that name a bad tree's fault, and a debug label. 100 agents cost the main thread 0.12 to 0.29 ms a frame headless on two machines (limit 1). Perception adds four points for budgeted vision, hearing, memory and a deterministic example.
No production character or visual editor has been evaluated (#370).

## What 100 looks like

Behaviour trees, State Trees and Smart Objects in Unreal; perception in The Last of Us.

## Sub-features a 100 requires

1. Behaviour trees or state trees
2. Perception (sight, hearing, memory)
3. Smart objects
4. Navmesh rebuild on destruction
5. Debug views

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Run `pytest -s tests/test_perception.py` in `aaa/` with 100 perceivers and two targets. Require
  at most 50 rays per frame, less than 2 ms mean CPU time and zero net object growth.
  Record p95, worst time and the oldest observation to expose delayed updates.
- 100 agents pathing at CPU-MS 2 ms or less.
- Navmesh tile rebuild 50 ms or less after a wall breaks.

## Evidence that proves it

- Debug view video

## Where we are

- **Stock Godot 4.7.2:** NavigationServer, agents, avoidance.
- **Ours:** `AaaStateTree` and its runner, manager and label (`addons/aaa_ai`), plus `aaa_perception` and the perception example.
- **Gap to 100:** In-game perception tests, smart objects, navmesh rebuilds, a tree editor, a real character using it.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G20](G20-crowds-and-mass-entities.md)

Next steps, in order:

1. Verify perception latency in a real scene and keep the ray budget under movement.
