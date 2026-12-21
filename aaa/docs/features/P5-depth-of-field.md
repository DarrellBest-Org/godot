# P5 Depth of field

**Rating: 50 / 100.** Goal: 100. Focus blur.

**Rating basis:** Stock bokeh DOF; CONA's aim DOF is game code. Nothing in the fork.

## What 100 looks like

Scatter-based cinematic bokeh with near-field handling; [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) added Accumulation Depth of Field for film-style results.

## Sub-features a 100 requires

1. Scatter-gather bokeh with shaped apertures
2. Near-field blur over in-focus edges
3. Physical camera (f-stop, focal length)
4. Accumulation DOF for offline capture
5. Autofocus for agents and cinematics

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- No halo: edge test FLIP 0.1 or less vs Cycles DOF (to build).
- DOF PASS-MS 1 ms or less at 1440p HIGH.

## Evidence that proves it

- Bokeh test frames

## Where we are

- **Stock Godot 4.7.2:** Bokeh DOF and physical camera attributes.
- **Ours:** Nothing in the fork.
- **Gap to 100:** Scatter quality and accumulation.

## How it gets built

- **Engine or add-on:** Add-on first.
- **Depends on:** [G18](G18-cinematics.md)

Next steps, in order:

1. Accumulation DOF for `playtest --record`
