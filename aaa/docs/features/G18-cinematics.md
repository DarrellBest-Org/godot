# G18 Cinematics

**Rating: 35 / 100.** Goal: 100. Cutscenes, trailers and captured footage.

**Rating basis:** Stock AnimationPlayer and Movie Maker plus our recorded playtests (merged). No sequencer. 30 to 35 (2026-12-21): camera paths (`aaa_cinematics/camera_path.gd`): keys are camera poses; the camera moves on a centripetal Catmull-Rom curve at constant speed with eased ends and turns with a spherical cubic blend; `aaa playtest --camera-path` plays one (with `--record`, the clip), logs every frame's pose and fails a frame within 0.25 m of collision geometry. The pool's fly-through: 30.4 m, 16.2 s (three keys moved on 2026-12-22, clear of the hall's new gallery columns and springboard), through all 6 keys at their headings, cruise speed within 5%, no wall (tests). No shots, takes, focus pulls or timing to music yet.

## What 100 looks like

Sequencer with Movie Render Graph (production-ready in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available)).

## Sub-features a 100 requires

1. Sequencer with shots and takes
2. Camera rigs
3. Offline renders with accumulation (P5)
4. Subtitles (G22)

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- A 30 s trailer renders at 4K from the CLI with exit code 0 (pytest).

## Evidence that proves it

- The trailer

## Where we are

- **Stock Godot 4.7.2:** AnimationPlayer tracks, Movie Maker capture.
- **Ours:** `playtest --record` (merged); camera paths (`playtest --camera-path`, the pool's `flythrough`).
- **Gap to 100:** Sequencer.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P5](P5-depth-of-field.md)

Next steps, in order:

1. Camera path tool (done: `camera_path.gd`)
2. Shots and takes on a timeline (key times, cuts between paths), focus and fov per key
