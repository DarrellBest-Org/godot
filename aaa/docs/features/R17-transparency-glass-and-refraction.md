# R17 Transparency, glass and refraction (added 2026-12-21)

**Rating: 35 / 100.** Goal: 100. Glass, windows, liquids and other see-through surfaces.

## What 100 looks like

Order-independent transparency, rough refraction and ray-traced translucency in modern AAA (Unreal's Substrate and RT translucency).

## Sub-features a 100 requires

- Order-independent or sorted transparency without popping
- Rough refraction
- Thin glass with dirt and cracks
- Transparency in RT effects

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- No sorting pop in a 50-pane window test
- Glass reads as glass in a side by side with photos

## Evidence that proves it

- Window grid test frames

## Where we are

- **Stock Godot 4.7.2:** Sorted alpha blending, screen-texture refraction, alpha hash.
- **Ours:** Glass split on import (roof shadow fix, merged).
- **Gap to 100:** OIT, rough refraction.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R1](R1-core-renderer.md)

Next steps, in order:

1. Weighted blended OIT option
2. Rough refraction
