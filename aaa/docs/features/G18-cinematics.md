# G18 Cinematics

**Rating: 44 / 100.** Goal: 100. Cutscenes, trailers and captured footage.

**Rating basis:** Stock AnimationPlayer and Movie Maker plus our recorded playtests (merged). No sequencer. 30 to 35 (2026-12-21): camera paths (`aaa_cinematics/camera_path.gd`): keys are camera poses; the camera moves on a centripetal Catmull-Rom curve at constant speed with eased ends and turns with a spherical cubic blend; `aaa playtest --camera-path` plays one (with `--record`, the clip), logs every frame's pose and fails a frame within 0.25 m of collision geometry. The pool's fly-through: 35.6 m, 18.8 s, through all 6 keys at their headings, cruise speed within 5%, no wall (tests). 35 to 40 (2026-12-22): shots, zooms and focus pulls. A key's metadata `fov` and `focus` move the lens and the sharp plane between keys (stock depth of field, physically scaled blur outside the sharp range); `camera_sequence.gd` plays its camera paths as shots with a hard cut between them. The pool's `trailer`: 3 shots, 14.3 s: a push in widening 38 to 62 degrees, a focus pull from the duck at 1.3 m to the hall at 9 m, a rise tightening 68 to 48 degrees; cuts, monotonic zooms, the sharp range around the focus distance and no wall are tested, and a render test shows the focus distance deciding which part of the frame has detail (the duck 5.24 against 1.88). 40 to 44 (2026-12-22): shot lengths, holds and takes. A path's `seconds` sets how long the shot takes (the cruise speed is worked out; the pool's push in is 5 s to the microsecond); a key's metadata `hold` stops the camera on that key, easing to the stop and away (the trailer waits 1 s on the duck before the focus pull; a 2.5 s hold in the middle of the fly-through keeps its 30 s length and one cruise speed on both sides, tested); a path with the metadata `take_of` is another version of that shot and plays when the shot's `take` names it (`--set Views/trailer/s3_rise:metadata/take=s3_descend`), under the shot's name in the run's record. The frame after a cut is measured against the same pose a second into a hold: the cut from the corridor into the hall leaves 11.3 grey levels of the previous shot in its first frame (the water's mirror image) and needs 26 frames to settle, so that test is marked as an open defect; the cut inside the hall is clean. No timing to music, no editor timeline and no offline accumulation yet.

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
- **Ours:** `playtest --record` (merged); camera paths (`playtest --camera-path`, the pool's `flythrough`); shots with cuts, zooms, focus pulls, set lengths, holds and takes (`camera_sequence.gd`, the pool's `trailer`).
- **Gap to 100:** Sequencer.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P5](P5-depth-of-field.md)

Next steps, in order:

1. Camera path tool (done: `camera_path.gd`)
2. Shots on a timeline (done: cuts between paths with `camera_sequence.gd`, focus and fov per key)
3. Key times and takes (done: `seconds`, `hold`, `take_of` and `take`; the cut-frame check is in and fails on the corridor-to-hall cut). Open: a clean first frame after a cut (the mirror image, then what settles over 26 frames), for example by drawing a new shot's first pose for some frames that the clip leaves out
4. The 30 s 4K trailer from the CLI (the acceptance line), with offline accumulation (P5)
