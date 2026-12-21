# Development log

## 2026-12-21: full feature specs at the 2026 bar
- Owner: the catalog was "simplified too much"; "REALLY juice it up with all the latest cutting edge features AAA
  studios use". Moved the catalog into `aaa/docs/features/` (one spec per feature: bar with named engines and games,
  sub-features, acceptance criteria and budgets on RTX 3080 / Thor / Steam Deck, evidence, gap, engine vs add-on,
  dependencies) and kept the rated index in `AGENTS.md`.
- Researched current primary sources: UE 5.6/5.7/5.8 release posts, DLSS 4.5 and DLSS 5 / RTX Kit 2026.3, AMD FSR
  Redstone, id Tech 8 path tracing, SIGGRAPH 2026 Advances, Godot 4.7, Unity 6.4 (list in the features README).
- Added 25 features (R15-R22, P11-P12, G20-G28, T10-T15): many lights, path tracing, neural rendering,
  tessellation, volumetric effects, denoising, VRS, crowds, PCG, facial capture, generative pipeline and others.
  Re-rated 7 existing ones against the 2026 bar. Overall 33 of 77 (was 40 of 52): the drop is the new features.
- Cold review sent it back (factual slips, unmeasurable criteria, ratings above 0 with nothing built, too thin).
  Fixed: DLSS 5 is RTX 50 only and announced for fall 2026; DLSS 4.5's 6x and dynamic frame generation were
  announced for spring 2026, not shown as shipped; MegaLights and UE 5.6 wording now match their pages. Every spec
  now has a Rating basis line, every criterion names a metric from the README's list and its tool (missing tools
  are marked "to build"), and the big specs have 8-11 sub-features with how studios do them and a target. Added
  R23 work graphs, R24 Gaussian splats, P13 input latency, T16 photogrammetry. 31 ratings changed. Now 81
  features, overall 29.
- The per-pass frame budget (14 ms GPU at 1440p HIGH on RTX 3080) is a planning target, not a measurement.

## 2026-12-21: AAA feature ratings, catalog and board
- Rated 52 AAA features 0-100 against the 4.7.2 source on `aaa/4.7`, master, all fork PRs and CONA `main`:
  overall 40 (rendering 39, post 52, geometry and systems 32, tools 47). Judgment, not benchmarks; the only
  real-GPU numbers are walkingcorpses' RTX 3080 pool runs. `aaa/4.7` has no engine patch yet (verified: its log
  ends at upstream's `4.7.2-stable` bump).
- Put the full catalog in `AGENTS.md` and added `BOARD.md` with every open PR as a row and the claim-on-master
  workflow (DECISIONS 2026-12-21).

## 2026-12-19 (second session)
Picked up milestone 1 from the first session (stopped for a model switch). Cloud container, 4 CPUs, no GPU,
llvmpipe Vulkan under xvfb.

- Kit export made byte-identical (verified 3 runs, 26 modules). Kit re-exported, imported cleanly.
- First route run failed at the doorway: a 0.3 m hole under the door (fixed with a threshold), then the runner
  spinning at 3 fps (fixed: one turn per rendered frame). Route passes all 10 checkpoints in 36 s game time.
- Six shots checked by eye: correct, no pause overlay. Plaster blotches read as camouflage at room scale (art
  follow-up).
- Preview bake: `--aaa-bake-quality=low --aaa-bake-texel-scale=0.25`, 870 s, 296 lightmapped meshes, one
  1.1 MB EXR. Baked vs unbaked shots show warm bounce from the sun patches (view_2 SSIM 0.72 against unbaked).
- Wrote `blender.py`, `compare.py`, `service.py`, `cli.py`, `mcp_server.py` (21 tools), and tests. Ruff, ruff
  format and strict mypy clean.
- Acceptance: a magenta tile material fails the pixel check while two clean runs match; a dead work lamp fails
  the route at the breaker (state now reports lamps lit, not just the switch); a bad override, a missing scene,
  a broken launch, a timeout and a killed game all return the right error codes and leave no processes.
- MCP end to end (`tests/test_mcp_e2e.py`): doctor, Blender export, scene edit saved and reopened, live run
  with capture, place, interact, pause, resume, reset, a seeded defect caught then a clean rerun, compare.
  Found and fixed: the scene tool could not save into a new folder.
- Full suite: 37 passed in 6 min; 40 after the review fixes.
- Not done: Thor frame times and MEDIUM bake, a Codex session check, audio, reference-image review of the look.

### Code review (same day)
A review of the branch found ten issues, all fixed with tests where cheap:
`res:///abs` paths escaped the project; Windows had no process-group stop (now `CREATE_NEW_PROCESS_GROUP` +
`taskkill /T`); macOS defaulted to xvfb; a failed re-bake could report OK from the old lightmap (now only data
written since the bake started counts, and a bake error dialog fails it); `create` with a bad root type hung the
scene tool; JSON arrays set vectors to zero and live `set` cleared resources (one converter, `addons/aaa_core/
values.gd`, now serves both); control requests had one 120 s timeout (now per op, and `run_request` takes
`timeout_seconds`); a failed first status left a run alive; one global MCP lock let a bake block `run_stop`
(now one lock for project writers and one per live run).

### Independent quality check (same day): sent back, fixed
A second reviewer found: a fresh clone hung for the whole run timeout (the harness used global class names
that exist only after an import); tools could run Blender scripts and read or write files anywhere; `run_stop`
could wait behind a 30-minute request; the e2e test's "fix" was only a rerun and it compared a shot with itself;
`ruff check .` failed in `blender/pool_kit.py`; tiny images crashed the compare; the control port had no token.
Fixed: preloaded scripts instead of class names, automatic import (stamped), a readiness watchdog; path scope and
opt-in scripts; per-run token; stop without the run lock and with a 5 s quit ask; thread-safe run bookkeeping;
the e2e test now breaks a scene file (sun and lamp off), catches both defects, edits the file back and passes
against a separate baseline run, and a stdio test launches the real server. Kit exports unchanged by the lint
fix (byte-compared). 46 tests pass on a fresh clone with no `.godot/` (9.5 min).

### Milestone 2, cloud part: spots, reports, capture_at, seam test (2026-12-19)
- `--aaa-spot=x,y,z,yaw[,pitch]` (CLI `--spot`, MCP `spot`) starts the player at a place; the `spot` op reads or
  moves it. Python checks the spot before Godot starts (`bad_spot`, exit 2).
- `report` writes reports/<name>/report.json (+ frame.png when rendered) with the note, spot, run, state, log and
  `aaa playtest [--scene ...] --spot=...` to reopen the game there (--scene only for a scene other than the main one). The player settles under gravity between
  requests, so a report's height can differ from the spot asked for by a few mm (the test allows 5 cm).
