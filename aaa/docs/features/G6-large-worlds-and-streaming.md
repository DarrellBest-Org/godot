# G6 Large worlds and streaming

**Rating: 25 / 100.** Goal: 100. Worlds bigger than memory, loaded as you move.

## What 100 looks like

World Partition with one-file-per-actor, HLOD and [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available)'s Fast Geometry Streaming; Decima's and Rockstar's streaming.

## Sub-features a 100 requires

- Cell streaming with priorities
- Origin rebasing or double precision
- Memory budgets per cell
- One-file-per-object editing
- Streaming tests

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Drive across 10 km with no frame over 25 ms on RTX 3080
- Load a cell under 200 ms

## Evidence that proves it

- Streaming hitch graph
- Drive video

## Where we are

- **Stock Godot 4.7.2:** Double-precision builds and threaded loading; no cells.
- **Ours:** Nothing in the fork; CONA streams its own tiles.
- **Gap to 100:** A game-agnostic streaming layer.

## How it gets built

- **Engine or add-on:** Add-on first; engine C++ for loading priorities.
- **Depends on:** [T13](T13-memory-and-load-budgets.md), [G2](G2-impostors-and-far-detail.md)

Next steps, in order:

1. Extract CONA's tile streamer into a platform add-on
