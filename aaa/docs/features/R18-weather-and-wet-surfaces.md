# R18 Weather and wet surfaces (added 2026-12-21)

**Rating: 15 / 100.** Goal: 100. Rain, puddles, wetness, dust and wind as a system.

## What 100 looks like

Ghost of Tsushima's wind, Red Dead Redemption 2's mud and wetness, Forza's rain: one weather state driving materials, particles, sky and sound.

## Sub-features a 100 requires

- Weather state machine
- Wetness and puddles on all materials
- Rain and splashes
- Wind field driving foliage, cloth and particles
- Sound hooks

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Dry to storm in 60 s with no pops
- Under 1 ms total at 1440p

## Evidence that proves it

- Weather transition video

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing in the fork; CONA has wet streets and rain.
- **Gap to 100:** The whole system, game-agnostic.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R9](R9-sky-atmosphere-and-clouds.md), [G16](G16-vfx.md), [G9](G9-vegetation-and-foliage.md)

Next steps, in order:

1. Port CONA's wetness to a platform add-on
2. Wind field