- `capture_at` renders from any pose with a temporary copy of the game camera, then restores the camera.
- Seam test (`aaa seams`, MCP `seam_test`): for each `aaa_seam` marker, frames 10 um before and after, facing
  forward and back, compared by SSIM (pass >= 0.98). Pool entrance door: 0.9987 / 0.9986 at 320x180 and
  640x360 on llvmpipe (the residue is TAA and fog jitter). The failure path is tested with a stub run whose
  lamp pops past the threshold; no real seam exists in the pool to test against.

### Milestone 2, cloud part: audio P0 (2026-12-19)
- New addon `aaa_audio` (footsteps, zones, director) and a harness event log (`record_event`, `events` op,
  events.json, MCP `run_events`).
- Sounds: 26 footstep takes (shoe on concrete walk and run, two concrete landings, shallow water) from the
  owner's footsteps-movement-sfx pack and two room-tone loops (hull_resonance_wind for the hall,
  ventilation_shaft for the corridor) from deep-sea-horror-sfx, all CC0, sha256 checked against each pack's
  MANIFEST.csv; 1.2 MB in `game/audio/`.
- Pool route, headless: 82 tile steps and 9 water steps (only on the basin floor), steps 0.80 m apart on
  straight walks, no take repeated twice in a row, zones Corridor then Hall. Pushing into a wall for 2 s gives
  at most one step; a 3 m drop logs a landing at over 6 m/s.
- First try left a 15 cm gap between the corridor and hall zones (the wall's thickness in the doorway): the
  listener was briefly in no zone. The corridor box now reaches the wall's middle.
- Not checked: how it sounds. The cloud has no audio device (dummy driver); listening is owed on Thor.

### Milestone 2, cloud part: approved baselines (2026-12-19)
- `aaa baseline check/approve/list` and MCP `baseline_*`, stored in `<project>/baselines/` (with `.gdignore`).
- First version used the compare's verdict, which sent a frame with a big new bright patch to "review" (its
  edges no longer matched). Baseline views have recorded camera poses, so the pose now decides "same view".
- Pool at 320x180 on llvmpipe: the first check reports all six views new, approving that run makes the next
  run pass. No baselines committed (llvmpipe frames are useless on Thor).

### Head bob and engine builds (2026-12-19)
- Head bob in the reference player from distance actually walked (lowest at each 0.8 m stride, matching the
  footsteps; eased in over the first stride; settles to level when blocked or standing). `bob_enabled` turns it
  off. Test: walking dips it within 3.5 cm, pushing into a wall settles it to 0.
- `engine/build.sh` / `install.sh` and `.github/workflows/aaa_engine.yml`: the .NET editor and templates from a
  pinned ref (4.7.2-stable) for Linux, Windows, macOS. The fork's Actions are off (no check runs on any commit),
  so CI is untested until the owner enables them.
- Cloud proof of `engine/build.sh` (Linux, editor only, no LTO, 4 cores): 2,905 compile units, about 35 min,
  163 MB editor (production builds carry no symbols, so `strip` gains nothing). The editor reports
  `4.7.2.stable.mono.custom_build.ed1daf0bf`; a C# test project builds (`--build-solutions`) and runs on it;
  the platform's 64 tests pass with `AAA_GODOT` pointing at it (12.3 min). This run had no AccessKit SDK (the
  script now installs it). Windows and macOS are untested until Actions runs.

### PR 1 re-check follow-ups (2026-12-19)
- Readiness watchdog adapts per machine (`ready_times.json` in artifacts, headless and rendered apart).
- `needs_import()` prunes hidden and `.gdignore` folders (CONA keeps sim and tests under `.gdignore`).
- Writes narrowed: never the platform's own code or docs; `AAA_WRITE_PATHS` widens.

### Reality survey, platform side (2026-12-19)
- `aaa survey` / MCP `survey` (`survey.py`): renders manifest spots with `capture_at`, compares with photos in
  look mode, ranks metrics by how many spots miss them the same way (map-wide at half or more). Tested on stub
  frames (a repeated gap is map-wide, a one-spot gap is not) and on two pool spots against gray stand-ins.
  CONA still needs the spot picker (real coordinates to game cameras) and a licensed photo source.

### Milestone 2 quality check sent back (2026-12-19), fixes
- Engine CI checked out `4.7.2-stable` from the fork, which has no tags (my earlier `ls-remote` showed upstream's
  tags, not the fork's). It now checks out godotengine/godot; a tag `aaa-engine-<ref>-<n>` picks the ref.
- Templates went into `4.7.2-stable.mono`; the editor looks in `GODOT_VERSION_FULL_CONFIG` = `4.7.2.stable.mono`.
  build.sh now takes the name from the editor's own `--version` (the cloud editor prints
  `4.7.2.stable.mono.custom_build.ed1daf0bf`, which gives `4.7.2.stable.mono`). An export of the pool slice with
  templates from a full cloud build is still running; its result gets its own entry.

### Export proof of the template folder fix (2026-12-19)
- Cloud build of 4.7.2-stable (ed1daf0bf0) with build.sh: editor, template_release and template_debug, packaged
  with `templates/version.txt` = `4.7.2.stable.mono`. install.sh put them in
  `editor_data/export_templates/4.7.2.stable.mono/`.
- `godot --headless --export-release Linux` of the pool slice with a minimal temporary preset found the templates
  and wrote `pool.x86_64` + `pool.pck`. The binary is byte-identical to the built `linux_release.x86_64`. It ran
  headless and quit cleanly (exit 0; leak warnings only at exit).
- Cloud gotcha: the session's environment resets kill background builds. Run SCons in foreground chunks of under
  10 minutes; it resumes where it stopped.
- Survey reference photos pass the read scope; the watchdog is timed per project, scene and quality; script
  folders are never writable (the .blend source moved to `aaa/sources/`); baselines ignore driver versions in the
  profile and report engine, driver or API changes; install.sh checks the new editor before swapping; the event
  buffer drops in chunks; actions pinned to commits; tag and refs pass through env.

### Packaged exports as an operation (2026-12-19)
- `export.py` (`Exporter`): `aaa export` / MCP `export` and `export_templates`. Template lookup copies the
  editor's rule (self-contained `._sc_` vs user data folder) and its folder name (`template_version`).
- First try: smoking a release build through the harness timed out at 120 s. The harness ignores `--aaa-*` in
  release builds (no test interface, by design), so the game idled. Release smokes now run `--quit-after`
  and require a clean exit; debug smokes use the harness and need `SMOKE OK`.
- Verified with the cloud-built 4.7.2 .NET editor: Linux release (plain) and debug (harness) exports of the pool
  slice both pass. `tests/test_export.py` (13 tests; the 2 real exports skip without Linux templates installed;
  run with `AAA_GODOT=~/tools/godot-aaa/godot`).

