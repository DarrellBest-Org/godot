# G17 Audio

**Rating: 42 / 100.** Goal: 100. Sound.

## What 100 looks like

Wwise and Unreal MetaSounds; acoustic simulation (Project Acoustics, Steam Audio); The Last of Us Part II's audio.

## Sub-features a 100 requires

- Occlusion and propagation
- HRTF
- Acoustic simulation
- Procedural sound graphs
- Loudness standards

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Loudness within -23 LUFS ±1 on the mix test
- Occlusion audible through one wall in an A/B

## Evidence that proves it

- Recorded A/B clips

## Where we are

- **Stock Godot 4.7.2:** Buses, reverb, 3D players, interactive music.
- **Ours:** `aaa_audio` footsteps, room tone, reverb zones, event log, `aaa loudness` (merged).
- **Gap to 100:** Occlusion, HRTF, simulation.

## How it gets built

- **Engine or add-on:** Add-on; Steam Audio GDExtension.
- **Depends on:** none

Next steps, in order:

1. Steam Audio integration
2. A listen on Thor
