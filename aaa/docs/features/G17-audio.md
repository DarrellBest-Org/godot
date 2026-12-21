# G17 Audio

**Rating: 44 / 100.** Goal: 100. Sound.

**Rating basis:** Stock buses and 3D audio plus our footsteps, room tone, reverb zones and loudness tool (merged). Never heard on Thor. 42 to 44 (2026-12-21): the pool route's mix, recorded by Movie Maker, meets the loudness target and is checked by a test: it read -14.91 LUFS with peaks at 0 dBFS (the steps clipped), now -23.91 LUFS, peak -8.01 dBFS as measured by that test (not computed), from a -9 dB Master trim (balance unchanged). Needs a listen.

## What 100 looks like

Wwise and Unreal MetaSounds; Steam Audio and Project Acoustics for propagation.

## Sub-features a 100 requires

1. Occlusion and propagation
2. HRTF
3. Acoustic simulation
4. Procedural sound graphs
5. Loudness standards

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- LUFS -23 ±1 on the mix test (`aaa loudness`).
- Occlusion: 6 dB or more attenuation through one wall (harness measurement).

## Evidence that proves it

- Recorded A/B clips

## Where we are

- **Stock Godot 4.7.2:** Buses, reverb, 3D players, interactive music.
- **Ours:** `aaa_audio` and `aaa loudness` (merged); the pool route mix at -23.9 LUFS, peak -8.0 dBFS (`test_the_pool_route_mix_meets_the_loudness_target`).
- **Gap to 100:** Occlusion, HRTF, simulation.

## How it gets built

- **Engine or add-on:** Add-on; Steam Audio GDExtension.
- **Depends on:** none

Next steps, in order:

1. Steam Audio integration
2. A listen on Thor