### First three-platform engine run (2026-12-19, tag aaa-engine-4.7.2-stable-1, run 50551415887)
- Windows failed at SCons start: the Direct3D 12 driver needs its SDK (`install_d3d12_sdk_windows.py`), which
  build.sh never installed. macOS failed: "MoltenVK SDK installation directory not found". The 4.7.2 copy of
  `install_vulkan_sdk_macos.sh` installs today's LunarG SDK without the MoltenVK component; upstream master
  names the components. build.sh now installs D3D12 on Windows and ANGLE on both (optional, as upstream).
- Review of that fix: the copied script fetched LunarG's "latest" SDK with no pin or checksum. Replaced by
  `aaa/engine/install_moltenvk_macos.sh`: Homebrew's molten-vk 1.4.2 bottle (arm64_sonoma), sha256 pinned from
  homebrew-core 40bab7895f, passed to SCons as `vulkan_sdk_path`. LunarG and the bottle host cannot be reached
  from the cloud, so the hash comes from the formula, and the first macOS run is its proof. The bottle targets
  macOS 14+. Needs a new tag (`-2`); the cloud cannot run Windows or macOS builds.
- `aaa export` marks its temporary preset; a file with that mark, left by a killed export, is replaced.

### Motion recordings (2026-12-20)
- `recording.py` + `playtest(record_fps=...)` / `--record FPS`. Godot's Movie Maker renders every frame at a fixed
  step, so motion is true to time on any machine. Tried first by hand: the pool route at 15 fps under xvfb on
  llvmpipe wrote 545 frames (36.3 s) plus `frame.wav` in 4 min 49 s; ffmpeg made a 9.9 MB H.264 clip in 6 s.
  The PNG frames took 353 MB, hence frames are deleted once the clip exists.
- Movie Maker ignored `--resolution 640x360` and recorded at 1280x720 (the project's window size).
- Tests: `tests/test_recording.py` (8: clip frame count and even-size padding via ffprobe, sheet size, no-ffmpeg
  fallback, refusals before launch, and a real 2 s recorded run).

### Device input and binding coverage (2026-12-20)
- Harness `device_input` / `bindings`, control ops `device` and `bindings`, MCP `run_device_input` and
  `run_bindings`. `input` presses actions directly; `device` sends the InputEvent a keyboard, pad or mouse sends,
  so a broken or missing binding shows (the result lists the actions the event triggered).
- First version matched actions with `InputMap.event_is_action`, which ignores a stick's direction: left stick
  up matched move_forward and move_back. `event.is_action_pressed(action)` checks the direction.
- Recording review fixes: a truncated frame no longer loses the report (sheet_error), a missing, failing or
  hung ffmpeg keeps the frames with a reason, and a failed, crashed or timed-out run marks the recording partial.

### Camera fitting (2026-12-20)
- `posefit.py`, `Platform.fit_camera`, MCP `run_fit_camera`, CLI `aaa fit-camera`. Score: correlation of blurred
  edge maps (radius 2 and 8 at 160 px wide).
- First search (each parameter up and down, halve all steps when nothing helps) stalled on the pool: yaw and
  field of view trade off, and it crept along that ridge until the budget ran out (yaw 33 for 30, fov 76.5 for
  70, score 0.91). Hooke-Jeeves (repeat a successful move) reached yaw 30.5, pitch -5, fov 71 (score 0.99) in 60
  renders.
- Position free from a guess 1.1 m off: 0.92 at a wrong pose. Fitting the view first, then everything, gave
  0.94 but still 0.9 m off. Kept the two stages; documented that position needs more than one photo.
- A synthetic renderer (pans and zooms a low-passed noise panorama) tests the search in under a second. Sparse
  dots failed as a test scene: no overlap once shifted, so the score had no slope.

### Rubble generator (2026-12-20)
- `addons/aaa_rubble/rubble_field.gd`: volume-filled elliptical heap, buried fragments dropped, MultiMesh per
  cell, size class and one of three fragment meshes (two jittered slabs, a jittered icosahedron). Measured
  headless: 1,000,000 requested on a 12 x 8 m, 2.5 m heap: 269,510 drawn (17,596 large, 68,109 medium,
  183,805 small), 730,490 hidden, 175 MultiMeshes, 0.77 s to generate. Two piles in the pool (60,000 and
  40,000 requested) under broken ceiling tiles; screenshots in the project files (pool-rubble*.png).
- The harness merged each node's state with Dictionary.merge, so a second pile replaced the first. It now
  merges one level deep.
- First headless check printed nothing: `_ready` does not run for a node added in `_initialize`; the check
  calls `generate()` itself.

## 2026-12-20: rubble review follow-ups

- Pile settings are guarded: size limits and exponent ranges in the inspector, clamped at build time, and an
  exponent of -1 takes the log-uniform branch instead of dividing by zero.
- Stats carry a `fingerprint` (a hash over every instance buffer); the seed test now compares every stat but
  `seconds` between two builds of one seed. The 1M build time limit went from 20 s to 120 s for slow CI.
- Measured (not guessed) where the suite's +3.5 min went: not the rubble tests (4 s together) but drawing the
  piles in every rendered picture on llvmpipe. With AAA_RUBBLE_SCALE=0, the posefit test went 196 s to 124 s and the
  broken-material acceptance test 146 s to 115 s; a plain shots playtest only 99 s to 91 s. Tests now set
  AAA_RUBBLE_SCALE=0.1 (conftest), except the rubble test, which asks for full counts.

## 2026-12-20: asset validation (`aaa validate`, MCP `validate_assets`)

- Backlog "Editor tooling" P0 asset validation and P1 diagnostics for missing resources and oversize textures.
- Godot half finds missing dependencies (uids resolved first, path hint second) and files that fail to load.
  Found while building it: a GDScript with a parse error still loads as a Script; `can_instantiate()` is false
  for it, and reparsing tells it apart from an abstract class. Reparsing a script in use (an autoload) fails with
  "Cannot reload script while instances exist", so healthy scripts are never reparsed.
- Python half reads image headers and `.import` files (texture budget, 4x4 alignment for VRAM compression, stale
  imports); no engine needed, so it stays fast on CONA's tree.
- The reference project validates clean (45 files loaded by Godot, 213 scanned). A generated broken project
  reports each planted problem exactly once, and nothing from its `.gdignore` folder.

## 2026-12-20: pool look against Afterlight, and going past it

- Owner: the pool "looks terrible" next to OpenAI's Afterlight frames; then "good improvements but I want godot
  engine to be more powerful than the reference images". Visual quality now leads over tooling.
- Poly Haven CC0 scans fetched through `game/aaa_assets.json` (AssetLibrary, md5-checked, cached, gitignored).
- The 400 m OutsideGround plane at y=-0.25 cut through the drained basin and hid its floor: every basin-floor
  material change looked like it did nothing until it was removed (verified in the render).
- `AaaSunShafts` (compositor effect): the render data's projection already carries the Vulkan y flip, so the
  sun's screen v is 0.5 + ndc.y/2 (verified with a debug render: with the other sign the rays fanned out of a
  sunlit floor patch). Bright surfaces are kept out of the mask by a high threshold (20); the open sky casts.
