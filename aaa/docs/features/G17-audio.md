# G17 Audio

**Rating: 52 / 100.** Goal: 100. Sound.

**Rating basis:** Stock buses and 3D audio plus our footsteps, room tone, reverb zones and loudness tool (merged). Never heard on Thor. 42 to 44 (2026-12-21): the pool route's mix, recorded by Movie Maker, meets the loudness target and is checked by a test: it read -14.91 LUFS with peaks at 0 dBFS (the steps clipped), now -23.91 LUFS, peak -8.01 dBFS as measured by that test (not computed), from a -9 dB Master trim (balance unchanged). Needs a listen. 44 to 46 (2026-12-21): one-shot scatter (`one_shot_scatter.gd`): a box that plays a random take of a sound set at a random point every few seconds; the pool drips into its basin water (3-9 s apart) and its roof creaks (12-30 s apart), from takes we synthesise (`sources/make_oneshots.py`); seeded, logged as harness events, checked by tests; the pool route mix still reads -23.9 LUFS, peak -8.0 dBFS with them in. Never heard: the takes were checked on spectrograms only. 46 to 52 (PR #305): name-based layered events, 2D/3D voice pool with virtual playback, ducking and profiling/capture. Custom 4.7.2 fork: 10 tests passed; 500 logical voices / 64 physical, 0.211 ms p95 pool-step CPU (not mixer CPU), zero new nodes or loop memory growth; offline WAV mix -23.6 LUFS/-16.4 dBFS peak. Actual AudioServer CC0 demo records 9.94 s of stereo without clipping, with voice virtualization/rejoin and -10 dB ducking; recording is pre-Master-fader. Human listening review and acoustics PR #281 are separate, so neither gets credit here.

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

- [Deterministic offline mix](../images/sound-events-test-mix.ogg) and [voice timeline](../images/sound-events-test-timeline.png) from #305.
- [Actual audio mixer demo](../images/sound-events-live-mix.ogg) and [timeline](../images/sound-events-live-timeline.png), from the reference project's CC0 sounds. Human ear review pending.

## Where we are

- **Stock Godot 4.7.2:** Buses, reverb, 3D players, interactive music.
- **Ours:** #305 sound events, physical/virtual voice pool, ducking and mixer evidence are merged, alongside the existing baseline `aaa_audio`, loudness and scatter tools. #281 adds room/portal occlusion, automatic reverb and mass-law tracing (`propagation_check.gd`, `tests/test_acoustics.py`), including prior standalone Movie Maker wall A/B evidence; this branch is not yet merged. The custom 4.7.2 engine (ce658197e) passes the headless acoustic suite, including a one-slot 3D voice-pool regression that fails before the ownership fix: explicit registration steals the pool endpoint's filter bus and overwrites gain/filter; after the fix, standalone discovery and propagation remain active (51.85 dB concrete wall loss), while the reusable endpoint retains each logical voice's bus, gain, position and filter during priority stealing, virtualization, 250 ms rejoin and propagation teardown. Only the ordinary source gets a dedicated filter bus; bus count returns to baseline. The original sound-events suite also passes all ten tests in an audio-only project with #305 present. The fresh headless pass measured 100.05 µs mean solve/step for four sources, zero object/memory delta over 200 frames (not mixer CPU). No new rendered wall A/B or listening review is claimed; the merged #305 rating remains unchanged.
- **Ownership boundary:** AaaVoicePool-created physical 3D endpoints are explicitly excluded from both automatic discovery and manual propagation registration. Ordinary independently owned scene players receive the acoustic effects. Processing pooled events per logical voice (including virtualization/rejoin and mixer routing) is a separate follow-up under [G17 #368](https://github.com/DarrellBest-Org/godot/issues/368), not implemented by this isolation fix.
- **Gap to 100:** Integrated occlusion/propagation with the voice pool, HRTF, full wave/ray acoustic simulation (Steam Audio), procedural sound graphs and production soundscape/listening validation.

## How it gets built

- **Engine or add-on:** Add-on; Steam Audio GDExtension.
- **Depends on:** none

Next steps, in order:

1. Steam Audio integration
2. A listen on Thor
