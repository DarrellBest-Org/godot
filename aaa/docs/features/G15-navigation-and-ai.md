# G15 Navigation and AI

**Rating: 49 / 100.** Goal: 100. How characters move and decide.

**Rating basis:** Stock credit: NavigationServer, agents and avoidance. Step 1 (2026-12-23): `aaa_ai`, state trees that many characters share, with utility choice, checks that name a bad tree's fault, and a debug label. 100 agents cost the main thread 0.12 to 0.29 ms a frame headless on two machines (limit 1). Perception adds four points for budgeted vision, hearing, memory and a deterministic example.
Step 3 (46 to 49, 2026-12-30): #300 adds local, asynchronous navmesh rebuilds after geometry changes. The checked arena opens and closes a route after destruction and rubble, respectively, without rebuilding untouched tiles. It meets the stated tile and main-thread cost targets in this synthetic headless test. No production character or visual editor has been evaluated (#370).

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
- **Ours:** `AaaStateTree` and its runner, manager and label (`addons/aaa_ai`), plus `aaa_perception`, the perception example and the smart object index.
- **Navmesh rebuild (#300):** `AaaNavTiles` asynchronously rebuilds affected 16 m tiles when a wall breaks or rubble blocks a route; dirty boxes are merged first. On Thor's custom Godot 4.7.2 Mono build `ce658197e`, tested feature/integration revision `ee3d4cf313a26f3c78bb5006f343c6108b52b089`, `pytest -s tests/test_nav.py` passed all 3 checks. The headless arena's route was initially blocked, reachable after the wall broke, and blocked again after adding rubble. Only the center tile rebuilt each time; eight tiles were untouched. Wall break: 6.350 ms tile and 0.147 ms main-thread cost; rubble block: 6.116 ms tile and 0.157 ms main-thread cost. The cluttered-tile selected-pass metrics were 6.471 ms / 0.114 ms (best-of-three, not worst case). Targets are 50 ms per tile and 0.5 ms on the main thread.
- **Limits of this evidence:** Synthetic arena, not rendered frame timing or production character throughput. The route/debug-view visual evidence and a measured 100-agent production pathing test remain unverified. The add-on does not generate jump or climb links automatically.
- **Gap to 100:** In-game perception tests, smart object performance, production navmesh rebuild/pathing tests, a tree editor, a real character using it.

### Smart object evidence

The optional smart object index supports queries, reservations, timeouts and release.
Run `pytest -s tests/test_smart_objects.py` from `aaa/`. Compare all five 200-query passes
on 5,000 objects for `query`, `query_into` and `query_nearest`. The target is 1 ms.
The portable 2 ms guard on the fastest pass does not establish that the target is met.
Defining a kind snapshots its tags and slots. Define a new kind to change future placements.
Use the opaque 64-bit ID from `place_id_of` to move or remove a packed place. Old IDs stop
working when the corresponding place is removed, even when its storage is reused.
The [debug view](../images/smart_objects_debug.png) shows free, claimed and occupied slots.
Keep the G15 score unchanged until the cost target and integration with a character are verified (#370).

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [G20](G20-crowds-and-mass-entities.md)

Next steps, in order:

1. Verify perception latency in a real scene and keep the ray budget under movement.

RTX-native debug overlay (actual navigation map query): blocked, opened, reblocked. Red is unreachable, yellow is reachable; green marks the rebuilt center tile.

![Initially blocked](../images/g15-nav-before.png)
![Route opens](../images/g15-nav-open.png)
![Route reblocked](../images/g15-nav-block.png)