- `AaaBunting` dressing node; plaster darker and grimier; glass dirt halved; fog density 0.004.
- Side by side: project files godot-aaa/pool-before-after-2.png. Plan: BACKLOG "Beyond Afterlight".
- Cloud frames are llvmpipe at 1280x720 and LOW bake; the real look needs Thor (GPU, MEDIUM bake).
- Later the same day: hanging lamps (Poly Haven), `aaa decal` procedural graffiti (six tags on the pool walls),
  `aaa leaf` + `AaaIvy` procedural ivy, review fixes (fetcher tests, mirror visibility/ownership, per-view sun).
  Failed first tries, kept for the record: a VisibleOnScreenNotifier3D for the mirror (the mirror's own camera
  always sees the plane, so it never turned off); PIL's effect_noise for decals (unseeded, so not reproducible);
  a SceneTree check script that built in _initialize (nodes added to root there do not get _ready yet).

## 2026-12-20: path-traced lighting reference (`aaa reference`)

- New: `aaa reference` / MCP `render_lighting_reference` (reference.py, gdscripts/scene_export.gd and
  clay_scene.gd, blender_scripts/reference_render.py, addons/aaa_render/clay_override.gd). Cycles clay vs the
  game's clay frame, gap per region in stops after matching medians. ~2 min per view in the cloud.
- Verified first: the frames line up (red/cyan overlay, edges match). Blender's sun needed strength pi x energy
  (Godot multiplies directional energy by pi, light_storage.cpp); before that the sunny side looked 1.6 stops hot.
- Found: kit_post_import switched shadows and baked GI off for any mesh holding a glass surface, so the timber
  roof (skylight glass) cast no shadow and was not baked. view_2's worst cell went +3.7 -> +1.1 stops on the
  stale bake. Fixed by splitting glass into a child node (test_glass_is_split_off...). LOW rebake: 21 min.
- After the rebake the shadows match the reference, and the interior is now much darker than Cycles (game
  median 0.14 x the reference): the LOW bake's bounce light is far too weak, and the clay frame's lightmap
  carries real (darker, warm) albedos. Next: clay bake for a like-for-like number, MEDIUM bake on Thor, and
  bounce strength until the interior matches.
- Fresh clone at fe06e56522: 143 passed, 2 skipped (58 min beside the bake).

## 2026-12-20: exposing the pool for its interior

- With the roof shadowing correctly, view_2's median dropped 35x (0.045 -> 0.0013 linear). Lightmap median fell
  0.19 -> 0.085. A +4 stop push of the frame showed the bounce light was all there, only far under the sun:
  the scene was exposed for sunlight. tonemap_exposure 0.85 -> 4.0 (windows and sun patches burn out, as in
  Afterlight). Frames: project files godot-aaa/pool-exposure-fix.png, pool-before-after-4.png.
- Failed: baking a clay variant for a like-for-like gap. clay_scene.gd packs an instance of the pool, which saves
  as a scene inheriting pool.tscn; the editor bake then wrote pool.exr and pool.lmbake (the real ones; restored
  from git) and reported no new lightmap after 34 min. A clay bake needs a standalone copy, not an inherited one.
- aaa_bake now waits up to 600 frames for a scene to open (a 24 MB scene took longer than 10).
- Clay mode also turns off glow and colour grading (adjustment contrast 1.22 had been in the game's clay frame).

## 2026-12-20: review leftovers from PR 4, and a like-for-like lighting number

- test_the_search_finds_a_pool_view_again failed on a fresh clone (yaw 34 vs 30). Root cause, from the fit
  history: the pattern search stopped at yaw 34 / fov 78 (score 0.81) because a wider view is partly made up for
  by turning, and from there no single-parameter move scored better. The search now tries every two-parameter
  diagonal at the current steps before halving them: it returns yaw 30 / pitch -5 / fov 70, score 0.9997. New
  unit test (a sharp diagonal valley) fails without the change and passes with it. Evidence: project files
  godot-aaa/camera-fit-fix.png.
- blender/pool_kit.py: ruff format, one unused unpacked name. Kit export stays byte-identical (test passes).
- Clay lightmap, measured: a LOW bake of the clay variant, rendered with that bake, against Cycles on view_2:
  mean gap 1.09 stops (1.73 against the real-albedo bake), tint now matches, and at equal exposure the game's
  interior is about 1.4 stops darker than the path tracer (exposure ratio 1.755 at the game's 4.0 against
  Cycles at 0.85). Project files godot-aaa/clay-bake-vs-cycles.png. Observed, LOW bake on llvmpipe only.
- Still broken: baking a clay variant through the editor writes the real pool.exr and pool.lmbake (restored from
  git both times), even when the variant is a standalone scene with its LightmapGI emptied. Not yet traced;
  the measurement above used that accidental bake and was then reverted.

## 2026-12-20: self-explanatory reference evidence

- Review nit on PR 5: the clay-bake comparison image had no labels and no numbers. `aaa reference` now writes
  `evidence.png` (labelled frames, edge overlay, stop heatmap, footer with the gap and the render setup).
  The overlay showed the framing already matched; only the labels and numbers were missing. Regenerated for
  view_2 from the earlier run: mean gap 1.09 stops, game 0.8 stops brighter at its own exposure.

## 2026-12-20: Windows support (contributor PC: Windows 11, RTX 3080, Godot 4.7.2, Blender 5.2.6)

First run of the platform on Windows and on a real GPU. Branch `claude/windows-support`. Marked **verified** (measured
or tested here), **observed** (seen once, not tested) or **guessed**.

- Full suite on the contributor's checkout before the fixes: 147 passed, 4 failed, 4 skipped in 10 min 40 s. The 4
  failures and what they were (verified):
  - `test_an_include_that_leaves_the_folder_is_refused[/etc/passwd]`: a real hole. `Path("/etc/passwd").is_absolute()`
    is False on Windows (no drive), so `folder / name` resolved to the drive root and the fetcher wrote there (the
    run left `C:\etc\passwd`, 3 bytes of test data; deleted). Now refused by `Path.anchor` and a resolved-containment
    check. New Windows cases (`C:outside.bin`, `C:/outside.bin`, `..\..\outside.bin`); the old code fails two of them.
  - `test_a_self_contained_editor_reads_templates_beside_itself`: Windows makes symlinks only in Developer Mode or as
    admin. The direct path is now checked first and the symlink half skips when it cannot be made.
  - `test_a_broken_ffmpeg_keeps_the_frames_and_says_why[failing]`: the fake ffmpeg was a `#!/bin/sh` script. A `.cmd`
    on Windows.
  - `test_the_search_finds_a_pool_view_again`: camera fit stops short on GPU frames. Fixed on master by PR 5
    (two-parameter diagonals), which landed while this branch was in review.
- UTF-8 (verified): Godot writes UTF-8; Python on Windows read and wrote text as cp1252, so non-ASCII in logs, result
  files or reports came out garbled (`Größe` as `GrÃ¶ÃŸe`) or raised. Every `read_text`, `write_text` and `text=True`
  pipe in `src/` and `tests/` now names UTF-8 (ffmpeg pipes also `errors="replace"`). Test
  `test_utf8_output_survives_the_pipe_and_the_log` fails on the old code.
- Off-screen test windows (verified): rendered runs opened a 1280x720 window on the desktop of the person using the
  PC. `AAA_OFFSCREEN=1` now starts Godot minimized without focus (STARTUPINFO) and restores it left of every monitor.
  Failed tries, kept for the record: Godot's `--position -32000,-32000` (Godot clamps a new window's corner onto a
  screen, `DisplayServerWindows::_create_window`); `SetWindowPos` after launch (lands only when Godot reads its
  messages, about 6 s later after loading: the window sat centred on the main monitor that long);
  `SetWindowPlacement` with a fully off-screen rectangle (Windows pulls it back to 0,0); queued restore then move
  (one 3 ms sample on the monitor in 3 of 5 runs). Kept: restore by `SetWindowPlacement` to a rectangle whose only
  pixel column on a monitor is the invisible resize border, then a queued move fully off. Sampled every 3-5 ms: never
  on a monitor (DWM frame bounds) in 6 of 6 runs (taskbar at the bottom; a taskbar docked left or top is handled by the work-area offset a placement needs, guessed from the Windows docs, not tested); the shots of all 7 views are bit-identical to an on-screen run
  (SSIM 1.0, mean error 0). `tests/test_offscreen.py` launches Godot and fails without the watcher.
