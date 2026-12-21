# P5 Depth of field

**Rating: 55 / 100.** Goal: 100. Focus blur.

## What 100 looks like

Cinematic bokeh with near-field scatter; [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) added Accumulation Depth of Field for film-style results.

## Sub-features a 100 requires

- Scatter-based bokeh
- Near-field handling
- Physical camera parameters
- Offline accumulation for cinematics

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- No halo around in-focus foreground
- Under 1 ms at 1440p HIGH

## Evidence that proves it

- Bokeh test frames

## Where we are

- **Stock Godot 4.7.2:** Bokeh DOF and physical camera attributes.
- **Ours:** CONA aims DOF when aiming.
- **Gap to 100:** Scatter quality and accumulation.

## How it gets built

- **Engine or add-on:** Add-on first.
- **Depends on:** [G18](G18-cinematics.md)

Next steps, in order:

1. Accumulation DOF for `playtest --record`
