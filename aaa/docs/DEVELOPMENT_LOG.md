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
## 2026-12-20: pool MEDIUM lightmap and the first GPU baselines (contributor PC: Windows 11, RTX 3080)

Branch `claude/pool-medium-bake` (stacked on `claude/bake-import-race`, whose fix the bake needs). **Verified.**

- `aaa bake res://slices/pool/pool.tscn --quality medium` (texel scale 1.0, 4 bounces): BAKE OK 13.0 s; the
  imported copy's md5 is the file's. The bake is deterministic: the same md5 (`b6bfcb15`) as a MEDIUM bake made
  before PR 4 (PR 4 changed exposure, not what is baked). `pool.exr` grows from 1.46 MB to 11.8 MB (LOW packed 12
  slices; MEDIUM keeps 2 larger ones). `pool.tscn` is not committed: the editor re-saves it in a newer format with
  new unique_ids and no content change.
- Cost, same master, back to back, `aaa playtest --no-shots --route --perf 30 --quality high --resolution
  1920x1080`, about 6,140 frames each:

  | Lightmap | frame median | p95 | p99 | max | GPU median | video memory | load |
  |---|---|---|---|---|---|---|---|
  | LOW (from git) | 5.13 ms | 7.12 | 7.86 | 23.7 | 4.36 ms | 2391.1 MiB | 2056 ms |
  | MEDIUM | 5.10 ms | 7.18 | 8.06 | 18.0 | 4.36 ms | 2394.7 MiB | 2042 ms |

  No measurable frame cost; 3.6 MiB more video memory.
- First approved baselines: `game/baselines/slices__pool__pool/forward-plus-on-nvidia-geforce-rtx-3080-medium-1280x720`
  (7 views, 8 MB), from run `20261220-134257-playtest-98d5ca`, after looking at every view (approve note in the
  folder). A fresh run then checked against them: pass, SSIM 1.0 on all 7. Observed: view_1 (entrance corridor) is
  nearly black; approved as the current state, it is the look gap in BACKLOG "Next" item 2. The baselines'
  `revision` reads `353565ae6aa6-dirty`: they were approved before the lightmap was committed.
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

## 2026-12-21: `aaa reference` measured a frame with no baked light (the "sun's bounce" finding below was WRONG)