- Resolution (verified): asking for 2560x1440 on a 2560x1440 monitor drew 2560x1421 (Windows shrinks a window that
  does not fit). The run record had the true size; playtest now adds `resolution_warning`.
- After the fixes, same checkout: 155 passed, 0 failed, 5 skipped in 10 min 38 s (with an early posefit fix
  applied, since found unreliable). Fresh-clone numbers for this branch alone are in its PR.
- GPU numbers (verified, RTX 3080, LOW bake from git, quality high, the 10-checkpoint route, 30 s perf):
  1920x1080: frame median 4.71 ms, p95 6.58, p99 7.22, max 15.21, GPU median 3.99 ms, video memory 2394 MiB.
  2560x1421: frame median 7.22 ms, p95 9.26, p99 9.91, max 11.99, GPU median 6.27 ms. 683 draw calls, 1.04 M
  primitives. (`perf` ran in the same run as the route; vsync off.)
- Observed: a MEDIUM bake (texel 1.0, 4 bounces) takes 13.5 s here and barely changes the interior's brightness
  (view medians move by 1 of 255), so the dark interior is not a bake-quality problem; PR 4's exposure change is the
  answer for that. The bake itself waits for PR 4 (backlog, "Windows").
- Review (a second agent, cold, 2026-12-20) found and this branch fixed: the resolution warning read the stretch base
  size, so a stretching project would be warned on every OS (the harness now records `window_size` and the warning
  reads that); the placement rectangle was in screen, not workspace, coordinates; a docstring described a dropped
  approach; `git status` output was decoded without `errors="replace"`; an NTFS stream name (`x.png:hidden`) passed
  the asset path check (it stayed inside the folder). Each has a test that fails without the fix, except the
  coordinates (needs a docked taskbar) and the docstring.
- Fresh-clone QA found `test_a_fresh_clone_imports_then_runs` failing about 2 runs in 3 on this PC: Godot 4.7.2
  exits with 0xC0000005 (access violation) after `--import` on a project with no `.godot`. Plain Godot without the
  platform does it too (verified: 1 of 5 raw `--headless --import` runs on fresh copies). The crash leaves
  `.tmp` files of the sun-shaft shaders in `.godot/imported`, so it happens while the last files are written, not
  strictly at quit. `aaa import` now runs the import again on exactly that exit code, at most twice, and reports it
  in `engine_warnings`; any other failure still fails. Verified: the new test fails on the old code; 6 real
  `aaa import` runs on fresh copies all ok, one after two crashes; that copy has every imported file the others
  have and its shots playtest passes (7 views, RTX 3080). Not reported upstream yet.
- Final QA found the other face of it: Godot hung mid-import on a fresh clone (log ends at `pool_steps_2.glb`, 79%,
  "Importing Scene...", then nothing for 15 minutes until the timeout; 316 of about 396 files written). `process.run`
  now takes `quiet_timeout` (stop a run that prints nothing for that long, code `stalled`), and `aaa import` uses
  300 s on Windows only and reruns a stalled import like a crashed one (at most 2 reruns in all, named in
  `engine_warnings`). Off Windows nothing changes: one slow file may stay silent for minutes there. The 300 s rests on
  one project: a normal import of the pool was never silent for more than 3.4 s.
  Tests: a child that prints once and sleeps is stopped in seconds; a stalled import is rerun. Both fail without the
  change.

## 2026-12-20: octahedral impostors (contributor PC: Windows 11, RTX 3080)

Branch `claude/impostors`, first half of backlog look item 4 (trees outside the windows need far models).
**Verified** unless marked.

- `aaa impostor` / MCP `bake_impostor` (impostors.py, gdscripts/impostor_bake.gd) and
  `addons/aaa_render/shaders/impostor.gdshader`; details and numbers in COMMANDS.md "Impostors".
- Built in steps, each measured with `impostor_check.gd compare`:
  1. Albedo, normals, 4-frame blend. Test model at a 30 degree close view: IoU 0.81-0.94, ghosting at 50 degrees.
  2. Per-frame re-projection onto each frame's plane: no change. The ghosting is parallax, not the plane.
  3. The Poly Haven shrub scored IoU 0.34-0.52, shifted. Part was the check: a 30 degree view at 4 radii shows
     perspective inside the model, which orthographic frames cannot have. The check now looks from about 20
     radii with a 6 degree lens, as impostors are used. Still 0.40-0.62: parallax between frames (7.5 degrees
     apart, the shrub 0.58 m deep) moves leaves about 15 px, and the alpha cut keeps only where frames overlap.
  4. A depth pass in the normal atlas's alpha, and three ray steps to the stored depth per frame: shrub
     0.72-0.80, test model 0.95-0.98 at every pitch, 50 degrees included.
  5. In a field of 400 copies the impostors read thinner (alpha-test mips). Alpha grows with mip level:
     `mip_coverage` 0, 0.15 and 0.25 measured against the meshes (non-ground pixels 0.357/0.401/0.418 vs 0.382,
     mean luminance 138.4/134.2/132.5 vs 134.1); 0.15 is the default.
