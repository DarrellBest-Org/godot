# R18 Weather and wet surfaces (added 2026-12-21)

**Rating: 20 / 100.** Goal: 100. Rain, puddles, wetness, dust and wind as one system.

**Rating basis:** Sub-feature 2 is built for floors: `aaa wetness` solves where rain water stands (depth, soak and silt
from the scene's own floor, walls and roof openings) and `wetness.gdshaderinc` draws it on any material with a relief
and a porosity: soaked joints first, damp skin, tide rings, mud, dust film, drip rings, mirror reflections by Fresnel
(measured within 2 % of the formula). Tile uses it; walls, other materials, a weather state, rain particles, wind,
snow and sound hooks do not exist yet.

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
- **Ours:** Solved standing water and damp on tiled floors (`addons/aaa_water`, `aaa wetness`), floating leaves.
- **Gap to 100:** The whole system, game-agnostic.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R9](R9-sky-atmosphere-and-clouds.md), [G16](G16-vfx.md), [G9](G9-vegetation-and-foliage.md)

Next steps, in order:

1. Wetness on the scan and masonry materials (they still use the noise puddles in `surface_common.gdshaderinc`) and on walls
2. A weather state that raises and dries `AaaWetnessMap.strength` over time, with rain particles
3. Wind field
