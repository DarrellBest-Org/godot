# G18 Cinematics

**Rating: 59 / 100.** Goal: 100. Cutscenes, trailers and captured footage.

**Rating basis:** Stock AnimationPlayer and Movie Maker plus our recorded playtests (merged). No sequencer. 30 to 35 (2026-12-21): camera paths (`aaa_cinematics/camera_path.gd`): keys are camera poses; the camera moves on a centripetal Catmull-Rom curve at constant speed with eased ends and turns with a spherical cubic blend; `aaa playtest --camera-path` plays one (with `--record`, the clip), logs every frame's pose and fails a frame within 0.25 m of collision geometry. The pool's fly-through: 30.4 m, 16.2 s (three keys moved on 2026-12-22, clear of the hall's new gallery columns and springboard), through all 6 keys at their headings, cruise speed within 5%, no wall (tests). 35 to 40 (2026-12-22): shots, zooms and focus pulls. A key's metadata `fov` and `focus` move the lens and the sharp plane between keys (stock depth of field, physically scaled blur outside the sharp range); `camera_sequence.gd` plays its camera paths as shots with a hard cut between them. The pool's `trailer`: 3 shots, 14.3 s then (30 s since the trailer entry below): a push in widening 38 to 62 degrees, a focus pull from the duck at 1.3 m to the hall at 9 m, a rise tightening 68 to 48 degrees; cuts, monotonic zooms, the sharp range around the focus distance and no wall are tested, and a render test shows the focus distance deciding which part of the frame has detail (the duck 5.24 against 1.88). 40 to 44 (2026-12-22): shot lengths, holds and takes. A path's `seconds` sets how long the shot takes (the cruise speed is worked out; the pool's push in is 5 s to the microsecond); a key's metadata `hold` stops the camera on that key, easing to the stop and away (the trailer waits 1 s on the duck before the focus pull; in a test, the fly-through set to 30 s with a 2.5 s hold in its middle and 1 s on its last key takes 30 s, at one cruise speed on both sides of the hold); a path with the metadata `take_of` is another version of that shot and plays when the shot's `take` names it (`--set Views/trailer/s3_rise:metadata/take=s3_descend`), under the shot's name in the run's record. The frame after a cut is measured against the same pose 110 frames into a 4 s hold (RTX 3080, 640x360 asked, mean difference in grey levels of 255; two settled frames differ by 0.29): the cut from the corridor into the hall is 13.25 off in its first frame (the error is in the water's mirror image), 6.8 in the next, 3.6 after 10 frames, 1.1 after 30 and at the noise level after about 60, so the test reports an expected failure for that one comparison; the cut inside the hall is clean. No timing to music, no editor timeline and no offline accumulation yet. 44 to 50 (2026-12-22): the trailer. `playtest --camera-path --camera-preroll N --record` draws each shot's first pose N frames before the shot starts and cuts the clip to the path's own frames; with 90 frames the first frames after the corridor-to-hall cut are the settled picture (tested; without pre-roll they were 5 to 13 grey levels off). Recordings are now the size asked for: Movie Maker recorded every clip at the project's 1280x720 whatever `--resolution` said, so a 4K run gave a 720p clip (the harness now sets Movie Maker's size in memory before it starts; not for a project whose stretch mode is `viewport`). A path's last pose is now drawn before the camera goes back (the clip's last frame was the player's view), and the first pose is drawn in its own frame also after other steps. The pool's trailer is 30 s in six shots, and it renders at 3840x2160 from the CLI with exit code 0 (the acceptance line; an opt-in test, `AAA_TRAILER_4K=1`, because it takes about an hour). 50 to 52 (2026-12-22): the first camera rig, handheld. A path's `shake` (degrees) lets the aim wander smoothly, `shake_speed` times a second, the same way every run (`shake_seed`); the position stays on the path. The trailer's fifth shot is handheld at 0.4 degrees: pitch and yaw each stay within 0.4 degrees (the aim within 0.57 of the steady shot), each turns at under 1.9 degrees a second, two runs wander alike and another seed differs (tested). No crane, dolly or look-at rigs yet. 52 to 54 (2026-12-22): a camera that follows a target. A path's `aim_at` (a node, with `aim_offset`) keeps the camera aimed at it with a level horizon while the camera rides the keys' positions. Tested: a target that moves while the camera does stays within 0.01 degrees of the frame's centre over 41 samples with no roll; a target straight overhead still gives a real pose; the pool's `s3_rise` aimed at the rubber duck holds it within 0.01 degrees on every frame and says so in the record; a target that is not there fails the run with its reason. No pool shot uses it yet (set per run with `--set`). No lag or framing rules (the target is dead centre), no crane or dolly rigs. 54 to 57 (2026-12-26): accumulated recordings. `--camera-samples N` draws N frames per clip frame and averages those inside the shutter (`--camera-shutter`, 180 degrees) in linear light, sound cut to match. The pool's fly-through squeezed into 2 s (640x360, 15 fps, RTX 3080): 16 samples are 0.0076 of full light from a 64-sample clip on average (0.0086 when the pool's own motion blur stays at 180 degrees and the samples show as copies; the harness opens it to 360 for the run). Motion blur only: no depth of field by accumulation (P5), no sub-pixel samples for edges. 57 to 59 (2026-12-26): both, with `--camera-fstop F` (P5): each sample from its own point on the lens and its own point within the pixel.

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
- **Ours:** `playtest --record` (merged); camera paths (`playtest --camera-path`, the pool's `flythrough`); shots with cuts, zooms, focus pulls, set lengths, holds and takes (`camera_sequence.gd`, the pool's `trailer`); handheld shake and a camera that follows a target (`shake`, `aim_at`).
- **Gap to 100:** an editor timeline (sequencer), camera rigs, subtitles (G22), timing to music.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P5](P5-depth-of-field.md)

Next steps, in order:

1. Camera path tool (done: `camera_path.gd`)
2. Shots on a timeline (done: cuts between paths with `camera_sequence.gd`, focus and fov per key)
3. Key times and takes (done: `seconds`, `hold`, `take_of` and `take`; the cut-frame check is in and fails on the corridor-to-hall cut). Open: a clean first frame after a cut (the mirror image, then what settles over about 60 frames), for example by drawing a new shot's first pose for some frames that the clip leaves out
4. The 30 s 4K trailer from the CLI (done: `--camera-preroll`, clips cut to the path, recordings at the size asked, the pool's six shots). Accumulated motion blur and depth of field are done too (`--camera-samples`, `--camera-fstop`). Open: averaging while the run draws (every sample is a PNG on disk until the end, too much for 30 s at 4K), a faster way to write 4K frames than Movie Maker's PNGs (about 3 s a frame)
5. Camera rigs (done: handheld `shake`, a camera that follows a target with `aim_at`, off-centre with `aim_frame`; open: crane and dolly rigs, a follow with lag, a pool shot that uses `aim_at`), an editor timeline, timing to music, subtitles (G22)