- Test (`tests/test_impostors.py`): bakes the test model, compares nine far views: IoU >= 0.92, colour <= 0.06.
  It fails without the depth step (IoU 0.87) and with a flipped frame (0.39). The test model has a red box at +X
  and a blue box at -Z, so a turned or mirrored frame shows in colour.
- Bench, 400 shrub_04 with sun shadows, 1280x720: GPU 2.34 -> 0.21 ms, 12.5 M -> 2,046 triangles.
- Review (cold, other agent) found a bug: an orthographic camera (a directional light's shadow cascade) was
  followed toward its position, not along its axis, so copies far from the cascade centre cast shadows from the
  wrong frame. Reproduced with two new orthographic views, the model 20 radii off-centre: IoU 0.51-0.60, fixed
  0.97. (A first try used `Camera3D.h_offset` to shift the picture; it moves the render transform back, so the
  model was never off-centre and both shaders passed. A wide picture, cropped, does it.) Also from the review:
  an 85 degree view, the mip level from screen derivatives (`textureQueryLod` is missing in GLSL ES), the model
  root's transform reset before baking, `res://` required for the prefix.
- Not done: trees in the pool (follow-up PR), self-shadowing, views from below, Linux run.
- Observed: a small colour fringe where two boxes overlap between frames (third pair of the test model in
  `docs/images/impostors.jpg`).
- Follow-up, found baking Poly Haven `jacaranda_tree` for the pool (18 m, 312k triangles): the normal pass
  flipped back-face normals a second time (Godot already turns NORMAL toward the camera for `cull_disabled`,
  `scene_forward_clustered.glsl`), so a leaf card's back was stored as if lit from behind; and it ignored the
  materials' normal maps and UV scale. Fixed (normal map applied as Godot does). The test model's alpha card is
  bigger so its back face counts: colour difference max 0.074 with the old baker, 0.035 now (limit 0.06).
  Shrub colour 0.079-0.132 to 0.061-0.097. `impostor_check` also reports `colour_difference_blocks` (4x4 pixel
  averages): the tree scores 0.13-0.16 per pixel but 0.04-0.07 in blocks, the rest is leaf shimmer the mesh shows
  per pixel and the atlas filters.
- Observed, not fixed: in sunlight the tree impostor is brighter than its mesh (mean 76 vs 57 of 255), the
  canopy's shadows on itself (listed under "not done" above). With ambient light only they are close (26 vs 23).
  Baking SSAO into the albedo was tried and changed nothing measurable, so it was taken out.
- Albedo atlas now VRAM-compressed (S3TC, 12.6 MB on the GPU for 12 x 256 px frames, was 50 MB), the normal +
  depth atlas still lossless. Measured on the jacaranda: IoU 0.808-0.940 and block colour 0.044-0.071 lossless,
  0.044-0.072 albedo compressed, 0.044-0.080 both compressed. The old "VRAM compression smears the normals"
  comment had no measurement behind it; for the albedo it does not hold.
## 2026-12-20: water stains, cracks and a decal scatter (contributor PC: Windows 11, RTX 3080)

Branch `claude/decal-scatter`. **Verified** unless marked.

- `aaa stain` and `aaa crack` (MCP `make_stain_texture`, `make_crack_texture`; decals.py). Stain look from how
  water stains form: minerals are left where the drying edge stops (the "coffee ring"), one line per wet-dry
  cycle; on plaster the salts dry pale (efflorescence) on the dry side of the line. First version read as smooth
  parabolas with parallel rings (blurred white noise is too flat); fractal noise from upscaled coarse grids made
  the outline, each tide line and the mottling irregular. The first in-game shots showed the stains barely
  visible on the pool's brown plaster: darker damp patch, pale salt bloom and a soft top edge (the straight top
  read as a box) fixed it. Cracks needed a thicker core to read at 2.5 m.
- `AaaDecalScatter` (addons/aaa_dressing): reads mesh triangles under a target (no physics), filters by facing,
  box and face size (wall end caps at corners took decals until faces under half the smallest decal's area were
  dropped), area-weighted seeded picks with a spacing. Test (`dressing_check.gd`): a wall slab and a floor slab;
  same seed same 10 placements, another seed different, wall normals horizontal, floor decals on the top face,
  spacing kept. The test fails without the node (the check script cannot build it).
- Pool: three scatters in build_pool.gd's DECALS table (10 stains on the upper walls, 12 wall cracks, 10 floor
  cracks), 7 decal textures (1.0 MB). All 32 placed (probe). Close-ups before/after from the same cameras:
  `docs/images/decal-scatter.jpg`. In the seven review views the change is small (under 1,300 pixels moved by more
  than 8 levels per view): decay at a distance, not a new look.
- Cost, 1080p `--quality high` route perf, back to back: frame median 5.06 -> 5.05 ms, GPU 4.27 -> 4.25 ms, load
  2041 -> 2091 ms (the triangle scan).
- pool.tscn was not rebuilt: rebuilding it from the unchanged build_pool.gd on this PC changed 635 hunks of mesh
  data embedded from the Poly Haven props (their glTF import differs on this machine; **guessed**: the platform).
  The Decals nodes were taken from a temporary build and spliced in (ext_resource ids renamed `decals_N` by hand;
  the next real rebuild renames them, harmless), so the scene diff is only the new nodes and their resources.
