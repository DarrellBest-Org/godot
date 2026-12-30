# G6 Large worlds and streaming

**Rating: 40 / 100.** Goal: 100. Worlds bigger than memory, loaded as you move.

**Rating basis:** Stock double-precision builds and threaded loading. Built `aaa_world`: a grid streamer (threaded load, instantiation in a per-frame budget, hysteresis, priority by travel, unload) and a floating origin, measured by `aaa world-stream` on a synthetic 1,600-tile city: instantiation p99 1.9 ms under a 2 ms budget (naive 4.1), 0 thrash with hysteresis (79 without), object count back within 0.2% after unloading, float32 error at 40 km 0.02 mm with the origin vs 11.7 mm without. Limits: a frame with an origin shift takes 8 to 11 ms (22 to 32 before far tiles were left for later), tiles at 300 m/s outrun a 2 ms budget, concurrent threaded scene loads corrupt RIDs on the headless renderer (limited to one load at a time), no real tiles or GPU numbers. #302's partial-span spline rebuilds can support streamed content, but do not establish G6's drive-hitch or cell-load criteria; the rating stays 40.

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
- **Related spline support (#302):** Off-thread geometry for 100 m spans, with local edits rebuilding only changed spans. See the synthetic worker timings and seam/partial-edit checks under [G26](G26-procedural-content-generation-in-the-engine.md). No load or streaming-throughput claim is made for G6.
- **Not measured:** a real GPU, a 10 km drive, cell load time (LOAD), a real game's tiles.
- **Origin shifts** (2026-12-22): only the tiles in view or near move in the shift's frame, the others within the budget in
  the frames after, never in sight. With 120 tiles loaded that frame takes 8 ms (median; worst 11.0) at 60 m/s against
  22 (worst 31.6), headless on a 4-core cloud machine. The cost is the visible mesh instances, not the nodes: tiles
  merged into MultiMeshes move for a twentieth.
- **Gap to 100:** A shift frame is still 5 to 6 ms over the worst other frame at 60 m/s (aim: 4); no memory budget per cell; no HLOD beyond the load radius; no one-file-per-object editing; no drive route with HITCH on the RTX 3080.

## How it gets built

- **Engine or add-on:** Add-on first; engine C++ for loading priorities.
- **Depends on:** [T13](T13-memory-and-load-budgets.md), [G2](G2-impostors-and-far-detail.md)

Next steps, in order:

1. Run `aaa world-stream --rendered` and a 10 km drive on the RTX 3080, and add LOAD per cell
2. Make the origin shift cheaper still: tiles of few mesh instances (merge at bake time), or in the engine, move a tile's
   instances in the rendering server without telling each node
3. Memory budgets per cell, and G2's far stand-ins beyond the load radius
4. Move CONA's tile streamer onto the add-on
