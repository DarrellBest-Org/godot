# R18 Weather and wet surfaces (added 2026-12-21)

**Rating: 8 / 100.** Goal: 100. Rain, puddles, wetness, dust and wind as one system.

**Rating basis:** No stock system. CONA's wet streets and rain are game code. Nothing in the fork.

## What 100 looks like

One weather state driving materials, particles, sky and sound (Red Dead Redemption 2's mud and wetness, Forza's rain, Ghost of Tsushima's wind).

## Sub-features a 100 requires

1. Weather state machine with transitions
2. Wetness and puddles on all materials (porosity-aware darkening and gloss)
3. Rain, splashes and drips (G16)
4. Wind field for foliage, cloth and particles
5. Snow and dust accumulation
6. Sound hooks (G17)

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Dry to storm in 60 s with POP 0.02 or less (to build).
- Total weather PASS-MS 1 ms or less at 1440p.

## Evidence that proves it

- Transition video

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing in the fork.
- **Gap to 100:** The whole system, game-agnostic.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R9](R9-sky-atmosphere-and-clouds.md), [G16](G16-vfx.md), [G9](G9-vegetation-and-foliage.md)

Next steps, in order:

1. Port CONA's wetness to a platform add-on
2. Wind field