- Review (cold, other agent) sent it back with three bugs, each reproduced by a new case in `dressing_check.gd` that
  placed **0 of 10** before the fix and 10 of 10 after: a 4 m box over a 30 x 30 m floor (a triangle was kept only
  with a corner in the box; now any overlap, weighted by its share in the box and sampled inside the clipped box,
  since plain rejection on a 900 m² triangle hit 3 of 10 in the allowed tries); a 6 x 6 m floor of 0.005 m²
  triangles (the minimum face area was half the smallest decal; now `min_face_area`, default 0, and the pool sets
  its old values); a mirrored floor (negative scale reverses the winding; the normal is flipped). Also: only
  triangle surfaces of an ArrayMesh are read, and a warning when fewer than `count` are placed. Pool still places
  all 32; the evidence picture was reshot after the fix (before = the base branch's pool.tscn). Perf numbers above
  are from the first version (same decal count).
## 2026-12-20: the bake waits for the editor's reimports (contributor PC: Windows 11, RTX 3080)

Branch `claude/bake-import-race`. **Verified** unless marked.

- On a GPU a bake is fast (MEDIUM pool: 13 s) and ended while the editor was still reimporting the textures that
  opening the scene showed to be used in 3D (97 on a fresh pool). The editor then could not import the new
  lightmap: "Attempted to call reimport_files() recursively". Seen two ways: BAKE FAIL ("wrote no new lightmap")
  when no lightmap was imported before, and BAKE OK with the previous lightmap still imported (the game kept
  loading the old one: pool.exr's imported copy had 12 slices for 2) when one was. The cloud's 21-minute LOW bake
  always finished after the reimports, which is why it never showed.
- Fix in `addons/aaa_bake`: before baking, wait until the editor has neither scanned nor imported for 30 frames
  (at most 3600 s, `IDLE_TIMEOUT_SECONDS`); after saving, reimport the lightmap files, wait again, and fail unless each imported copy's
  source md5 is the md5 of the file on disk.
- New `tests/test_bake.py`: a tiny project of its own (the bake plugin, 30 fresh 2048 px textures, a lit scene)
  bakes once, makes the textures new again, moves the sun, bakes again, and checks the game would load the second
  lightmap. Old plugin: 3 of 3 runs fail (BAKE FAIL, "reimport_files() recursively" in the log). New plugin: 2 of 2
  pass, about 44 s each. With 6 textures the reimports finished first and the old plugin passed, so the count
  matters.
- Used for real: `aaa bake res://slices/pool/pool.tscn --quality medium` on the current master: BAKE OK 13.0 s
  (25 s with editor start), log free of the recursive reimport, imported md5 = file md5.

## 2026-12-20: the downloads' import settings are kept in git (contributor PC: Windows 11, RTX 3080)

Branch `claude/polyhaven-imports`. **Verified** unless marked.

- Found while checking the first GPU baselines from a fresh clone: SSIM 0.967 to 0.997 there (view_6 under the 0.97
  threshold) against 1.0 in the tree they were approved in. Cause: `assets/polyhaven/` was ignored whole, so a
  clone fetched the files and Godot imported every texture as 2D (`compress/mode=0`, no mipmaps). Only when an
  editor opened a scene using them (a bake, for one) did it log "Texture detected as used in 3D" and reimport 97
  of them with mipmaps, VRAM compression, and for 32 normal maps `normal_map=1` (30 with roughness filtering).
  Games and playtests run from a clone that never opened the editor rendered the 2D imports.
- Fix: `.gitignore` keeps the downloads out but lets their `.import` files in (125 files: 98 textures, 26 glTF,
  1 HDR), copied from a tree where the editor had done the detection. Godot uses an existing `.import` for a new
  source file; a `.import` whose source is not fetched yet is left alone (`_delete_internal_files` only runs for
  files the editor saw and then lost). The two maps no material uses (concrete_wall_003 arm, nor_gl) stay 2D.
- New test `test_the_downloads_import_settings_are_in_git` (offline, git-tracked files only): fails without the
  files ("concrete_wall_003"), passes with them.
- Observed, not changed: `aaa validate` on a clone before `aaa fetch` warns `stale_import` for these files (a
  warning; every Godot command fetches first).
## 2026-12-20: gap numbers carry their exposure; framing is measured

- PR 6 review: the log's "1.4 stops darker" and the sheet's "0.8 stops brighter" looked contradictory, and the
  edge overlay looked misaligned. Both explained, now printed on the sheet:
  - Same data, different exposures. The game frame was rendered at exposure 4.0 and Cycles at 0.85, a 2.24-stop
    difference: 0.8 brighter as rendered is 1.4 darker at equal exposure. `aaa reference` now reports
    `equal_exposure_stops` and prints both exposures.
  - Framing measured, not eyeballed: `framing_offset` fits the edges and finds the view_2 frames aligned (shift
    0,0 px, scale 1.000, match 0.71). The red-only and cyan-only edges are shading (shadow and sun-shaft edges
    differ), not camera error. Verified on the v2 clay-bake frames.

## 2026-12-20: clay bakes no longer overwrite the source lightmap

- Cause (verified): the editor reopens the last session's scenes after it starts and makes the last current one
  active. `.godot/editor/editor_layout.cfg` had pool.tscn current, so when that restore landed after aaa_bake
  opened pool_clay.tscn, the Bake button baked pool.tscn and wrote pool.exr/pool.lmbake (reproduced once more at
  texel 0.05: pool.exr rewritten, the plugin reported "the bake wrote no new lightmap").
- Fix: aaa_bake waits until the open scenes stop changing before opening its scene, and refuses to press Bake if
  the edited scene is no longer the one it prepared. Rerun: wrote only pool_clay.exr/.lmbake (6.5 min at texel
  0.05, LOW), pool.exr and pool.lmbake untouched. clay_scene.gd now saves a standalone variant with an empty
  LightmapGI (an inherited one was a red herring, kept because a standalone file is simpler to bake).

## 2026-12-20: lens character: anamorphic streaks, chromatic aberration, film grain (contributor PC: RTX 3080)

- Built `AaaLens` (addons/aaa_render/lens.gd, four compute shaders), backlog "Beyond Afterlight" item 5, the
  lens half. Stock Godot 4.7 has glow but no streaks, no chromatic aberration and no grain. Same structure as
  AaaSunShafts: a CompositorEffect before tonemapping, half-resolution bright pass, blurs, composite.
- Verified (`tests/test_lens.py`, RTX 3080): streak +69/83/108 of 255 along the lamp's row 60 px out, 0 above and
  below; aberration 0.01 moves red and blue apart 2.07 px at 102 px from the centre (2.04 expected); grain 0.1
  measures 0.040 stops (0.041 expected); all at 0 leaves the frame identical. Without lens.gd the test fails (the
  check script cannot find `AaaLens`).
- Failed first try, kept: the grain bound was set in 8-bit levels on a background of `Color(0.18)`. That colour is
  sRGB, linear 0.027, and grain that deep in the shadows is under a level after encoding (std 0.74 levels against
  1.3 guessed). The test now measures in linear stops on an sRGB 0.5 background.
- In the pool (before/after shots, quality high, 1280x720, `docs/images/lens.jpg`): a faint blue streak through the
  sun in view 7, a one-pixel red/blue fringe on the mullions at the frame's edge in view 2, grain not visible at
  that size. Mean change per view 0.6-3.1 of 255. Kept subtle on purpose; the owner judges the strength.
- Cost (route, perf 30 s, quality high, 1920x1080, two runs each): GPU median 5.39/5.30 ms without, 5.54/5.44 ms
  with; frame p95 8.81/8.70 vs 8.96/8.88 ms; texture memory +35 MB measured, of which the full-resolution copy
  and two half-resolution buffers explain 25 MB (16.6 + 2 x 4.1); the other 10 MB is not traced.
- Review (cold, separate agent): no serious bugs. Fixed: seed cast for negative values, frame counter wrapped
  below 2^24, RIDs freed on the render thread, two test assertions that could not fail (the lamp check now
  measures the vertical fringe 51 px below the centre: red-blue about 1 px). Same free-on-main-thread pattern is in
  AaaSunShafts: left for its own change.
- Stacked on `claude/impostors` for `Platform.build(..., rendered=True)`, which the check needs.

## 2026-12-20: auto exposure for interiors (contributor PC: RTX 3080)

- Godot's own auto exposure (read in `luminance_reduce.glsl`): the linear mean of max(R, G, B) over the frame, eased,
  never snapped. Measured in the check scene, a window 50x the wall on 12 % of the frame darkens the wall by 2.48
  stops. Built `AaaAutoExposure` instead (histogram of log luminance, bright and dark tails left out, centre
  weighted, clamped around the authored exposure, snaps on camera jumps).
- Verified (`tests/test_exposure.py`): window shift 0.000 stops; clamp 1.502 of 1.5; easing 1.482 one frame after a
  change, 0.009 after 2 s; jump snapped 1.502. Without auto_exposure.gd the test fails.
- Found while calibrating: the meter saw two views alternating. The planar reflection's camera ran the world's
  compositor, so the puddle mirror got sun shafts and grain of its own before the main frame added them again.
  Fixed by an empty compositor on the mirror camera (the engine prefers the camera's).
- Pool key -5.3: the mean of the five hall views (-5.73 to -4.80), which exposure 4.0 was tuned for. Calibrated with
  a scratch build that read the meter back each frame (not committed: a readback stalls the GPU).
- Pool, before and after (quality high, 1280x720): medians entrance 3.7 -> 25.3, sunlight 52.0 -> 72.3, shadows
  73.7 -> 64.3, wet tile 83.0 -> 60.3, reflections 79.7 -> 63.3, materials 41.0 -> 62.3, backlit 110.7 -> 63.3;
  clipped pixels 0.0-0.4 % -> 0.0-0.4 %. Two runs: shots within 0.03 of 255 (grain). GPU (a separate run: route, perf 30 s,
  1920x1080): within noise (medians 6.21/5.48 ms without, 5.22/5.86 with).
- Review (cold, separate agent): no serious bugs. Fixed: stereo meters the first eye and exposes every eye alike;
  shaders freed even when the effect dies before its first frame; snap_angle 90 (45 a frame is a fast flick at
  30 fps); ignore ranges capped at 0.45 each; the test checks the window was drawn and eases at speed 1 so a slow
  frame cannot fail it. Kept, marked `shortcut:`: a bin cut by a cut-off adds its whole mean.
- Observed, not fixed (PR 16): the lens streak from a puddle highlight runs across the whole width of view 4 as a
  thin blue line.
- Owner to judge: the hall now looks more even. Views 3-5 are a little darker and the view into the sun has lost
  some glare. The sun shafts and the windows' detail read better.
## 2026-12-20: streak cap; edited compute shaders are re-imported

- In the pool's view 4 a sun glint on the wet deck drew the lens streak across the whole frame: a blue line 58.8 of
  255 along row 667. A higher threshold (12) and a shorter streak (0.1-0.12) left it in place: the glint is far
  above any threshold, and the third blur pass reaches the frame's width whatever the length. Fixed by
  `streak_cap` (default 4.0, linear luminance above the threshold that one pixel may throw). Shots at cap 4.0 and
  uncapped, each compared with a cap-1.5 shot (blue channel, of 255): view 4's line row 58.8 uncapped, and at cap 4
  the brightest streak row anywhere is 8.2 (no line); the sun's streak in view 7 is 5.4 uncapped and 1.1 at cap 4,
  so the pool's streaks are now faint (`streak_intensity` is the knob; a large area just above the threshold can
  still add up, so look before raising it). Test: a 4000x lamp streaks the same as the 40x one (uncapped: the row
  clipped white).
- Found on the way: an edited `.glsl` compute shader kept running its old import, because `needs_import` did not
  count `.glsl` (Godot imports them as RDShaderFile). Added; `test_needs_import_sees_changed_sources_but_not_gdignored_ones`
  fails without it. Side effect, on purpose: a `.glsl` that does not compile now fails every run's import until it
  is fixed (before, the run used the last good import without saying so).

## 2026-12-21: review on PR 16: lens RIDs freed, bad pixels guarded, an exaggerated frame

- `lens.gd` captured copies of its RIDs at free time; freed before the render thread ran `_create_pipelines`, they
  were all empty and the shaders and sampler leaked. It now captures the `_owned` array, which `_create_pipelines`
  fills, as `auto_exposure.gd` does. Not tested directly (no leak counter exposed); same pattern as PR 17's.
- `lens_bright.glsl` drops NaN and infinite pixels: an infinite one became NaN (inf * 0) and streaked its row.
  `lens_check.gd` adds `streak_nan` (a box drawing 1/0); `tests/test_lens.py`: the row beside it changed by 127
  levels with the old shader (fails), 0 now.
- `docs/images/lens-exaggerated.jpg`: views 4 and 7, lens off, the pool setting, and exaggerated (streak 2.0 at
  threshold 2, aberration 0.01, grain 0.15). Mean absolute change against off: pool setting 2.69 and 1.71 levels,
  exaggerated 12.29 and 6.58. RTX 3080, MEDIUM preset.
## 2026-12-21: impostors lit at their surface, not on the flat quad (found checking PR 15 from outside)

- Seen (verified): the pool's jacaranda impostors, viewed from outside the north wall, had hard-edged dark wedges
  across their canopies that the real meshes do not. The shader lit and depth-tested each pixel on the quad
  through the model's centre: the quad facing the camera and the shadow pass's quad facing the sun cross, and the
  half of one behind the other was shadowed.
- Fix: each frame's ray march already finds where the view ray meets the stored depth; the blended hit point is
  now `LIGHT_VERTEX` and `DEPTH` (in the shadow pass too). No early depth test for impostors (they write DEPTH).
- Test: the compare views now have the sun's shadows on. Old shader: colour difference up to 0.066 (fails the
  0.06 limit); new: IoU 0.960-0.983, colour 0.010-0.037. RTX 3080. Also `scipy` declared (review on PR 14).
## 2026-12-21: review on PR 13: a stain and a crack up close in good light

- `docs/images/decal-scatter-closeup.jpg`: a scratch script framed each wall stain (9) and wall crack (12) from 2 m
  along its normal, with the scatter's decals on and off, and the best-lit, most-changed of each were kept:
  `stains_06` (frame mean 151.5 of 255, the decal changes the middle by 6.23 levels on average) and
  `wall_cracks_07` (133.0, 2.10; shown as a 2x centre crop). Observed: the cracks stay faint even in good light
  (most change their frame by under 0.6 levels); stronger cracks would be an art call.
- Review nit (setting `target` in the tree rebuilds twice): kept. The deferred rebuild from `_ready` is what sees
  meshes other generators build in their own `_ready`; without it a scatter set up early misses them.
