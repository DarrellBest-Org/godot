# G17 Audio

**Rating: 42 / 100.** Goal: 100. Sound.

**Rating basis:** Stock buses and 3D audio plus our footsteps, room tone, reverb zones and loudness tool (merged). Never heard on Thor.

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
- **Ours:** `aaa_audio` and `aaa loudness` (merged).
- **Gap to 100:** Occlusion, HRTF, simulation.

## How it gets built

- **Engine or add-on:** Add-on; Steam Audio GDExtension.
- **Depends on:** none

Next steps, in order:

1. Steam Audio integration
2. A listen on Thor
