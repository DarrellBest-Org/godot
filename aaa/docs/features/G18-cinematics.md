# G18 Cinematics

**Rating: 44 / 100.** Goal: 100. Cutscenes, trailers and captured footage.

**Rating basis:** Stock AnimationPlayer and Movie Maker plus our recorded playtests (merged). No sequencer. 30 to 35 (2026-12-21): camera paths (`aaa_cinematics/camera_path.gd`): keys are camera poses; the camera moves on a centripetal Catmull-Rom curve at constant speed with eased ends and turns with a spherical cubic blend; `aaa playtest --camera-path` plays one (with `--record`, the clip), logs every frame's pose and fails a frame within 0.25 m of collision geometry. The pool's fly-through: 30.4 m, 16.2 s (three keys moved on 2026-12-22, clear of the hall's new gallery columns and springboard), through all 6 keys at their headings, cruise speed within 5%, no wall (tests). 35 to 40 (2026-12-22): shots, zooms and focus pulls. A key's metadata `fov` and `focus` move the lens and the sharp plane between keys (stock depth of field, physically scaled blur outside the sharp range); `camera_sequence.gd` plays its camera paths as shots with a hard cut between them. The pool's `trailer`: 3 shots, 14.3 s then (15.5 s since the entry below): a push in widening 38 to 62 degrees, a focus pull from the duck at 1.3 m to the hall at 9 m, a rise tightening 68 to 48 degrees; cuts, monotonic zooms, the sharp range around the focus distance and no wall are tested, and a render test shows the focus distance deciding which part of the frame has detail (the duck 5.24 against 1.88). 40 to 44 (2026-12-22): shot lengths, holds and takes. A path's `seconds` sets how long the shot takes (the cruise speed is worked out; the pool's push in is 5 s to the microsecond); a key's metadata `hold` stops the camera on that key, easing to the stop and away (the trailer waits 1 s on the duck before the focus pull; in a test, the fly-through set to 30 s with a 2.5 s hold in its middle and 1 s on its last key takes 30 s, at one cruise speed on both sides of the hold); a path with the metadata `take_of` is another version of that shot and plays when the shot's `take` names it (`--set Views/trailer/s3_rise:metadata/take=s3_descend`), under the shot's name in the run's record. The frame after a cut is measured against the same pose 110 frames into a 4 s hold (RTX 3080, 640x360 asked, mean difference in grey levels of 255; two settled frames differ by 0.29): the cut from the corridor into the hall is 13.25 off in its first frame (the error is in the water's mirror image), 6.8 in the next, 3.6 after 10 frames, 1.1 after 30 and at the noise level after about 60, so the test reports an expected failure for that one comparison; the cut inside the hall is clean. No timing to music, no editor timeline and no offline accumulation yet.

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
3. Key times and takes (done: `seconds`, `hold`, `take_of` and `take`; the cut-frame check is in and fails on the corridor-to-hall cut). Open: a clean first frame after a cut (the mirror image, then what settles over about 60 frames), for example by drawing a new shot's first pose for some frames that the clip leaves out
4. The 30 s 4K trailer from the CLI (the acceptance line), with offline accumulation (P5)