- Bug (verified): since PR 11, clay_scene.gd empties the variant's LightmapGI so the variant can be baked, but
  `aaa reference` never baked it: the clay frame had no baked light, only unshadowed sky ambient. Every gap since
  then measured that. view_2 (RTX 3080): mean gap 1.00, worst -2.9 (the wall in shade), game 0.84 stops brighter
  at equal exposure. Fix: `--bake` (default: the variant's own LightmapGI settings) bakes the clay lightmap first
  (30 s at the pool's MEDIUM); `--bake none` keeps the scene's own lightmap. The bake files go with the variant.
  Three new tests fail without the change (`tests/test_reference.py`).
- With the clay bake, view_2: mean gap 0.94, game 1.23 stops darker at equal exposure. By brightness band
  (game/Cycles at equal exposure, linear): shade (reference 20-50th percentile) -1.18 stops, mid (50-80th)
  -1.78, sunlit (90-98th) -0.11. Picture: `docs/images/reference-clay-bake.jpg`.
- Split by light source (sun or sky energy set to 0 on both sides):
  - sky only: shade +0.43, mid -0.27: the sky's light is about right;
  - sun only: sunlit -0.08 but shade -4.09 and mid -3.35: the sun's bounce light is 10-16x too weak.
- Ruled out: bounces (4 and 8 give the same frame within 0.07 of 255); the sun's bake mode (dynamic and static
  both -4.07/-4.09; static showed the sun patches baked where the real-time sun draws them, so the sun reaches the
  floor in the bake); doubling `bounce_indirect_energy` (+0.23 in shade with the sky on); the clay albedo (0.5
  linear in Godot and Cycles; the lightmapper reads material_override and surface overrides, lightmap_gi.cpp).
- WRONG, kept as a record: the "weak sun bounce" came from a second tool bug (next entry), not the lightmapper.
- Review (cold agent): the cleanup glob `<name>_clay.*` could take any file of that stem in the folder; it now
  deletes the variant and its four bake files by name (test: a failed bake leaves `level_clay.png` alone). A scene
  with no LightmapGI now skips the bake instead of failing (test). "none" is mapped to no bake once, in the service.
  New tests shown failing on the old code: `test_a_failed_bake_still_removes_the_variant_and_nothing_else`,
  `test_a_scene_without_a_lightmap_is_not_baked`, and the three earlier ones (clay bake order, keep-lightmap,
  the godot-marked GDScript check). The default bake path's only real run is by hand (view_2, above).
- Found in QA: `aaa import` on a fresh clone failed every time (7 of 7) since PR 9: the downloads' `.import` files
  are tracked but `aaa import` did not fetch the downloads, unlike every other Godot command. It fetches first
  now (`test_aaa_import_fetches_missing_downloads_first` fails without it); the fresh clone then imported at the
  first try. This belongs to PR 9's branch; it is here because this branch is stacked on it.
- Observed: one run of `test_the_clay_variant_drops_its_lightmap_unless_asked_to_keep_it` failed in a full-file
  run right after editing clay_scene.gd, and passed in the three runs since; the error was not captured.

## 2026-12-21: the clay variant was not clay where the bake reads it; with that fixed the pool is within a stop

- Bug (verified): `clay_scene.gd` set clay on every surface, then `PackedScene.pack()` saved only the nodes the
  root owns and links to instanced scenes, so the clay on nodes inside them was dropped. The editor bake reads
  the saved file (the override's script does not run in the editor): 362 of the pool's 478 GI surfaces kept stone,
  plaster, tile and metal. So the "clay" lightmap bounced light off the real, darker albedos, and the -4 stops
  "sun bounce" above was that. Found by loading the saved variant in a headless script and listing materials
  (`tests/gdscripts/clay_audit.gd`).
- Fix: flatten the variant before saving (nodes inside instanced scenes owned by the root, scene links dropped).
  Nodes with no owner (built in `_ready`) stay unsaved and are built again when the variant runs. Audit after:
  453 clay, 0 others (the remaining 25 are see-through and keep their own on purpose); 478 is every surface of
  every GI-enabled geometry node, scatter (MultiMesh) left out, the same in the source. Test
  `test_the_saved_clay_variant_is_clay_inside_instanced_scenes_too` failed on the old code (116 clay) and checks
  that the save loses nothing (478 = 478) and that a run builds nothing twice (361 meshes running the variant and
  the source).
- All pool views, clay bake at the scene's MEDIUM, 4 bounces, RTX 3080, 640x360, Cycles 64 samples (bands are
  game/Cycles in stops at equal exposure):

  | view | mean gap | equal exposure | shade | mid | sunlit | worst region | framing |
  |---|---|---|---|---|---|---|---|
  | view_1_entrance | 0.51 | -0.25 | -0.10 | -0.63 | -0.25 | -0.95 | aligned |
  | view_2_sunlight | 0.42 | -0.01 | +0.05 | -0.13 | -0.06 | +0.85 | aligned |
  | view_3_shadows | 0.33 | -0.05 | -0.05 | -0.11 | -0.08 | +1.14 (window glass) | aligned |
  | view_4_wet_tile | 0.31 | -0.00 | -0.03 | -0.06 | -0.05 | +0.96 | aligned |
  | view_5_reflections | 0.28 | -0.05 | -0.03 | -0.09 | -0.05 | -0.75 | aligned |
  | view_6_materials | 0.16 | +0.08 | +0.06 | +0.01 | +0.20 | +0.83 | not aligned (blank wall, -2 px) |
  | view_7_backlit | 0.29 | -0.17 | -0.18 | -0.22 | -0.39 | +0.73 | aligned |

  view_2 by light source after the fix: sky only +0.76 at equal exposure (shade +1.01), sun only -0.43 (shade
  -0.67); together they land at -0.01. Observed, not chased: the sky alone reads brighter than Cycles and the sun
  alone darker; both together match within 0.13 in every band.
- Picture: `docs/images/reference-clay-bake.jpg` (before, the half fix, the fix).

## 2026-12-21: see-through materials are clear in the clay frame, as in Cycles

- The Cycles reference draws see-through materials (glass, water) fully clear (a Transparent BSDF); the clay frame
  kept the game's own. The pool's glass shader is grimy (alpha up to 0.6+, a grime albedo the sun lights), so
  view_3's windows read +1.14 stops and the grime also shaded the clay bake. Now the clay override gives them a
  fully clear material (alpha 0), which the bake lets through too. Whether the dirty glass looks right is for
  `aaa compare --mode look` against photos, not the clay reference.
- Test: the clay audit counts "clear"; `test_the_saved_clay_variant_is_clay_inside_instanced_scenes_too` now
  requires every see-through surface clear (old: 25 see-through, 0 clear; new: 25 clear).
- All views (RTX 3080, MEDIUM clay bake): view_3 worst +1.14 -> +0.68, mean 0.33 -> 0.28. But the clear glass
  exposed the view through the windows: view_5 worst -0.75 -> -1.54 and view_7 +0.73 -> -2.17, the outside
  reading 1.5-2.2 stops darker in the game. Cause found next entry (the game's sky faces the wrong way).

## 2026-12-21: the pool's sky faced the wrong way (photo sun behind the player)

- Found with a sky-only scene (no geometry; the pool's sky, sun and four cameras at 0/90/180/270 degrees) through
  `aaa reference`: the sun in the photo showed up looking -Z in the game and +Z in Cycles, where the Sun light
  comes from. Picture: `docs/images/pool-sky-check.jpg` (game left, Cycles right; the trees match pairing game
  0 with Cycles 180).
- Cause (verified in the engine source): Godot reads a panorama at u = atan2(x, -z) / TAU of the direction turned
  by the inverse sky orientation (`sky.glsl` panorama_coords, `sky.cpp` inverts the orientation). `_sky_yaw`
  assumed (u - 0.5) * TAU and the opposite sign: the sky sat 164 degrees off. Fix:
  `yaw = SKY_SUN_U * TAU - atan2(to_sun.x, -to_sun.z)`; `pool.tscn` sky_rotation -3.2787 -> 6.4203.
  Checked by rendering the game's look_180 and finding the photo sun: candidate +0.137 rad puts it at pixel
  450,105 against 450,107 expected from the Sun light; the old value and the offset-only fix are ~100 px off.
- Test: `tests/test_pool_sky.py` (offline: the committed scene's sky_rotation and Sun basis with the engine's
  convention) fails on the old scene (-164.29 degrees) and passes (0.00).
- The pool's MEDIUM lightmap is rebaked with the turned sky (25 s, RTX 3080; pool.exr 11.84 -> 11.85 MB). The
  editor's re-save of pool.tscn (uids added, lines reordered, some ext_resources dropped) was thrown away; only the
  sky_rotation line changed. GPU baselines re-approved after looking at all seven against the old ones
  (`docs/images/pool-sky-fix-before-after.jpg`, SSIM to the old 0.62-0.92): the sun-side windows are brighter,
  view_7's window behind the shafts now burns out (the photo's sun is behind it now), view_6's tiles are lit more
  evenly, view_1's door view is darker.
- `aaa reference`, all views, clay bake, clear see-through (stops, game/Cycles at equal exposure):

  | view | mean gap | equal exposure | worst region |
  |---|---|---|---|
  | view_1_entrance | 0.28 | -0.60 | +0.55 (framing "not aligned": scale 1.01, shift 0) |
  | view_2_sunlight | 0.44 | -0.02 | +1.61 (basin wall by a deck seam, below) |
  | view_3_shadows | 0.28 | -0.15 | +0.43 |
  | view_4_wet_tile | 0.27 | -0.14 | -0.67 |
  | view_5_reflections | 0.29 | -0.09 | +0.44 (was -1.54 with clear glass, old sky) |
  | view_6_materials | 0.17 | -0.03 | +0.82 (framing 2 px off) |
  | view_7_backlit | 0.35 | -0.11 | +0.84 (was -2.17) |

- Seen, not fixed: in view_2 a slit between the deck and the basin wall shows the grass outside in both
  renders, and the basin wall beside it is +1.61 stops in the game: most likely the lightmap leaking through the
  slit (texels are coarser than Cycles' pixels). A geometry seam: BACKLOG.
- Not redone here: the auto exposure key (PR 17, -5.3) was calibrated under the old sky.
- Review (cold agent), answered from the engine source: no mirror between the bake panorama and the lightmapper's
  lookup (`copy.glsl` octmap-to-panorama writes (-sin phi, ., -cos phi) at u = phi / TAU; `lm_compute.glsl`
  reads atan(x, z) - PI: the same u); a clear (alpha 0) pane casts no real-time shadow (alpha-pass materials
  cast only with depth in the alpha pass, `render_forward_clustered.cpp`) and passes all light in the bake (the
  material pass writes alpha, `scene_forward_clustered.glsl`).
- Open (engine, not verified): the radiance octmap is rendered with the sky orientation applied (`sky.cpp`
  update_radiance_buffers), and the lightmapper turns its lookup by the inverse orientation again
  (`lightmap_gi.cpp` environment_transform), so a baked sky may be turned twice. Negligible for the pool: its yaw
  is 0.137 rad after a full turn (7.8 degrees more at most); a half-angle test changed little. Sky-only view_2
  after the fix: +0.55 at equal exposure (shade +0.94), sun-only -0.43; together -0.02.

## 2026-12-21: pool deck seam closed (`claude/pool-deck-seam`)

- Cause (verified, ray probe `tests/gdscripts/deck_holes.gd`): the deck is 2 x 2 m slabs on odd coordinates, and the
  builder skips every slab whose centre is inside the basin's box (|z| <= 3). The basin's long edges are at z = +-3,
  so z = 3.35..4 (behind the 0.35 m coping) had no deck on either side: 504 of 2640 probe points open (counting only hits at deck height; 383 counting any collider). Light came in
  through it (view_2's basin wall +1.61 stops) and a player could fall out of the hall.
- Fix: a 2 x 1 m deck piece `pool_floor_2x1` (`blender/pool_kit.py`, same slab, half deep), 16 of them at z = +-3.5
  (`build_pool.gd`; the 16 nodes added to `pool.tscn` by hand, as the builder names them: a full rebuild changes 696
  lines of ivy and rubble mesh data). Probe: 0 holes. MEDIUM rebaked, 24 s; the atlas went 2 -> 17 slices,
  `pool.exr` 11.85 -> 12.58 MB.
- Kit export check: re-exporting the kit changes only `pool_floor_2x1` (new) and `pool_debris_b`, and the unchanged
  script exports the same `pool_debris_b` bytes, which differ from the committed file (that export predates this
  branch; not replaced here).
- `aaa reference`, all views (clay bake, clear glass, RTX 3080), image `docs/images/pool-deck-seam.jpg`:

  | view | mean gap | equal exposure | worst region |
  |---|---|---|---|
  | view_1_entrance | 0.30 | -0.68 | +0.73 (framing not aligned, as before) |
  | view_2_sunlight | 0.39 | -0.06 | +0.76 (was +1.61) |
  | view_3_shadows | 0.26 | -0.15 | +0.41 |
  | view_4_wet_tile | 0.21 | -0.18 | +0.58 |
  | view_5_reflections | 0.29 | -0.12 | +0.56 |
  | view_6_materials | 0.18 | -0.04 | +0.82 (framing 2 px off) |
  | view_7_backlit | 0.35 | -0.13 | +0.85 |

## 2026-12-21: rubble collision (`claude/rubble-collision`)

- Before (verified): the rubble heaps were drawn only. A player dropped on the pool's deck heap (0.7 m tall) ended at
  y 0.001, on the deck inside the pile.
- `addons/aaa_rubble/rubble_field.gd`: a pile at least `collision_min_height` (0.1 m) tall gets one static body:
  its surface as a triangle mesh from `height_at` (10 rings x 32 segments, 608 triangles), and a convex hull of the
  fragment's own transformed mesh for each large fragment lying loose on the floor. The pool's heaps have no large
  class (`size_max` 0.18 < `large_size` 0.25), so they get the surface only; the 1 cm litter layers get nothing.
- Same seed, same pile: the fingerprint of the 1M-fragment check pile is unchanged (3171390040); generating it went
  1.10 -> 1.16 s, with 2509 hulls.
- Tests (each failed on the old code): the player stands at 0.701 m on the deck heap (top 0.7); the pool's piles report a
  surface and the litter none; the 1M check pile reports 608 triangles and one hull per loose large piece.
- Review (cold agent) found a hole: the middle fan's triangles had zero area (its first two points are both the
  middle), so the first test passed at 0.665 m with the capsule bridging a 0.17 x 0.12 m hole. Fixed (fan a, d, c),
  and the check now asserts no zero-area and no downward-facing triangles (Jolt collides one-sided). Also from the
  review: the body is left out of the Blender reference export (`aaa_no_reference`).
- Footsteps: the route crosses the basin heap, and one step on its slope sounded as water (the basin's zone): that
  frame had no floor contact. The heap's body carries `aaa_surface` = `rubble`, and `footsteps.gd` now also casts a
  0.3 m ray down for collider metadata before it falls back to the zone.
- Not done: large pieces sitting on the pile's surface get no hull of their own (the surface carries the player);
  merged meshes to bake large pieces into the lightmap.

## 2026-12-21: sky-only vs baked lighting A/B (`claude/lighting-ab`)

- New control op `lighting` (`harness.gd` set_lighting, `control_server.gd`): `sky_only` clears every LightmapGI's
  `light_data` (kept in metadata), `baked` puts it back; both turn CameraAttributes auto exposure off, so the two
  frames share one exposure. Reachable from `aaa session` and MCP `run_request` (they pass any op through).
- Pool, view_2, RTX 3080 (`docs/images/lighting-ab-pool.jpg`, top baked, bottom sky-only): sky-only is brighter, not
  darker (mean 113 vs 75 of 255). Without the lightmap every surface gets the sky's ambient unoccluded, so the end
  wall and the columns deep in the hall are lit flat; the bake supplies the occlusion and contrast. Putting the bake
  back gives the same frame (mean 75.0 vs 74.8).
- Test `test_the_lighting_ab_takes_the_bake_away_at_one_exposure_and_puts_it_back` (render): failed on the old code
  (unknown op), passes. First draft asserted sky-only darker, which was wrong for this scene; it now asserts the size
  of the change only.
- Review (cold agent), no bugs; fixed: the pool's three reflection probes update once, so sky-only reflections
  still showed the bake: each switch now re-renders them (`refresh_probes`). Measured effect on view_5_reflections
  sky-only: 0.23 of 255 levels mean, 0.1% of pixels over 10 levels; the probes barely show in this view. Auto exposure is held on the world and
  every camera (view cameras included), not only the current one. Not tested: the hold itself, since the pool has a
  fixed exposure and no CameraAttributes (`auto_exposure_held` 0). Lights with bake mode STATIC draw in real time
  once the lightmap is gone (checked in the engine source), so no light is lost in sky-only.

## 2026-12-21: 4K checks (`claude/native-4k`)

- Found (verified): `aaa session --resolution 3840x2160` on the owner's 2560x1440 screen captured 3840x1421. Windows
  shrinks a window taller than the screen, and the root viewport (no stretch mode) renders at the window's size,
  so every "4K" frame and frame time was for another size. Playtest only warned (`resolution_warning`).
- Fix: the harness gets `--aaa-resolution=WxH` and, when the window came up another size, sets the root window's
  content scale to `viewport` at that size (`fit_resolution`): the 3D view renders and captures at the size asked,
  scaled into the window. Projects with their own stretch mode are left alone and still warn. The run record adds
  `render_size`; the warning now compares that.
- 4K capture checked by eye at 1:1 (`docs/images/pool-4k-crop.jpg`): full detail, right aspect.
- Test `test_a_4k_run_renders_and_captures_4k_on_any_screen` (render): 3840x1421 on the old code (fails), 3840x2160.
- Pool route, MEDIUM preset, RTX 3080 (Windows), `aaa playtest --no-shots --route --perf 30`:

  | resolution | frame median | p95 | p99 | GPU median | video memory |
  |---|---|---|---|---|---|
  | 1280x720 | 2.23 ms | 4.17 ms | 4.70 ms | 1.77 ms | 2.08 GB |
  | 3840x2160 (window 3840x1421) | 11.35 ms | 13.56 ms | 14.23 ms | 10.09 ms | 2.90 GB |

  The 4K row includes scaling the frame into the 2526x1421 pillarboxed window and presenting it there: not a
  native 4K present.
- Review (cold agent), no bugs. Fixed: mouse look read `relative`, which the stretched window scales (4K in a
  1421 px window: 1.52x), so the route's turns overshot and a person's mouse turned faster. `player.gd` reads
  `screen_relative` (unscaled) and the route runner sets it. `fit_resolution` now always applies the viewport
  scale (a window shrunk later is still covered). Test `test_a_route_walks_the_same_at_4k_in_a_smaller_window`:
  route 31.52 s at 720p and 31.35 s at 4K on the old input (fails), 31.52 s at both now.

## 2026-12-21: stained glass (`claude/stained-glass`, Afterlight item 4)

- `aaa glass` (MCP `make_stained_glass`, `decals.stained_glass`): seeded leaded-glass image, mirrored Voronoi panes,
  alpha = opacity. Test `test_stained_glass_is_deterministic_mirrored_and_its_alpha_is_opacity`.
- `AaaStainedGlass` node (`addons/aaa_render/stained_glass.gd`): the window's glass gets the image (world triplanar
  over the glass's extent, emission `glow` 0.8) and a run-time Decal projects it along the sun from the window
  (rays from the glass's corners and middle find where the light lands). The pool's x = -3 south window.
- First tries (observed): alpha 0.6 glass with no glow read as pastel tints over the bright sky (blending cannot
  filter); glow 2.0 washed out. Alpha 0.86 and glow 0.8: blue and green panes are 6.7% of the window's pixels,
  0% with clear glass (test `test_the_stained_glass_window_reads_as_coloured_glass`, fails on the old scene).
- The bake (found, verified): the kit's glass is `GI_MODE_DISABLED`, so the first MEDIUM rebake was byte-identical.
  The node now puts its pane in the bake. Result: the basin wall below that window is about 6 of 255 levels darker
  (sky light held back by the glass); no colour tint is visible in the lightmap, because the sun is a dynamic light
  and only bounce light crosses the glass in the bake. MEDIUM rebake 25.7 s, RTX 3080 (Windows).
- Baselines unchanged (all pass, SSIM 0.974 to 0.999 against the approved ones). Image:
  `docs/images/pool-stained-glass.jpg` (before and after, same cameras).
- Test `test_the_pool_stained_glass_colours_its_window_and_throws_its_patch_into_the_basin`: the old scene has no
  `stained_glass` state (fails); now 1 glass surface, patch at (0.70, 0.42, -0.80).
- Review (cold agent), no blockers. Fixed: patch depth measured from the window's middle (corner ray lengths
  were off by up to a meter, clipping one end); the clay variant kept the pane in its bake (clay_scene.gd now
  flags the root before instancing); the image mirrors pixel for pixel (pixel centres); the state test waits
  for the patch. Noted, not fixed: X-facing glass may show the image flipped (only Z-facing checked).
- Fresh-clone QA (commit before the review fixes): 187 passed, 2 failed, 5 skipped. The clay-variant failure was
  review finding 2 (fixed, passes). `test_a_route_walks_the_same_at_4k_in_a_smaller_window` failed once in the
  full run and passed on rerun in the same clone (31.52 s both): a timing flake under load, owed a look.
## 2026-12-21: review on PR 10: lightmap in Git LFS, before/after of the MEDIUM bake

- `aaa/.gitattributes` puts `game/slices/pool/pool.exr` and `pool.lmbake` in Git LFS (Angel's condition for the
  ~12 MB per rebake). SETUP lists git-lfs. Earlier commits on the stacked branches still hold their full copies;
  only bakes from here on are LFS objects.
- `docs/images/pool-medium-bake.jpg`: views 2, 3 and 5, master's LOW preview bake against this MEDIUM bake, same
  scene (each with its own `.import`: LOW has 12 atlas slices, MEDIUM 2; mixing them draws blocky garbage).
  Mean level LOW to MEDIUM: view 2 78.2 to 74.9, view 3 94.8 to 94.4, view 5 103.2 to 102.1; mean absolute pixel
  change 5.7, 3.2 and 4.7 (whole-frame numbers; detail differences not measured).

## 2026-12-21: review on PR 20: clay before/after next to Cycles

- `docs/images/clay-clear-glass.jpg`: `aaa reference` re-run on the parent branch (glass drawn) and this one (glass
  clear), with the Cycles frame, RTX 3080, MEDIUM clay bake. view_3: mean 0.333 to 0.277 stops, worst +1.14 to
  +0.68 (the windows). view_7: mean 0.295 to 0.432, worst +0.73 to -2.17: with the glass clear the outside shows,
  and it is darker than Cycles' because this branch's sky still faces the wrong way (fixed in PR 21). Same numbers
  as the first measurement above.

## 2026-12-21: review on PR 23: walking over the deck heap, before and after

- `docs/images/rubble-collision-walk.jpg`: the player walks along the deck over the heap (spot 3.6, 0.1, -4.7,
  facing +x; `move_forward` 0.4 s per step; RTX 3080, MEDIUM preset), player camera each step. Before (parent
  branch): height 0.00 m all the way (walks through the pile), footsteps tile x8. After: 0.00, 0.09, 0.53, 0.69,
  0.25, 0.00 m; footsteps tile, tile, rubble x4, tile, tile.
- Same image: the heap's collision surface (its one ConcavePolygonShape3D's debug mesh, cyan, drawn through
  geometry) from a scratch render script. The deck heap has no loose large pieces, so no hulls show there.

## 2026-12-21: review on PR 25: a mouse-turn test instead of route times; before/after of the 4K capture

- The route-time test (`test_a_route_walks_the_same_at_4k_in_a_smaller_window`, under 0.05 s apart) failed once in a
  full fresh-clone run and passed on rerun: the route runner turns once per rendered frame, so its time depends on
  the frame rate too. Replaced by `test_the_mouse_turns_the_same_at_4k_in_a_smaller_window`: one mouse move of
  200 screen pixels through the new `device` control `mouse_motion` (CLI, MCP `run_device_input`). 25.21 degrees
  at 720p and at 4K now; 25.21 and 38.32 (1.52x) with the old look code that read `relative` (fails). 15 s instead
  of 80 s.
- `docs/images/pool-4k-before-after.jpg`: view_2 asked at 3840x2160 on the owner's 2560x1440 screen. Parent branch:
  3840x1421 (a wider, cropped frame); this branch: 3840x2160, the framing the 720p baselines have.

## 2026-12-21: review on PR 28: the patch's limits, and no sun no patch

- The patch hides while its sun is hidden (`patch_visible` in the state; the stained-glass test switches the Sun
  off through `set` and sees it go). Limits now in the node's header: placed once at startup (does not follow a
  moving sun) and not shadowed (mullions and anything between window and floor do not cut it).
- Lightmap: this branch's bake is now an LFS object (merge of PR 10's `.gitattributes` up the stack).
## 2026-12-21: review on PR 13: a stain and a crack up close in good light

- `docs/images/decal-scatter-closeup.jpg`: a scratch script framed each wall stain (9) and wall crack (12) from 2 m
  along its normal, with the scatter's decals on and off, and the best-lit, most-changed of each were kept:
  `stains_06` (frame mean 151.5 of 255, the decal changes the middle by 6.23 levels on average) and
  `wall_cracks_07` (133.0, 2.10; shown as a 2x centre crop). Observed: the cracks stay faint even in good light
  (most change their frame by under 0.6 levels); stronger cracks would be an art call.
- Review nit (setting `target` in the tree rebuilds twice): kept. The deferred rebuild from `_ready` is what sees
  meshes other generators build in their own `_ready`; without it a scatter set up early misses them.
