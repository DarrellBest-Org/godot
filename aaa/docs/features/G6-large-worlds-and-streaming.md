# G6 Large worlds and streaming

**Rating: 20 / 100.** Goal: 100. Worlds bigger than memory, loaded as you move.

**Rating basis:** Stock double-precision builds and threaded loading only. CONA's streamer is game code. Nothing in the fork.

## What 100 looks like

World Partition with one-file-per-actor and HLOD; [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) improved the experimental Fast Geometry Streaming plugin; Decima and Rockstar streaming.

## Sub-features a 100 requires

1. Cell streaming with priorities by distance and velocity
2. Origin rebasing or double precision
3. Memory budgets per cell
4. One-file-per-object editing (T15)
5. HLOD (G2)
6. Streaming tests on a drive route

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 10 km drive: HITCH 0 frames over 25 ms on RTX 3080 (`--perf`).
- Cell load 200 ms or less (LOAD).

## Evidence that proves it

- Hitch graph
- Drive video

## Where we are

- **Stock Godot 4.7.2:** Double-precision builds and threaded loading.
- **Ours:** An add-on, `aaa_world` (2026-12-22): `AaaWorldStreamer` keeps scene tiles loaded round moving points, with
  hysteresis, priority by distance and direction, threaded loading, a main-thread budget a frame and optional pooling;
  `AaaFloatingOrigin` keeps coordinates near zero (0.02 mm error at 40 km against 11.7 mm). `aaa world-stream` measures
  hitches, pop-in, thrash and memory on a synthetic 5 km city, and `tests/test_world_streaming.py` gates them. Numbers
  and limits: [COMMANDS.md](../COMMANDS.md#world-streaming-addonsaaa_world).
- **Not measured:** a real GPU, a 10 km drive, cell load time (LOAD), a real game's tiles.
- **Gap to 100:** An origin shift costs 17 to 27 ms with 120 tiles loaded (headless, 4-core cloud machine); no memory
  budget per cell; no HLOD beyond the load radius; no one-file-per-object editing; no drive route with HITCH on the RTX 3080.

## How it gets built

- **Engine or add-on:** Add-on first; engine C++ for loading priorities.
- **Depends on:** [T13](T13-memory-and-load-budgets.md), [G2](G2-impostors-and-far-detail.md)

Next steps, in order:

1. Run `aaa world-stream --rendered` and a 10 km drive on the RTX 3080, and add LOAD per cell
2. Make the origin shift cheap (engine: move a tile's instances without visiting its nodes)
3. Memory budgets per cell, and G2's far stand-ins beyond the load radius
4. Move CONA's tile streamer onto the add-on
