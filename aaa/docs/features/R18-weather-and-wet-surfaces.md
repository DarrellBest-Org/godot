# R18 Weather and wet surfaces (added 2026-12-21)

**Rating: 24 / 100.** Goal: 100. Rain, puddles, wetness, dust and wind as one system.

**Rating basis:** `AaaWeather` with `AaaSky.change_weather()`: one state of eight kinds that eases (sub-feature 1), driving sky, clouds, air, sun and wind, and handing `rain`, `wetness`, `gusts` and `lightning` to the game. `AaaRain` (drops lit by sky and lamps, splashes, dry under roofs) and `AaaLightning` (flashes, bolts, thunder's delay, a limit for players who must not see flicker) follow it. Nothing wets materials from it yet; CONA's wet streets and rain are game code.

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

- Dry to storm in 60 s with POP 0.02 or less. Sky only: 0.007 over the first 14 s at four times `change_weather`'s own pace, every frame.
- Total weather PASS-MS 1 ms or less at 1440p.

## Evidence that proves it

- Transition video

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** the weather state, its sky, falling rain and lightning ([COMMANDS](../COMMANDS.md), "Weather").
- **Gap to 100:** Wet materials, a wind field and sound that follow the state; rain's GPU cost, puddle rings, drips.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R9](R9-sky-atmosphere-and-clouds.md), [G16](G16-vfx.md), [G9](G9-vegetation-and-foliage.md)

Next steps, in order:

1. Port CONA's wetness to a platform add-on, driven by `AaaSky.weather()`
2. Wind field
