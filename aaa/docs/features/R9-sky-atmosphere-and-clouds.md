# R9 Sky, atmosphere and clouds

**Rating: 62 / 100.** Goal: 100. The sky, sun, atmosphere and clouds.

**Rating basis:** `aaa_sky` (add-on): physical sky at four wavelengths, 0.10 to 0.23 stops from six measured clear skies (target 1); volumetric cumulus as whole clouds on flat dark bases with sunset light, close beside a photo at the same sun height, their brightness close to two measured cloudy skies; a clock for sun, moon and stars (moon within 0.04 degrees; stars found where they are in four night photos), moonlight through the same air and clouds, light pollution on Bortle's scale, the Milky Way from Gaia's star counts; cloud shadows that move over the ground (fork engine, Forward+; other engines dim the whole sun); eight weathers that ease into each other (POP 0.007 from clear to storm), grey air under closed cloud; sky light into ambient and reflections every change. Altocumulus, storm towers and rain shafts; the planets, twinkling and lunar eclipses; light shafts in haze, as fans of fine rays before a low sun; POP 0.00068 over a day (target 0.02). Fair-weather groups mix cloud widths and heights. The isolated sky compute passes took up to 0.743 ms at 1440p on an RTX PRO 6000 Blackwell (#358). The RTX 3080 budget is still open.

## What 100 looks like

Physical atmosphere with time of day and volumetric clouds that cast shadows (Horizon Forbidden West's Nubis, Microsoft Flight Simulator, Unreal's Sky Atmosphere and Volumetric Cloud).

## Sub-features a 100 requires

1. Precomputed atmospheric scattering (Rayleigh, Mie, ozone). Target: sky within 1 STOPS of a photo at matching sun angle.
2. Volumetric clouds with ray marching and temporal upsampling (Nubis). Target: PASS-MS 1 ms or less at 1440p.
3. Cloud shadows on the ground. Target: present and moving (pytest frame diff).
4. Time-of-day rig with sun, moon, stars. Target: 24 h cycle with POP 0.02 or less.
5. Weather states driving clouds (R18).
6. Sky lighting into GI and reflections. Target: probe update 1 s or less after a change.

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Clouds PASS-MS 1 ms or less at 1440p on RTX 3080.
- POP 0.02 or less across a full day cycle (`aaa sky-day`, 0.00068 on 2026-10-28 with six 160-frame samples).
- STOPS 1.0 or less vs a sky photo (`aaa compare`).

## Evidence that proves it

- Day-cycle time-lapse
- Photo vs render side by side

## Where we are

- **Stock Godot 4.7.2:** Physical and procedural sky shaders, panoramas.
- **Ours:** `aaa_sky`: atmosphere tables, sun colour, cumulus and cirrus, clock, moon, stars, Milky Way and city glow, distance haze, weathers, moving cloud shadows through `DirectionalLight3D.light_projector` (`aaa/4.7`), `sun_share()` (see [COMMANDS](../COMMANDS.md)).
- **Observed on Thor (#358).** [Two Poly Haven skies and the same views in the renderer](../images/sky-fair-weather.jpg) and [wind, a storm front and a day in motion](../images/sky-fair-weather.mp4). Across two views and two cloud covers, the mean absolute error in 40 sky regions fell from 0.937 to 0.858 stops. Two pairs improved and two worsened. The largest individual gaps in `aaa compare --mode look` still exceed one stop. The cloud forms vary more, with smaller ones lower over their shared base.
- **Measured on Thor (#358).** At HIGH, 2560×1440, 70% cover on an RTX PRO 6000 Blackwell, updating the first cloud tile and the shadow map on separate frames cut the peak for the instrumented compute passes from 1.335–1.453 to 0.740–0.743 ms. The mean rose from 0.228 to 0.234 ms and the 95th percentile from 0.615 to 0.653 ms. These passes exclude the final sky drawing, the scene's haze and the cost of applying the projector.
- **Gap to 100.** Check the full cost on the target card. Close the brightness gaps near the horizon and add storm anvils.

## How it gets built

- **Engine or add-on:** Add-on (sky shader and compute) first.
- **Depends on:** [R3](R3-dynamic-global-illumination.md), [R18](R18-weather-and-wet-surfaces.md)

Next steps, in order:

1. Measure PASS-MS on the RTX 3080 with the full scene, including haze and the sky draw
2. Anvils, shafts that follow the wind
