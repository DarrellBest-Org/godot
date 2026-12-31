# Commands and tool catalog

The CLI (`aaa`) and the MCP server (`aaa-mcp`) are two faces of one service layer
(`src/aaa_platform/service.py`), so the same operation gives the same result either way. Every operation
returns a JSON object; failures return `{"ok": false, "error": {"code", "message", ...}}` with a log path when
there is one.

CLI exit codes: 0 pass, 1 the operation ran and failed (failed test, failed bake, compare verdict fail or
review), 2 usage error or missing tool.

## CLI

| Command | Does |
|---|---|
| `aaa doctor` | Godot, Blender, project, display: found or missing |
| `aaa kit export SCRIPT OUT [--seed N] [--blend FILE]` | Runs a Blender kit script headless, lists the .glb files |
| `aaa kit run SCRIPT [-- ARGS]` | Runs any Blender script headless |
| `aaa import` | Imports new and changed assets; fails on import errors |
| `aaa build res://SCRIPT.gd [-- ARGS]` | Runs a headless SceneTree script (scene builders) |
| `aaa scene tree res://SCENE.tscn [--depth N]` | Prints a scene's node tree |
| `aaa scene edit res://SCENE.tscn OPS.json [--dry-run] [--create] [--save-as res://...]` | Applies scene ops, all or nothing |
| `aaa scene diff A B` | Human-readable semantic diff of two `.tscn` files (no Godot run needed). Ignores reordered/renumbered resource IDs, `load_steps` and regenerated node `unique_id`s. See "Scene diff and merge" |
| `aaa scene merge BASE OURS THEIRS [--out FILE]` | Three-way semantic merge of `.tscn` files (no Godot run needed). Clean merges write `--out` (or return `merged`); conflicting edits to the same property or node return named conflicts (exit 1) and never write `--out`. See "Scene diff and merge" |
| `aaa bake res://SCENE.tscn [--quality low\|medium\|high\|ultra] [--texel-scale F]` | Bakes LightmapGI through the editor. On Godot 4.7 (stock and our `aaa/4.7`), whose lightmapper reads the sky 180 degrees off, it corrects the scene's sky for the bake (`BAKE SKY` line); a LightmapGI custom sky is only warned about (`BAKE WARNING`) |
| `aaa blockout bake res://SCENE.tscn [--out res://OUT.tscn] [--node PATH] [--texel-size M]` | Merges `AaaBlockout` nodes in a scene into one static `MeshInstance3D` with `ConcavePolygonShape3D` collision, non-overlapping lightmap UV2 and level-metre UV1, removing the source editor blockout nodes. See "Level blockout" |
| `aaa export [linux\|windows\|macos] [--mode release\|debug] [--preset NAME] [--smoke S]` | Packaged build into `artifacts/exports/<run>/`, smoked where it can run; exit 1 if the smoke fails |
| `aaa fit-camera PHOTO GUESS.json [--budget N] [--keep-position] [--scene res://...] [--resolution WxH]` | The game camera that matches a photo (`posefit.py`) |
| `aaa templates` | Where the editor reads export templates and which targets are installed |
| `aaa loudness FILE [--target LUFS] [--tolerance LU] [--peak-ceiling DBFS]` | Integrated LUFS, loudest 3 s, peak of a WAV or clip; exit 1 off target |
| `aaa lipsync FILE.wav [--text "..."] [-o FILE.visemes.json] [--fps N]` | Audio-to-viseme curves (12 visemes, coarticulation, bilabial closure, jaw speed limit) from WAV audio alone or English G2P + DTW forced alignment (`lipsync.py`, numpy only) |
| `aaa decal TEXT [--seed N] [--out PNG] [--size W H] [--age 0..1]` | Procedural spray-paint graffiti tag as an RGBA decal texture |
| `aaa impostor res://MODEL [--out res://PREFIX] [--frames N] [--frame-size PX] [--shade-density D]` | Octahedral impostor of a model: atlases and a one-quad scene (needs a renderer) |
| `aaa lod-pop res://MODEL [--threshold PX] [--out DIR]` | POP at a mesh's automatic LOD switches: the model alone under a sun, the camera dollying from 1.8 to 24 radii in geometric steps, at the LOD threshold (pixels, Godot's default 1) and again with LODs off. A change in triangles drawn marks each switch; `switches` give its pair SSIM, the same pair's at full detail and `switch_drop` (their difference: what the swap adds); `pop` and `full_detail_pop` are the runs' worst pair drop below the median. Needs a renderer |
| `aaa lod-gate res://PATH ... [--max-drop D] [--threshold PX]` | The LOD gate: `lod-pop` for every model under the folders or models given that is imported with automatic LODs (`meshes/generate_lods=true`), worst `worst_switch_drop` first; exit 1 when any is over `--max-drop` (G1's POP budget, 0.02) or a run failed. On an RTX 3080 about 27 s for the first model and 7 s a model after (the pool's kit and Poly Haven folders, 62 models: 7 min 20 s) |
| `aaa body-bench BODY ... [--counts N ...] [--seconds S] [--size W H] [--no-jumps] [--out DIR]` | How many people from `build_body.py` (their folders) fit into a frame: crowds of 1, 10, 25 and 50 walk in rows from 1.6 m on, each measured four ways: the full body for everybody (Godot's own levels of detail thin its triangles out), level 1 for everybody, each its own level, and the same with the joint helpers on for all. Frame and render CPU times, `poses_ms` (a frame without drawing: poses, helpers, scripts), `gpu_ms` and `frame_ms_no_helpers` with the joint helpers off (else the graphics card waits for the scripts, slows its clock and looks slower than it is), triangles with shadows, vertices that follow the bones, video memory. `jumps` gives the SSIM lost at each change of level, as `lod-pop` does, for the picture and for the part that the person fills. `software: true` means that no graphics card drew it and its times say nothing. Bodies outside the project need `AAA_ALLOW_PATHS`. Needs a renderer |
| `aaa world-stream [--manifest JSON] [--speed M/S] [--distance M] [--laps N] [--view M] [--load-radius M] [--unload-radius M] [--budget-ms MS] [--origin-threshold M] [--shift-every S] [--shift-near M] [--naive] [--rendered] [--out DIR]` | A camera flown through a streamed world, by default a synthetic city of 40x40 tiles: frame times, the streamer's share, the frames with an origin shift, pop-in distance, thrash, tiles and memory, as JSON and a plot; `passed` has a verdict per gate. See "World streaming" |
| `aaa soak [--minutes N] [--warmup-minutes N] [--sample-seconds S] [--resolution WxH] [--headless] [--budget FILE] [--out DIR]` | Whether memory stays bounded for an hour (T13): laps through a streamed synthetic city, the world freed and rebuilt every fourth. RAM, video memory and resident counts at the end of each lap may grow by 1 % at most after the warm-up. Writes `report.txt`, `soak.json`, `soak.png` and `samples.jsonl`. Exit 0 pass, 1 fail, 3 cannot tell. See "Memory soak" |
| `aaa physics-bench [--scene S ...] [--count N ...] [--seed N] [--warmup-steps N] [--steps N] [--limit-ms MS] [--limit-bodies N] [--rendered] [--record FPS [--keep-frames]] [--out DIR]` | 60 Hz 3D physics benchmark (G13) across `falling_boxes`, `stacked_wall`, `ragdolls`, `characters` and `ray_casts`: median/p95/max `step_ms`, active body counts, memory, engine, processor, thread count, Markdown table and honest pass/fail against the 5,000-body 4 ms/step bar; `--record` captures `clip.mp4` and `sheet.png` of the debug view. See "Physics benchmark" |
| `aaa anim-audit TARGET [--fps HZ] [--ground-y M] [--foot-sole-offset M] [--plant-height-cm CM] [--max-slide-cm CM] [--max-penetration-cm CM] [--max-loop-pos-cm CM] [--max-loop-deg DEG] [--pop-pos-cm CM] [--pop-deg DEG] [--foot-bone NAME ...] [--stride-velocity VX VY VZ] [--limits JSON] [--no-default-limits] [--no-root-motion] [--no-plot] [--out DIR]` | Audits every `Skeleton3D` animation clip in a `res://` scene/model or folder (headless): foot slide while planted, feet through the ground, loops that do not close, joints past their limits, pops and non-finite keyframes, plus foot height and speed PNG plots; exit 1 on any fault. See "Animation audit" |
| `aaa tile-wear PREFIX [--seed N] [--tile-pixels P] [--grime-pixels P]` | Worn ceramic tile textures: 64 tiles from sound to gone as two texture arrays, and a tileable grime map, for `tile_surface.gdshaderinc`. See "Worn tile" |
| `aaa scan-material ALBEDO OUT --source S --author A --licence L [--normal N] [--height H] [--roughness R] [--max-clamp F] [--no-tile]` | De-lights, range-checks and seamlessly tiles a photo-scanned material (with one shared minimum-error cut across all provided maps) and writes `<out>.json` provenance (CC0 or CC BY only). See "Scanned materials" |
| `aaa wear res://SCENE [--out res://PREFIX] [--voxel M]` | Geometry-driven wear volume of a scene: crevices and edges, water run-off from openings, rust run-off below metal, sky exposure, as a lossless Texture3D for its shaders (headless, seconds). See "Wear volumes" |
| `aaa wetness res://SCENE [--out res://PREFIX]` | Standing water: solves where rain collects on each `AaaWetnessMap` floor of a scene (puddles in its real low spots, damp edges, soak, silt), one lossless RGBA8 map per node (headless, seconds). See "Wetness maps" |
| `aaa splats IN.ply [--out res://FILE.splat] [--min-opacity F] [--source URL] [--author NAME] [--licence LIC]` | Converts a standard 3DGS binary PLY (degrees 0..3) to a compact Godot-space `.splat` (`ASP1`) file for `AaaSplatCloud`, rotating positions, quaternions and spherical harmonics to Godot's axes and recording bounds and licence metadata. See "Gaussian splats" |
| `aaa data check MANIFEST.json` | Validates CSV and JSON game data tables against their schema (types, finiteness, ranges, enums, duplicate keys, cross-table `ref` links); every error names `file`, `row` and `column`; exit 1 on any error. See "Data tables" |
| `aaa data build MANIFEST.json [--out res://FILE.aaatab]` | Validates every table in `MANIFEST.json` and compiles them atomically into one deterministic `ATAB` v1 binary pack for `AaaTable`; leaves any existing output untouched on validation errors. See "Data tables" |
| `aaa impostor-swap res://MODEL res://IMPOSTOR [--fade off\|self\|dependencies] [--out DIR]` | POP where the model hands over to its impostor: the impostor gets a visibility range at 12 radii (10 % margin) and the model's parts become its visibility children (one swap distance, as Godot does HLOD); the camera dollies 0.8 to 1.2 times that, the bounding sphere filling the frame height at the swap. POP = worst pair SSIM drop below the median; `swap_window` = frames where Godot swaps (off: distance + margin to the node, the margin is hysteresis; the impostor shows the next frame) or fades (self, dependencies). Needs a renderer |
| `aaa leaf [--seed N] [--out PNG] [--size PX]` | Procedural ivy leaf (RGBA) for foliage cards |
| `aaa foliage-reduce SOURCE OUT.glb [--alpha PNG] [--only NAME] [--leaf-triangles N] [--wood-triangles N] [--seed N]` | Light game model from a heavy scanned plant: curved leaf cards that hold the crown's cover, decimated wood, origin at the trunk's foot, one UV set (the one each material reads: Godot ignores glTF's `texCoord`). Place it with `AaaTreeStand` |
| `aaa grow-tree RECIPE.json --out OUT.glb [--seed N]` | Grows a tree of a species nobody has scanned: branches that compete for light, a bark scan, leaves cut from photographs. See "Grown trees" |
| `aaa leaf-atlas RECIPE.json --out PREFIX` | Leaf atlas (albedo with alpha, normal) cut from scanned plant sheets by a recipe: `sources/foliage/*.json` |
| `aaa poster TITLE [LINE ...] [--style paper\|sign] [--seed N] [--out PNG] [--size W H] [--age 0..1]` | Procedural old poster (paper) or enamel sign (RGBA decal), see "Decals" |
| `aaa stain [--seed N] [--out PNG] [--size W H] [--streaks 0..1]` | Procedural water stain from a leak (RGBA decal, leak at the top) |
| `aaa crack [--seed N] [--out PNG] [--size PX] [--branches N]` | Procedural plaster or concrete crack (RGBA decal) |
| `aaa ies FILE [--kind spot\|omni] [--out PNG] [--spot-angle DEG] [--size PX]` | IESNA LM-63 profile (Types A, B, C) to an sRGB Godot projector PNG and JSON sidecar for `AaaIesLight` |
| `aaa reference res://SCENE.tscn --view V [--size W H] [--samples N] [--grid ROWS COLS] [--out DIR]` | Path-traced clay reference of a view (Blender Cycles) vs the game's clay frame: lighting gap per region in stops |
| `aaa validate [res://FOLDER ...] [--max-texture PX]` | Broken references, files that fail to load, oversize textures, stale imports, meshes without LODs, unused assets, material values no real surface has; exit 1 on any error |
| `aaa audit [res://FOLDER ...] [--max-texture PX] [--max-materials N] [--max-texels-per-meter PX] [--no-cache] [--strict]` | Space- and time-waste audit (extends `aaa validate`, Godot-free with incremental cache): unused assets (computed paths listed as `unsure`, never `unused`), duplicate files, textures larger than they can show, missing mipmaps or VRAM compression, meshes without LODs, too many materials, scripts with empty `_process`/`_physics_process`. Each finding carries `size_bytes`, `savings_bytes`, `vram_savings_bytes` and `fix`; `--strict` exits 1 on any finding |
| `aaa ui-audit res://SCENE.tscn [--expansion F] [--rendered] [--out DIR]` | Walks gamepad focus with D-pad events (unreachable controls, focus traps), tests popup close focus restoration, checks AccessKit screen-reader names, swaps in accented expanded pseudo-localized text for clipped labels, and draws `focus_map.png`; exit 1 on any fault. See "UI audit" |
| `aaa playtest [--scene res://...] [--spot X,Y,Z,YAW[,PITCH]] [--no-shots] [--camera-path [NAME]] [--camera-preroll FRAMES] [--camera-samples N [--camera-shutter DEG] [--camera-fstop F]] [--route [NAME]] [--perf S] [--smoke S] [--quality Q] [--resolution WxH] [--set N:P=V] [--set-shader RES:P=V] [--headless] [--timeout S] [--record FPS [--keep-frames]]` | One scripted run. `--timeout` caps the whole run; without it the start and the steps after it get 1800 s each (3600 s for the steps of a recording, which draws every frame, times `--camera-samples`), plus the `--perf` and `--smoke` seconds for the steps, and a game that hangs while starting is stopped sooner (`not_ready`, see SETUP.md). `--record` adds clip.mp4 and sheet.png. `--camera-path` plays a camera path (`aaa_cinematics/camera_path.gd`, group `aaa_camera_path`) or a sequence of them (`camera_sequence.gd`: its path children are shots, a hard cut between them) after the shots; a key's metadata `fov` (degrees) and `focus` (metres to the sharp plane) make zooms and focus pulls, its `hold` (seconds) stops the camera on it, and a path's `seconds` sets the shot's length and its `shake` (degrees, with `shake_speed` and `shake_seed`) makes it handheld (camera_path.json then gives each shot's `shake` and, for a handheld shot's frames, `wander`, the degrees of pitch, yaw and roll added, and `steady_forward`, the aim without it; a key's `pose_forward` is always without it); a shot's `aim_at` (a Node3D, as a path from the shot's node) keeps the camera looking at that node, `aim_offset` metres from its origin, at `aim_frame` in the picture ((0.5, 0.5) the middle, (0.33, 0.5) the left third; a target far above or below slides from it, up to 70 degrees is safe on a third at 60 degrees of view), with a level horizon, wherever the node is that frame: the camera still rides the keys' positions, their headings are not used (camera_path.json then gives the shot's `aim_frame`, `aim_at` and each frame's `aim_target`, the point aimed at, and a key's `pose_forward` is the aim at the target there; a key's `focus` stays a distance in metres and does not follow the target; a shot whose `aim_at` names no Node3D, or the shot itself or one of its keys, fails with that reason); a path with the metadata `take_of` is another take of that shot, played with `--set PATH/TO/SHOT:metadata/take=NAME`; every frame's shot, pose, fov, focus and sharp range goes to camera_path.json, and the step fails if a 0.25 m sphere at the camera touches collision geometry (it looked through a wall); with `--record` the clip is the fly-through. `--camera-preroll N` (0 to 600) makes the run a trailer: each shot's first pose is drawn N frames before the shot starts, so exposure, fog and reflections have settled when it does, and with `--record` the clip and the sheet hold the path's own frames only (no warm-up, no pre-roll, nothing after; `recording.frames_recorded` counts all that were drawn). A recording is as large as `--resolution` asks (`recording.size`): Godot's Movie Maker takes its size from the project settings, so the harness sets the window size override in memory before the movie starts. Godot ignores that for a project whose stretch mode is `viewport` (its movie is the base viewport size); `recording.size_warning` says when the size is not the one asked for. A 4K recording writes a PNG of about 3 s a frame: pass `--timeout` (a 30 s trailer at 4K needs more than the 3600 s a recording's steps get by default). `--camera-samples N` (with `--camera-path` and `--record`) draws N frames per clip frame and averages those inside the shutter: see "Accumulated recordings". `--perf` (not headless) starts the game with `--gpu-profile`, so the perf summary also has `passes_gpu_ms` (every render pass's median and p95 GPU ms, as `viewport N/<pass>`, slowest first), `viewports_gpu_ms` (each viewport's passes summed) and `main_viewport` (the one matching the measured GPU time; others are mirrors, probes, SubViewports). Timestamps lag the sampled frame by the frames in flight: compare medians. `timestamp_read_ms` is the main-thread cost of reading them; after the first 20 frames only as many frames are read as keep it under 0.05 ms a frame on average. Also in the summary: `gpu_total_ms` (every pass of every viewport), `process_ms`, `physics_ms`, `threads`, `first_frame_ms`, peaks of memory and draw calls, `record_ms` (what recording cost a frame) and `conditions`; see "Performance gate". Vsync is off in these runs; GPU time with and without the timestamps was the same within run-to-run noise (RTX 3080). A project needs `debug/settings/profiler/max_timestamp_query_elements` above Godot's 256 if a frame draws more passes (the pool: 2048), or each frame logs an error |
| `aaa explore [res://SCENE.tscn] [--minutes M] [--seed N] [--cell M] [--fall-depth M] [--stop-when-explored] [--headless] [--quality Q] [--resolution WxH] [--out DIR] [--timeout S]` | Runs the exploratory QA bot (`addons/aaa_harness/explorer.gd`) for up to `--minutes` of game time using real inputs, visiting unexplored areas and reporting falls out of the world, stuck spots, floor holes and script/engine errors, each with a reproducible `--spot`, plus an annotated `coverage_map.png`. With `--headless` passes `--fixed-fps 60` so 60 Hz physics runs at full CPU speed. Exit 1 if any fault is found. See "Exploratory QA bot" |
| `aaa ghost-trail [--speed PX] [--mode off\|taa\|fxaa\|smaa ...] [--alpha] [--out DIR]` | GHOST in pixels on the anti-aliasing test scene: a 4 px bar slides over a board of 3 px stripes at `--speed` pixels a frame (0-16, default 8; it always ends 30 % right of centre), once per mode (default all); each mode's last moving frame is compared with the same pose after 60 still frames. `trail_px`: how far behind the bar the difference reaches (its farthest column, columns averaged over the bar's height, smoothed over 6 px, above 0.02), `trail_frames` = that over the speed, `trail_mean_difference`. `--alpha`: a transparent bar (Godot draws no motion vectors for it). Needs a renderer |
| `aaa motion-blur [--case object\|cross\|pan\|foreground\|still\|cut\|camera_off\|object_off ...] [--mode off\|msaa\|taa\|fsr2 ...] [--speed PX] [--shutter DEG] [--samples N] [--out DIR]` | `AaaMotionBlur` against the truth: test scenes moving at `--speed` pixels a frame (0-64, default 32), drawn in the same frame with and without the effect, next to the mean in linear light of 32 poses over the open shutter. Per case and mode: `error` and `error_without` (mean linear difference and FLIP from the truth), their `error_ratio` (below 1: the blur helps), `ghost` (pixels past the true smear's end, median and 5th/95th percentile over rows and both sides; negative: cut short) with `ghost_without`, `plate_max_change` (a plate fixed to a panning camera, 8-bit steps), `halo` and `halo_without` (linear difference from the truth in the 16 px beside that plate) and `max_change` for `still`, `cut`, `camera_off` and `object_off` (0 wanted). Needs a renderer |
| `aaa dof [--case ramp\|lamps\|bar\|near\|ground ...] [--mode off\|msaa2\|msaa\|taa ...] [--f-stop N] [--points N] [--out DIR]` | `AaaDepthOfField` against the truth: the scene in `slices/dof` drawn sharp, with the effect, with Godot's own depth of field (high quality, circle, same blur at infinity) and as the mean in linear light of `--points` (256) sharp pictures from all over the lens. Per case and mode: `error` (mean linear difference clipped at white, and FLIP), `discs` (diameter, light and evenness of eight lamps, next to the thin-lens `formula` and the truth's), `halo` (light beside a dark bar in focus, as a share of the truth's), `focus_max_change`. `extras`: off at f-stop 0 and strength 0, autofocus, blades, cat's eyes, clamp. Writes PNGs, a `*_sheet.png` per case and mode (sharp, Godot's; ours, truth) and `report.json`. Needs a renderer; about 2.5 minutes on llvmpipe |
| `aaa stability [--view V] [--frames N] [--dolly M] [--region L,T,R,B] [--scene res://...] [--resolution WxH] [--quality Q]` | Temporal stability of a view: N consecutive frames (30, at least 3), still or moving M metres a frame. TSTAB = mean luminance SSIM of each frame against the next (1 = no flicker); POP = the worst pair's drop below the median pair (a LOD swap, light switch or hitch); `pair_ssim_p05` catches a flicker every other frame, which POP cannot. `mean_change` = mean luminance change a frame (8-bit levels), `sharpness` = mean luminance gradient of the first frame; SSIM divides by the local contrast, so TSTAB alone hides shimmer in a busy picture. `--region` (shares of the frame) repeats the three for a part of it: on a dolly the floor at the feet sets the whole frame's TSTAB, a band over the far floor shows its moire. With `--dolly`, GHOST = 1 - luminance SSIM of the last moving frame against the same pose held 30 frames (what TAA, SSR, SSAO and GI history still lagged; `ghost_side_by_side`, `ghost_heatmap`), with `ghost_floor` = 1 - SSIM of two consecutive settled frames (grain and jitter alone: GHOST near the floor means no lag); AaaAutoExposure adapts during the settle frames and is then held (stock CameraAttributes auto exposure is not touched). Use a view, not a game camera a player rig moves. Frames, per-pair SSIM and the worst pair's side by side in `artifacts/runs/<run>/stability/` |
| `aaa sky-day [--date YYYY-MM-DD] [--day-seconds S] [--frames N] [--cover C] [--look EL BEARING] [--out DIR]` | POP of `addons/aaa_sky` over a day of `--day-seconds` (3600): 160 consecutive frames at 30 fps round sunrise, noon, sunset, moonrise, moonset and the switches of the lamp between sun and moon. `pop` is the worst burst's drop below its median pair (limit 0.02), `step` the largest jump of the picture's mean in levels of 255, which SSIM hardly sees. Needs a renderer; about 5 minutes on llvmpipe |
| `aaa seams [--seam NAME] [--scene res://...] [--resolution WxH] [--epsilon M] [--threshold T]` | Crosses each `aaa_seam` threshold both ways; exit 1 if a pair of frames differs |
| `aaa survey MANIFEST.json [--scene res://...] [--resolution WxH] [--out DIR]` | Renders each spot, compares it with its real photo (look mode), ranks the gaps that repeat across spots; writes SUMMARY.md |
| `aaa baseline check [--run ID] [--metric ssim\|dinov2\|flip\|lpips] [--threshold T] [--scene res://...] [--quality Q] [--resolution WxH]` | A run's shots (default: a new shots-only run) vs the approved frames; writes `baseline/REVIEW.md`; exit 1 unless every view passes. The verdict is on `--metric` (default SSIM, lowest passing 0.97; DINOv2 lowest 0.99, which passes a pool view one stop darker and fails it with an object gone; FLIP highest passing 0.05, LPIPS 0.013: both pass the pool's run-to-run noise and fail the Sun at half energy in every view the sun reaches, see "Approved baselines") |
| `aaa baseline approve RUN_ID [--view V] [--note TEXT]` | Makes a run's shots the approved frames (after looking at them) |
| `aaa baseline list` | The approved frames and where they came from |
| `aaa perf-gate [RUN ...] [--budget FILE] [--against RUN ...] [--no-baseline] [--repeats N] [--perf S] [--route [NAME]] [--scene res://...] [--quality Q] [--resolution WxH] [--headless] [--out DIR]` | Holds `--perf` runs (given, or N new ones; default 7 of 10 s) to the scene's budget and approved baseline; writes `report.txt`, `report.json` and `chart.png`. Exit 0 pass, 1 fail, 3 cannot tell, 2 refused or a mistake in the budget. See "Performance gate" |
| `aaa perf-gate [RUN ...] --approve [--note TEXT]` | Makes the runs (given, or 10 new ones) the performance baseline of their scene and profile |
| `aaa session REQUESTS.json [--keep-going]` | Starts a live run, sends control requests in order, stops it |
| `aaa compare REF CAND [--mode pixel\|look] [--mask M] [--align] [--threshold T] [--out DIR]` | Image comparison |
| `aaa patch make OLD NEW OUT --key PRIV.pem [--from-version V] [--to-version V]` | Signed, checksummed binary delta patch (`*.aaapatch`) between two build directories using content-defined chunking (T18). See "Patches and add-on packs" |
| `aaa patch apply PATCH BUILD --key PUB.pem [--dry-run]` | Verifies RSA-2048 signature, payload/chunk SHA-256 and source build digest, then crash-safely updates `BUILD` byte for byte |
| `aaa patch check PATCH --key PUB.pem [--build DIR]` | Verifies a patch's signature and checksums without modifying files; with `--build`, reports whether `DIR` matches `old`, `new`, `dirty_tx` or `mismatch` |
| `aaa patch keygen PRIV_OUT PUB_OUT [--bits 2048]` | Generates an RSA signing keypair (PKCS#1 private PEM + SPKI public PEM, directly verifiable by Godot `CryptoKey`) |
| `aaa patch pack DIR OUT --id PACK_ID --version VER --key PRIV.pem [--game-version V] [--folder F]` | Builds a deterministic folder-scoped Godot `.pck` (V2) archive and signed `.aaapack.json` manifest for `AaaPackLoader` |
| `aaa reports serve [--store DIR] [--host 127.0.0.1] [--port 8765] [--max-bytes N] [--rate-limit N]` | Stdlib HTTP crash/error report collector (`POST /v1/reports`, `GET /health`): size limits, rate limits, path-trick checks, never stores client IP |
| `aaa reports list [--store DIR] [--version V] [--kind crash\|error]` | Lists collected crash/error groups by fingerprint with counts per version |
| `aaa reports show ID [--store DIR] [--symbols PATH]` | Shows a stored report or group (by `report_id` or `fingerprint`), optionally symbolising its engine backtrace via `addr2line` |

The one-command smoke test: `aaa playtest --route --smoke 10`.

`--resolution WxH` is the size rendered and captured, even when the window cannot be that big (a 3840x2160 run on a
1440p screen): the harness renders at the size asked and scales it into the window. The run record has `render_size`
(the pixels drawn) and `window_size`; a project with its own stretch mode is left alone, and the playtest warns
(`resolution_warning`) when `render_size` differs from the size asked. Mouse look reads `screen_relative`, so a
render scaled into a smaller window turns at the same rate.

## MCP tools

All tools are listed by `tests/test_mcp.py`; `tests/test_mcp_stdio.py` launches the installed `aaa-mcp`
over stdio. The ones marked below were exercised end to end in `tests/test_mcp_e2e.py` or
`tests/test_acceptance.py` on 2026-12-19 (Linux, software Vulkan). Paths are scoped (SETUP.md, "Scope").
Tools that write the project or run its Godot take turns; each live run takes turns with itself; reads and
`run_stop` never wait (a stop ends a request in flight, which then fails as disconnected).

| Tool | Exercised | Notes |
|---|---|---|
| `doctor` | yes | |
| `kit_export` | yes | |
| `blender_script` | yes (failure path) | |
| `import_assets` | CLI `aaa import` | same service call |
| `build_scene` | CLI `aaa build` | same service call |
| `scene_tree` | CLI `aaa scene tree` | |
| `scene_edit` | yes | save_as into a new folder, reopen and read back |
| `scene_diff` | service, CLI and MCP (`tests/test_scene_diff.py`, `tests/test_mcp.py`) | see "Scene diff and merge" |
| `scene_merge` | service, CLI and MCP (`tests/test_scene_diff.py`, `tests/test_mcp.py`) | see "Scene diff and merge" |
| `bake` | CLI `aaa bake` (LOW, 1025 s) | the MCP wrapper calls the same service method |
| `blockout_bake` | CLI `aaa blockout bake` (`tests/test_blockout.py`) | see "Level blockout" |
| `export` | yes (`tests/test_export.py`, Linux release and debug) | needs installed templates |
| `export_templates` | CLI `aaa templates` | |
| `validate_assets` | service and CLI (`tests/test_validate.py`) | see "Asset validation" |
| `ui_audit` | service, CLI and MCP (`tests/test_ui_audit.py`) | see "UI audit" |
| `audit_assets` | service, CLI and MCP (`tests/test_audit.py`) | see "Asset audit" |
| `measure_loudness` | service and CLI (`tests/test_loudness.py`) | see "Loudness" |
| `generate_lipsync` | service and CLI (`tests/test_lipsync.py`) | see "Lip sync" under People |
| `make_graffiti_decal` | service and CLI (`tests/test_decals.py`, `tests/test_foliage.py`) | see "Decals" |
| `bake_impostor` | service (`tests/test_impostors.py`, a test model baked, then compared) | see "Impostors" |
| `measure_lod_pop` | service (`tests/test_lod_pop.py`, the Poly Haven barrel) | CLI `aaa lod-pop` too |
| `lod_gate` | service (`tests/test_lod_pop.py`, the old tyre folder and the pool gable) | CLI `aaa lod-gate` too |
| `body_bench` | service (`tests/test_body.py`, a crowd of three) | CLI `aaa body-bench` too |
| `make_tile_wear` | service and CLI (`tests/test_tilewear.py`) | see "Worn tile" |
| `scan_material` | service, CLI and MCP (`tests/test_scan.py`) | see "Scanned materials" |
| `bake_wear` | service (`tests/test_wear.py`: synthetic rooms, no Godot) | CLI `aaa wear`; see "Wear volumes" |
| `bake_wetness` | service (`tests/test_wetness.py`: synthetic floors, then the command and the node on a tiny project) | CLI `aaa wetness`; see "Wetness maps" |
| `import_splats` | service and CLI (`tests/test_splats.py`) | CLI `aaa splats`; see "Gaussian splats" |
| `measure_impostor_swap` | service (`tests/test_impostors.py`, the test model, hard and crossfade) | CLI `aaa impostor-swap` too |
| `grow_tree` | service (`tests/test_treegrow.py`, a small recipe grown and read back; the shipped recipes' skeletons) | CLI `aaa grow-tree`; see "Grown trees" |
| `make_leaf_texture`, `make_leaf_atlas`, `make_stain_texture`, `make_crack_texture`, `make_poster_texture` | service and CLI (`tests/test_decals.py`, `tests/test_foliage.py`) | see "Decals" |
| `import_ies` | service, CLI and MCP (`tests/test_ies.py`) | see "IES profiles" |
| `render_lighting_reference` | service (`tests/test_reference.py`, the pool at 160x90) | see "Lighting reference" |
| `playtest` | yes | `scene` runs a scene other than the main one; `record_fps` records it (`tests/test_recording.py`) |
| `explore` | unit + check (`tests/test_explore.py`) | exploratory QA bot (`addons/aaa_harness/explorer.gd`), coverage map PNG and `--spot` fault reports |
| `baseline_check`, `baseline_approve`, `baseline_list` | service yes (tests), MCP wrappers no | |
| `perf_gate`, `perf_approve` | service, CLI and MCP (`tests/test_perf_gate.py`) | see "Performance gate" |
| `survey` | service yes (tests), MCP wrapper no | |
| `compare_images` | yes | |
| `view_image` | yes | |
| `run_start`, `run_stop` | yes | start takes `scene` and `spot`; stop ends within 20 s and verifies no process is left |
| `run_capture` | yes | |
| `run_place`, `run_input`, `run_state` | yes | |
| `run_request` | yes | pause, resume, reset, spot |
| `run_capture_at` | yes | any camera pose without moving the player |
| `run_fit_camera` | integration (`test_the_search_finds_a_pool_view_again`) | see "Camera fitting" |
| `run_device_input`, `run_bindings` | integration (`test_real_controls_go_through_the_bindings`) | |
| `run_events` | yes | footstep, audio_zone and any game's own events |
| `run_report` | yes | bug report with spot, frame, state, log, reproduce command |
| `measure_stability` | yes | CLI `aaa stability` too |
| `measure_sky_day` | service (`tests/test_sky_haze.py`) | CLI `aaa sky-day` too |
| `measure_world_stream` | service and CLI (`tests/test_world_streaming.py`), MCP wrapper against a fake | CLI `aaa world-stream` too; see "World streaming" |
| `measure_soak` | service and CLI (`tests/test_soak.py`), MCP wrapper against a fake | CLI `aaa soak` too; blocks for the whole soak; see "Memory soak" |
| `measure_physics_bench` | service, CLI and MCP (`tests/test_physics_bench.py`) | CLI `aaa physics-bench` too; see "Physics benchmark" |
| `audit_animation` | service and CLI (`tests/test_anim_audit.py`), MCP wrapper against a fake | CLI `aaa anim-audit` too; see "Animation audit" |
| `measure_ghost_trail` | yes (`tests/test_ghost_trail.py`) | CLI `aaa ghost-trail` too |
| `measure_motion_blur` | yes (`tests/test_motion_blur.py`) | CLI `aaa motion-blur` too |
| `seam_test` | yes | CLI `aaa seams` too |
| `run_look`, `run_set` | ops yes, MCP wrappers no | `look`, `set`, `get`, `quality`, `log` ops exercised with `aaa session` |
| `run_list` | **no** | |

## Live run control requests

Sent with `run_request` (MCP), `aaa session` (CLI), or as one JSON line to the game's control port with
the run's `token` field (the tools add it). Each
op gets a timeout fitting its length (route 30 min, perf and input their duration plus 2 min, others 2 to 5
min); `run_request` takes `timeout_seconds` to override it. A client connecting while a request runs waits.

| op | Fields | Returns |
|---|---|---|
| `status` | | run metadata, hardware, ops, presets |
| `state` | | merged state of `aaa_state` nodes, paused, errors, frame |
| `views` | | names of the fixed views |
| `capture` | `view` (empty: player camera), `path` (under artifacts) | shot metadata incl. camera and `exposure`: each AaaAutoExposure's readout of the saved frame (see `exposure`) |
| `input` | `action`, `seconds` (max 10), `strength` | held, then released |
| `device` | a control (see "Device input"), `seconds` | sent through the bindings; returns the `actions` it hit |
| `bindings` | | every gameplay action's controls, `no_keyboard_or_mouse`, `no_controller` |
| `lighting` | `mode`: `sky_only` or `baked` | the A/B of what the bake adds: `sky_only` takes every LightmapGI's data away (real-time lights and sky remain), `baked` puts it back; CameraAttributes auto exposure (world and every camera) is held off in both and every AaaAutoExposure is held at the exposure it has when the first `lighting` call comes (call `baked` first, then capture both), and once-updating reflection probes are re-rendered. `sky_only` means real-time lights plus sky ambient, no bounce. `reset` restores all. Returns `lightmaps`, `auto_exposure_held` (CameraAttributes switched off plus AaaAutoExposure effects held), `probes_refreshed`, `tonemap_exposure` |
| `exposure` | `hold` (optional bool: freeze or release every AaaAutoExposure first) | `effects`: one readout per AaaAutoExposure, read on a frame drawn after the request: `exposure_stops` (applied now), `target_stops` (where it eases to), `metered_log2` (log2 luminance of scene light the meter saw, before `tonemap_exposure`), `key`, `hold`, `serial`, `served` (false: the effect drew no frame in time, the values are old or empty). Headless runs: `no_renderer`. The hold set by `lighting` stays until `exposure` with `hold: false` or `reset`. A view's `metered_log2` is what its `key` should be for the effect to leave it alone |
| `look` | `yaw_degrees`, `pitch_degrees` | state |
| `place` | `position` [x,y,z], `yaw_degrees` | state |
| `route` | `name` | route result |
| `explore` | `minutes`, `seed`, `cell_size`, `fall_depth`, `stop_when_explored` | exploratory QA result: faults with `--spot`, coverage, `cpu_ms`, `memory_bytes` |
| `perf` | `seconds`, `samples` | frame time summary |
| `pause`, `resume` | | paused |
| `reset` | | reloads the scene, state |
| `tree` | `node`, `depth` | node tree |
| `get` | `node`, `property` | value as a Godot literal |
| `set` | `node`, `property`, `value` (Godot literal) | |
| `set_shader` | `resource` (res:// ShaderMaterial), `parameter`, `value` | |
| `quality` | `preset` | |
| `log` | | errors and warnings so far |
| `spot` | optional `spot` "x,y,z,yaw[,pitch]" to move there | the player's spot in that form |
| `report` | `note`, `name` (folder under `reports/`) | report.json path, spot, state, log, frame (rendered runs), `reproduce` command |
| `capture_at` | `position` [x,y,z], `rotation_degrees` [pitch,yaw,roll], `fov` (0 keeps), `path` | shot metadata; the player does not move |
| `events` | `category`, `since` (index) | events, `next` index, `dropped` |
| `seams` | | the `aaa_seam` markers: name, position, rotation, crossing direction |
| `frames` | `view` (empty: game camera), `count` (3-600, default 30), `step` (metres a frame along the view, default 0), `path` (folder under artifacts), `settle` (0-300, default 0: frames to hold the last pose, then save `settled.png`) | `frames`: paths of consecutive rendered frames (nothing skipped), `settled` (that frame and the next, for the noise floor; `settled_error` if they could not be saved, the moving frames still count); AaaAutoExposure is held after the settle frames; the camera is put back afterwards |
| `quit` | | writes result.json and exits |

## Scene ops (`scene_edit`)

`tree`, `get`, `set`, `list_properties`, `add_node`, `instance_scene`, `delete_node`, `rename_node`,
`reparent_node`, `duplicate_node`, `attach_script`, `connect_signal`, `add_to_group`. Paths are relative to
the scene root (`.` is the root). `value` is JSON; `value_text` is a Godot literal such as
`"Vector3(1, 2, 3)"` and wins when both are given. A JSON array sets a vector, colour, quaternion or rect
from its numbers; a `res://` string loads a resource into a resource property. The first failing op stops the batch and nothing is saved.

## Level blockout (`addons/aaa_blockout`)

Editor-only greybox modelling inside Godot: draw rooms, push and pull faces, cut doors and windows (including doors
through two walls, touching or separated by a cavity), add stairs and ramps, and bake everything into one static mesh
with collision, lightmap UVs and level-metre coordinates. Nothing of the add-on ships in an export.
For nested blockouts, bake individual nodes from the deepest child up. The CLI rejects a parent that still contains another blockout before changing the scene.

- `blockout_mesh.gd` (`AaaBlockoutMesh`, pure mesh logic, no editor dependencies): stores interior-disjoint closed
  convex cells and resolves their exposed boundary via plane-bucketed 2D coplanar subtraction, O(E) axis-hashed
  T-junction stitching, and convex ear clipping so every operation leaves a closed, outward-wound (Godot CW) 2-manifold
  with zero internal faces. World-scale metre UVs (`UV`, 1.0 unit = 1.0 m) are computed per planar face; lightmap UVs
  (`UV2`) use deterministic shelf packing into `[0, 1]^2` with uniform texel density and 2-texel gutters. Undo/redo
  stores canonical little-endian binary snapshots (`AAAB`), so undo and redo restore byte-identical geometry.
- `blockout_node.gd` (`AaaBlockout`, `@tool` `Node3D`): persists `mesh_bytes`, draws a procedural 1 m grid preview
  (`blockout_grid.gdshader`, no external textures) and an on-demand wireframe + outward-normal debug view (`debug_view`).
  Costs nothing when idle: no autoload, no `_process` or `_physics_process`, and no per-frame allocation.
- `plugin.gd` (`EditorPlugin`): 3D spatial toolbar and viewport face picking wired to `EditorUndoRedoManager`, plus an
  `EditorExportPlugin` (`AaaBlockoutExportStrip`) that skips `res://addons/aaa_blockout/*` and strips any unbaked
  `AaaBlockout` nodes during export. `aaa export`'s temporary presets also set `exclude_filter="addons/aaa_blockout/*"`.
- `aaa blockout bake res://SCENE.tscn [--out res://OUT.tscn] [--node PATH] [--texel-size M]` (MCP `blockout_bake`):
  merges all `AaaBlockout` nodes in a scene (or `--node`) into one static `MeshInstance3D` (`GI_MODE_STATIC`) with a
  `StaticBody3D` + `ConcavePolygonShape3D` child, lightmap `UV2` at `--texel-size` m (default 0.1 m) and metre `UV1`,
  and removes the source `AaaBlockout` nodes.
- Headless check: `godot --headless --path game --script res://addons/aaa_blockout/blockout_check.gd -- <work_dir>`
  (`tests/test_blockout.py`). The desktop target for push/pull plus a mesh rebuild is 5 ms per tick on a room
  with at least 200 faces. The test records all 50 timed edits across five passes after warmup. It requires a
  median at or below 5 ms and allows up to 10 ms for the slowest individual tick. Snapshot time is reported separately.

## The harness contract (any game)

A game opts in by adding the `Harness` autoload (`addons/aaa_harness/harness.gd`) and putting nodes in groups:

- `aaa_view`: Camera3D fixed viewpoints (node name = file name)
- `aaa_route`: a node whose Node3D children are checkpoints (reached within 0.45 m across and 2 m up or down), with optional metadata `aaa_face`,
  `aaa_action`, `aaa_expect` (state paths to expected values)
- `aaa_player`: the player, with `look(yaw, pitch)` and `place(position, yaw_degrees)`; a spot's pitch is read
  from the current viewport camera when it belongs to the player
- `aaa_seam`: Node3D thresholds for the seam test (doorways, streaming or portal boundaries, water surfaces
  you want continuous); the node's -Z is the crossing direction
- `aaa_state`: nodes with `aaa_get_state() -> Dictionary`
- Events: any system may call `Harness.record_event(category, data)` (find it at `/root/Harness`; it keeps
  nothing unless a test drives the game). Read back with the `events` op, or `events.json` after a scripted run.

## Audio (`addons/aaa_audio`)

- `footsteps.gd` under a CharacterBody3D: a step per stride of distance actually covered on the floor after
  `move_and_slide` (walk 0.8 m, run 1.3 m above 3.6 m/s), a landing after a fall faster than 2.5 m/s. Sets are
  `sound_set.gd` resources keyed `surface`, `surface/run`, `surface/land`. Surface: the floor collider's
  `aaa_surface` metadata (or a parent's; from this frame's floor contacts, else a 0.3 m ray down from the feet),
  else the audio zone at the feet, else `default_surface`.
  Logs `footstep` events: kind, surface, speed, take, position.
- `audio_zone.gd`: a box (`size`) with room tone (`ambience`, `ambience_db`), reverb (room size, damping, wet)
  and a floor `surface`. Highest `priority` wins, then the smallest. `for_listener = false`: footsteps only.
  Setting `auto_reverb = true` computes Sabine/Eyring RT60 per octave band and early-reflection predelay from
  room volume and `wall_material`/`floor_material`/`ceiling_material` (or explicit `surface_areas`).
- `audio_director.gd`, one per scene: puts the current camera in a zone, crossfades room tone on the `Ambience`
  bus, moves the `SFX` bus reverb to the zone's settings (and restores initial `predelay_msec`/`predelay_feedback`
  when leaving an `auto_reverb` zone), logs `audio_zone` events, reports `audio.zone` state.
- `acoustics.gd` (`AaaAcoustics`): pure architectural acoustics — 6-band absorption and surface-mass tables with
  textbook sources (`tile`, `carpet`, `plaster`, `ceiling_tile`, `water`, `concrete`, `drywall`, `wood`, `brick`,
  `glass`), Sabine/Eyring RT60, early-reflection delay, Godot `AudioEffectReverb` mapping, field-incidence mass
  law, composite door transmission, and opening-bend diffraction.
- `audio_portal.gd` (`AaaAudioPortal`): a rectangular opening (`size`, `open_fraction`, `door_material`) between
  two `audio_zone` rooms (or open air), resolved explicitly or by probing along +/- local Z.
- `sound_propagation.gd` (`AaaSoundPropagation`): light-path room/portal occlusion and propagation driver for
  existing `AudioStreamPlayer3D` nodes. Lazily discovers rooms, portals and players regardless of scene-tree order,
  runs zero-allocation Pareto multi-label Dijkstra through portals plus direct mass-law wall tracing, cross-fades
  two near-equal openings, drives virtual position/volume and a per-source `AudioEffectLowPassFilter` bus with
  exponential smoothing, budgets at most `max_updates_per_frame` solves per frame, draws paths when `debug_draw`
  is set, and exposes `external_solver` for a future backend (such as Steam Audio). Check headless:
  `godot --headless --path game --script res://addons/aaa_audio/propagation_check.gd` (`tests/test_acoustics.py`).
- `sound_event.gd` (`AaaSoundEvent`): data resource for playing one sound by name with layers (`make_layer`,
  `add_sound_set_layer`), random pitch and level jitter, no-repeat take windows, onset delays, and optional
  intro / looping body / outro phases. Immutable at run time so multiple pools share one asset without cross-talk.
- `voice_pool.gd` (`AaaVoicePool`): priority-arbitrated player pool enforcing global (`max_voices`) and per-event
  physical limits across pre-allocated `AudioStreamPlayer` / `AudioStreamPlayer3D` nodes (zero nodes made during
  play, `set_process(false)` when idle, zero per-frame allocation). Over-limit or stolen voices advance virtually
  and rejoin physical playback at their playhead within 20 ms. Exposes `pulse_ducking` / `set_ducking_trigger`,
  rolling timeline sampling (`enable_timeline`), and opt-in offline stereo WAV mix capture (`start_mix_capture`,
  `save_mix_wav` — reads live player properties and the `AudioServer` bus/mute/amplify chain for 16-bit
  `AudioStreamWAV` streams; compressed Ogg/MP3 and live reverb use Movie Maker `--record`).
- `ducking.gd` (`AaaAudioDucking`): frame-rate-independent bus ducking (attack, hold, release in seconds, depth
  in dB) applied via per-instance `AudioEffectAmplify` effects so base bus levels are preserved and cleaned up on
  detach.
- `voice_timeline.gd` (`AaaVoiceTimeline`): idle-free debug overlay and headless `render_image()` renderer for
  per-voice physical/virtual/intro/outro lanes, voice counts against the limit line, and ducking curves. Check:
  `godot --headless --path game --script res://addons/aaa_audio/sound_events_check.gd -- <work_dir>` (`tests/test_sound_events.py`).
  Real mixer playback check: `godot --headless --max-fps 120 --path game --script res://addons/aaa_audio/sound_events_live_check.gd -- OUTPUT_DIR` (existing absolute directory). Uses the project's CC0 ambience/footsteps/drips/creaks, recording the Master effect chain before its fader. Allows the mixer to drain before shutdown; emits WAV, timeline and runtime event summary.
  **Integration note:** the room propagation driver and pooled positional players have overlapping bus, position and gain ownership; use independently until #281's combined reuse regression passes.
- Buses (`default_bus_layout.tres`): Master, SFX (reverb), Ambience. Sounds in `audio/`, credits in
  `audio/CREDITS.md` (all CC0, from the owner's packs).

The harness is inert without `--aaa-...` arguments and refuses to run in release exports unless the export
has the `aaa_harness` feature, so shipped builds carry no test interface.

## Comparison modes

- **pixel**: same viewpoint. SSIM, PSNR (null for identical frames), mean error, changed fraction, NVIDIA FLIP (`flip`: mean perceived difference, 0 = identical, 1 = maximal; `flip_p99`; `flip_ppd`; LDR, sRGB, 67 pixels per degree whatever the size, so compare FLIP scores only between frames of one resolution; about 1.8 s per 4K pair on the CPU; for scale: a 1/255 dither 0.014, a whole frame one stop darker 0.63), LPIPS (`lpips`: learned perceptual distance, AlexNet v0.1, 0 = same; needs `pip install -e .[perceptual]` (torch CPU is enough), else None; the AlexNet backbone downloads once into `TORCH_HOME`; 0.3 s at 720p, 2.2 s at 4K on the CPU; it shrugs off exposure shifts that FLIP flags and catches lost detail), DINOv2 (`dinov2`: cosine similarity of the frames' ViT-S/14 features, 1 = same content; same extra, else None; the weights (85 MB, Apache-2.0) download once into `HF_HOME`; 0.2 s per 720p pair, 0.6 s at 4K on the CPU; the whole frame is resized to 224 px high; on a pool view one stop darker reads 0.997, a grey box over 1/16 of it 0.964, another view 0.74: it tracks content, not pixels), worst 5 tiles, heat maps (`heatmap`, `flip_heatmap`), side by side. `aaa baseline check` reports every score per view; its verdict is on `--metric` (SSIM by default).
  `edge_agreement` below 0.5 or an alignment shift above 5 % sets `alignment_review` and the verdict
  `review`: the camera probably differs, so the score is not a verdict.
- **look**: a photo against a render of the same place. Brightness, contrast, shadows, highlights,
  saturation, warmth, fine detail and edge density, ranked by gap, each with what to change. Built for
  comparing CONA map spots against street-level photos.

## Approved baselines

`<project>/baselines/<scene>/<profile>/<view>.png` and `.json` (run, revision, engine, time, note, camera). The
profile is renderer + GPU + quality + resolution, so frames from other hardware or settings are never
compared. Each view comes back `pass`, `fail` (the `--metric` score past its threshold; SSIM below 0.97 by default), `review` (the view's
camera pose changed since approval) or `new` (nothing approved). A run passes only if every view passes and
it shot every approved view (`baselines_without_shot` lists the others; delete the files of a view you removed);
a run that itself failed (errors, a crash) fails, whatever its frames look like (`run_failed`). Look
at the side-by-sides (`view_image`, or `baseline/REVIEW.md` in the run's artifacts) before approving.

The default thresholds of the two difference metrics were measured on the pool (medium, RTX 3080, Windows), each
frame against the same view of a first run:

| Change | FLIP at 1280x720 | LPIPS at 1280x720 |
|---|---|---|
| A repeat run (12 runs, 84 pairs): the noise | up to 0.022 | up to 0.0074 |
| The Sun at half energy, the five views the sun reaches | 0.120 to 0.160 | 0.023 to 0.029 |
| The Sun at half energy, entrance and materials (no sun in view) | 0.028 and 0.040 | 0.0024 and 0.0077 |
| The whole frame one stop darker (pixel values halved) | 0.38 to 0.47 | 0.110 to 0.164 |
| **Default threshold** (geometric mean of rows 1 and 2) | **0.05** | **0.013** |

At 1920x1080 and 320x180 (3 repeat runs each) the same rows read: noise up to FLIP 0.018 and 0.014, LPIPS 0.0065
and 0.0029; the sunlit views FLIP 0.119 to 0.158 and 0.115 to 0.167, LPIPS 0.023 to 0.027 and 0.023 to 0.029. Those
few runs fit the same defaults. All of this is one scene on one GPU: a scene with more noise (particles, heavier
temporal effects) or another GPU needs its own `--threshold`. In the one measured run, the dimmer sun passed on every metric in the
two views it does not reach (SSIM 0.996 and 0.992, FLIP within 0.010 of the default in the materials view); no test
holds that. `tests/test_integration.py` holds the five sunlit views and a repeat run to the defaults.

## Performance gate

`aaa perf-gate` answers one question: may this build be this slow? It takes repeated `--perf` runs of one setup and holds
them to two things, each kept with the game under `<project>/perf/` (which carries a `.gdignore`):

- **a budget**, `perf/budgets/<scene>.toml` (or `.json`; `<scene>` is the path with `__` for `/`), written by hand;
- **a baseline**, `perf/baselines/<scene>/<profile>.json`, written by `--approve` from 5 runs or more (10 is better).
  `--against RUN ...` compares with other finished runs instead, such as those from before a change.

```toml
[for]                      # optional: runs of another setup are refused
quality = "high"
resolution = "2560x1440"
gpu = "RTX 3080"           # the model the GPU's name ends with: not a 3080 Ti, not a 3080 Laptop GPU

[limits]
frame_median_ms = 16.6     # also gpu_, render_cpu_, process_ and physics_, each _median_ms, _p95_ms or _p99_ms
gpu_median_ms = 14.0
main_thread_cpu_ms = 8.0   # also all_threads_cpu_ms
video_memory_mb = 6000     # also texture_memory_mb: the highest of the recording
ram_mb = 4000              # Godot's own allocations, the highest since the start
draw_calls = 3000          # the most in one frame
load_ms = 8000

[passes]
Glow = 0.5                 # one pass of the main viewport
[passes."Reflections"]     # or several together
limit_ms = 1.0
passes = ["Process SSR", "other/*", "frame/*ReflectionProbe*"]

[[hitches]]
over_ms = 50
max = 0                    # frames in a run

[baseline]                 # optional
tolerance_percent = 3      # a smaller change never fails
detect_percent = 10        # a pass means a slowdown this big is ruled out
metrics = ["frame_median_ms", "gpu_median_ms"]   # default: medians, frame p95, main thread CPU, load, memory, draw calls
```

A scene with limits for several machines names each one, and leaves `gpu` out of `[for]`:

```toml
[platforms.desktop]
gpu = "RTX 3080"           # the model, as above
[platforms.desktop.limits] # any of [limits], over the common ones
video_memory_mb = 6000
load_ms = 2000
```

A run on a machine that no platform fits is refused (`perf_mismatch`), a headless or software one too: the common limits
alone would read as a pass. The report names the platform used.
Each variant of a model (Ti, SUPER, Laptop GPU) needs its own section.

Pass names are Godot's timestamp names, as `passes_gpu_ms` lists them; `other/` means the other viewports (mirrors,
SubViewports), `frame/` what is drawn outside any, `all/` everywhere, and `*` any text. A name neither the runs nor
Godot know is an error that gives the closest one, as is any unknown key. A pass limit is compared with the baseline
too. `perf/budgets/slices__pool__pool.toml` holds the per-pass table of `features/README.md`.

What each number is:

| Metric | From | Limits |
|---|---|---|
| `process_*` | the main thread from `process_frame` to `frame_pre_draw`: every `_process`, deferred call, timer, tween, navigation | Script time alone is not to be had: Godot times scripts only under a debugger |
| `physics_*` | a physics step, from `physics_frame` to its end | leaves out contact callbacks of a frame's first step, flushed before that signal |
| `main_thread_cpu_ms`, `all_threads_cpu_ms` | the system's own count per thread (`threads` in the summary lists each by name), a frame's mean | Linux only. Time on the CPU, so a wait does not count, and another program's work hardly shows |
| `load_ms` | process start to the first frame drawn with the scene loaded (`first_frame_ms`) | the first run after a change also compiles shaders: runs the gate makes start with an uncounted one |
| `video_memory_mb`, `texture_memory_mb` | Godot's video memory monitors, the highest of the recorded frames | a peak while loading, before the recording, is missed |
| `ram_mb` | Godot's static memory peak since the start (`static_peak_bytes`) | not the whole process: drivers and other libraries are left out. Release builds do not count it, so they cannot be judged |
| `gpu_*` | all passes of all viewports | needs a GPU |

**Memory and load.** A memory limit is a ceiling: one run over it fails, however few the runs, and a pass needs 5 runs or
more, all at or under it. The number shown is the highest run's, and the range is from the lowest run to the highest. Load time is judged as every other time. A memory or load
limit that the runs cannot answer (missing, zero, video memory of a headless run, any limit for a GPU the runs did not
use) is `cannot_tell`, so the gate does not pass. A value of any metric that is not a finite number is `cannot_tell` too. `samples` in
report.json lists each run's number.

**Verdicts.** The run is the unit: each run gives one number per metric, and the measured value is their median. For a
limit, `pass` and `fail` need the whole 95 % interval of that median on one side of it; for a baseline, `fail` needs a
slowdown that is surely above zero (5 % false alarms over all lines together) and at least the tolerance, `pass` needs
a slowdown of `detect_percent` ruled out at 95 % by runs even enough to have shown it. The 95 % does not hold against a mildly
uneven baseline: with half its runs 5 to 15 % slow, about 1 in 7 slowdowns of 11.5 % still passed in simulation. Everything else is `cannot_tell`, exit 3: fewer than 5 runs, runs too
noisy, a limit inside the interval, no approved baseline (use `--no-baseline` to judge the budget alone). The report
gives for each comparison the smallest slowdown it would catch. A small change fails nothing by itself, so slow creep
under the tolerance shows only against an old baseline: re-approve for a reason, not by habit.

On recorded noise (`tests/test_perf_gate.py`, 200 simulated gates each, 7 runs against 10): with runs 1 % apart an
unchanged game passed 171 times, 28 could not be told and 1 was a false alarm; a GPU 10 % slower failed all 200. When
half the baseline came from a slow stretch of the machine, a main thread 11 % slower passed 1 time in 300. With the
9 % spread of a container that was compiling, an unchanged game gave 3 false alarms and no slower one passed; most gates
there say `cannot_tell`. Measure on a machine that does nothing else.

**Refused** (`perf_mismatch`, exit 2): runs that differ in scene, renderer, GPU, CPU, preset, resolution, engine build,
route, spot, overrides, frame cap or revision among themselves; a baseline or `[for]` of another setup. A changed driver
or system version is only noted. So the approved baseline cannot judge a change to the engine itself: another build is
another setup. Compare the frame times of two engine builds by hand until there is a switch for it.

**`--approve` warns** (`warnings`) of each metric whose own runs lie too far apart to show a 10 % slowdown. Approve
again on a quiet machine then: gates against such a baseline mostly say `cannot_tell`.

**Software renderer** (llvmpipe): GPU, frame time and hitch limits are `not checked`, whatever was measured, and so are
GPU comparisons; the rest is. Headless runs draw nothing, so only the main thread, RAM and the load time are checked.
A budget for a named GPU holds less there: its CPU time limits are `not checked`, and its memory and load limits are
`cannot_tell`. So the pool's budget, which limits the load time on an RTX 3080, never passes on another machine. If
nothing could be checked the gate cannot tell.

## Memory soak (`aaa soak`)

T13 asks for no leak over an hour: RAM growth of 1 % or less. The soak flies one fixed lap (2.4 km at 60 m/s) through a
synthetic city of 16x16 tiles, each with meshes, bodies and a texture of its own, again and again, and frees and rebuilds
the whole world before every fourth lap. The city is written once into the artifacts and holds no game's data.

```bash
aaa soak                                   # 5 minutes of warm-up, then 60 measured, on this machine's GPU at 1920x1080
aaa soak --budget perf/budgets/city.toml   # also holds the peaks to that budget's memory limits for this GPU
aaa soak --headless --minutes 5            # a quick look at RAM and counts; can fail, cannot pass
```

Close other games and run no other GPU measurement meanwhile.

- **What is compared.** Memory moves by a tenth and more along a lap. So each lap ends with a checkpoint at the same place,
  when exactly the tiles within the load radius are left, and only checkpoints after the warm-up are compared. The samples
  in between (every 5 s) are for the graph; peaks are of the whole run, warm-up included, and of every frame for the counters
  that Godot keeps itself.
- **Growth** is the median of the last five checkpoints against that of the first five. **Trend** is the Theil-Sen slope
  through all of them over the time measured. Both must be 1 % or less. The limit is not an option: over it, find the
  leak and file it.
- **Quantities**, all held to it: Godot's own allocations (0 in release builds: cannot tell), the whole process (its own
  memory from `/proc`, swapped out or not; "not checked" on Windows and macOS), video and texture memory, resident tiles,
  objects, nodes, resources and orphan nodes. If the process grows and Godot's allocations do not, look at the driver, a
  library or fragmentation.
- **Cannot tell** (exit 3): level, but under 60 minutes, headless, on a software renderer, drawn at another size than asked
  for, or with a budget that is not for this GPU. The same when any counter is missing or no number at one checkpoint, or
  nothing was sampled for a minute. The report names each reason.
- **Which machine** has to be proven, or it cannot tell either: a named GPU that calls itself discrete or integrated and has
  no software renderer's name, `forward_plus` or `mobile` on Vulkan, Direct3D 12 or Metal with an API version, Linux,
  Windows or macOS, the engine and the processor. A virtual GPU is no proof. Only Windows and macOS may leave out the
  whole process.
- **Fail** (exit 1): anything over the limit or the budget, and a soak that crashed, logged an engine error, printed nothing
  for 7 minutes or was interrupted. Samples are written as they are taken, so an aborted soak still has its report, with
  the error and the log.
- **Budget.** `ram_mb`, `video_memory_mb` and `texture_memory_mb` of a scene budget (see "Performance gate"), with its
  platforms. One soak is enough here: its peak is that of an hour, not of a ten-second run.

Two full soaks on a 4-core cloud machine without a GPU, 2026-12-31 (start to end; neither can pass). The real-GPU run is owed:

| | headless | llvmpipe, 320x180 |
|---|---|---|
| Measured after the warm-up | 60.3 min, 88 checkpoints | 60.1 min, 86 checkpoints |
| Godot's own allocations | 65.1 to 65.2 MB, +0.20 % | 90.5 to 90.6 MB, +0.08 % |
| Whole process | 121.1 to 121.0 MB, -0.08 % | 484.3 to 531.4 MB, **+9.71 %** |
| Video / texture memory | none | 19.2 / 10.0 MB, level |
| Tiles, objects, nodes, resources, orphans | level | level |
| Verdict | cannot tell | fail |

Two more llvmpipe hours the same day logged glibc's own numbers (`mallinfo2`, every 5 s), one with a single heap arena:

| 60 minutes after the warm-up | default arenas | `MALLOC_ARENA_MAX=1` |
|---|---|---|
| Whole process | 472.2 to 512.8 MB, **+8.60 %** | 442.7 to 450.9 MB, **+1.87 %** |
| Heap in use | 466.7 to 467.2 MB | 463.7 to 466.3 MB |
| Heap freed but kept | 53.9 to 96.4 MB | 18.3 to 21.8 MB |
| Video memory | 18.75 to 19.25 MiB, **+2.67 %** | 18.75 to 19.25 MiB, **+2.67 %** |

(Medians at the start and the end, MB of 10^6 bytes. The heap is sampled along the laps, the process at the checkpoints.)

- **The process** grows because glibc keeps freed memory in several arenas, not because more is in use. With one arena
  8 MB of growth is left, still over the limit; the heap explains about 6 of it and the rest is not traced.
- **Video memory** rises once, by 512 KiB, and stays: at lap 7, 27 and 36 of three such hours (the first time within the
  warm-up). It is Godot's pool of upload buffers, which adds blocks when a frame needs more and never gives them back
  (up to `rendering/rendering_device/staging_buffer/max_size_mb`, 128 by default). Texture and buffer memory stay level,
  and with `block_size_kb` at 32 the step was 32 KiB. On a scene this small that is over 1 %. To tell it from a leak, take
  `texture_bytes` and `buffer_bytes` from `video_bytes` in `samples.jsonl`: one step is the pool, a slope is not.

![The llvmpipe soak: change at the checkpoints, RAM, video memory and resident counts](images/memory-soak.png)

## Physics benchmark (`addons/aaa_harness/physics_bench.gd`)

60 Hz 3D physics benchmark for G13 (`aaa physics-bench`, MCP `measure_physics_bench`). Not an autoload: it runs only
when invoked as a `SceneTree` script and costs nothing when unused.

- **Scenes (defaults):** `falling_boxes` (5,000 active `RigidBody3D` cubes dropping into a walled arena),
  `stacked_wall` (500 active bricks in running bond struck by a heavy sphere), `ragdolls` (50 articulated 10-body,
  9-`ConeTwistJoint3D` ragdolls = 500 active bodies tumbling over steps), `characters` (200 moving `CharacterBody3D`
  capsules calling `move_and_slide()` through a pillar arena) and `ray_casts` (2,000 `intersect_ray()` queries per step
  against 400 static box colliders, reusing one `PhysicsRayQueryParameters3D`; Godot's `intersect_ray()` allocates a
  return Dictionary per hit).
- **Measurements:** brackets `_physics_process` callbacks + `PhysicsServer3D::step()` per 60 Hz step with a
  pre-allocated microsecond `StepProbe` (zero per-step GDScript allocations; avoids Godot's stale 1-second
  `Performance.TIME_PHYSICS_PROCESS` maximum; `PhysicsServer3D::sync()` / `flush_queries()` precede `_physics_process`
  and are outside the bracket). Queries `PhysicsServer3D.BODY_STATE_SLEEPING` and `BODY_STATE_TRANSFORM` outside the
  timed loop so active/moving counts work on both Jolt Physics (where `get_process_info()` returns 0, reported as
  `null` for pairs/islands) and GodotPhysics3D. Reports `engine`, `physics_engine`, `physics_hz`, `processor`,
  `thread_count`, `worker_threads`, static memory delta (`memory_bytes`), setup time (`load_ms`), `orphans_after`, a
  Markdown table (`SUMMARY.md`) and `limit_check` against the G13 bar (5,000 active bodies at 4 ms or less per 60 Hz
  step). The headline requires all requested bodies awake at the start and end of measurement. Both the
  median and p95 must fit the budget before rounding. A run below the target count does not measure the gate.
  A recording can group steps within a movie frame. Its timing_mode is recording. Both recordings and
  below-target workloads report an unmeasured gate and a null pass value unless a count check fails.
  Run headless for a per_step measurement. Kept frames use a separate frames-* folder per invocation.
- **Debug view:** headless by default (no meshes or visual updates). With `--rendered` or `--record FPS`, draws all
  bodies in one speed-colored `MultiMeshInstance3D` per scene (updated after physics timing) with a HUD overlay and
  writes `clip.mp4` + `sheet.png` via Movie Maker.
- **Checks:** `tests/test_physics_bench.py` (pure-Python validation, table/limit logic, CLI/MCP wiring, plus
  `pytest.mark.godot` headless benchmark checks and `pytest.mark.render` debug view check).

## Reality survey

A manifest lists spots: `{"spots": [{"id": "s01", "reference": "photos/s01.jpg", "camera": {"position": [x, y, z],
"rotation_degrees": [pitch, yaw, 0], "fov": 60}}]}` (reference paths relative to the manifest). The game makes
it from its own real-world mapping (CONA: OSM coordinates to game meters, street photos from its sources). Each
spot gets a render, a side-by-side and look gaps; `map_wide` lists metrics that half the spots or more miss the
same way, with advice: the fixes that improve the whole map.

## Packaged exports

`export` builds what players run: compiled scripts, the `.pck` and the template binary, none of which an editor
run exercises. Templates are looked up where the editor reads them: beside a self-contained editor
(`._sc_`, as `aaa/engine/install.sh` installs it) in `editor_data/export_templates/<version>`, else the user's
data folder. `<version>` is the editor's full config version (`4.7.2.stable.mono`), so a misnamed folder fails
as `no_templates` before Godot starts. A project without `export_presets.cfg` gets a minimal temporary preset,
marked on its first line and removed afterwards (a marked file left by a killed export is replaced); a project with its own file must name a preset and the file is never edited. Where the
machine can run the build, it is smoked: a debug build through the harness smoke step (`SMOKE OK`), a release
build by running for the same time and quitting cleanly, because release builds carry no test interface.
`smoke.status` is pass, fail, blocked (another OS's build) or skipped.

Godot packs resources only; a file it has no loader for (`.bin`, `.hair`) is left out unless the preset's include
filter lists it, and the game finds nothing there. `left_out` names each such file that an exported script or scene
names, with that script (`{"file": "data/level.bin", "named_in": "main.gd"}`), and `ok` is then false. Files matched by
the preset's exclude filter do not count. A name put together from pieces without the file's extension is not seen.

## Patches and add-on packs (`patch.py`, `addons/aaa_packs`)

Small binary delta updates and folder-sandboxed add-on packs (T18):

- **`src/aaa_platform/patch.py` (`aaa patch make|apply|check|keygen|pack`)**:
  - **Delta format (`*.aaapatch`, `AAAP` v1)**: content-defined chunking (4-byte multiplicative hash in NumPy with
    16 KiB..128 KiB bounds, plus exact prefix/suffix trimming and coalesced copy spans), optional per-chunk zlib
    compression (falls back to raw when incompressible), full file and payload SHA-256 checksums, and an RSA-2048
    RSASSA-PKCS1-v1_5 SHA-256 signature over the canonical manifest (pure stdlib ASN.1/PEM, zero extra dependencies,
    directly verifiable by Godot 4's `Crypto.verify`).
  - **Crash-safe application**: `apply_patch` verifies signature, every chunk checksum and the exact source build
    digest before touching any live file; stages every modified/added file with `fsync` in `.aaa_patch_tx/staged/`,
    backs up replaced/deleted files in `.aaa_patch_tx/backup/`, atomically commits `.aaa_patch_tx/journal.json`, and
    installs files via atomic `replace`. Power loss before the commit marker leaves the old build immediately intact;
    power loss at or after commit converges cleanly on `recover_build` (forward to the exact new build by default, or
    `prefer="rollback"` to the exact old build).
      A failed directory scan stops build hashing or pack creation. Temporary files stay inside the transaction
      folder. Recovery keeps the transaction if its journal is missing or malformed, or if the installed build
      fails verification. Preserve that folder and restore a known-good release before trying another update.
      Directory open or write errors stop installation. On Windows and filesystems without directory sync,
      file contents are flushed but a sudden power cut can still lose directory changes. After an interruption,
      run `recover_build(build_dir)` before launch and check the build digest against the expected release.
      Restore a known-good build if recovery fails or the digest matches neither release.
  - **Signed packs (`make_pack` / `verify_pack`)**: packs a content directory into a deterministic Godot `.pck` (V2)
    scoped to `<allowed_root>/<pack_id>/` beside a signed `.aaapack.json` manifest.
- **`addons/aaa_packs/pack_loader.gd` (`AaaPackLoader`, `RefCounted`)**:
  - Zero idle cost (no autoload, no `_process`, no per-frame allocation; multiple independent instances supported).
  - Verifies the RSA-2048 signature (`Crypto.verify`), `game_version`, exact archive byte length and streaming
    SHA-256 (`Crypto.constant_time_compare`), then inspects every entry in the `.pck` (V2/V3/V4) or `.zip` directory
    table BEFORE calling `ProjectSettings.load_resource_pack`. Refuses encrypted PCK directories, sparse bundles,
    `PACK_FILE_REMOVAL`/`PACK_FILE_DELTA` flags, embedded NULs, `..` traversal, sibling prefixes and any path outside
    `<allowed_root>/<pack_id>/`.
- **`addons/aaa_packs/pack_debug_view.gd` (`AaaPackDebugView`, `PanelContainer`)**:
  - Event-driven overlay displaying mounted packs, versions, scopes, entry counts, sizes, hashes and mount times
    (`load_ms`). Disables `_process` and `_physics_process` (zero per-frame work/allocation) and disconnects cleanly on
    `_exit_tree`.
- **Headless check**: `godot --headless --path game --script res://addons/aaa_packs/pack_check.gd -- <work_dir>`
  (`tests/test_patch.py`), printing `BUILD PACKS {json}` with `load_ms`, `cpu_ms` and `memory_bytes`.

Measured on a real 1,090.5 MB (1,040 MiB) build (512 MiB monolithic `game.pck` + two 256 MiB world packs + 16 MiB
executable + config, Linux CPU, `tests/test_patch.py::test_one_gb_build_three_changes_and_3mb_limit`, verified byte
for byte after apply):

| Change kind (1,090.5 MB build) | Patch size | Share of build | `make` time | `apply` time |
|---|---|---|---|---|
| 2 MiB incompressible texture swap (+4 KiB shift, header & dir tail in 512 MiB PCK) | 2.454 MB (2,454,021 B) | 0.225 % | 3.93 s | 3.20 s |
| Script + config hotfix (32 KiB shifted in PCK + 16 KiB JSON) | 38.1 KB (38,095 B) | 0.0035 % | 1.43 s | 3.85 s |
| New 4 MiB signed add-on pack (`dlc_01.pck` + `.aaapack.json` + config) | 4.207 MB (4,206,934 B) | 0.386 % | 1.63 s | 1.72 s |

Limits:
- Godot's `PackedData` cannot unload a `.pck`/`.zip` once mounted via `ProjectSettings.load_resource_pack`;
  `unregister_pack` removes the record from `AaaPackLoader`'s registry only.
- `apply_patch` hashes the build before and after applying, so on a 1 GB build I/O dominates the ~1.7–3.8 s apply time.

## Motion recordings

`playtest --record FPS` runs the game under Godot's Movie Maker (`--write-movie`, `--fixed-fps`): every frame
is rendered and the game is stepped by exactly 1/FPS per frame, so the clip shows real-time motion even on a
software renderer that draws a few frames a second (the run just takes longer: a 36 s walk of the pool took
4.8 minutes on llvmpipe). The run's `recording` gives `clip.mp4` (H.264 with the game's mixed audio, made by
ffmpeg; `AAA_FFMPEG` overrides the path) and `sheet.png`, eight evenly spaced frames labeled with their time,
which an agent opens with `view_image` to judge motion without playing video. A run that failed, crashed or
timed out keeps its frames and marks the recording `partial` (on an error it comes back in the error's details). Frames are deleted once the clip
exists (`--keep-frames` keeps them; without ffmpeg they are always kept). Movie Maker records at the project's
window size, not `--resolution`. Not with `--headless` (nothing is drawn) or `--perf` (frame times are fixed).

### Accumulated recordings

`playtest --camera-path --record FPS --camera-samples N` is for final footage: the game runs at FPS x N, and each clip
frame is the mean light of the drawn frames that fall while the shutter is open (`--camera-shutter` degrees of 360,
default 180, from the frame's start). Everything that moves is blurred along its true path, whatever a real-time blur
gets wrong (curved paths, transparent surfaces, long smears). `AaaMotionBlur`, where it is on, is opened to 360 degrees
for the run, so each sample covers its own step and the samples meet without gaps (up to a step of twice its
`max_blur`, 10 % of the frame's height as shipped; draw more samples for faster moves). The clip and its sound are cut to
the path's own frames, as with `--camera-preroll`, whose frames keep their length (N drawn frames each); less
than a clip frame left at a shot's end is dropped.
`recording` adds `samples`, `samples_open` (how many are averaged), `shutter` (the angle in whole samples, steps of 360/N) and `frames_recorded`;
`--keep-frames` keeps the averaged frames (`frames_folder`) and the drawn ones (`samples_folder`). When they could not be averaged,
or the run failed, the drawn frames are kept anyway.

`--camera-fstop F` adds true depth of field: each sample looks from its own point on the opening of a full-frame lens
at that f-stop, with the view sheared so that what is in focus stays still (the method of `aaa dof`'s reference).
The focus distance comes from the path's `focus` keys, the focal length from its field of view; a shot without `focus`
keys plays as it does without the flag, and a path with none fails. In a shot with them the real-time depth of field
(Godot's and `AaaDepthOfField`), `AaaMotionBlur` and TAA are off (they would smear the hops across the lens); the samples also shift within a pixel, which smooths edges in focus.
So a fast move needs more samples than without it: only the open ones count, 8 are the least taken and 32 or more look smooth
(`--camera-samples 64` at 180 degrees). FSR 2, if a project uses it, is not turned off.

The averaging runs while the game draws and deletes the samples it has used, so the disk does not hold the whole path.
It does hold the frames drawn before the path until its first clip frame is made (a warm-up of 30 x N, the pre-roll, also
at each cut), and every frame of steps after it: leave `--route`, `--smoke` and `--shots` out of such a run. `--keep-frames` keeps them all (at 4K roughly 6 to 13 MB each: 30 s at 30 fps with 16 samples is 90
to 190 GB). When a run fails, its clip holds the clip frames made until then, and only the samples not yet used are kept.

Limits: the run takes N times as long. FPS x N must divide the
48000 Hz sound evenly (the error names the nearest N that does). The mean is of the finished picture, after
tonemapping, so a lamp brighter than white streaks dimmer than on film. Bodies move once per physics step: at rates
above it a fast one shows as copies unless physics interpolation is on.

## Animation audit (`addons/aaa_motion`, `aaa anim-audit`)

Offline animation quality checker for `Skeleton3D` clips (G10). Runs headless without mutating the skeleton or
`AnimationPlayer`, without requiring nodes to enter the `SceneTree`, and costs zero CPU or memory when unused (no
autoload, no `_process`, no background threads).

- `AaaAnimAudit` (`addons/aaa_motion/anim_audit.gd`, `RefCounted`): evaluates `Animation` tracks directly against
  `Skeleton3D` rest poses at `sample_fps` (default 60 Hz) and reports every fault with `clip`, `bone`, `time` (s),
  measured value and limit:
  - `foot_slide`: cumulative horizontal travel during a contiguous planted contact (`sole_y <= ground_y + plant_height_m`,
    default 2 cm) above `max_foot_slide_m` (default 1.5 cm, so a 1 cm slide passes and a 2 cm slide fails). Contacts split
    across a `LOOP_LINEAR` seam merge cleanly using the clip's horizontal root displacement. Set `stride_velocity` for
    in-place clips.
  - `ground_penetration`: foot sole below `ground_y - max_penetration_m` (default 0.5 cm).
  - `loop_mismatch`: for `LOOP_LINEAR` clips, bone position (> 1 cm in character-space metres, ignoring root XZ when
    `allow_root_motion_xz` is true), rotation (> 2 deg) or scale (> 0.01) gap between `t = 0` and `t = length`.
  - `joint_limit`: angular deviation from rest pose beyond explicit per-bone `joint_limits` (gimbal-free rotation-vector
    `min`/`max` degrees and/or `max_angle_deg`) or conservative axis-agnostic humanoid defaults (`use_default_limits`).
  - `pop`: central third-difference discontinuity on local scaled bone positions and local bone rotations
    (`dp[i] - 0.5 * (dp[i-1] + dp[i+1])` above 4 cm or 15 deg, FPS-invariant across 30/60/144 Hz, without propagating
    ancestor pops to untouched child bones) or instantaneous speed above 12 m/s / 900 deg/s.
  - `non_finite`: NaN, infinity or zero-length quaternion keyframes (detected before engine interpolation so no
    `ERROR:` is emitted).
- `AaaAnimAudit.build_debug_mesh(clip_report)`: builds an on-demand `ArrayMesh` (`PRIMITIVE_LINES`, unshaded
  vertex colours: green planted, cyan swing, red sliding, magenta reported ground penetration, yellow pop markers)
  with zero per-frame work.
- `aaa anim-audit <scene or folder>` (MCP `audit_animation`, via packaged `aaa_platform/gdscripts/anim_audit_run.gd`
  so it runs on any `AAA_PROJECT`): scans a `res://` scene/model (`.tscn`, `.scn`, `.glb`, `.gltf`, `.fbx`) or
  recursively scans a `res://` folder (skipping symlinked subdirectories, collecting unloadable files in
  `load_errors`), writes `report.json` and per-clip foot height/speed PNG plots (`anim_audit.py`), and exits 1 when
  any fault or load error is found.
- Budget: a 10 s clip (65 bones, 64 keyed tracks, 601 samples at 60 Hz) audited in 2 s or less on one 2020 desktop core.
- Headless check: `godot --headless --path game --script res://addons/aaa_motion/anim_audit_check.gd`
  (`tests/test_anim_audit.py`).

## Device input

`device` names one control: `{"device": "key", "key": "W"}`, `{"device": "pad_button", "button": "a"}`
(names: a, b, x, y, back, guide, start, left_stick, right_stick, left_shoulder, right_shoulder, dpad_up,
dpad_down, dpad_left, dpad_right, or an index), `{"device": "pad_axis", "axis": "left_y", "value": -1.0}`
(left_x, left_y, right_x, right_y, trigger_left, trigger_right, or an index) or
`{"device": "mouse_button", "button": "left"}` (left, right, middle, wheel_up, wheel_down, or an index 1-9) or
`{"device": "mouse_motion", "x": 200, "y": 0}` (the mouse moved by that many screen pixels, sent once).
An unknown name fails as `unknown_control`. A control still held when the client goes away or the run resets
is released, sticks included.

## Haptics (`addons/aaa_input`)

Controller rumble patterns with per-motor curves, layers, priority, 3D distance falloff, strength scaling, and automatic
shutoff on pause, unplug, exit-tree, and quit. Not an autoload: add `AaaHapticsPlayer` only where haptics are wanted;
`_process` stays disabled whenever no voice is playing and turns off again as soon as the last pattern stops.

- `haptic_pattern.gd` (`AaaHapticPattern`, extends `Resource`): independent `weak_curve` (high-frequency) and
  `strong_curve` (low-frequency) `Curve`s over normalized `[0, 1]` time, `duration` (seconds), `loop`, `priority`, and
  time-offset layers (`add_layer(weak, strong, start_s, duration_s, weak_scale, strong_scale, layer_priority)`).
  Overlapping layers combine by screen blend (`1 - prod(1 - s_i)`), with optional `layer_priority_ducking`. `bake()`
  compiles layers into flat typed arrays and bakes curves once so `sample(time_s)` allocates nothing. Optional
  `left_trigger_mode` / `right_trigger_mode` capture adaptive trigger intent on the asset.
- `haptics_player.gd` (`AaaHapticsPlayer`, extends `Node`): `play(pattern, gain, device, priority_override)` and
  `play_at(pattern, world_position, max_distance_m, falloff_power, gain, device, source_node)` mix concurrent voices per
  device via screen blend so combined output never exceeds `1.0`, scale by global `strength` (at `0.0`, nothing is sent
  to any device), and attenuate spatial sources by `(1 - d / max_distance_m)^falloff_power` against `listener`, the
  active `Camera3D`, or `listener_position`. Midpoint overlap sampling keeps total motor impulse and duration consistent
  at 30 and 144 fps. `NOTIFICATION_PAUSED` (when `stop_on_pause`), `Input.joy_connection_changed(..., false)`,
  `NOTIFICATION_WM_CLOSE_REQUEST`, `NOTIFICATION_EXIT_TREE`, and `NOTIFICATION_PREDELETE` all halt motors immediately.
  `supports_adaptive_triggers()` returns `false` and `set_trigger_effect()` returns `{"ok": false, "supported": false,
  "code": "unsupported"}` until the engine exposes adaptive trigger output. All voice slots and scratch buffers are
  preallocated in `_init()` (zero per-frame allocation; budget 0.05 ms/frame with 8 active patterns).
- `haptics_debug_view.gd` (`AaaHapticsDebugView`, extends `Control`): live weak/strong scrolling waveform oscilloscope,
  motor level bars, active voice count, master strength, and adaptive-trigger status; disables `_process` when hidden or
  detached.
- Headless check: `godot --headless --path game --script res://addons/aaa_input/haptics_check.gd` (`tests/test_haptics.py`,
  which also plots the five recorded proof patterns to `haptics_patterns.png` with a recording fake device; needs a feel
  check on a real pad).

## Camera fitting

A survey spot's camera comes from a photo's GPS and compass, which are off by meters and degrees.
`fit-camera` / `run_fit_camera` searches around that guess for the render whose structure matches the photo:
the score correlates blurred edge maps at two scales, so walls, windows and rooflines count and color and
lighting do not. The search fits yaw, pitch and field of view first, then (unless `--keep-position`) position
too, within a render budget (default 60). Measured on the pool at 320x180 (llvmpipe): from a guess 12 degrees
off in yaw, 5 in pitch and 8 in field of view it found the view within 0.5 degrees and 1 degree of fov (score
0.99 from 0.55, 60 renders, 2 minutes). With the position also 1.1 m off it reached 0.94 but a wrong pose
(0.9 m away, 2 degrees and 7 degrees of fov off): position is not reliable from one photo at short range, so
fit the view only when the spot's position is trusted. The photo should have the render's aspect ratio.

## Gameplay cameras (`addons/aaa_camera`)

Priority-driven gameplay camera stack (no autoload, zero per-frame work when idle or disabled, multiple independent
instances supported):

- `camera_brain.gd` (`AaaCameraBrain`, extends `Node3D`): selects the highest-priority available rig (`AaaFollowRig`,
  `AaaOrbitRig`, or any custom `Node3D` implementing `is_rig_available`, `step_rig`, `get_camera_transform` and
  `get_pivot_position`; missing `priority` defaults to `0`) and drives a `Camera3D`. Defaults to `UpdateMode.PHYSICS`
  (safe under single- and multi-threaded 3D physics; `UpdateMode.IDLE` with `wall_avoid_enabled = true` requires
  single-threaded physics). Blends with quintic smootherstep (`C1`/`C2` endpoints) and inertial coasting on mid-blend
  interruptions or freed targets/rigs, so transitions have no jump in position or speed. Signals (`active_rig_changed`,
  `blend_started`, `blend_finished`) fire only after state updates finish, so listeners may safely register or
  unregister rigs during callbacks. Set `debug_draw = true` to draw pivot, desired boom, resolved boom and probe sphere
  wireframe via `ImmediateMesh` (zero nodes and zero work when false).
- `follow_rig.gd` (`AaaFollowRig`, extends `Node3D`): third-person follow rig with shoulder offset, horizontal
  look-ahead and an exact piecewise-linear critically damped spring so 30 fps and 144 fps track the same trajectory
  within millimetres. Rigs never run `_process`; only the brain steps active/blending rigs.
- `orbit_rig.gd` (`AaaOrbitRig`, extends `Node3D`): player-controlled orbit rig (`add_look_input`, `set_angles`,
  `add_zoom`) with pitch/distance clamping and exact critically damped pivot, angle and zoom tracking.
- `wall_avoid.gd` (`AaaCameraWallAvoid`, extends `RefCounted`): sweeps one reusable `SphereShape3D` per frame via
  non-allocating `PhysicsDirectSpaceState3D.cast_motion_into` (falling back to `cast_motion` on Godot 4.7), paired
  with a reusable zero-radius ray guard (`intersect_ray_into` / `intersect_ray`) so bodies overlapping the probe
  sphere at `pivot` still block the camera. Pull-in is immediate (`skin_width` clearance); exponential recovery
  applies only while recovering from an obstruction, so unobstructed cuts, blends and zoom-outs track `desired_pos`
  directly.
- `shake.gd` (`AaaCameraShake`, extends `RefCounted`): deterministic seeded trauma-based procedural shake with
  continuous time-indexed noise and quadratic distance falloff (`add_trauma_at_distance`). Setting
  `intensity_scale = 0.0` (or `brain.set_shake_intensity_scale(0.0)`) mutes shake to exact zero output with zero
  noise evaluation.
- Budget: 0.05 ms/frame CPU, 1 shape cast/frame, zero per-frame GDScript allocations. Headless check:
  `godot --headless --path game --script res://addons/aaa_camera/camera_check.gd` (`tests/test_gameplay_camera.py`).
  Thor headless verification (2026-12-30, custom Godot `ce658197e`, integrated code `b55ea37cc332`):
  8 tests passed, median/p95 0.009/0.014 ms across 2,000 frames, one shape cast per frame and
  zero steady memory growth. Across 1,000 synthetic corridors / 18,000 steps, no wall incursions
  or near clips. These timings do not establish rendered whole-frame performance.

## Loudness

`aaa loudness` (MCP `measure_loudness`) measures a mix with ITU-R BS.1770 (pyloudnorm): integrated LUFS, the
loudest 3 s window, and the sample peak. Any recorded playtest (`--record`) reports the same under
`recording.loudness`, measured from Movie Maker's `frame.wav` before the frames are removed. The defaults are
the console and PC reference for games (-24 LUFS within 2 LU, peaks at or under -1 dBFS; IESD/ASWG-R001); mobile
games aim near -18. `ok` is false for silence, a level outside the window, or a peak over the ceiling. The peak
is the sample peak, not an oversampled true peak, so a true-peak meter can read slightly higher.

## Asset validation

`aaa validate` (MCP `validate_assets`) checks a project, or some of its folders, without changing it:

| Kind | Severity | Found by |
|---|---|---|
| `missing_dependency` | error | Godot: a scene, resource or script refers to a file (or uid) that does not exist |
| `load_failed` | error | Godot: a file whose references all exist still fails to load (a script parse error, a corrupt resource) |
| `texture_too_large` | error | Python, image header: a side over `--max-texture` (default 4096) |
| `unreadable_image` | error | Python: an image Pillow cannot open (`.hdr`/`.exr` it cannot read are skipped) |
| `texture_not_block_aligned` | warning | Python: VRAM compressed (`compress/mode=2` in its `.import`) with a side not a multiple of 4 |
| `stale_import` | warning | Python: a `.import` file whose source is gone |
| `no_lods` | warning | Python: a mesh import (scene or OBJ) with LODs off (`meshes/generate_lods=false` for a scene, `generate_lods=false` for an OBJ mesh; meshes overriding it to Enable are named), or meshes whose `generate/lods` override is Disable (named). A `.glb` in which every mesh has a `_mid` and a `_far` version beside it brings its own and is not reported |
| `unused` | warning | Both: an imported file under the folders that no scene or resource anywhere in the project depends on (Godot's dependency lists, `.lmbake` included) and that no other file in the project names by its exact `res://` path or uid (any text: code in any language, data, `project.godot`, `.cfg`, other assets' `.import`; its own `.import` does not count). A folder set as a property in a `.tscn` or `.tres` counts as using the files directly in it. A `csv_translation` source is never flagged (`project.godot` lists the `.translation` files made from it). A warning, not an error: a script may build a path at run time, and a source the platform reads outside Godot (the impostor baker's model) is used without Godot knowing |
| `material_range` | warning | Python: a StandardMaterial3D or ORMMaterial3D (in a `.tres`, or a scene's sub-resource) that no real surface matches, one warning per file naming each material: lit albedo above 1; `metallic` between 0.05 and 0.95 without a metallic texture; a flat (untextured, not vertex-coloured) metal with linear albedo luminance under 0.3; a flat non-metal under 0.01 (charcoal is 0.02-0.04) or over 0.95 (snow is 0.8-0.9, so Godot's default white warns). Unshaded materials are skipped; transparent, refracting, emissive, detail-mapped and vertex-coloured ones are not judged on brightness; an ORMMaterial3D (its metal is in `orm_texture`) only on albedo above 1 |

Folders Godot ignores (hidden, `.gdignore`) are skipped. The Godot half is `aaa_platform/gdscripts/dependency_check.gd`,
which ships with the platform rather than the game, so it runs on any project. Errors come first in `issues`.

## Asset audit

`aaa audit` (MCP `audit_assets`, `src/aaa_platform/audit.py`) extends `aaa validate` to find what wastes disk space,
VRAM and frame time without launching Godot. It keeps an incremental per-file cache (keyed on `mtime_ns` and file
size under `artifacts/audit_cache/`, disabled with `--no-cache`) so a 10,000-file project runs cold in under 20 s
and warm in under 3 s.

| Kind | Meaning | Size / savings |
|---|---|---|
| `unused` | An asset that no scene, resource (including compressed `RSCC` binary `.res`/`.scn`), script, config or used `.gltf`/`.lmbake` references directly or transitively | Disk size and estimated VRAM saved by deleting it |
| `unsure` | Unreferenced asset matched by a computed path in a script (`%`, `+`, `.format`, `.path_join`, `DirAccess`, `Path.Combine`) — listed under `unsure`, never as `unused`, and excluded from guaranteed savings | File size reported under `unsure_bytes` |
| `duplicate` | Byte-identical file (or matching Git LFS SHA-256 OID) keeping one canonical copy (preferring a used copy) | Disk bytes saved by removing extra copies |
| `oversized_texture` | Texture (including `.hdr`/`.exr`) larger than it can show: exceeds import `process/size_limit`, `--max-texture` (default 4096), or every bounded UI (`TextureRect` with `expand_mode!=0`, `TextureButton` with `ignore_texture_size=true`, `NinePatchRect`), scaled `Sprite2D`, or 3D (`Decal`/`Sprite3D`/primitive `MeshInstance3D` at `--max-texels-per-meter`, default 2048 px/m, including ancestor scale) display size | Estimated disk and VRAM bytes saved by downscaling |
| `missing_mipmaps` | 2D texture (`importer="texture"`, >= 32 px) with `mipmaps/generate=false` | File size; fix enables mipmaps |
| `uncompressed_texture` | 2D texture (`importer="texture"`, >= 32 px) with `compress/mode` neither 2 (VRAM Compressed) nor 4 (Basis Universal) | File size and estimated VRAM bytes saved by switching to `compress/mode=2` |
| `no_lods` | Imported 3D mesh (`.glb`/`.gltf`/`.obj`) with LOD generation disabled (skipping `.glb` models with their own `_mid`/`_far` meshes) | Model file size; fix enables LODs |
| `too_many_materials` | Model (`.glb`/`.gltf`/`.obj`) or scene mesh node exceeding `--max-materials` (default 8) | File size; fix merges materials |
| `empty_process` | GDScript `_process` / `_physics_process` or C# `_Process` / `_PhysicsProcess` body that does nothing (`pass`, bare `return`, comments/docstrings only) | Script file size; fix removes the callback |

Every finding includes `size_bytes`, `savings_bytes`, `vram_savings_bytes`, `detail` and `fix`. Top-level
`disk_savings_bytes` and `vram_savings_bytes` deduplicate per file path so no file is double-counted, and
`elapsed_ms`, `cpu_ms` and `memory_bytes` report the audit's own cost. Pass `--strict` to exit 1 when any
actionable finding exists.

## Data tables (`addons/aaa_data`, `aaa data check|build`)

Typed game data authored in spreadsheets (CSV, RFC 4180 with UTF-8 BOM support) or JSON (`[{...}]` or `{"rows": [...]}`),
validated offline and compiled into one deterministic columnar binary (`*.aaatab`, magic `ATAB` v1) with a trailing SHA-256
checksum.

- **Manifest (`MANIFEST.json`)**: `{"tables": [{"name": "items", "source": "items.csv", "key": "id", "columns": [...]}]}`.
  Column types: `int` (signed 64-bit, optional `min`/`max`), `float` (finite IEEE-754 float64, optional `min`/`max`),
  `bool`, `string` (optional `min_length`/`max_length`), `enum` (`values: [...]`), and `ref` (`target: "<table_name>"`,
  pre-resolved to target row indices at build time). Keys are `string` or `int`.
  String cells must contain no NUL and must not start with U+FEFF. The reader would truncate the
  value or remove the first character. Validation reports the offending row and column before publishing.
- **Validation (`aaa data check MANIFEST.json`)**: reports every error with `file`, `table`, `row` (CSV header = 1,
  first data row = 2; JSON 1-based), `column`, `code` (`wrong_type`, `non_finite`, `out_of_range`, `missing_value`,
  `empty_key`, `duplicate_key`, `invalid_enum`, `missing_ref`, `missing_column`, `unknown_column`, `empty_file`), and
  `message`. `aaa data build` refuses to write or overwrite `--out` if any error exists.
- **Runtime (`addons/aaa_data/table_schema.gd` `AaaTableSchema`, `addons/aaa_data/table.gd` `AaaTable`)**: plain
  `RefCounted` classes with zero idle cost (no autoload, no `_process`, no per-frame allocation). String keys use a
  pre-built open-addressing 31-bit DJB2 hash index matching Godot's `String.hash() & 0x7FFFFFFF`; integer keys use
  sorted `PackedInt64Array.bsearch()`. Sibling tables in the same pack (`get_table(name)`, `resolve_ref(key, col)`)
  share storage without reference cycles (`WeakRef`).
- **Live reload**: `reload()` and `reload_if_changed()` check file size, mtime and the 32-byte SHA-256 trailer
  (catching same-second, same-size rebuilds), then verify the header, SHA-256, schema, bounds, float finiteness,
  and enum/ref index ranges into temporary stores before swapping `self` and all sibling handles atomically and
  emitting `reloaded(generation)`. Both Python and GDScript report the verified 32-byte trailer digest as `sha256`.
  Any failure keeps the previous table and generation intact and emits nothing; recursive reloads from inside a
  `reloaded` listener are refused as `reload_in_progress`.
- **Exports**: include `*.aaatab` in the export preset's non-resource filters.
- **Limits & check**: target 100,000 rows loaded in <= 100 ms and key lookup in <= 1 us (tests allow 2x for slower
  machines). Headless check:
  `godot --headless --path game --script res://addons/aaa_data/aaa_data_check.gd -- <work_dir>` (`tests/test_tables.py`).

## Climbers (`addons/aaa_foliage/vine.gd`)

`AaaVine` grows a climber over the scene's own faces. Give it `sources` (`AaaVine.source(at, heading, shoots, reach,
spread, loose)`: a crack, a broken pane, a wall's foot), a leaf atlas (`aaa leaf-atlas`) and a light direction, then call
`grow(root)` in the build step and save `growth` as a `.res`. Shoots hug the surface, turn inner corners, wrap round
edges and, with nothing to hold, hang under their own weight. Leaves keep off the wall, point down, turn to the light, and
yellow and brown by strand (`dying`). `leaf.gdshader` lets light through the blade; `contact.gdshader` darkens the wall
behind. Same seed over the same scene, same plant. `slices/pool/pool_vines.gd` is the worked example. Check:
`godot --headless --path game --script res://addons/aaa_foliage/vine_check.gd`.

## Ground cover (`addons/aaa_foliage`)

`ground_cover.gd` (`AaaGroundCover`, a Node3D with a `region` box) strews dead leaves and grows weeds and moss on the
real surfaces of a scene. A builder adds it last, sets its layers and calls `bake(root)`, which casts rays at the
scene's triangles (`AaaSurfaceProbe`): leaves drift against walls and under `leaf_sources`; weeds root in tile joints
and wall feet that get both light (`to_sun`, open sky) and water (crevices, rain through open roofs, `wet_points`);
moss spreads from damp shaded joints and up a wall's foot. `exclude` boxes stay bare and `weed_exclude` boxes keep
walk routes clear of plants. The result, an `AaaCoverData`, is saved by the builder and drawn as MultiMeshes in 3 m
chunks, so each chunk takes its own light from the bake's probes. Same `cover_seed`, same cover. Alpha-blended
surfaces count as glass (light passes, rain does not); nodes in the group `aaa_no_cover` are ignored.
`slices/pool/pool_ground_cover.gd` is the example. Check it headless:
`godot --headless --path game --script res://addons/aaa_foliage/ground_cover_check.gd`.
On few cores a render of a scene with many new shaders can hang after its first frame (seen on 4 cores with
llvmpipe); `threading/worker_pool/max_threads=16` in an untracked `game/override.cfg` got past it.

## Grown trees (`aaa grow-tree`, `treegrow.py`, `sprigs.py`)

For a species nobody has scanned. A JSON recipe (`sources/trees/*.json`) gives the trunk and its leaders, the crown's
envelope, how branches compete for light (space colonisation: Runions, Lane and Prusinkiewicz, "Modeling Trees with a Space
Colonization Algorithm", 2007), the sprigs, a Poly Haven bark scan and photographs of the species' own leaves with their
outlines in pixels. Girth follows the pipe rule; limbs swell into their forks and the trunk into its roots. Leaves are set
along twigs in an atlas of sprigs, their photographs' light evened out, and shaded by the bunch they sit in. The same recipe
and seed give the same bytes; another seed is another tree. Then:

    aaa grow-tree sources/trees/white_alder.json --out game/foliage/trees/white_alder.glb
    aaa import
    aaa impostor res://foliage/trees/white_alder.glb --out res://foliage/trees/white_alder_far --frames 8 --frame-size 256

`--shade-density` sets how fast light dies inside the far crown. A tree stand uses 4.5 without it, which
suits every tree here (within 12 % of the mesh's light with the sun in front or behind, but for the alder, 16 %, and the toyon, 25 %, over from behind).

In the new `.glb.import` set `meshes/light_baking=0`, `import_script/path=""` and `gltf/embedded_image_handling=2`, as the
other trees have: no lightmap coordinates for leaves, and no second copy of the textures. Knobs that matter most for a
crown's look: `crown.clumped` and `clump_radius` (billows and gaps), `sprigs.length`, `spacing` and `most` with `leaves.spacing` and `side_twigs` (grain and cost: a sprig whose leaves touch blurs into one big leaf from 20 m, so leave gaps a few leaves wide),
`sprigs.bends` (1: four triangles a sprig, right for sprigs under a metre; 2: eight, and the card droops in a curve; the
saving pays for more sprigs), `sprigs.round` and `bunch` (how much a bunch shades as one). Judge it against photographs of whole trees at 25 to 35 m:
in those of these species 1 to 14 % of the inside of the crown is open sky, mostly 5 to 12.

Every vertex carries how much of the sky the crown hides from it in the x of its second UVs (Beer's law through the sprigs
before it). `AaaTreeStand` darkens the sky's light and its mirror image by it (`crown_shade`, 1 by default), and `aaa
impostor` bakes it into the stand-in's leaf atlas (green), so the inside of a crown is dark near and far.

Slice: `slices/grove/` (`aaa build res://slices/grove/build_grove.gd`), the nine kinds in dry grass with 34 more behind,
nine views. Another `--seed` is another tree of the same species: grow two or three of a kind that fills a street.

## Tree stands (`addons/aaa_foliage/tree_stand.gd`)

`AaaTreeStand` scatters scanned trees or bushes (`models`, from `aaa foliage-reduce` or `aaa grow-tree`) over a rectangle, seeded and spaced.
Give it `far_models` (each model's impostor, from `aaa impostor`) and every tree hands over to its stand-in at `far_radii`
times its own bounding sphere. The handover is a per-pixel dissolve over 10 % of the distance either side
(`aaa_render/shaders/lod_dissolve.gdshaderinc`), on leaves and bark alike and in the shadow map too: Godot's own range fades multiply alpha, so
cut-out leaves vanish half way in one frame. `viewers` (a box, world space) says where cameras can be; stand-ins nobody
in it can see are not built. `slices/pool/pool_trees.gd` is the example. Placement check, headless:
`godot --headless --path game --script res://addons/aaa_foliage/tree_stand_check.gd`. Film of one handover, and the same
move with the mesh all the way (what the second film does not show is the handover's own):
`... tree_stand_check.gd -- swap <model.glb> <model_far.tscn> <dir> <radii> <sun yaw>`.
The ground shadow halfway through it, beside each version's own: `... tree_stand_check.gd -- shadow <model.glb> <model_far.tscn>`.

## Quality presets and plants (`addons/aaa_render/quality_presets.gd`)

`AaaQuality.apply("low" | "medium" | "high", viewport, environment)`. A node that scales its own cost joins the group
`AaaQuality.QUALITY_GROUP` and has `quality_changed()`, called after each apply; it reads its settings with
`AaaQuality.value(name)`. Before any apply, everything is as authored (HIGH).

| Setting | low | medium | high |
|---|---|---|---|
| `foliage_density`: share of vine leaves, litter, weeds and moss drawn (vine leaves grow a little to make up) | 0.45 | 0.75 | 1 |
| `foliage_distance`: times a tree stand's `far_radii` | 0.17 | 0.33 | 1 |
| `ground_cover_shadows`: 0 none, 1 plants, 2 dead leaves too | 0 | 1 | 2 |

`apply` also sets the project's MSAA setting at run time: Godot compiles pipelines ahead of time for that setting, not
for the viewport's, so a preset with another MSAA compiled every surface twice (on llvmpipe about 1 GB on LOW).

## Rubble (`addons/aaa_rubble`)

`rubble_field.gd` on a Node3D makes a heap from `fragment_count` fragments (up to millions) when the scene
loads: the elliptical pile (`footprint`, `peak_height`) is filled as a volume, every fragment buried deeper
than its own size is dropped, and the rest is drawn with MultiMesh per cell and size class.
Sizes follow a power law (`size_min`, `size_max`, `size_exponent`). Each piece is one of four kinds, mixed by
`kind_shares` (concrete, plaster, tile, brick): a fragment kit of convex pieces cut from a box by planes (three shapes a
kind; plaster and tile are flat with cuts spread round them, bricks keep their size and lose an end, concrete is a
lump). Pieces lie at rest on their broad side, turned at random and tilted with the heap's slope. `rubble_kit.gdshader`
shades each face by what it was (paint over plaster, glaze over biscuit, brick skin over clay, concrete paste), with
dust on up faces and buried pieces darker; colours are `paint_colors`, `glaze_colors`, `brick_color`, `concrete_color`.
The concrete lumps come from photogrammetry scans when `scan_scenes` names some (one model each, simplified to
`scan_triangles` at load, recoloured from `concrete_color` by `rubble_scan.gdshader`). `lumpiness` makes the heap an
irregular slump instead of a dome.

**Scanned pieces.** `piece_sets` takes sets of broken pieces modelled from CC0 scans, used instead of the cut boxes of their
kind: `res://addons/aaa_rubble/pieces/brick.tres` (whole, half and chipped bricks, mortared lumps of 3 to 12),
`stucco.tres` (cement stucco up to 0.9 m with its wire, and plaster on wood lath), `concrete.tres` (chips, chunks, slabs
up to 1.9 m, two with bent bars, and whole and broken block), `timber.tres` (splinters, broken studs, joists up to 2.4 m,
boards, plywood and a piece of framing), `rooftile.tres` (clay barrel and S tiles, whole, broken, chipped and a mortared
stack) and `shingle.tres` (composition shingles: scraps, strips, torn mats, and pieces of the deck up to 2.4 m on snapped
rafters, for the heap of a wood house). Timber, roof tile and shingles have no cut shape: give them the fifth, sixth and
eighth entries of `kind_shares` (the seventh is the litter's and stays 0), which count only with those sets. From code: `field.piece_sets = [load(...)]`,
before `prepare_offline_data()` where that is used. `litter.tres` is not rubble but what lies on it: handfuls of splinters,
crumbs and paper scraps, single sheets and rags. With it in `piece_sets` a heap gets `litter_density` handfuls a square meter
(20), laid on the highest thing under them, never over a gap, and thinning out on the floor round the heap; `cloth_colors`
colours the rags, and the `litter` count in the state is apart from the fragments. Not on a `soil` bank, where
`aaa_litter` does it. Pieces keep their real size: a brick is never scaled past 0.9 to 1.1,
block not at all, concrete from 0.75 to 1.4, timber from 0.7 to 1.25 in length only, and stucco slabs stretch to 2 times (about 1.8 m) without getting thicker.
`paint_colors` colours the stucco's painted face and 15% of the concrete's cast faces, `concrete_color` the rest of those and
`brick_color` and `roof_tile_color` the clay, `shingle_color` the granules; broken cement, mortar, wood and wire keep the scan's colour. The paint on concrete has flaked and faded
(`finish_wear` of the set's material, 0 for none). The heap's body becomes dust and grit (`pieces/fines_*.jpg`) in the
colour of the pieces that fills the hollows between them, and every piece is let down until it lies on it or on another
piece (`heap_fill.gd`; not on a `soil` bank). The threaded path has no such body, as before. Each piece holds three levels
of detail that the engine picks by distance per cell, so `triangles` in the state (all of them near) is far above what a
frame draws. All shapes of a set about as long are one draw a cell: the mesh only counts corners and
`rubble_piece.gdshader` looks them up in a texture, so another material on those multimeshes shows nothing. A 40 x 60 m field
of three sets takes 119 multimeshes. Large pieces, and medium ones within about 12 m, cast shadows from their far version.
A new set is a `rubble_piece_set.gd` resource: a scene with `<name>`, `<name>_mid` and `<name>_far` meshes, and a material of
that shader. The sets are made by `blender/rubble_brick.py`, `rubble_stucco.py`, `rubble_concrete.py`,
`rubble_timber.py`, `rubble_rooftile.py`, `rubble_litter.py` and `rubble_shingle.py`; sources are in
`pieces/SOURCES_*.md`. Godot 4.7.2 counts the triangles of a multimesh with levels of detail for one instance only, so
do not measure heaps by its primitive counter.
`piece_check.gd` checks them headless.

Every piece takes soil at its foot and a film of dirt (`rubble_common.gdshaderinc`:
`soil_color`, `soiling`, `dust`, `grime`), and pieces on the floor get a soft dark contact blot (`contact_min_size`).
Give `soil_color` and `concrete_color` as dry materials: `wetness` darkens them. Real ones reflect 22 to 34 % (dry soil), 7 to
14 % (dark wet soil), 20 to 30 % (rough concrete) and 10 to 15 % (red brick), as linear luminance ([Engineering Toolbox](https://www.engineeringtoolbox.com/light-material-reflecting-factor-d_1842.html)); `tests/test_debris_albedo.py` keeps ours there.
Thin litter: `rectangular` spreads it into the corners, and `soil` (a node with `cover_at`/`height_at`, such as
`addons/aaa_drift`) makes it lie in the banked soil at walls and corners, all but `open_share` of it.
`dust_bed` adds a decal of settled dust (`dust_color`, optional `dust_normal`/`dust_orm`) round the heap. The state
adds `kinds` (drawn per kind); `rubble_check.gd` also checks the kit (`kit_worst_closure`, `kit_unbroken`,
`kit_flat_min_aspect`) and litter on a soil bank (`litter_*`). Large pieces (`large_size` and up) cast
shadows; medium ones draw to `medium_range`, small ones (under `small_size`) to `small_range`, fading. Same
`seed`, same pile. Its state (`rubble.<node name>`: requested, drawn, hidden, per class, multimeshes, seconds,
and `fingerprint`, a hash of every instance buffer that two builds of one seed share) is in every run's state.
**Cost.** Pieces that others cover from every side are left out (`skip_covered`), scanned lumps get simpler shapes in the
smaller classes (`SCAN_DETAIL`), and from `far_range` (30 m) a heap is its `far_pieces` biggest pieces over its body,
about 15,000 triangles. The body is one simple mesh that lies under the pieces at every distance, so no light shows through. `stats.triangles` and `stats.far_triangles` give both. For streets full of heaps, lower
`far_range` first, then `fragment_count`. Debris is on render layers 18 and 19, so the dust bed's Decal stays off it.

**Wet or dry.** `wetness` (0 dry, the default, to 1 soaked) on a field and on `large_debris.gd` darkens the pieces, turns
their dust to mud and films their tops with water. It works on a copy of `material`, so a shared material stays as it
was. The soil has the same setting as a parameter of its material.

**Steel.** `metal_debris.gd` adds rebar torn out of the concrete, twisted angle sections and strips, and crumpled corrugated
sheet to the heap named by `heap` (put the node at the same transform), or to bare floor when it is empty. Set how many with
`rebar_bunches`, `section_count` and `sheet_count`, and keep it out of walls with `bounds`. It is one mesh and one draw
call plus shadows, five to eight thousand triangles for the default counts (about a sixth of that from `far_range` on), with no collision and not drawn past `draw_range`. Paint, zinc and
`rust` are parameters of `rubble_metal.gdshader`; it takes `wetness` like the rest.

**Concrete.** Close up (a pixel under about 6 mm), a break shows crushed stone and grit in its paste and a cast face
shows water stains and pinholes. It is worked out in the shader from the piece's `concrete_color`, with no textures, on
the scanned lumps and the cut pieces alike. Farther off that detail is skipped.

**Banks.** `banked` piles a field against a wall along the footprint's -Z edge, highest at the wall, `footprint.y` deep.
Turn the node so its -Z points at the wall. No piece reaches into the wall.

**Mirrors.** Small pieces are on render layer 18 (`CRUMB_LAYER`), the rest on 19. Leave 18 out of a mirror's `mirror_layers`
to skip them there.

**Draw calls.** Pieces are drawn in one multimesh per size class, kind, shape and cell: 36 for one cell. With `cell_size` 0
(the default) each of those 36 batches sizes its own cells: it is halved while it has more than `CELL_TRIANGLES` (8,000) or is wider
than `CELL_WIDEST` (24 m), never into cells under `CELL_NARROWEST` (4 m). A 12 x 8 m pile of 100,000 fragments is 74 multimeshes
instead of 496 with cells of 4 m, a scatter of 1,700 pieces over 24 x 10 m is 24. Wide cells add their extra reach to
`small_range` and `medium_range`, so no piece goes sooner than it did; crumbs at the far side stay a few meters longer.
A `cell_size` above 0 gives square cells of that size, centred on the node. Cells never change where the pieces lie.

**Distant planks, slabs and steel.** `large_debris.gd` and `metal_debris.gd` have a `far_range` (20 m; 0: never) like the heap's:
from there a timber is one plank between its mean ends, all slabs share one shape, bars have three sides, sections and
sheets lose their thickness and corrugations are zigzags, about a sixth of the triangles. The near version fades out over
the distant one. `stats.triangles` and `stats.far_triangles` give both.

**Timber and slabs.** `large_debris.gd` lays broken timbers (splintered or sawn ends) and slabs of tiled screed on the
heap named by `heap`: propped on the highest points under them, inside `bounds`. `solid` gives each a collision box (off by default: the heap is solid, and loose
planks snag a player walking over it). `timber_material` takes
`rubble_timber.gdshader` with a wood scan. State: `large_debris.<node name>`.

`AAA_RUBBLE_SCALE` (0 to 1, default 1) multiplies every pile's `fragment_count`, for slow machines. `rubble_check.gd` measures a pile headless:
`godot --headless --path game --script res://addons/aaa_rubble/rubble_check.gd -- 1000000 7`.
Fragments take light from the bake's probes, not the lightmap. Collision: a pile at least `collision_min_height`
(default 0.1 m) tall gets a `Collision` static body: a 10-ring, 32-segment triangle surface following the pile's
height, plus a convex hull (the fragment's own mesh) per large fragment lying loose outside it. Medium and small
pieces have none; thin litter stays walk-through. The body's footstep surface is `surface` (default `rubble`), and it
is left out of the Blender reference export. The state adds `collision_triangles` and `collision_hulls`.

## Loose cable and wire (`addons/aaa_rubble/loose_wire.gd`)

On a Node3D: electrical cable with perished black, grey and white jackets (`cable_count`, `cable_length`,
`cable_diameter`, `jacket_shares`; `stripped_share` of the ends show copper, from three cores when the cable is 6.5 mm or
thicker), tangles of thin rusty tie wire (`tangle_count`, `wire_*`, `tangle_radius`) and flexible metal conduit
(`conduit_*`). Set `heap` to a `rubble_field.gd` that shares its transform and comes before it in the tree, and cables come
out of the heap and lie over its pieces as drawn (`heap_top.gd` reads them back from its MultiMeshes); leave it empty for a
flat floor or street at Y = 0. `soil` names a soil bank (`addons/aaa_drift`, anywhere in the scene), and the strands lie on it
where it is higher; without it a bank buries them. `footprint`, `bounds`, `seed`, `wetness`, `material` and `stats` work as on the steel.

Cables keep the curl of their reel (`coil_radius`). Each strand is laid over the ones before it and over its own turns with
real height at the crossing, and comes down again over a length set by its stiffness (`wire_settle.gd`).

**Hanging.** `hang_from` takes points above the floor, one cable each, of a `hang_length`: long enough, it comes down in a
chain curve and lies on along the floor; too short, it dangles with its end curled. `spans` takes pairs of points with a
cable sagging between them, `span_slack` longer than straight. Set the counts to 0 for hanging cables alone.

**Cost.** One mesh, plus one for the soft dark under strands on flat ground (`contact` 0 leaves it out, 15 m range): two
draw calls. The defaults make 20,000 to 42,000 triangles; bends get points, straight runs do not. Cables have 8 sides, conduit
12, wire 5, copper strands 3. The shader (`rubble_wire.gdshader`) never draws a strand thinner than `min_pixels` (1.2):
it widens far ones, shades them flat and dissolves them when they would be 4 to 8 times too wide. At 720p and a 45 degree
lens that is about 5 to 11 m for 1.6 mm wire and 24 to 48 m for 8 mm cable, further at higher resolutions; `draw_range`
(35 m) ends them all. `shadows` off keeps lying strands out of the shadow passes. No collision. State: `loose_wire.<node name>`. Check it headless:
`godot --headless --path game --script res://addons/aaa_rubble/wire_check.gd -- 7`.

## Litter (`addons/aaa_litter`)

`litter_field.gd` on a Node3D lays litter over a floor, street or room when the scene loads: office sheets (flat, curled,
crumpled, torn, sodden), torn scraps, newspaper, corrugated cardboard (knocked-down cartons, torn pieces, cartons that caved
in standing open) and tied rubbish bags. `area` (centred on the node, nothing reaches past it), a count per kind
(`sheet_count`, `scrap_count`, `newspaper_count`, `card_count`, `box_count`, `bag_count`) and `density`, which multiplies
them all. Pieces gather in drifts and along `walls` (pairs of X, Z points; empty: the edges of `area`) within
`drift_width`, with bare floor between: `clustering` 0 is even, 1 all drifts. `exclude` boxes (AABB, node space, height
ignored) stay clear. `ground` names a rubble heap (`surface_at`) or a soil bank (`height_at`) that shares the node's
transform; without it the floor is flat at Y = 0. Each piece comes down until its underside touches the floor or what
already lies there, so pieces overlap without passing through each other; one that finds no place counts as `skipped`.

`wetness` (0 dry, 1 soaked) leaves more sheets sodden on the floor and darkens paper and card; `dirt`, `soil_color`,
`paper_colors`, `newspaper_color`, `card_colors` and `bag_colors` set the look (dark bag colours are black sacks, pale ones
clear film that shows what is in it). `solid_bags` gives each bag a convex hull; paper and card never collide. Same `seed`,
same litter. `flat_shadows` off spares sheets, newspapers and card in every shadow pass, for places with many shadowed lights.
State: `litter.<node name>` (pieces per kind, skipped, triangles, multimeshes, shapes, widest_gap,
fingerprint, seconds). Print is drawn in code and says nothing.
**Cost.** One MultiMesh per mesh variant whatever the counts (at most 32, and one for contact shade); the defaults are about
90,000 triangles, 13,800 a bag at full detail, so lower `bag_count` first. Not drawn past `draw_range`, scraps past a third of it. Large
pieces are on render layer 19 and scraps on 18, like the rubble.

Paper is folded by reflection (`litter_mesh.gd`), so creases are straight and no sheet stretches. The bags
(`bags/litter_bags.glb` with `litter_bag_normals.png`) are simulated film; make them again with
`python sources/make_litter_bags.py game/addons/aaa_litter/bags/litter_bags.glb`. Check a field headless:
`godot --headless --path game --script res://addons/aaa_litter/litter_check.gd -- 7` (`tests/test_litter.py`).

## Soil drifts (`addons/aaa_drift`)

`drift_bank.gd` on a Node3D banks soil, silt and dust up over a rectangle of floor (`size`, centred on the node) when the
scene loads: highest along the `walls` (pairs of X, Z points; `wall_weights` for curbs) and more in corners
(`corner_boost`), round heaps (`mounds`: X, Z, radius, height), skipping `holes`. `reach_min` to `reach_max`, `gaps`,
`patches` and `raggedness` shape the outline; `peak_height` is the soil's height at a wall (noise and corners take it up
to about 1.8 times that). The mesh is drawn twice: solid soil (`drift_soil.gdshader`) cut into grit at the rim, and a
see-through silt film past it (`drift_film.gdshader`). Clods and chips lie half sunk in it (`clods_per_m2`, `chips_per_m2`,
`chip_colors`), drawn up to `debris_range`. `material` is a ShaderMaterial of `drift_soil.gdshader` with two scans
(`grit_*`, `dry_*`; set `use_scans`); film and clods copy its settings; `wetness` soaks all three. The pool uses Poly Haven `brown_mud_rocks_01` and
`brown_mud_dry`.

Visual only: no collision and no shadow casting; light comes from the bake's probes. Same `seed`, same soil. To lay debris
on it: `height_at(x, z)` and `cover_at(x, z)` in the node's space (cover: 0 at the rim, 1 deep in the bank, below 0
outside), `height_at_global(position)` in the world. They work before the node is ready. State: `drift.<node name>`
(triangles, covered_m2, highest, clods, chips, fingerprint, seconds). `drift_check.gd` measures a bank headless:
`godot --headless --path game --script res://addons/aaa_drift/drift_check.gd -- 7`.

## Splines (`addons/aaa_spline`)

Procedural meshes, repeated props and ground-following curves along `Curve3D` paths (G26, G6), with zero per-frame work
when idle (`_process` is enabled only while a `WorkerThreadPool` build is in flight).

- `AaaSplineMesh` (`spline_mesh.gd`, `@tool`, `Node3D`): bends `source_mesh` along `curve` (or parent `Path3D.curve` when
  null) with optional `start_cap_mesh`, `end_cap_mesh`, `join_mesh`, parabolic cable `sag_height` / `sag_span_length`,
  and per-span `ConcavePolygonShape3D` collision (`generate_collision`). Uses double-reflection Rotation Minimizing Frames
  (Wang et al., 2008) with closed-loop twist distribution (`FrameMode.RMF`) so vertical and 3D loops never flip and close
  within 1 mm, plus `FrameMode.WORLD_UP` for level roads and kerbs on hills. Splits geometry into stable ~100 m spans
  (`span_length`) with one `MeshInstance3D` per span and one `ArrayMesh` surface per unique material (one draw call per
  material and 100 m span); editing one control point hashes each span's frames and rebuilds only the changed span(s).
  `rebuild_async()` runs all curve evaluation, frame transport, vertex bending and collision extraction off the main thread
  in a self-contained `RefCounted` job with generation checks and clean cancellation on `_exit_tree` / `PREDELETE`.
  `debug_view = true` draws a static line overlay (centerline and RMF right/up ticks) rebuilt only on demand.
- `AaaSplineScatter` (`spline_scatter.gd`, `@tool`, `Node3D`): scatters `meshes` (posts, lamps, bollards) along a `Curve3D`
  in the same 100 m spans, producing at most one `MultiMeshInstance3D` draw call per mesh and span. Supports lateral/vertical
  offsets, `both_sides`, `face_inward`, `align_to_slope`, weighted mesh picks and SplitMix64 seeded yaw/scale/offset jitter,
  with off-thread evaluation and partial-span rebuilds.
- `AaaGroundFollow` (`ground_follow.gd`, `@tool`, `Node3D`): projects a `Curve3D` (and optionally its Bézier handles onto
  the ground tangent plane) via `snap_to_physics`, `snap_to_callable`, `conform_to_physics` or `conform_to_callable`,
  automatically excluding collision bodies owned by sibling/child `AaaSplineMesh` nodes.
- Editor plugin (`plugin.cfg`, `plugin.gd`): watches selected `Path3D` curves via `Curve3D.changed` (coalesced per frame,
  no polling) and rebuilds dependent `AaaSplineMesh` and `AaaSplineScatter` spans as points move; adds "Rebuild Spline" and
  "Snap to Ground" buttons to the 3D viewport toolbar.
- Budget and headless check: target 1 km of fence in 50 ms off the main thread (one 2020 desktop core), one draw call per
  material and 100 m span, < 1 mm join gap, < 1 cm collision error. Run headless:
  `godot --headless --path game --script res://addons/aaa_spline/spline_check.gd` (`tests/test_spline.py`), or pass
  `-- --render <out.png>` under a renderer to capture the road, kerb, fence and sagging cable proof view over a hill.

## Procedural placement (`addons/aaa_pcg`)

`AaaPcgGraph` (`addons/aaa_pcg/pcg_graph.gd`) is a Resource holding typed `AaaPcgNode` Resources wired by `node_name`,
with no editor UI yet. Sources (`AaaPcgGridSource`, `AaaPcgPoissonSource`, `AaaPcgCurveSource`, `AaaPcgFootprintSource`: along the walls, in the
corners or beside the entrances of building outlines, never inside a neighbour) generate points on
any `AaaPcgGround` (`flat`, `from_callable`, `from_physics`); filters (`AaaPcgSlopeFilter`, `AaaPcgHeightFilter`,
`AaaPcgNoiseFilter`, `AaaPcgPolygonFilter`, `AaaPcgDistanceFilter` to paths or another node's points,
`AaaPcgDensityFilter`), `AaaPcgTransform` (align to normal, yaw, scale range, offset), `AaaPcgMerge` and
`AaaPcgSelfPrune` (footprint radius with priority) shape the streams; `AaaPcgMultiMeshOutput` (weighted mesh choice)
and `AaaPcgSceneOutput` spawn the results. Cycles, missing inputs, wrong port or node types and bad parameters report
clear errors naming the node.

Every random draw hashes `(graph_seed, node_name, point_id, channel)` via 64-bit SplitMix64 (`pcg_hash.gd`), never
call order, so adding an unrelated node leaves other nodes untouched. Evaluating a region cell by cell
(`evaluate_cells` with `tile_region` for exact float32 boundaries kilometres from the origin) yields the exact same
points and canonical SHA-256 as evaluating it whole, borders included (Poisson disk uses a 3x3 phase-group grid with
exact light-cone halos; self-pruning runs Parallel Priority MIS over a certified halo and sets `Result.inexact` /
`inexact_nodes` with a single `push_warning` if an adversarial chain ever exhausts its round budget). `AaaPcgEdits`
(`removed`, `moved`, `added` keyed by stable id) applies after evaluation so manual edits survive parameter changes
and cross-cell moves appear once in their destination cell.

`AaaPcgSource.create(graph, cell_size, ground, edits)` (`pcg_source.gd`) dresses the world round a moving player: set it
as the `source` of an `AaaWorldStreamer`, whose worker threads then evaluate each tile's cell and whose frame budget the
nodes enter under. A tile's root has the evaluated `Result` as metadata `pcg_result` (the point ids for `AaaPcgEdits`);
`set_edits` counts for tiles made afterwards, so follow it with the streamer's `remake(cells)` (for a moved point, the cell
it left and the one it went to). The graph and what the ground's callable reads must not change while it
streams, and a physics ground is refused. Check headless with `res://addons/aaa_pcg/pcg_source_check.gd`.

Check the graph headless:
`godot --headless --path game --script res://addons/aaa_pcg/pcg_check.gd`; rendered 60 m street before/after:
`godot --path game --script res://addons/aaa_pcg/pcg_street_check.gd -- <out dir>`. Test: `tests/test_pcg.py`
(set `AAA_KEEP_PICTURES` to copy `before.png` and `after.png`).

## Destruction (`addons/aaa_destruction`)

`voronoi_fracture.gd` (`AaaVoronoiFracture`) is a pure static Voronoi fracture module: `fracture(solid, seeds, rng_seed,
cluster, relief, parallel)` clips a convex solid (box `Vector3` in meters, outward `Array[Plane]`, or closed convex
`Mesh`) by neighbouring bisector planes and returns closed convex chunks with vertices, triangles, outward normals, UVs,
volume (m^3) and centre of mass (m). Outer faces stay on surface 0 with meter UVs continuous with the unbroken face; cut
faces go to surface 1 (inner material). Passing `cluster` (`point`, `radius`, `share`) clusters smaller chunks near an
impact point and larger slabs farther away. Passing `relief` (`amplitude`, `step`) subdivides and displaces interior cut
faces with a deterministic 3D noise field that is identical on both sides of every cut and zero on the solid's outer
edges (so neighbours fit without gaps before breaking), while keeping `hull_points` as the simple convex hull for
collision. When `parallel` is true (default) and called from the main thread, per-chunk clipping and relief run over
`WorkerThreadPool.add_group_task` into pre-sized slots (falling back serially inside pool tasks so concurrent prepares
never deadlock), producing byte-identical geometry to a single-threaded run (`chunks_digest`).

`fracture_body.gd` (`AaaFractureBody`, a `Node3D`) shows the unbroken box as one `StaticBody3D`. By default
(`prepare_on_ready = false`), untouched walls hold no pieces until the first `break_at(point, impulse)`, which spreads
Voronoi fracture and cut relief over `WorkerThreadPool.add_group_task`, shows an immediate crack decal and dust puff,
and spreads chunk mesh, `RigidBody3D` and `ConvexPolygonShape3D` building across frames (`build_chunks_per_frame`,
`build_budget_ms`). Set `prepare_on_ready = true` for walls that must break on the exact frame of `break_at()`. Call
`await AaaFractureBody.prewarm(parent = null)` during scene loading to build shared textures, fragment meshes and
materials and render each concrete, decal, rubble MultiMesh and `GPUParticles3D` pipeline once in a 16x16 `SubViewport`
(freeing everything it adds), so the first break costs the same as later breaks.

Cut faces default to the rubble kit's concrete shader (`fracture_concrete.gdshader` on
`addons/aaa_rubble/rubble_common.gdshaderinc`) with chipped edges and exposed aggregate; `fracture_fx.gd` emits a light
concrete dust and crumb burst (`GPUParticles3D`, off headless) when loose chunks break, lighter dust puffs where big
pieces land, and prepares wall-foot small concrete rubble from `aaa_rubble` off the main thread before applying its
MultiMeshes, dust bed and collision across frames. Fallen pieces rest on any `RubbleField` heap via `surface_at` and
freeze static after `settle_time` seconds of stillness. Global caps bound both loose (`max_live_bodies`, default 256)
and settled (`max_settled_bodies` / exported `settled_body_cap`, default 512, 0 unbounded) chunks across all walls,
retiring the oldest first; retiring a chunk (by small-piece expiry or either cap) transitively wakes any settled pieces
resting on or stacked above it so nothing stays frozen in mid-air. Chunks farther than `hold_radius` stay fixed until
hit directly or until nothing holds them up (below), and never count against either cap; pieces smaller than `small_piece_size` expire after
`small_piece_lifetime` seconds; reparenting preserves chunk tracking. Emits `broken(point, chunk_count)` for sound and
VFX hooks.

**What falls without being hit** (`support_graph.gd`, `AaaSupportGraph`: no nodes, usable on a worker thread). Pieces
that share a cut face are linked. Supports are the pieces that touch a static body (within 8 cm, or sunk into it) and
those on `anchor_sides` or in `anchor_boxes`. After every hit:

- A held piece with no way to a support falls, with all the others in the same step.
- Each piece passes its weight and what it carries to the pieces nearer a support. A link holds its shared area times
  `link_strength` (80,000 N/m^2) in shear or pull, and up to 20 times that when one piece sits on the other. A piece with
  more to carry cracks loose, unless the pieces beside and above it, up to 3 links away, can help. That may bring down
  more, one round every `crack_interval`. The strength is far below real concrete's on purpose: a wall end sticking out
  about 4 m holds and 6 m does not. Turning moments, and rubble landing on held pieces, are not counted.
- `collapsed(point, count)` is sent when pieces come down this way, `broken` only for hits. Falling pieces slide a little
  out of line (`fall_shake`) or a wall would sink straight down and stand there as loose blocks. Each falls as its own
  body, not joined into larger lumps.

`needs_support = false` keeps the old way: held pieces hang until hit.

**Several walls** (`structure.gd`, `AaaStructure`): put walls and slabs under one, sides touching within `joint_gap`, and
they hold each other up. Knock out the ground wall and the one above falls. A whole wall counts as one piece; when it
loses `open_share` (15%) of what held it, it is cut into held pieces so only the part over the gap comes down, and when
nothing holds it, it is cut and dropped (after the cutting time below). Walls of one structure must lie flat against
each other, not overlap. Without a structure, other breakable walls count as fixed ground. `collapsed` on the structure
repeats that of its walls. A wall nothing held before the first hit is left alone until it is hit itself.

The first hit adds the structure's walls to the graph, 16 in each physics tick (`WALLS_PER_TICK`), so nothing unsupported
comes down until they are all in: 0.1 s with 96 walls, a third of a second with 294. Hits that land and walls that are
freed meanwhile count as soon as the last wall is in.

Nothing is built and nothing runs until a hit: untouched walls no longer process at all, and broken ones stop when their
pieces are at rest. The same seed and hits bring down the same pieces.

```gdscript
var building := AaaStructure.new()
for wall in [ground_wall, slab, upper_wall]:   # AaaFractureBody each, with hold_radius set
    building.add_child(wall)
add_child(building)
building.collapsed.connect(func(point, count): rumble(point, count))
ground_wall.break_at(hit_point, 900.0)
```

Measured headless on a shared Xeon at 2.3 GHz, three runs, medians: links of 200 pieces worked out in 1.1 ms on a worker
thread; on the main thread 0.9 ms once to find the ground and join the wall and 0.8 ms for its first solve, then 0.14 ms
after a hit (0.34 ms at the 90th percentile). In a 5,000-piece building a hit takes 1.4 ms (4.6 ms at the 90th
percentile, 5.8 ms at worst); solving all of it at once would take 23 ms. Letting 200 pieces go takes 1.7 ms. The graph
is 142 bytes a piece, and each cut wall keeps 820 bytes a piece of links and outlines.

The most expensive physics tick of a structure after the first hit on it (`tick_ms`, the structure's own work on the main
thread), at worst in 24 runs: 3.7 ms with 96 walls, 3.5 ms with 294. All walls in one tick, each compared with all the
others, took 18 ms and 71 ms on the same machine.

Check (`tests/test_support_graph.py`):
`godot --headless --path game --script res://addons/aaa_destruction/support_check.gd`.

**Measured timing** (4 x 3 x 0.3 m concrete wall, all defaults on — relief, dust, crumbs, foot rubble, lazy thread —
Godot 4.7.2-stable Forward+ with Jolt Physics on Ubuntu 24.04.5 LTS, AMD Ryzen 9 9950X3D 16-core / 32-thread; rendered
runs at 1280x720 with sky, directional shadows and textured floor on llvmpipe software Vulkan 1.4.318):

- Cutting (headless): 40 pieces flat ~3.9 ms / with relief ~38.0 ms; 120 pieces flat ~18.1 ms / with relief ~78.3 ms.
- Headless break (4 s window, ~6.9 ms idle frame): 40 pieces appear in ~76-83 ms, worst frames <= 10.7 ms; 120 pieces
  appear in ~159-160 ms, worst frames <= 11.2 ms.
- Rendered break on llvmpipe after `prewarm()` (~1.19 s once at load): first and later breaks match (~213-217 ms to
  40 pieces, worst frames ~76-82 ms over a ~48-57 ms software-rasterised median; ~388-394 ms to 120 pieces, worst
  frames ~93-110 ms over a ~56-58 ms median).
- Rendered on that processor's small built-in GPU (RADV Raphael/Mendocino, 1280x720, ~9-11 ms median) after `prewarm()`:
  40 pieces in ~96-100 ms, 120 in ~195 ms; worst frame of the first break 20 ms, of later ones 18-22 ms, but for one
  138 ms frame in one of four runs that was not explained. The machine was busy with other work.

**Determinism and networking.** Only the cut is the same on every machine (same seed, same pieces); the rigid-body
physics after it is not. For co-op, the server must own the pieces, or they are for show only.

Check headless and rendered (`tests/test_fracture.py`):
`godot --headless --path game --script res://addons/aaa_destruction/fracture_check.gd` and
`godot --path game --script res://addons/aaa_destruction/fracture_render_check.gd -- <out dir>`.

## Vehicles (`addons/aaa_vehicle`)

Raycast 4-wheel vehicles on Jolt Physics, with zero per-frame cost when unused or asleep (no autoload, no `_physics_process`).

- `AaaVehicleSetup` (`vehicle_setup.gd`, `Resource`): shared read-only vehicle specification (mass, wheelbase, track width,
  centre-of-mass height, suspension frequency and damping ratio, per-axle anti-roll stiffness, Pacejka longitudinal and
  lateral tyre parameters, engine torque curve, gear ratios, final drive, drive bias, ABS/brake force, aero drag, rolling
  resistance, hill-hold, and sleep thresholds). Analytical helpers (`predicted_zero_to_100_s`,
  `predicted_braking_distance_m`, `predicted_turning_circle_m`, `performance_figures`) compute independent performance
  targets directly from the physical parameters.
- `AaaVehicle` (`vehicle.gd`, `RigidBody3D`): runs inside `_integrate_forces`, which Jolt skips completely once the body
  sleeps (0 ms/step asleep). Uses 4 disabled child `RayCast3D` nodes (`force_raycast_update()`, stack `RayResult`, zero
  `Dictionary` allocations) and fixed 4-wheel buffers (no per-step heap allocations while driving). Uses critically
  damped contact-patch stick anchors for hill-hold/parking (zero creep on a 10-degree slope even while awake), Ackermann
  steering, Kamm's-circle combined slip, timestep-clamped spring/damper stability across 30–144 Hz, and optional lazy
  `debug_draw` (suspension struts, contact patches, normal/longitudinal/lateral force vectors, velocity; disabled
  automatically while asleep). Signals: `gear_changed(gear)`, `sleep_changed(asleep)`. Call
  `set_controls(throttle, brake, steer, handbrake, reverse)` and read `get_telemetry()` for speed, slip, and suspension
  plots.
- Headless check: `godot --headless --path game --script res://addons/aaa_vehicle/vehicle_check.gd` (`tests/test_vehicle.py`,
  prints `BUILD VEHICLE {json}`). Budgets: 0.05 ms/step driving, 0 ms asleep, 40 driving in 2.0 ms (tests allow 2x for
  slower CI cores). Thor headless verification (2026-12-30, custom Godot `ce658197e`, integrated code
  `28d7c1475862`): 8 tests passed; single median/p95 0.030/0.056 ms and 40-vehicle median/p95
  0.534/0.895 ms, no asleep integration, 0–100 km/h in 5.32 s and approximately 37.17 m to stop
  from 100.18 km/h. The nominal 0.05 ms single-car median target passed; p95 was slightly above it.
  These timings are integration CPU time, not whole-frame GPU results.

## Wear volumes

`aaa wear res://slices/pool/pool.tscn` (MCP `bake_wear`) bakes where wear goes from the scene's own shape, so
dirt, water and rust follow the geometry instead of noise. `gdscripts/wear_dump.gd` writes every visible mesh
triangle in world space with its class (solid; see-through: alpha-blended or alpha-scissor materials; metal:
`metallic` 0.5 or more, or the material's `aaa_wear_class` meta set to `"metal"`), and the box from the scene's first
`AaaWearVolume` (`addons/aaa_render/wear_volume.gd`: centre, `size`, `voxel_size`). `wear.py` lays the surface area
on the voxel grid (two passes: surfaces sealed inside geometry, such as the end caps where wall modules butt,
are dropped because they face no open air), then writes four fields as RGBA8:

| Channel | Field | How |
|---|---|---|
| R | surfaces nearby / 4 | Gaussian-weighted surface area (sigma 0.15 m), normalized so a flat wall reads 1 at 0.15 m: inside corner ~1.7, three-way ~2.1, outside edge < 0.85 |
| G | run-off | sky share x 2.5 at each near-surface voxel, carried downward along surfaces (never through solids), 1/e after 3 m |
| B | rust run-off | metal surface nearby, carried straight down (also through air, so it drips onto floors), 1/e after 1.6 m |
| A | sky exposure | share of 17 upward rays (vertical, rings at 35 and 60 degrees) that leave the box without crossing a solid; see-through and thin metal (frames, mullions) do not block |

Output: `<prefix>.png` (Y slices in a grid, no side over 4096 px; in a slice rows are Z, columns X), `<prefix>.png.import` (Godot's 3D texture importer,
lossless; an existing one keeps its uid) and `<prefix>.json` (box, voxel, triangle counts, means). The bake is
deterministic. The pool's (29 x 12.6 x 12.8 m at 0.1 m, 4.7 M voxels, 545 k triangles) takes about 15 s.

Shaders opt in with `#include "res://addons/aaa_render/shaders/wear.gdshaderinc"`, then
`Wear w = wear_at(world_pos, world_normal)` and `wear_apply(w, world_pos, world_normal, porosity, albedo,
roughness)`; or read `w.crevice`, `w.edge`, `w.runoff`, `w.rust`, `w.sky` themselves (the pool's tile shader drops
tiles where water runs, the metal shader rusts there). Per-material dials: `wear_grime`, `wear_runoff`, `wear_rust`
and the three colours. The node finds every ShaderMaterial under its parent that declares `wear_volume` and sets
the box and texture on it; `strength` 0 (or no texture) leaves every surface as it was. Re-run `aaa wear` after
moving geometry, as with a lightmap.

## Wetness maps

`aaa wetness res://SCENE [--out res://PREFIX]` (MCP `bake_wetness`) solves where rain water stands on a scene's level
floors, so puddles sit in real low spots. Each `AaaWetnessMap` node (`addons/aaa_water/wetness_map.gd`) is one floor
area centred on the node, its origin on the floor plane, not rotated; a scene may hold several (a deck, a basin
floor). `wear_dump.gd` (shared with `aaa wear`) gives the triangles, then `wetness.py`:

1. **Floor**: near-level surfaces within 0.15 m of the plane, plus seeded settlement (`settlement_mm`, about peak to
   peak; `settlement_scale_m`, the longest wavelength) and `fall` (meters of drop per meter along X and Z). Solid
   geometry crossing 5 cm above the plane is wall; where there is no floor (a pool's edge) water runs off.
2. **Rain**: the sky each cell sees through roof openings and windows, plus a small base.
3. **Water**: every cell drains to its depression; each fills, then spills over its lowest saddle into the next one or
   off an open edge. Volume is conserved. `rainfall` 1 brings as much water as all low spots hold. Floor enclosed by
   walls on all sides gets an outlet at its median height, so it never floods.

| Channel | Field |
|---|---|
| R | fine clearance: water level minus floor height, -8..+8 mm as 0..1 |
| G | coarse clearance: the same, -40..+120 mm as 0..1 |
| B | soak: rain and splash, standing water or not |
| A | silt: where water stands deepest, and along walls and obstacles |

Clearance is positive under water and at most 0 on dry floor, where it follows the nearest puddle's level and falls off
with distance. Columns are world X, rows world Z. Output per node: `<prefix>_<node_name>.png` and its `.import`
(lossless, mipmaps, linear; an existing one is kept), and one `<prefix>.json` with settings and statistics. Default
prefix: the scene's path + `_wetness`. Assign the PNG to the node's `map`. MultiMesh scatter (rubble, litter) and nodes in
`aaa_no_wear` or `aaa_no_reference` are left out, as in the wear bake.

The node sets `wetness_map`, `wetness_origin` (min corner x, floor y, min corner z), `wetness_extent` (X, Z meters) and
`wetness_strength` (0 with no map) on its `materials`; a material belongs to one map, a second claimant reports an
error. `clearance_at(world)` reads the map on the CPU (meters; `OUTSIDE`, -1000, beyond the area) to place floating
debris. Re-run `aaa wetness` after moving geometry or changing the node's bake settings.


To draw it, a shader includes `res://addons/aaa_water/shaders/wetness.gdshaderinc` and makes three calls after its dry
surface is done: `wet_at(world_pos, normal, relief)`, `wet_apply(...)` and `wet_shade(...)` (`surface_tile.gdshader` is
the example). `relief` is the surface's height off its face in meters, so water fills joints, chips and holes first.
Dials per material: `wet_mud`, `wet_silt`, `wet_dust_film`, `wet_absorption`, `wet_drips`. An `AaaPlanarReflection` that
names the material gives sharp reflections. `AaaFloatingDebris` puts dead leaves on the water of a map.

## Deeper water

`AaaWaterSurface` (`addons/aaa_water/water_surface.gd`) is a level rectangle of still or slow water: pools, tanks,
flooded rooms, ponds. Place it at the surface over any opaque geometry and pick a `preset` (clear, green, muddy), or set
`absorption` and `scattering` per metre. For caustics, set `sun` and list the submerged materials in
`caustic_receivers`; their shaders include `res://addons/aaa_water/shaders/caustics.gdshaderinc`, which says how. Puddles
a few millimetres deep are the wetness maps above, not this. `slices/water_test` is the example scene, and
`tests/test_water.py` measures the shader against its formulas. It reads the depth buffer, so capture on llvmpipe with
quality low or high: 2x MSAA there leaves the depth texture empty.

## Worn tile

`aaa tile-wear res://materials/tiles/worn --seed 7` (MCP `make_tile_wear`) makes what a worn ceramic tile material
needs. Any spatial shader can use it: include `res://addons/aaa_render/shaders/tile_surface.gdshaderinc`, set the
three textures, and call `tile_surface(world_pos, world_normal, to_eye)`. It returns a dry surface: albedo,
roughness, world normal, `relief` (meters below the tile face) and `porosity` (0 glaze, 1 mortar), the last two for
whatever wets it. The pool's `surface_tile.gdshader` is the example.

| Image | Channels |
|---|---|
| `<prefix>_shape.png`, 64-layer array | RG slope (signed square root, 128 level), B height (0.96 glazed face, 0 bottom of the 9 mm bed), A glaze left |
| `<prefix>_look.png`, 64-layer array | R cracks and crazing, G glaze tone, B ceramic (0 = bed), A roughness |
| `<prefix>_grime.png`, tileable, about 4 m | R flaking dirt film, G run-off streaks, B settlement cracks, A pitting |

Layers 0-19 are sound tiles, 20-31 chipped, 32-43 cracked, 44-55 broken, 56-63 the mortar bed. The shader picks a
state per tile from a wear level that is smooth over several tiles, so holes are patches ringed by broken tiles. The
scene's wear volume raises the level (run-off, corners, edges), and so does the old waterline (`waterline`). Dirt film,
streaks, rust and lime follow the same volume. Joints and tiles smaller than a pixel fade to their average instead
of a moire; near the camera a second lookup along the view ray gives holes their depth.

Dials: `tile_damage` (0 = every tile whole), `grime`, `tile_streaks`, `tile_settlement`, `tile_soil` with a scanned
ground, `tile_tilt`, `tile_offset`, `grout_width`, and the colours. Without the textures the tiles are whole and plain.
`addons/aaa_render/tile_check.gd` renders the test wall `tests/test_tilewear.py` measures. The wear volume's `wear_runoff_color` and `wear_rust_color` tint the
streaks; the film uses `grime_color`, not `wear_grime_color`.

## Scanned materials

`aaa scan-material raw_diff.png res://materials/brick/brick --normal raw_nor.png --height raw_disp.png --source "https://..." --author "Name" --licence "CC0 1.0"` (MCP `scan_material`) turns a photo-scanned material into de-lit, range-checked, seamlessly tiled textures plus a provenance sidecar (`<out>.json`). All inputs must have the same dimensions (16-bit grayscale inputs are scaled by 65535 and 16-bit height/roughness maps stay 16-bit on output). Roughness is passed through the same tile cut only when `--roughness` is given and is never invented from albedo.

1. **De-lighting (linear light, log luminance).** Albedo is decoded from sRGB to linear light before removing shading and mean linear reflectance is preserved:
   - *Directional* (when `--normal` is given): fits six non-isotropic second-order spherical-harmonic modes (`n_x`, `n_y`, `n_x n_y`, `n_y (n_z - z0)`, `n_x (n_z - z0)`, `n_x^2 - n_y^2`) over surface normals by Tukey biweight IRLS (high-passing both luminance and basis identically when local relief is present, and masking deep recessed cavities when `--height` is given so the fit runs on open faces). Radially symmetric steepness terms (`n_z`, `3 n_z^2 - 1`) are excluded because they confound isotropic rough/smooth albedo with overhead light. Beyond 4-quadrant leave-one-out CV, quadrant light-direction consistency and 1st-order dipole dominance, five physics separability checks gate the correction: a Lambertian dipole slope bound, opposite-slope normal support (rejecting one-sided overlapping patterns such as roof tiles or shingles), matched-bin odd-vs-even symmetry (opposite slopes must move in opposite directions rather than both darkening like recessed joints), neutral-light chromaticity invariance (rejecting moss, rust or dirt whose hue tracks slope), and height-class vs direction stratification (comparing pixels at the same normal across local height classes so pattern-by-height contrast is not mistaken for directional light).
   - *Cavity occlusion* (when `--height` is given): estimates horizon-based ambient occlusion over eight compass directions (inferring relief scale from the normal map when present), regresses how much occlusion is baked into the photo, and undoes a clamped share (at most 75 %, capped at 2x lift per pixel). Gated by 4-quadrant CV, physical ambient-occlusion slope bounds (rejecting unphysically steep black joints and outlier cracks), neutral chromaticity invariance (rejecting coloured dirt, moss or mortar in recessed joints) and horizon-cavity specificity after controlling for raw elevation.
   - *Low-frequency* (always): fits a smooth degree-2 2D Legendre shading field (`u`, `v`, `u^2`, `uv`, `v^2`) to multi-lag pairwise differences of log luminance on a coarse 20x20 macro grid (averaging out fine repeating brick/tile/grain contrast while masking 1- and 2-cell luminance and chromaticity borders to zero weight), gated by 4-quadrant CV, positive extrapolation in at least 3 of 4 quadrants, and chromaticity invariance across the active smooth pairs.
2. **When light cannot be separated from the surface pattern.** Leaving light in is a smaller fault than corrupting a clean scan. Whenever a component shows candidate shading that fails its physics separability checks, that component is left completely unchanged (`0` correction) and recorded in `delight.notes` (`"directional light not separable, left as it is"`, `"cavity occlusion not separable, left as it is"`, or `"low-frequency light not separable, left as it is"`) alongside its `*_status` (`"applied"`, `"none_detected"`, `"not_separable"`, or `"not_provided"`).
   - *How real colour variation survives:* isotropic rough-vs-smooth albedo contrast is excluded from SH; one-sided overlapping geometry fails opposite-slope support and dipole bounds; dark recessed joints fail odd-vs-even symmetry and AO slope bounds; moss, rust, dirt and mortar shift chromaticity alongside the candidate shading and are rejected; hard borders between two materials are masked to zero weight in low-frequency pairwise differences so the reflectance ratio across the border is preserved.
   - *Where it cannot tell them apart:* a very broad, smooth, achromatic albedo fade at lens-vignette scale (no edge and no hue shift); a repeating pattern whose colour tracks its slope in the same way everywhere (left unchanged and noted as not separable); hard-edged cast shadows; and coloured directional light tinting shaded facets.
   - *Clean-scan check:* measured across eight Poly Haven CC0 scans (`painted_plaster_wall`, `concrete_wall_003`, `brown_mud_rocks_01`, `roof_tiles_14`, `brick_wall_005`, `cobblestone_floor_08`, `wood_planks_grey`, and `rock_wall_08`) with every available map combination (`albedo` alone, `+normal`, `+height`, `+normal+height`, both full-frame and cropped): clean change is `0.00%` linear RMS (`0.0%` of pixels moved > 10 %), and relighting with a known sun and vignette improves every map combination on all eight scans (`+8.5%` to `+92.8%` error removed, never worse than the lit input). Downscaled 256 px copies of `roof_tiles_14`, `cobblestone_floor_08`, and `wood_planks_grey` live under `aaa/tests/data/scans/` (with `SOURCES.md`) for automated regression tests. Blind check on seven more Poly Haven scans that were not used while tuning (`bark_willow_02`, `brick_wall_006`, `castle_brick_01`, `cobblestone_large_01`, `gravel_floor`, `red_brick_03`, `roof_slates_02`): six clean scans change by `0.0%`; `roof_slates_02` changes by 7.1% (14% of its pixels by more than 10%), because the low-frequency step reads a broad tone drift across the slates as light. All seven relit scans improve under two sun directions with every map combination. Compare the output with the input on scans that have a broad tone drift.
3. **Albedo range.** Checks linear luminance against `validate.py`'s bounds (`0.01`..`0.95`, and channels `<= 1.0`), reports the out-of-range pixel share, fails with `albedo_out_of_range` when that share exceeds `--max-clamp` (default `0.15`), and clamps out-of-range pixels into bounds while preserving hue (nudging 8-bit boundary rounding so every saved pixel validates cleanly).
4. **Seamless tiling.** Crops an overlap band (~25 % of each side, kept a multiple of 4 for sides >= 32 px) in X and Y with one shared Efros & Freeman minimum-error boundary cut (periodic along the second pass). For albedo, height and roughness, a two-band split blends only low frequencies across the overlap band with a linear ramp while high frequencies keep the sharp cut, hiding large-area tone steps without blurring detail. Normals keep the sharp cut and are renormalised. Pass `--no-tile` to de-light and range-check without tiling.
5. **Provenance.** Requires non-empty `--source` and `--author`, accepts only `CC0` and unrestricted `CC BY` (refusing SA, NC, ND and all other licences with `bad_licence`), and writes `<out>.json` beside the textures with `id`, `maps`, `resolution`, `format`, `source`, `author`, `licence` and `files`. Deterministic: identical inputs produce byte-identical outputs.

## Displacement (`pom.gdshaderinc`)

Relief on flat geometry by parallax occlusion mapping: `materials/cobble_street.tres` (38 mm deep), `brick_wall.tres`
(11 mm) and `gravel_ground.tres` (33 mm) are ready to use on any mesh. They lay a Poly Haven scan in world space with
`materials/shaders/surface_displaced.gdshader`; the depths were fitted from each scan's normal map against its height map,
so they are the stones' real depth, not a taste setting. Example scene: `slices/displacement/displacement.tscn`
(`aaa build res://slices/displacement/build_displacement.gd` writes it).

Any shader can feed its own height, a texture or a pattern. Name the function before the include:

```glsl
float my_height(vec2 uv, float footprint) { ... }  // uv in meters; footprint = meters a pixel; 1 = mesh surface, 0 = bottom
#define POM_HEIGHT(uv, footprint) my_height(uv, footprint)
#include "res://addons/aaa_render/shaders/pom_surface.gdshaderinc"
```

`pom_surface.gdshaderinc` brings uniforms, `vertex()` and `light()`; its header shows the `fragment()` to write.
`pom.gdshaderinc` alone has only functions: `pom_box_frame` (dominant axis), `pom_plane_frame` (any axis pair, one call
per axis for triplanar), `pom_uv_frame` (mesh UVs), `pom_march`, `pom_shadow`, `pom_height_normal`, `pom_map_normal`.

| Uniform | Does |
|---|---|
| `pom_depth_m` | Depth of the relief below the mesh surface |
| `pom_max_steps` (32), `pom_min_steps` (6) | The cost knob; 0 = plain normal mapping. Steps used = sideways travel of the ray / `pom_feature_m` (or the pixel's size when that is bigger), so few straight on and more at shallow angles; then 5 halvings and a secant |
| `pom_fade_start_m`, `pom_fade_end_m` (12, 20) | Flattens with distance |
| `pom_graze_flat`, `pom_graze_full` (0.02, 0.07) | Flattens between 4 and 1 degrees above the surface (sines): the mesh outline stays flat, so relief there gives itself away |
| `pom_shadow_steps` (24), `pom_sun_softness` (0.02) | The relief's own shadow from directional lights; `pom_lamp_shadows` adds every lamp, one march each |

It writes `DEPTH` (props meet the stones, SSAO sees them) and `LIGHT_VERTEX` (other things' shadows land on the relief).
Rules and limits:

- Godot 4.7 ignores `DEPTH` in the depth prepass and shadow maps of a shader that has no `discard` (or another reason for its
  own depth pass): the flat mesh hides the relief. `light()` in `pom_surface.gdshaderinc` has a never-taken `discard`
  for this; a shader using `pom.gdshaderinc` alone needs one too.
- `light()` replaces Godot's: Lambert and GGX at `SPECULAR` 0.5. No clearcoat, rim, anisotropy, and area lights are untested.
- The outline and mesh edges stay flat, and collisions do not know the relief. Motion vectors are the flat mesh's.
- Forward+ only so far; Mobile and Compatibility are untested. Curved meshes switch projection axis with a hard seam.
- Every pixel marches twice (depth prepass and color) and loses early depth rejection. PASS-MS is unmeasured (no GPU).

Check: `addons/aaa_render/pom_check.gd` and `tests/test_displacement.py` (`AAA_DISPLACEMENT_OUT=DIR` keeps the frames).
The truth is a 2-million-triangle grid displaced by the same height function (procedural setts, 40 mm deep), lit by Godot's
own light and shadow map. Mean absolute error in 8-bit steps at 512x512 on llvmpipe, 2026-12-22:

| View | Normal mapping | POM (32 steps) | SSIM normal mapping / POM |
|---|---|---|---|
| Head-on | 14.5 | 2.3 | 0.756 / 0.970 |
| 45 degrees | 30.7 | 1.6 | 0.425 / 0.981 |
| 15 degrees above the floor | 37.2 | 1.1 | 0.262 / 0.977 |
| Floor leaning 30 degrees against its projection plane | 28.4 | 1.8 | 0.467 / 0.976 |

Error at 15 degrees by step cap: 2: 9.9, 4: 3.8, 8: 2.2, 16: 1.4, 32: 1.1, 128: 1.1. A dot 40 mm down moves 15.25 px
against the surface between two cameras 0.3 m apart (15.33 by projection; the mesh reference 15.25). A 40 mm wall under a
45 degree sun shades 38 mm of the groove's floor. In a slow drift the picture changes per frame as much as the real mesh's
(8.92 and 8.99; normal mapping 11.3); inside the grazing fade, 3 degrees up, the error rises to 8.6 (39.1 for normal mapping).

## Room damage

Broken rooms for any shader with its own coordinates: plain functions in `addons/aaa_render/shaders/`, no uniforms, no
wear volume, in meters on the surface. Each include says what its arguments are; `room_damage_check.gd` renders them all.

| Include | Call | Gives |
|---|---|---|
| `broken_drywall.gdshaderinc` | `broken_drywall(uv, pixel, wear, seed, eye, lath)` | holes with torn paper, studs and cavity at real depth; `lath` for plaster on wooden laths |
| `worn_tile.gdshaderinc` | `worn_tile(shape, look, grime, worn_tile_look(kind), uv, dx, dy, wall, wear, seed, eye)` | tile from `aaa tile-wear`: bathroom, kitchen, green, mosaic, floor, or your own `WornTileLook` |
| `torn_floor.gdshaderinc` | `torn_floor(uv, pixel, wear, seed, eye, carpet)` | vinyl or carpet torn and folded back over old boards |
| `wall_marks.gdshaderinc` | `wall_marks(uv, pixel, cracks, damp, run_off, seed)`, then `wall_marks_apply()` | fine cracks and damp tide marks on the caller's own wall |

The first three return a `RoomDamage` (`room_damage.gdshaderinc`). Multiply its `ao` into the albedo: the engine's own AO
dims ambient light only, and a hole must stay dark under a flashlight. GPU cost is not measured yet.

## Impostors

`aaa impostor res://assets/polyhaven/shrub_04/shrub_04_1k.gltf` (MCP `bake_impostor`) turns a model into an
octahedral impostor, one camera-facing quad for far-off copies (Ryan Brucks' method, 2018). The platform's
`impostor_bake.gd` renders the model from `--frames` x `--frames` directions over the upper hemisphere
(hemi-octahedral layout), orthographic, into three passes: albedo with alpha (the renderer's unshaded draw),
normals in the model's space and depth (override materials that keep each surface's alpha cut-out). `impostors.py`
turns the albedo to sRGB, bleeds colours into the clear pixels, packs depth into the normal atlas's alpha and writes `<prefix>_albedo.png`,
`<prefix>_normal.png` (with lossless, mipmapped import settings), for a model with cut-out surfaces `<prefix>_leaf.png` (half size: which
texels are leaves, so the shader can tint them and let light through; `leaf_tint`, `leaf_transmission`), and `<prefix>.tscn`: a MeshInstance3D with a quad
and `addons/aaa_render/shaders/impostor_lit.gdshader`, the model's bounds as its cull box and its mean roughness. Default prefix
`res://impostors/<model name>`, 12 frames of 256 px (a 3072 px atlas pair).

Each frame is drawn at 4 x its size and averaged down in linear light, with the model's textures read without
mipmaps. Godot's importer averages a mipmap's sRGB bytes, and mixes in what lies between the leaves: on the jacaranda's
leaf cards (a JPEG with no alpha, black between the leaflets) mip 8 is 1.95 stops darker than the leaves, mip 9 2.70.
Averaging the frames' own sRGB bytes darkens the same way. Reading no mipmaps alone won back 0.36 stops of that tree's
atlas, averaging in linear light alone 0.09, both together 1.16. A bake of a 4-million-triangle tree takes up to an hour on llvmpipe.
The committed jacaranda is an older bake (one sample a texel, no mipmaps then). A rebake of 2026-12-22 against it, stops from
the mesh (its textures read without mipmaps, light over coverage, sun behind or beside, 20 radii off): 400 px both within
0.05; 128 px -0.10..+0.04 against -0.35..-0.25; 128 px past the shadow distance +0.14..+0.23 against -0.06..0.00; ambient
light alone, 400 px, +0.26 against +0.17..+0.20. Coverage is the same (7 % over the mesh at 400 px, 13-14 % at 128). Better
in some, worse in others, and smoother close up, so the old one stayed.

The shader blends the four frames around the view direction. It reads each frame where that frame's view ray
meets the stored depth, in three steps, so parallax between frames lines up. It scales alpha with the mip level
(`mip_coverage`) so thin parts keep their coverage far off. It lights with the baked normals, and casts and
receives shadows (in the shadow pass the light is the camera).
`impostor_lit.gdshader` has its own light. A far pixel averages leaves that face different ways, so it lights the
spread of their normals (the averaged normal's length), not one face along the mean (`normal_spread`, 0 to turn off).
It also finds the model's shade on itself from the stored depth, for directional lights, past the light's shadow
distance too (`self_shadow`, 0 to turn off; `self_shadow_bias` in radii). Within the shadow distance the darker of
that and the shadow map counts. Impostors baked before 2026-12-22 use `impostor.gdshader` and look as they did; the atlases are the same, so
point the material at `impostor_lit.gdshader` to change one over (and set `roughness`). An orthographic camera, such as a directional
light's shadow cascade, is followed along its axis, not toward its position. Swap a model for it beyond a distance with
`visibility_range_begin`/`_end`, or use it alone for things only seen far off. Limits: glints of leaves with the sun behind them are too dim (below); the upper hemisphere only (from below, the horizon frames); flat at close range. The baker reads
MeshInstance3D parts only (no MultiMesh, no skinning). It reads the alpha cut-out of standard materials: a
A ShaderMaterial (wind foliage) is read through its shader parameters, by their usual names (albedo: `albedo_texture`, `texture_albedo`, `albedo_tex`, `albedo`, `base_color_texture`, `main_texture`; normal: `normal_texture`, `texture_normal`, `normal_tex`, `normal_map`, `normalmap`; colour: `albedo_color`, `albedo`, `base_color`, `color`, `tint`; cut-off: `alpha_scissor_threshold`, `alpha_scissor`, `alpha_cutoff`, `cutoff`, `alpha_threshold`, else 0.5 when there is an albedo texture); what the material sets wins, then the shader's own default. The cut-off only applies when the shader's code (its includes too) writes `ALPHA` or `ALPHA_SCISSOR_THRESHOLD` or discards: alpha in an opaque shader's texture is data. A parameter that is not there is skipped, and a shader with no albedo texture bakes as one colour (the bake warns, and `shader_surfaces` in its report counts them). Non-uniform scale on a copy bends
its normals. Triplanar materials bake normals and depth from plain UVs (the baker warns). A rebake overwrites `<prefix>.tscn` and its import settings. The Compatibility renderer is untested.

Check (`addons/aaa_render/impostor_check.gd`): `model` saves a test model, `compare` draws model and impostor
from nine far views between frames (silhouette IoU and colour difference): one near the top (85 degrees) and two
through an orthographic camera 20 radii off-centre. `canopy` saves a leafy test tree; `light` compares mean luminance
(stops) and contrast of model and impostor with the sun behind the camera, beside it, against it and high up, and
the impostor with no shadow map against the shadowed model (past the shadow distance). `bench` times a field of copies.
Measured on an RTX 3080 (2026-12-20; picture `docs/images/impostors.jpg`):
- Test model: IoU 0.95-0.98, colour 0.010-0.037. Without the depth step, IoU 0.87-0.97. With a frame upside
  down, IoU 0.39-0.50. The off-centre orthographic views scored 0.51-0.60 before the fix above, and 0.97 after.
- Poly Haven shrub_04: IoU 0.72-0.80, against 0.40-0.62 without the depth step.
- 400 shrubs with sun shadows at 1280x720: meshes 2.34 ms GPU and 12.5 M triangles, impostors 0.21 ms and 2,046
  triangles.

Canopy light, measured on llvmpipe (2026-12-22, `light`, two views, stops against the shadowed mesh; picture
`docs/images/impostor-canopy.jpg`), `impostor.gdshader` -> `impostor_lit.gdshader`:
- Test canopy: shadow map on -0.53..+0.20 -> -0.33..-0.06; past the shadow distance -0.43..+0.95 -> -0.19..+0.15.
- Jacaranda, sun not in front: shadow map on -0.68..+0.16 -> -0.64..-0.26; past it +0.03..+0.83 -> -0.34..-0.04.
  Its atlas alone (ambient light only) is 0.16-0.26 darker than the mesh. Sun in front, where the mesh's leaves
  glint: -2.6..-1.3 -> -1.5..-1.0.
- The GPU cost of the light (four texture reads per directional light and pixel) is not measured.

Rendered scripts: `Platform.build(..., rendered=True)` and `run_tool(..., rendered=True)` run Godot with a window
(through xvfb-run where `AAA_DISPLAY=xvfb`, hidden with `AAA_OFFSCREEN=1`).

## Lens (`AaaLens`)

`AaaLens` (`addons/aaa_render/lens.gd`) is a CompositorEffect for the lens character stock Godot does not draw:
anamorphic streaks (`streak_intensity`, `streak_threshold` in linear luminance, `streak_cap`: the most one pixel
throws, so a sun glint cannot streak the whole frame, `streak_length`: the reach of each blur pass's weights in frame widths,
`streak_tint`), lateral chromatic aberration (`aberration`: the red image that much bigger at the frame's edge, the
blue that much smaller) and film grain (`grain`, the noise's spread in stops; `grain_size`, `grain_animated`,
`seed`). It runs before tonemapping, on the HDR frame, after AaaSunShafts when both are on one Compositor. Each
effect is off at 0; with all three at 0 the frame is untouched, bit for bit. `aaa reference` clay frames drop the
compositor, so the lens never enters a lighting gap.

Passes: bright (half resolution, above the threshold) -> three horizontal blurs (strides 1, 8, 64, 8 taps a side,
exponential weights) -> copy (only with aberration) -> composite. The pool uses streak 0.3 above 6.0, aberration
0.0015 and grain 0.04 (`build_pool.gd`, `pool.tscn`).

Check (`addons/aaa_render/lens_check.gd`, `tests/test_lens.py`): an orthographic test scene (grey background, a 40x
lamp, a white bar near the edge) drawn once per setting. Measured on an RTX 3080 (2026-12-20; picture
`docs/images/lens.jpg`): streak +15/18/25 (R/G/B of 255, cap 4; +69/83/108 before the cap) 60 px along the lamp's row and 0 40 px above and below;
a lamp 100x brighter streaks no more than the capped 40x one;
red-blue edge shift 2.07 px at 102 px from the centre with aberration 0.01 (2.04 expected); grain 0.040 stops
(0.041 expected); everything at 0 identical to no effect. Cost in the pool, route, quality high, 1920x1080: GPU
median 5.39/5.30 ms without, 5.54/5.44 ms with (two runs each, about +0.15 ms), texture memory +35 MB measured
(the three buffers account for 25 MB; the other 10 MB is not traced). Forward+ only so far (Mobile untested); both
eyes share one grain pattern in stereo.

## Glass and refracting water (`glass_surface.gdshader`)

`addons/aaa_render/shaders/glass_surface.gdshader` shades a pane from what it is made of: index of refraction,
thickness in metres, colour after a given length of glass, roughness, dispersion and dirt. Ready materials in
`materials/`: `glass_window`, `glass_frosted`, `glass_dirty`, `glass_bottle` and `water_clear`
(`water_refractive.gdshader`, a basin seen from above). `glass.tres` and `water.tres` (plain alpha) are unchanged, and
no kit uses the new ones yet. The light a stained window throws is `AaaStainedGlass`, not this.

| Parameter | Does |
|---|---|
| `ior` | Bending and reflection. Window glass 1.52, water 1.33; 1.0 turns both off |
| `thickness`, `thickness_map` | Metres of glass (times the map's red). The mesh does not set it: a quad can be a 4 mm pane |
| `absorption_color`, `absorption_distance` | What is left of white light after that many metres (Beer-Lambert) |
| `roughness`, `roughness_map` | Frosting, one face ground. The blur grows with the distance to what is behind |
| `dispersion` | Colour fringes: 20 / Abbe number, as in glTF. Window glass 0.34 |
| `waviness`, `wave_size`, `normal_map`, `normal_strength` | Front face not parallel to the back: old drawn glass, relief |
| `dust`, `streaks`, `cracks`, `crack_spacing`, `grime_seed` | Procedural dirt in real metres on the pane, no textures or UVs |
| `closed_mesh` | On (default): draws only the near side of a box or bottle. Off for a single quad |
| `show_behind` | 1 (default) keeps transparent surfaces behind the pane; 0 drops them (see limits) |

`AaaGlass.set_screen_reads(node, false)` (`addons/aaa_render/glass.gd`) swaps every such material at or below a node
to `glass_surface_plain.gdshader`: the same parameters, dirt, reflection and opacity as sorted alpha, with no screen or
depth read. No quality preset calls it.

How it works: the view ray is bent in at the front face, carried through the thickness and bent out at the back; the
depth texture says where it meets the scene (three steps), and that point of Godot's copy of the screen is shown. A ray
that lands on something in front of the pane falls back to the unbent pixel. The blur is a mip level plus 8 taps. The
transmitted and reflected shares count both faces and the bounces between them. Godot copies the screen once, before
all transparent surfaces, so a pane adds only the difference it makes to that copy (premultiplied blending, may be
negative): panes behind it stay visible and nothing is refracted twice. Needs a float colour buffer: Forward+ only.

Check (`addons/aaa_render/glass_check.gd`, `tests/test_glass.py`; llvmpipe, linear light, 256 x 256):

| Measured | Result | Expected |
|---|---|---|
| Shift of the picture, pane at 45 degrees, 2 / 5 / 10 / 20 cm thick, ior 1.5 | 1.686 / 4.212 / 8.426 / 16.851 px | Snell: 1.685 / 4.213 / 8.426 / 16.852 |
| The same, 10 cm, ior 1.2 / 1.33 / 1.8 | 4.900 / 6.740 / 10.368 px | 4.900 / 6.739 / 10.369 |
| Left through 2.5 / 5 / 10 / 20 cm (red, 0.3 per 10 cm) | 0.683 / 0.505 / 0.276 / 0.083 | Beer-Lambert and two faces: the same to 0.0005 |
| Blur (standard deviation) 0.5 m behind, roughness 0.2 / 0.3 / 0.4 | 2.12 / 4.68 / 8.51 px | GGX model: 2.18 / 4.89 / 8.70 |
| Red to blue, 20 cm at 60 degrees, dispersion 0 / 0.5 / 2 | 0 / 0.230 / 0.934 px | 0 / 0.226 / 0.906 |
| Reflectance at 0 / 45 / 60 / 80 degrees | 0.077 / 0.096 / 0.164 / 0.561 | Fresnel, two faces: 0.077 / 0.096 / 0.164 / 0.559 |
| ior 1 and grey, against StandardMaterial3D alpha | identical | |
| Screen reads off, thin dirty pane, against on | 0.0005 at most | |
| SSIM against Cycles: clear 8 cm / roughness 0.2 / 0.4 / two thin tinted panes | 0.992 / 0.945 / 0.930 / 0.963 | R17 asks 0.9 for rough glass |

The Cycles frames come from `blender/glass_reference.py`, a real slab with the same shots file. `AAA_GLASS_OUT=DIR`
keeps the side by side (bare, ours, Cycles). Pictures: `docs/images/glass-vs-cycles.jpg`, `docs/images/glass-slice.jpg`
(old materials left, new right).

Limits:

- Two thick panes one behind the other double the hard edges of the picture, because each knows only the opaque scene
  (SSIM 0.53 against Cycles, worse than no pane). Thin panes are fine. `show_behind` 0 trades that for losing the pane behind.
- Two deeply coloured panes one behind the other mix wrongly, since blending has one opacity for three channels:
  green behind amber gave (0.74, 0.26, -0.06) where the product of the two is (0.20, 0.18, 0.01).
- Glass shows other transparent things (particles, alpha labels, decal cards) unrefracted. Use alpha scissor for print.
- What is off the screen or hidden by something in front cannot be shown; the frame's edge is repeated.
- Frosted blur bleeds colours from objects in front of the pane, which are in the mips.
- Fog is off on the pane: what it shows is already fogged, but its own reflection is not.
- Reflection probes and the sky only, as for every transparent surface (no SSR).
- llvmpipe has no 2x multisampling and Godot then resolves the depth texture wrongly (half the value, so everything
  looks twice as far). On a software renderer, look at glass and water at quality `low` or `high`, not `medium`.
- PASS-MS is unmeasured: no GPU here. The costs to measure are the screen copy with mips (once a frame when any
  such pane is in view) and, a pixel, 4 depth reads plus 1 colour read, 8 more with frosting, three times that with dispersion.

Slice: `slices/glass/` (`aaa build res://slices/glass/build_glass.gd`, then
`aaa playtest --scene res://slices/glass/glass.tscn --quality high`), six views; build with
`-- res://slices/glass/before.tscn before` for the same scene in the old materials.

## Sky, clouds and haze (`addons/aaa_sky`)

`AaaSky` (`addons/aaa_sky/sky.gd`) is one node for the outdoors: the sun's colour and strength, the sky, volumetric
clouds and distance haze, from one description of the air and one scale of light. It is physical (Rayleigh, aerosol,
ozone, multiple scattering after Hillaire 2020), so noon, sunset and dusk need no presets.

```gdscript
var sky := AaaSky.new()
sky.world = $WorldEnvironment      # gets the Sky, ambient and reflected light from it, and the haze effect
sky.sun_light = $Sun               # a DirectionalLight3D: gets direction, colour and energy
sky.sun_from = AaaSky.SunFrom.CLOCK
sky.latitude = 34.05; sky.longitude = -118.25; sky.utc_offset = -7; sky.hour = 17.5
sky.visibility_km = 30             # 200 alpine, 60 clear, 20 a hazy city, 5 mist
sky.cloud_cover = 0.35             # the share of the sky hidden
add_child(sky)
```

| Want | Use |
|---|---|
| The game turns its own sun | `sun_from = LIGHT`; the node reads the light's direction and writes its colour and energy |
| The game sets its own light | `drive_light = false`; read `sun_colour`, `sun_energy`, `sun_direction` and `sun_share()`, on `changed` |
| Only the sky, or only the haze | leave `world` empty; use `sky` (a Sky) and `haze` (a CompositorEffect, first on the Compositor) |
| A jump in time or place | `refresh()`: draws it all in one frame instead of over 64 |
| Cloud shadows that move over the ground | nothing to set with the fork's engine (`aaa/4.7`, Forward+): the node lays its shadow map over the world through `sun_light.light_projector`, for surfaces and volumetric fog. Any other engine dims all of `sun_light` while a cloud covers the sun at the camera. `AaaSky.can_cast_shadows()` tells which; `dim_light_under_clouds = false` turns both off |
| Shafts of light and dark bands in hazy air | nothing to set: under broken clouds the clouds' shadows show in the air, for the sun and the moon. Many small clouds give a fan of fine rays, a few big ones broad beams: try `cloud_base_km` 2.8, `cloud_thickness_km` 0.5, `cloud_size_km` 1, `cloud_detail_km` 0.4, `weather_size_km` 9 with the sun 5 to 10 degrees up, `visibility_km` 30 and `haze_height_km` 2.2. `shaft_strength` is their contrast (2; 1 is what perfectly even haze gives, 0 none) |
| Glass, water or smoke with the haze of its own distance | `#include "res://addons/aaa_sky/haze_material.gdshaderinc"`, `FOG = aaa_haze(VERTEX, SCREEN_UV, INV_PROJECTION_MATRIX);` in `fragment()`, and once `sky.haze.feed(material)` (again after turning the haze on or off). Without it a transparent surface gets the haze of what is behind it: fine up to some hundred metres, wrong for far smoke |
| Is this spot in a cloud's shadow? | `sun_share(position)`, or `cloud_shadow()` (a texture) over `cloud_shadow_area()` |

The include is for the default blend mode (not `blend_add`), replaces volumetric fog on that material, reads the depth texture
(which costs one copy of the depth buffer a frame), uses the volume of the frame before, and with several viewports the last one's.

### Kinds of cloud

| Want | Use |
|---|---|
| Altocumulus: small cloudlets in patches and rows, behind the low clouds | `altocumulus`: 0 none, 0.25 a few patches, 0.5 broken, 1 a closed rippled sheet; `altocumulus_height_km` (4). One lit sheet, not a volume: at most ten texture reads a texel (the cirrus takes three), two where there is none. It takes the sun's light away like the low clouds do (`sun_share()`, cloud shadows), and the moon lights it at night |
| Storm clouds: towers beside low, thin cloud, dark ragged bases | `storminess` 1 with a deep layer (`cloud_thickness_km` 5) and `cloud_cover` 0.8 (blue gaps) to 0.97. 0 leaves the cumulus exactly as it is; `cloud_cover` is measured at 0 |
| Rain falling in the distance | `rain`: grey shafts under the heaviest clouds, 1.2 to 40 km away. Nothing falls round the camera: that is for the game to draw |

### Night

Moon, planets, stars, Milky Way and city light need nothing but the place and date: the moon stands where it does and is lit as it is that
night, through the same air and clouds as the sun, and its light casts the clouds' shadows. While the sun is down `sun_light` is the
moon's (give `moon_light` a light of its own to keep them apart; with `sun_from = LIGHT` it is needed).

| Want | Use |
|---|---|
| A darker or brighter night | `night_brightness`: how many times brighter than real a night is drawn. 30000 puts the full moon 4 stops below the sun, 1 leaves everything to the game's own exposure |
| Darker or brighter without a moon | `dark_adaptation`: 0 nearly black, 0.7 (default) most of the missing stops made up, 1 as bright as under the full moon |
| Lamps that keep their place beside the moon | multiply their real strength by `brighter()` |
| How much light pollution | `light_pollution`, Bortle's scale: 1 wilderness, 4 open country, 6 a suburb, 9 the middle of Los Angeles; `city_light` is its colour. It lights air and clouds from below and drowns the stars |
| A moon for the story | `moon_from = ANGLES`, `moon_elevation`, `moon_bearing`; `moon_strength`, `moon_size`. Its phase still follows from where the sun is, so set the date for a full one |
| Which lamp now lights the world | `lamp_direction()`; `moon`, `moon_lit`, `moon_colour`, `moon_energy` |
| Where Venus or Jupiter stands | nothing to set: Mercury, Venus, Mars, Jupiter and Saturn stand and shine as they do that night. `planets[&"venus"].direction` and `.magnitude` |
| Stars that hold still | `twinkling`: 1 (default) as the eye sees it, more near the horizon, planets hardly; 0 as in a long exposure |
| A lunar eclipse | set the date and hour of a real one: the shadow crosses the moon, which turns copper, and its light goes. `moon_eclipsed` (0 to 1) tells how much |
| Less glow round the moon | `moon_glare`: 1 is what lenses add in photographs, 0 leaves it to the game's own bloom. It fades as the view narrows from 34 to 7 degrees, so a telephoto shot shows the moon's face |
| A city on the horizon | `city_share`: how much of `light_pollution` comes from one city some 19 km away, `city_bearing`: where. 0 is all round. Straight up stays on Bortle's scale |
| None of it | `night = false` |

![Five real night photos and the same place, minute and view from AaaSky](images/sky-night-photos.jpg)

![Sunset to night, the moon by phase, the Milky Way and a city's glow](images/sky-night.jpg)

### Weather

```gdscript
sky.change_weather(AaaWeather.of(AaaWeather.Kind.STORM))        # eases there, two thirds of the way every 20 s
sky.change_weather(AaaWeather.of(AaaWeather.Kind.FOG), 0.0)     # there now
```

The game decides which weather it is and when; the sky only gets there without a jump, from wherever it is, also halfway
through another change. `CLEAR`, `FAIR`, `BROKEN`, `OVERCAST`, `FOG`, `WIND`, `RAIN` and `STORM` are ready made. An `AaaWeather` is a
Resource, so a game can change a copy or save its own.

| Want | Use |
|---|---|
| Rain, puddles, trees and sound in step with the clouds | read `weather()` each frame: `rain`, `wetness`, `gusts` and `lightning` (flashes a minute) ease along with the rest. AaaSky draws only far rain shafts; `AaaRain` and `AaaLightning` below draw the rest, or the game its own |
| Between two kinds | `a.toward(b, 0.3)` |
| Its own easing | `change_weather(mixed, 0.0)` redraws everything, so rather set the sky's properties each frame |

`AaaWeather` has `altocumulus` and `storminess` as well, and its `rain` now also drives the shafts. `BROKEN` and `WIND` come with
some altocumulus, `RAIN` with a little storminess, `STORM` with all of it under a high veil. `CLEAR`, `FAIR`, `OVERCAST` and `FOG` are as before.

While a weather eases it owns the cloud, air and wind properties; the sun, the night and the rest stay the game's.

![Overcast, fog, rain and storm beside four photos, each pair shown equally bright](images/sky-weather-photos.jpg)

![Clear to storm in 100 seconds, `change_weather`'s own pace](images/sky-weather-change.jpg)

### Rain and lightning

```gdscript
var rain := AaaRain.new()          # falls round the current camera, as hard as the sky's weather says
rain.sky = sky
add_child(rain)
var lightning := AaaLightning.new()
lightning.sky = sky
lightning.struck.connect(func(at, distance_m, thunder_delay, bolt): play_thunder(at, thunder_delay))
add_child(lightning)
```

| Want | Use |
|---|---|
| Rain without an AaaSky | leave `rain.sky` empty and set `amount` (0 to 1), `wind`, `gusts` |
| Easier or harder to see | `strength`; `shutter` is how long the streaks are (seconds; 1/60 like the eye, 1/250 like a quick photo) |
| Trees, cloth and sound in the same gusts | read `rain.air` (m/s near the ground, gusts and all) and `rain.falling` |
| Dry under roofs | done by itself, slant and all: rain blows in under an edge as far as the wind takes it. After building or breaking a roof near the camera call `find_roofs()`; `roofs_move` looks every frame; `roof_layers` leaves things out |
| Cheaper | `drops`, `splashes`, `reach` |
| Lightning when the story wants it | `lightning.strike(over, bolt)`; `follow_weather = false` and `flashes_a_minute` for a rate of its own |
| Where flashes come | `nearest_km`, `farthest_km`, `bolt_share`; the same `random_seed` gives the same ones |
| Players who must not see flicker | `flash_limit`: `FULL`, `SOFT` (one slow swell, a quarter as bright, never two within 3.4 s), `NONE` (no light; `struck` still tells of thunder). Offer it in the options, before the first storm |

Drops are streaks as long as they fall in one shutter time (Atlas's speeds for Marshall and Palmer's sizes: 5 to 9 m/s in a
downpour), tilted by the wind and by the camera's own speed. They show the sky's light, blurred, and lamps mostly when seen
against them, so rain is plain before a dark wall and around a street lamp and all but gone before a bright sky. The scene
gets one draw for the drops and one for the splashes; at no rain, neither draws nor computes. Roofs are Godot's own height
map (`GPUParticlesCollisionHeightField3D`, 1024 x 1024), drawn again when the camera has gone 4 m or the slant changed by 8 degrees.
AaaRain needs that map to itself: Godot gives particles only one.

A flash is 2 to 5 strokes in up to half a second. It lights the clouds from inside (`AaaSky.flash()`, which a game can call
too), the ground through a DirectionalLight3D with shadows, and for 3 in 10 a branched bolt stands below the cloud; later strokes
leave its branches dark. Strengths are real ones times `strength`, up to `brightest`: faint by day, strong at night.

![Altocumulus by day and by moonlight, a storm, rain under a lamp, a bolt](images/sky-more.jpg)

![Shafts of light in hazy air beside photos](images/sky-shafts.jpg)

![The storm beside a photo, in three directions](images/sky-storm.jpg)

![Rain by day and under a lamp, then a flash with a bolt](images/sky-rain.gif)

Light units: a white surface facing the sun above the air is `energy` bright, as with a DirectionalLight3D of that
energy; through clear noon air about 0.8 is left. Sky, ambient light and haze follow from the same number, so do
not add a flat ambient colour or Environment's own distance fog on top; set the picture's brightness with exposure.
`white_kelvin` is the camera's white balance (5500, daylight). Volumetric fog can stay on for what is near; mist under
about 3 km of visibility is its job, and for mist set `haze_height_km` to 0.2 or 0.3.

How it works: compute passes fill tables (transmittance and multiple scattering when the air changes, the sky when the
sun moves 0.02 degrees) carrying four wavelengths, 440, 520, 580 and 650 nm, which one matrix turns into linear sRGB.
A cloud is a hill in a field of hills
(jittered points, `cloud_size_km` apart) cut at the height `cloud_cover` sets: wide ones grow into tall domes on a flat base,
narrow ones are carved away, and 3D noise gives the billows and frayed edges. Clouds are marched into a dome round the camera, an 8 x 8 grid of tiles, one a frame, from frozen parameters; the last
dome fades into the new one while both are moved by the wind and the camera, so nothing jumps; the map of their shadows fades the same way. The haze is a 64 x 40 x 48 grid through the frustum, applied by depth after the transparent pass. Under broken clouds each cell takes the direct light that the clouds' shadow map for the air leaves it, at four fixed places a cell, so nothing flickers; that map is 64 km long toward the lamp and 24 km across, and knows both cloud layers. The sky takes them from a finer layer of its own, 384 x 216 rays of 96 steps. The sky's own table is lit evenly, so the pass adds the difference to the sky and the clouds too, and the shafts run on from the hills into the sky. A sheet of cirrus sits above the clouds.

Checks: `tests/test_sky*.py`, with `aaa_platform.sky_spectral` (the same air at 37 wavelengths, on the CPU).

| Check | Measured (llvmpipe, 2026-12-22) |
|---|---|
| light model against 6 measured clear skies (Poly Haven HDRIs, sun at 1 to 50 degrees, 25 directions each) | 0.10 to 0.23 stops mean, each sky with its own exposure and haze |
| rendered sky and sun against the light model | within 0.02 stops at 45 degrees of sun; at 6 degrees 0.04 in green and 0.12 in blue |
| four wavelengths against 37 | 0.3 % rms |
| moon against PyEphem, 300 places and dates from 1950 to 2080 | worst 0.04 degrees, 72 km, 0.9 % of its disc lit |
| star map against the stars in four night photos (Poly Haven) | found in all four, 14 to 22 standard deviations above chance, 0 to 12 minutes from the camera's clock |
| sky over a city against Bortle's scale, straight up, 30 km visibility | within 10 % at levels 3, 5, 7 and 9 (the test's limit) |
| dusk, sun 0 to 18 degrees below the horizon | the zenith never gets brighter by more than 3 % from one step of 2 degrees to the next (the test's limit) |
| how uneven the storm is, mean of three views (blurred log2 light, standard deviation) | 0.67 stops; quarry_cloudy 0.64 |
| overcast, fog, rain and storm against overcast, misty and cloudy photos, red/green and blue/green of the sky | 1.02 to 1.05 and 1.01 to 1.08 (photos: 0.90 to 1.00 and 1.01 to 1.14) |
| clear to storm, every frame of 14 s at four times the normal pace | POP 0.007 (R18 asks for 0.02 at the normal pace) |
| POP over a day of 60 minutes, limit 0.02 | 0.0006 (28 October 2026) and 0.0005 (22 October), largest step 0.08 levels |
| hills all in haze against the sky behind them | 0.023 stops without clouds, 0.032 under broken ones |
| rays round a sun 5 degrees up, small clouds, 10 to 20 degrees from it | 15 of them, 0.43 stops between brightest and darkest direction |
| shafts while the camera turns 0.7 to 2.1 degrees | 99 % of the smooth sky changes less than 0.03 stops |
| half transparent pane 3 km off against half a solid one | 0.0004 stops with `aaa_haze`, 0.19 without |
| planets against PyEphem, 200 places and dates from 1950 to 2080 | worst 0.08 degrees |
| their magnitudes, 15 degrees or more from the sun | Mars, Jupiter, Saturn within 0.16; Venus 71 % and Mercury 92 % within 0.2, worst 0.6, as crescents: there we follow Mallama and Hilton (2018), PyEphem an older formula |
| five total lunar eclipses 2025 to 2029, shadow contacts against PyEphem's sun and moon | within 6 minutes (the test's limit) |
| flicker of a star's light (standard deviation) | 0.10 at 83 degrees up, 0.21 at 25, 0.22 at 19 |
| frame with stars twinkling against still, and against one changed sky parameter | 2 to 3.5 ms, 2 ms, 140 ms (software renderer): no reflection map is drawn again |
| city on one side against all round, straight up | within 2 %; at 10 degrees over 2.5 times brighter on its side than opposite |
| the moon's glow in three photos, brightness over that at 20 degrees | equal beyond 5 degrees before and after; at 2 to 3 degrees 3.0 to 7.9 in photos, ours was 2.8 to 3.6, now 4.3 to 6.0 |
| rain under the middle of a 6 m roof, calm / storm wind | none / 0 to 7 % of the picture's pixels, against 13 to 17 % above it |
| camera 10 cm aside with time stopped, rain 3 m away | moves 14.7 pixels, as it must (14.7) |
| change that rain makes to a black wall, a white wall, the sky (rms over its brightness) | 0.49, 0.005, 0.002 |
| `amount` 0 against a scene without rain | the same picture, the same draw calls |
| an hour of storm at 4 flashes a minute | 222 flashes, 59 bolts, the same ones again with the same seed |
| a gust that turns the rain and the roof map with it, change of the ground from frame to frame | 1.17 times the median at most (1.8 before the splashes kept their places) |
| most flashes in any second, `FULL` / `SOFT` / `NONE` | 5 / 1 / 0 (WCAG 2.3.1 allows 3) |
| `cloud_cover` against the share of the sky hidden, straight up | within 0.04 (the test's limit) |
| ground lit where `sun_share()` is above 0.9 and dark where it is below 0.1, seen from above under two suns | over 95 % of places (the test's limit; needs the fork's engine) |
| brightness of clouds away from the sun over the blue beside them, median | 3.4 (two measured skies: 3.9 and 3.2) |

![Six skies: noon, sun at 8 degrees, sunset and the sky opposite it, broken cloud, overcast](images/sky-day.jpg)

`addons/aaa_sky/sky_check.gd` renders any list of shots (see its header). Editing a `.glslinc` file does not make Godot
import the shaders that include it again, so each `#include` carries the file's hash in a comment: `tests/test_sky.py` says
which comment to update, and that change makes Godot (and every project that updates the add-on) import them again.

![Cloud shadows crossing the land: stock Godot dims the whole sun, the fork casts them](images/sky-cloud-shadows.jpg)

The projector takes any picture, in any game: tree shade, blinds, stained glass (`projector_area`, `projector_height`, `projector_outside`).

![A coloured picture on the sun: none, on the floor, and with volumetric fog](images/sun-projector.jpg)

Not done: GPU cost is unmeasured, and only Forward+ was run; cloud shadows are a map 16 km wide (`shadow_side_km`) with 30 m texels, past which the
ground gets their average; rain shafts slant one way whatever the wind; no rings on puddles, no drips or
drops on the lens, and splashes fall on anything level, also on water; the clouds' pattern in a flash is noise, not their own shape, and bolts strike level
ground at `origin_height_m`; a city's distance is fixed; the moon's glare shows beside a hill that hides the moon; no eclipses of the sun; the camera must stay below the
clouds, and hills never stand in front of haze-free cloud nor poke into one; transparent surfaces take the haze of what is
behind them.

## Crowds (`addons/aaa_crowd`)

Hundreds of walkers from one skinned person, drawn as instances. Three parts:

- `AaaVatBake.bake(...)` samples a skinned mesh's clips into two half-float textures (positions and normals), all surfaces in one table; at most 16,384 vertices and 4,096 pixels a side, and it says which limit was broken.
- `AaaCrowdSim` moves the walkers: goals, stepping aside before a collision, circles and wall segments to walk round, and no walker standing in another. Narrow doorways (gaps of 0.7 to 2.3 m between wall ends with a wall on both sides, detected when `add_segment_obstacle` is called, or added explicitly with `add_door(a, b)`) hold one side at a time while the other side waits beside the opening clear of the exit lane, hand over when empty or after 5 walkers or 8 s, and funnel walkers single-file through openings down to 0.9 m. Everything lives in arrays, including door state, so the same seed gives the same `state_hash()` whether stepped directly or on a worker thread, and dropping an `AaaCrowdSim` while a step is queued cancels and waits cleanly. A walker outside a door that gets nowhere for 45 steps walks off to one side for 45 more, so two queues cannot lock each other at a corner.
- `AaaCrowd` (a `Node3D`) draws them: `add_body_type(mesh, vat)` gives each surface its own material with the albedo, roughness, metallic and normal map of the original. Steps run on `WorkerThreadPool` and the picture blends between the last two (`threaded`, on by default). Walkers past `slow_distance` refresh less often and past `cull_distance` are not drawn. `hand_over(id, actor)` swaps a walker for a full character at the same place and heading, `take_back(id)` returns it. Calls that change the simulation (goals, new walkers, obstacles, doors, hand-over) wait for the running step first.

Check: `tests/test_crowd.py`. 1,000 walkers in two head-on streams with pillars and walls: 0.09 % of walker-steps overlap by 5 cm or more, none enters an obstacle, 7 are behind their start after 600 steps and all are through by 1,800. Doorways of 0.9, 1.2 and 1.6 m over 5 seeds each (10 one-way, 1v1, 5v5, 20v20), two doors in one wall (20v20) and a room with one door (25 leaving while 25 enter): every walker gets through with 0 wall penetrations and under 0.01 % 5 cm overlaps. A 1,000-walker step is about 19 to 22 ms of one worker thread; the main thread spends about 2 to 4 ms a frame (7 to 9 ms when it steps itself). Ryzen 9950X3D, not timed on a GPU.

Not yet: general paths round large obstacles and mazes (narrow doorways in walls are handled directly; multi-room routes still need waypoints from a navigation path), height from the ground (`heights` is the caller's), sitting, talking or standing groups, a distant sprite level.

## Motion matching (fork engine, `aaa/4.7`)

`MotionMatcher` picks, ten times a second, the frame of recorded motion that best goes on from the current pose towards
where the player wants to go, and blends to it by inertialization. There is no state machine to draw. `MotionDatabase`
holds the recordings. Both are engine classes, documented in the editor's help.

```gdscript
var database := MotionDatabase.new()
database.animation_library = preload("res://motion/library.res")   # clips with root motion in the hips
database.animation_tags = {"crouch_idle": ["crouch"]}              # optional, to include or exclude clips
database.build(skeleton)                                           # once; save it as .res to load it built
var matcher := MotionMatcher.new()
matcher.database = database
skeleton.add_child(matcher)                                        # the skeleton's parent is what moves
matcher.desired_velocity = Vector3(0, 0, 1.4)                      # each frame, from input or a navigation path
```

- The data decides how it looks. Record starts, stops, turns at several angles and curved walks; mirrored clips have to be
  added as clips of their own.
- `foot_lock` keeps a planted toe where it stands and takes a small step when the body gets too far from it. It takes the
  ground to be flat: for slopes and stairs put an IK modifier after the matcher.
- The matcher is a `SkeletonModifier3D`: springs, IK and ragdolls that come after it in the skeleton build on its pose, and
  `influence` blends it with an `AnimationMixer`.

Check: `tests/test_motion_matching.py`; the engine's `tests/checks/motion_matching` also films a course and plots the feet.
Measured on a shared 4-core 2.3 GHz Xeon, headless and without a skinned mesh:

| What | Measured | Limit |
|---|---|---|
| search, 10 minutes of motion at 30 Hz | 0.003 to 0.009 ms median, 0.013 ms 99th percentile | 0.2 ms |
| 50 characters, whole frame | 0.50 to 0.65 ms; 0.93 ms with 122 bones each | 10 ms |
| planted foot, farthest slide over nine courses | 1.5 cm (45 cm without the lock) | 2 cm |
| path error at 1 s, while the input stays the same | 7.6 cm | 10 cm |
| memory, 10 minutes of motion | 2.9 MB | |

## People (`addons/aaa_character`)

`AaaHead` puts a head together from a folder: `folder` (with `head.glb`, `head.json`, `head.rig`, skin maps and
`*.hair` grooms),
`iris_tint`, `cloth_tint`, `skin_profile`, `hair_density` (see `AaaHair` below). The camera's or world's Compositor needs an `AaaSkinScatter`.
The parts also work alone, on any mesh:

- `AaaSkinScatter` (CompositorEffect, Forward+): spreads the light that fell on skin by Burley's diffusion profile, in
  real millimetres. `profiles` holds four (light skin, dark skin, the white of an eye, wax) as millimetres for red, green and blue;
  `world_scale` for worlds not in metres; `samples`. Only materials with `skin.gdshader` (or eyes) are touched.
  Call `AaaSkinScatter.fit_lights(scene)` once your lights are there: with Godot's own `shadow_transmittance_bias`, red
  lines glow between fingers when a light is behind them. It sets that to 0 on lights that still have Godot's value.
- `skin.gdshader`: `profile`, `transmission` and `transmission_tint` (light through ears and nose), maps for albedo, normal and roughness/oil/cavity.
- `eye.gdshader`: a refracting cornea over a flat iris; put it on a ball whose +Z is the gaze. `tip` and `iris_radius`
  in metres, `pupil`, `lid_shade`.
- `AaaHair` + `hair.gdshader`: strands from a `.hair` file, lit fibre by fibre (reflection, light through, inner bounce).
  The file says for every point of a strand how much light reaches it through the hair about it and from which side, so hair
  is dark inside and lit where the light comes from; `depth_shade` sets how much, `pass_through` how much goes on from strand
  to strand and takes their colour. Files from before this (`AHR2`) still load, evenly lit.
  `root_pigment` makes hair darker and redder where it has just grown (0 is one colour; heads made up from a file get 1.1,
  less with grey hair), and `root_reach` says how far from the skin that goes. `forward` sends the light that strands pass on
  the way it came (0 to all sides alike; such heads get 1): a gold edge on blond hair with a lamp behind it, deeper colour in front.
  `density` is the share of the strands to build, a quarter unless a game asks for more (`AaaHair.USUAL`). They are picked evenly
  over the head and drawn wider for those left out, so the hair stays as full: from about 1.5 m away it looks like all of it, at half a
  metre strands and stubble are coarser. **For a close-up ask for all of it:** `body.put_on_head(folder, 1.0)`, or `hair_density = 1.0` on
  an `AaaHead`, also later (building it takes 2 s and stops the game meanwhile, a quarter 0.5 s). That is up to 2.6 million triangles, drawn
  again for shadows, and 160 MB a head against 40; brows and lashes are always whole. `shadow_share` is how many strands cast shadows (light goes through real hair) and
  `sky_scatter` how much sky light they pass on.
- `cloth.gdshader`: weave by position (no UVs needed), fuzz at grazing angles. With `use_uv` and `stitches` it draws the
  hems, seams and ribs that `sew.py` puts in a map.

`AaaWardrobe` puts clothes, hair and other things on a body with a `Skeleton3D`:

```gdscript
var wardrobe := AaaWardrobe.new()
wardrobe.skeleton = $Body/Skeleton3D
wardrobe.body = $Body/Skeleton3D/Skin
add_child(wardrobe)
wardrobe.wear(&"coat", preload("res://coat.glb").instantiate(), [covered])  # covered: a byte per vertex of the skin
wardrobe.wear(&"hat", preload("res://hat.glb").instantiate(), [], &"Head")  # no bones of its own: fixed to one
var coat := wardrobe.take_off(&"coat")                                       # as it was, to free or wear again
```

- A part follows the body's bones with the same names, also what hangs on a `BoneAttachment3D`. It has to be modelled on
  the same rig; other bones, their order and where the rig is in its scene don't matter.
- Bones that only the part has are added to the body's skeleton and stay there after it is taken off.
- Skin covered by any part is left out of the body, in every level of detail. With an engine that has `TrimmedMesh` the
  body's memory is shared; otherwise each change copies the body. Working out what a part covers is up to you for now.
- Not done: a `SkeletonModifier3D` in a part goes on moving the part's own skeleton, not the body's.

`AaaBodySliders` changes the shape of a body, everything worn on it and its bones together:

```gdscript
var sliders := AaaBodySliders.new()
sliders.skeleton = $Body/Skeleton3D
sliders.wardrobe = wardrobe                                                   # what is put on later gets the same shape
sliders.sliders = {"height": ["height_down", "height_up"]}                    # blend shapes shown at -1 and 1
sliders.bone_moves = {"height_up": {"Hips": Vector3(0, 0.07, 0)}}             # and where they put the bones, in metres
add_child(sliders)
sliders.set_slider("height", 0.6)                                             # also a property, slider/height
```

- Body and parts need blend shapes with the same names. A part without them keeps its form and goes with the bones, so it
  fits only small changes. Hard things (a badge) go with their bone, not outward with a fuller body, unless they have the shapes.
- A bone without a move goes with the one above it. `AaaBodySliders.measure_moves(body, skeleton, shapes)` works the moves out
  from the skin if a body came without them. On one body half of the bones were within about 2 mm, the worst 2.3 cm off.
- The skeleton's rests change. An animation that sets bone positions, not only rotations, overrides that for its bones.

`AaaSkinLook` gives one character a skin of its own, although characters from one scene share their materials:

```gdscript
var look := AaaSkinLook.new()
look.character = $Body
look.wardrobe = wardrobe                          # skin that comes with a coat gets the tone while it is worn
look.materials = ["skin"]                         # names of the skin materials in the model; skin.gdshader always counts
look.painted = Color(0.73, 0.56, 0.45)            # the tone the texture was painted in
look.tone = Color(0.37, 0.25, 0.18)               # and the one to show; freckles and lips change in proportion
look.settings = {"roughness": 0.6}                # anything else the material has, by name
add_child(look)
```

- Each character gets a copy of the material. Textures and shader stay shared.
- A tone far from the painted one also stretches what the texture lacks: palms, soles and lips of a dark skin are not just
  a darker light skin. `profile` 1 is the scattering of dark skin; there are four profiles for the whole scene.
- `tests/test_skin_look.py` changes one of two people from one scene in every way above. The other keeps every vertex and pixel.

The face moves:

- `set_expression("mouthSmile_L", 0.8)`: 55 expressions with ARKit's names (`expressions()` lists them), 16 at once. Each is
  also a property, `expression/<name>`, for an AnimationPlayer or a face-capture stream.
- `gaze` (degrees to the wearer's left and up) or `look_at_point(world)` turns the eyes; the lids go with them.
- `mount`, `follow_neck` and `neck_movement`: for a head on another body's neck, see `--neck` below.
- `alive` (0 to 1): blinks, small jumps of the eyes, slow play in brow and mouth. `alive_seed` keeps two heads apart.
- **Lip sync (`aaa lipsync`, `AaaLipSync`)**: `aaa lipsync FILE.wav [--text "..."] -o FILE.visemes.json` produces
  60 fps coarticulated 12-viseme curves (`sil`, `PP`, `FF`, `TH`, `DD`, `KK`, `CH`, `SS`, `RR`, `AA`, `EE`, `OO`)
  using numpy only (acoustic formant/band classification alone, or English letter-to-viseme rules + DTW forced
  alignment when `--text` is given), with full bilabial closure (`p, b, m`) and a biomechanical jaw speed limit
  (8.0 normalized units/s). `AaaLipSync` plays those curves on `AaaHead` (blending over expressions via
  `apply_speech`/`clear_speech`), a `MeshInstance3D` with ARKit blend shapes, or any face via its editable
  `viseme_map` (12 visemes to the 55 ARKit names), synced to `AudioStreamPlayer(3D/2D)` by the latency-compensated
  audio clock (zero drift, `set_process(false)` when silent, zero per-frame heap allocations). For unprepared speech,
  `play_live()` provides a clearly marked lesser fallback (`Mode.LIVE_FALLBACK`) driven by an
  `AudioEffectSpectrumAnalyzer`.

The expressions live on the face kit's own coarse mesh, in `head.rig`; skin, teeth, tears and every strand follow one of
its triangles in the vertex shader (`rig.gdshaderinc`, `AaaFaceRig`). For another mesh on the head (glasses, a scar), include
that file and tie its vertices the way `build_head.py` does. Blend shapes of the finished head would be 64 MB; this is 4.6.
Limits: Godot's motion vectors do not see it, so expect some ghosting under TAA and FSR 2 on fast movement.

`mouth.gdshader` tells tongue, gums, lining and teeth apart by the kit's polygon numbers and follows the lips on the rig:
they decide how much sky a spot inside the mouth sees and where their shadow falls, as shadow maps are too coarse for it. It
only works on heads from `build_head.py`. The tongue rests; no expression moves it. Pictures: `docs/images/portrait-mouth.jpg`
(before, now, path traced).

Wrinkles come with the expression: `face_folds.png` holds every fold fully formed (forehead, frown, nose, crow's feet,
under the eyes) and the rig says how much of them shows, measured from how far each expression squeezes the skin across
them (`folds.py`). `fold_strength` on `skin.gdshader` scales them: about 0.4 for a young face, 0 for none.

A head without a scan gets painted skin (`person_skin.py`) that follows the person file: `melanin`, `redness`, `freckles`,
`oil` and `age`. With age some folds stay in the resting face (`folds.rest`) and the face itself
sags (`ageing.py`). The skin
under hair is shaded (`groom.shade_scalp`), nostrils and ears are darkened by how little they see (`openness.py`), and
`head.json` says which scatter profile the skin has and how white the eyes are. `skin_profile` -1 takes the head's own.

Exports must include `*.hair`, `*.rig` and `*.json` ("Filters to export non-resource files"; `aaa export` without a
preset of your own does). Import `head.glb` with
light baking set to Dynamic (the lightmap unwrap this project defaults to drops thin triangles at the eyelids and ears)
and mesh compression off (it rounds the triangle numbers in UV2).

Make a head (Blender's Python with scipy, Pillow and numpy; a clone of
[ICT-FaceKit](https://github.com/ICT-VGL/ICT-FaceKit), MIT, for the topology). Same inputs give the same files:

```bash
cd aaa/blender/character; SCAN=../../sources/character/scan
python fit_scan.py $SCAN/head_scan_13.gltf $SCAN/landmarks.json <ICT-FaceKit>/FaceXModel fit.npz     # 15 s
python build_head.py <ICT-FaceKit>/FaceXModel ../../game/slices/portrait/head --scan $SCAN/head_scan_13.gltf \
    --photo $SCAN/head_scan_13_baseColor.jpg --fit fit.npz --size 2048                               # 4 min
python build_head.py <ICT-FaceKit>/FaceXModel ../../game/slices/portrait/_e --person people/goatee_45.json --size 2048
python shared_maps.py ../../game/addons/aaa_character/textures                                       # iris, white, knit
aaa build res://slices/portrait/build_portrait.gd
python portrait_reference.py ../../game reference.png --view view_1_portrait                         # Cycles, 1 min
python portrait_reference.py ../../game smile.png --view view_2_close --face mouthSmile_L=0.8,mouthSmile_R=0.8
```

`--person` makes up somebody instead of using a scan: a JSON file with any of the settings in `person.py`. Such a head is
nobody's likeness and needs no credit. The `seed` decides the bones of the face. Choose it before building: this draws
40 clay faces with the person's other settings in a minute, the first seed at the top left, then along the rows
(`docs/images/portrait-candidates.jpg`):

```bash
python candidates.py <ICT-FaceKit>/FaceXModel people/short_beard_38.json faces.jpg --first 1000
```

Seven examples are in
`blender/character/people/` (`docs/images/portrait-people.jpg`; `docs/images/portrait-skin.jpg` shows three before and after the skin of 2026-12-22).
`sex` makes a face a woman's or a man's ("female" or "male"): the kit's average is moved until women and men differ in eleven
sizes as 3,997 measured people do (NIOSH survey of 2004; `sexes.py` lists the sizes and what is our estimate: brow, eyebrows,
eyes and chin), and what the seed drew towards the other sex is mostly taken out. It also changes the defaults of `brow_ridge`, `lips`, `lean`
and `brows`, and women get no beard shadow. Without it the face lies between the two, as before. It moves the face of a seed, so
draw `candidates.py` again.
`brow_ridge` sets how far the bone over the eyes stands out: about 0.1 for women, 0.5 to 1 for men;
`lean` how hollow the cheeks are, `lips` how full the lips (0.5 is the kit's own; thin ones are 0.1 to 0.3). `hair_style` names
a haircut, see below. `docs/images/portrait-daylight.jpg`, `portrait-shade.jpg` and `portrait-level.jpg` show three examples before
and after the eyes, mouths and cheeks of 2026-12-22. `--size 4096` needs more
than 15 GB of memory, 3072 about 9 GB, 2048 about 4 GB. `--light` leaves out the subdivision: 55,000 triangles
instead of 141,000, hair not counted, for people a few metres away. To look at heads and expressions:

```bash
godot --path aaa/game --script res://slices/portrait/shoot.gd --resolution 800x800 -- \
    /tmp/shots view_1,view_2 res://slices/portrait/head "rest:" "smile:mouthSmile*=0.8;gaze=10/0"
```

#### Haircuts

`hair_style` is a file in `blender/character/cuts/`, or the name of a JSON file of your own next to the person's (ending
in `.json`). A new cut needs no code. There are:

| | |
|---|---|
| Short | `bald`, `buzz`, `crop`, `fringe_crop`, `high_and_tight`, `pixie`, `pompadour`, `short`, `skin_fade`, `spiky`, `swept`, `undercut`, `mohawk` |
| Long | `bob`, `half_shaved`, `long`, `long_fringe`, `mullet` |
| Tied | `bun`, `high_tail`, `tied`, `top_knot` |
| Curls and coils | `afro`, `coily`, `curly`, `ringlets` |
| Plaited | `box_braids`, `cornrows`, `locs`, `twists` |

```json
{
  "about": "Textured crop on top; the sides fade from bare skin over the ear.", "strands": 104, "points": 7,
  "areas": [
    {"where": "top", "blend": 1.5, "length": {"top": 3.8, "front": 3.2, "sides": 2.6},
     "comb": {"crown": 0.8, "forward": 1}, "lift": 0.55, "volume": 1.3, "texture": {"like": "choppy", "lock": 0.9}},
    {"length": {"up": [[-22, 0.05], [-6, 0.15], [10, 0.5], [24, 1.6]]}, "taper": false, "comb": {"down": 1}}
  ]
}
```

The first area that holds a place on the scalp decides what grows there; the last one has no `where` and takes what is left.
Lengths are in centimetres. A setting that does not exist stops the build and is named.

| In an area | |
|---|---|
| `where` | `all`, `fringe`, `top`, `crown`, `sides`, `back`, `nape`, or limits that all have to hold: `round` [from, to] degrees from the nose (0) to the nape (180), `up` [from, to] degrees over the brows, `over` or `under` a line of [round, up] points, `across` [from, to] centimetres to the wearer's left of the middle, `side` "left" or "right", `edge` [from, to] centimetres inside the hairline. `{"area": "top", "round": [0, 90]}` narrows a named one; a list means any of them. The ear is at 92 to 108 round, -17 to -40 up |
| `blend` | centimetres over which it mixes with the next areas; 0.3 is a clipped edge |
| `length` | a number; `top`, `front`, `sides`, `nape` for those places; a table of [place, length] by `up`, `round` or `edge` (a fade); or `to` a landmark (`brow`, `eye`, `nose`, `mouth`, `chin`, `neck`, `shoulder`, `chest`) `plus` some centimetres |
| `comb`, `then` | ways and how strongly each counts: `crown` (round the whorl), `parting`, `down`, `up`, `forward`, `back`, `left`, `right`, `middle` (to the middle line), `out` (off the head), `tie`. `then` is the way the tips go |
| `lift`, `stand`, `volume` | how upright it leaves the skin; how far it keeps its way clear of the head (1 for a mohawk); how far off the skin the outer hair lies |
| `stiff`, `weight`, `taper` | keeps its direction; hangs; `false` leaves out the clipping towards ears and nape |
| `texture` | `sleek`, `soft`, `choppy`, `wavy`, `curly`, `coily`, or `{"like": one of them, ...}` with `lock` (size), `pull`, `fray`, `ends` (0 blunt), `curl` [radius, pitch] `whole` (curls run through whole locks), `ribbon` (0.6 winds each lock into a hollow ringlet that covers 0.6 of every turn) and `start` (centimetres from the root to the first turn). Ringlets need about seven `points` a turn |
| `plait` | `kind` "plait", "twist" or "loc", `across` (the patch each takes), `thick`, `turn`; `rows` true for plaits along the scalp |
| `bare` | `true`: nothing grows |

For the whole cut: `strands` a square centimetre, `points` a strand, `width` in metres, `top` (what a person's
`hair_length` replaces; without it the cut has one length), `parted`, `over_edge` (long enough to hide its own hairline),
`kink` (how curled a beard grows with it) and `tie` (`round`, `up`, and the length of the `tail` or the radius of a `bun`).
Curls need five points a turn. A cut is held to 100,000 strands and 13 MB; hair never hangs before the eyes.

A made-up head can sit on a body that already exists, with its own neck, skeleton and clothes. Measure a ring of points
around that neck and the skin colour there, write them to a JSON file (`neck.py` describes it) and build with
`--neck body.json`. The head's neck then ends exactly on the ring, with the body's slope and colour, and goes on for 8 mm
inside. Measure it as the game draws the body: multiply the colours by any tint of its shader, and if its skin reflects
lights less than ours, say so with `shine` (`docs/images/portrait-other-shader.jpg`: before and after). In the game, hide the body's own head above the ring and hang the new one from the head bone:

```gdscript
var strip := func(pose: Transform3D) -> Transform3D: return Transform3D(pose.basis.orthonormalized(), pose.origin)
var bone: Transform3D = strip.call(skeleton.global_transform * skeleton.get_bone_global_pose(head_bone))
head.global_transform = bone * head.mount
head.follow_neck(neck_now, bone, neck_at_rest, head_at_rest)  # all four stripped of scale the same way
```

`follow_neck` bends the lower neck with the body's neck bone (in the vertex shader, hair too); call it whenever the pose
changes. Without it a turned head opens a gap at the ring. Put the ring under the chin and where the body's skin follows
the neck bone almost alone, usually 5 to 7 cm under the head bone. Give the file `shoulders` too (`build_body.py` does):
long hair then lies on them and on the clothes instead of going through. It lies as for a head held straight over hanging
arms; it does not move when the pose does. Give the skin of both parts `skin.gdshader` and the same
profile. Pictures, at rest and turned, and last a turned head without and with `follow_neck`: `docs/images/portrait-neck.jpg`.
The bodies in that picture, with their heads replaced by ours, are by [Renderpeople](https://sketchfab.com/renderpeople) under
[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/):
[Nathan Animated 003 - Walking 3D Man](https://sketchfab.com/3d-models/nathan-animated-003-walking-3d-man-143a2b1ea5eb4385ae90a73657aca3bc),
[Manuel Animated 001 - 3D Dancing Man](https://sketchfab.com/3d-models/manuel-animated-001-3d-dancing-man-e65e0fef4e0743868c8d5bff36d61116) and
[Eric Rigged 001 - Rigged 3D Business Man](https://sketchfab.com/3d-models/eric-rigged-001-rigged-3d-business-man-a46bc9f67aaa415bb4f3241eef900e7f).
The models themselves are not in this repository.

Make a whole body from measurements (numpy and scipy, no Blender; one to two minutes). What you leave out is what people with the given
measurements have on average, from a survey of 6,068 people (ANSUR II; `tape.py` lists the measurements). The mesh and its
shapes start from [MakeHuman's](https://github.com/makehumancommunity/mpfb2) (CC0), fetched at a fixed commit into
`~/.cache/aaa/makehuman` (or `AAA_MAKEHUMAN_CACHE`). `anatomy.py` makes the skin four times as fine and adds what that mesh
lacks: kneecaps, elbows, ankles, wrists, knuckles, collarbones, shoulder blades, spine, tendons and muscles, clearer on lean
and strong people, softer on heavy ones. `body_normal.png` holds what is finer than the mesh.
`body_skin.py` paints the skin for the same person as the head: pale, creased palms and soles, redder joints, veins, freckles and
moles, nails, and a small tile of pores. It ends at the neck in one even colour that the head's neck runs into. `--size` is the
width of its maps (4096 texels unless given). Put `AaaSkinScatter` on the Compositor, or the skin looks flat. Same inputs give
the same files:

```bash
cd aaa/blender/character
python build_body.py <body dir> --sex female --measure stature=1.70 weight=62 --person people/long_hair_27.json
python build_head.py <ICT-FaceKit>/FaceXModel <head dir> --person people/long_hair_27.json --neck <body dir>/neck.json
```

```gdscript
var body := AaaBody.from("res://people/anna/body")   # or a folder outside the project
body.wear("suit")                                    # the shirt (or --suit vest) and shorts built with it
body.put_on_head("res://people/anna/head")           # it bends with the neck by itself; add 1.0 for every hair in a close-up
body.sliders.set_sliders({"height": 0.5, "weight": -0.3})
```

The full body stays what everything is made from and measured on. A game shows lighter versions, which `build_body.py` makes
with it (`thinner.py`) from the same measurements:

| `body.level` | Triangles of skin + plain head | Vertices | Off by at most | Shown from about, 1080 pixels high, 50 degrees |
|---|---|---|---|---|
| 0, `body.glb` | 73,600 + 33,700 | 56,000 | | `AaaBody.from(folder, true)` only |
| 1, `body_1.glb` | 50,000 + 20,000 | 36,800 | 0.5 mm | close-up |
| 2, `body_2.glb` | 25,000 + 10,000 | 18,800 | 1.5 mm | 1.8 m |
| 3, `body_3.glb` | 11,000 + 4,500 | 8,600 | 3 mm | 3.8 m |
| 4, `body_4.glb` | 3,500 + 1,500 | 3,000 | 8 mm | 10.5 m |

A lighter version has some of the full one's points, and none is moved, so maps, bones, sliders, joint shapes, the neck's ring
and the list of covered skin stay right. "Off" is what 99.9% of the skin stays within, in bent poses and other sizes too.
`AaaBody` picks the level by the size on the screen, so that it is no more than `pixels` (1) off, and its suit goes with it.
`fixed_level` keeps one. At level 4 the helpers below rest, all but `solid_body`. In an engine without `LimbCollisionSolver3D` that
is slow, so there it rests at level 4 too, and works every other frame at level 3;
`far_helpers = true` keeps them all at work. Resting and changes of level leave `active` and `influence` of these helpers and
of the joints as a game set them; `influence` is less only in the quarter of a second in which a helper lets go or comes back. The level goes by the camera of the viewport that the body is in. Real heads, hair
and clothes sewn from patterns have no lighter versions yet. `body_levels_check.gd` compares the levels, `aaa body-bench` times
them.

Shoulders, elbows, wrists, hips, knees and ankles keep their thickness when they bend, and the shirt and shorts with them:
`bending.py` works out 36 blend shapes, and `AaaBody` gives each joint a `PoseDriver3D` (engine `aaa/4.7`) that shows them. In
an engine without that class the joints bend as before.

Before those, five modifiers change what an animation left undone, by what was measured in people. `AaaBody` has one of each; `active = false` turns it off:

| | What it does |
|---|---|
| `body.joint_limits` | `AaaJointLimits` keeps every joint within what people can do: a wrist folds to 72 degrees at most, a knee does not bend back, a fingertip does not come out at the back of the hand, a leg goes back by 36 degrees and an arm by 60. The bones of the back share one limit (85 degrees forwards, 50 turned), and so do neck and head. Walks, runs, turns and crouches recorded from people come through unchanged. The angles and where they come from are in the script |
| `body.pelvis` | `AaaPelvis` rolls the pelvis along with a raised thigh, 18% of the way from the first degree on, and rounds the lower back, so that buttock and thigh move as one. Legs and chest keep the direction of the pose, and it only adds what an animation does not roll the pelvis by itself |
| `body.collarbones` | `AaaCollarbones` lifts the shoulders with the arms, by what was measured in people: about 10 degrees up and 20 back over the whole way. The arms keep pointing where the pose points them, and it only adds what an animation does not lift the collarbones by itself |
| `body.solid_body` | `AaaSolidBody` keeps forearms and hands, to the fingertips, out of the trunk, the head and the legs, and moves them no more than that takes; the wrist bends too, up to the 54 degrees of daily life. The outline is measured on the skin, follows the sliders and knows the body's own clothes; `gap` leaves room for others. A hand that an animation leads through a leg slides over it instead, and goes back at up to `quickest` (1 m/s). Call `settle()` when a pose has nothing to do with the last one. It does not know the other arm, other people or things. An engine with `LimbCollisionSolver3D` (`aaa/4.7`) does the work itself, about 30 times faster; `solid_body_check.gd` compares the two |
| `body.forearms` | `AaaForearms` shares out the turn of a hand along the forearm over three twist bones (`LeftLowerArmTwist1` to `3`), as the two bones in it do, so that neither wrist nor elbow is wrung out |

`AaaFist.close(body.skeleton, "Left")` closes a hand to a fist: fingertips on the palm, the thumb across index and middle
finger. A third argument from 0 to 1 closes it partly.

On another character, add them to the skeleton in this order, before its `PoseDriver3D` nodes. `AaaJointLimits`, `AaaPelvis` and
`AaaCollarbones` need only the humanoid bones, `AaaForearms` the twist bones, `AaaSolidBody` the `tubes` and `forearm` of a `body.json` (`solids.py`).

Its bones have the names and axes of `SkeletonProfileHumanoid`, so animations made for that play as they are. The sliders
(`height`, `weight`, `muscle`, `chest`, `depth`, `waist`, `hips`, `thighs`, `calves`, `neck`, `legs`, `shoulders`, `arms`, `hands`,
`feet`) keep the neck's ring as it is, so any head goes on staying put. `height` and `weight` go from the 5th to the 95th
percentile. The survey is of soldiers: few of them are very heavy, and none is a child or old. `body_check.gd` measures and
draws bodies.

### Clothes from flat patterns (`sew.py`)

`sew.py` cuts a garment for a body that `build_body.py` made, sews it on that body in a cloth simulation and lets it hang:

```bash
cd aaa/blender/character
python sew.py <body dir> t_shirt --over suit     # over the shorts and shirt that were built with the body
```

```gdscript
body.wear("suit")
body.wear("t_shirt", &"top")
```

It writes `t_shirt.glb` and `t_shirt_stitches.png` into the body's folder, and in `body.json` which skin the garment hides.
It takes about two minutes, needs no Blender, and the same inputs give the same files. `--spacing` is the width of the
cloth's triangles (0.01 m, about 18,000 to 20,000 triangles for a T-shirt), `--part` another name for the files. The colour is
`albedo_tint` of the material on the garment's mesh.

A garment is a JSON file: one of `garments/`, or a path to your own. Its lengths are worked out from the wearer's
measurements, so one file fits everybody:

| | |
|---|---|
| `sizes` | lengths in metres, from `chest`, `hips`, `neck`, `shoulders`, `stature` and each other: `"half": "chest / 4 + 0.025"` |
| `pieces` | outlines of straight edges and curves. `mirror` draws half a piece, `pair` cuts one for each side, `on` says where it starts on the body |
| `seams` | which edges are sewn together |
| `fits` | a size that is changed until two rows of edges are as long as each other, as a sleeve and its armhole |
| `finish` | for each edge a `hem` (how wide it is folded over) or rows of `stitch` (metres from the edge) |
| `rib`, `thick`, `stiff` | for a collar: the edge that its ribs start at, how far it stands out, how many times as stiffly it folds |
| `fabric` | `weight` (kg a square metre), `stretch`, `bend` |

The garment has the body's bones, sliders and joint shapes. For raised thighs it gets shapes of its own: the legs rise under
the cloth in the simulation and push it onto the lap (engine `aaa/4.7` with `PoseDriver3D`). It does not swing yet.

A new scan needs 68 face landmarks (Multi-PIE order) in its own space: `landmarks.json` shows the format.

Against that reference (1000 x 1000, linear, llvmpipe, 2026-12-22), Godot minus Cycles in stops of green light, front view:
cheek +0.04, forehead +0.05, scalp hair -0.04, beard +0.14, neck +0.11, shaded cheek -0.18, shirt -0.14, shirt in shadow
-0.37. Side view, mostly in shade: cheek -0.15, side hair -0.17, ear -0.21, nose -0.23. SSIM: cheeks and nose 0.95, forehead
0.99, whole face 0.91, scalp hair 0.64. GPU time is not measured yet.

Lighting a person: a spot's shadow edge is much sharper than its `light_size` should give; `shadow_blur` 5 matches the
path-traced edge (it leaks at narrow gaps, such as a collar with a light behind it). With a plain colour background, dim
the sky with its material's `energy_multiplier`, not `background_energy_multiplier`: stock Godot 4.7.2 applies that one
twice to sky light (0.45 gives 0.2), our engine once. Pictures: `docs/images/portrait-vs-cycles.jpg`,
`docs/images/portrait-expressions.jpg`, `docs/images/portrait-wrinkles.jpg`.

## Hit reactions and ragdoll blend (`addons/aaa_motion`)

Physics-driven hit reactions and full-body ragdoll hand-back layered over animation as `SkeletonModifier3D` nodes (G10).
Both nodes are game-agnostic, carry no autoload, never enable `_process` or `_physics_process`, and set `active = false`
whenever idle so `Skeleton3D` skips them in C++ at 0 ms cost.

- `AaaHitReaction` (`hit_reaction.gd`, extends `SkeletonModifier3D`): add as a child of `Skeleton3D`, optionally tune
  per-bone springs and swing-twist limits via `configure_bone(...)` or `configure_humanoid_defaults()`, and call
  `apply_hit(bone_name, world_impulse, world_hit_point, propagation_depth, propagation_falloff)` or
  `apply_local_angular_impulse(bone_idx, local_omega)`. Impulses inject angular velocity into the struck bone and
  attenuate up parent joints and to immediate children; multiple hits add linearly inside joint limits. Active bones
  integrate an exact closed-form damped harmonic oscillator in bone-local exponential-map coordinates (one analytical
  step per bone inside limits, fine per-bone substepping only on ticks crossing a swing/twist limit, so 30 and 144 fps
  agree within 5 mm), clamp strictly to anatomical swing-twist limits, and blend back to the underlying animation within
  `blend_out_time` (default 0.5 s, within 1 mm). Zero per-frame heap allocation; budget <= 0.05 ms per active hit
  character, 0 ms when idle. Signals: `hit_applied`, `hit_finished`. Set `debug_draw = true` to draw per-bone strain
  colors and the last impulse vector (zero cost when false or idle).
- `AaaRagdollBlend` (`ragdoll_blend.gd`, extends `SkeletonModifier3D`): add as a child of `Skeleton3D` after
  `PhysicalBoneSimulator3D` and bind `simulator`, `animation_player`, and `character_root` via `setup(...)` or NodePath
  exports. `start_ragdoll(world_impulse, hit_bone_name, world_hit_point)` clears any sibling `AaaHitReaction`, zeroes
  stale body velocities, activates `PhysicalBoneSimulator3D`, tracks pelvis speed until settled (`ragdoll_settled`), and
  caches live world-space bone poses. `start_get_up(clip_override)` snapshots every bone in world space, detects supine
  vs prone from `hips_forward_axis`, samples the opening `clip_match_window` of `get_up_back` / `get_up_front` to match
  start time and spine yaw, probes the floor beneath the hips, moves `character_root` to match (preserving scale),
  re-expresses the captured ragdoll pose in the new skeleton space (0 mm frame-0 pop), stops physics, and smoothsteps
  into the get-up clip (capped by `max_blend_speed` and per-frame `max_frame_jump_m` so no bone jumps > 5 cm in a
  frame at 30 or 60 fps). Signals: `ragdoll_started`, `ragdoll_settled`,
  `get_up_started`, `get_up_finished`, `state_changed`. Set `debug_draw = true` to draw live ragdoll/blended skeletons,
  captured ghost pose, and root alignment arrow.
- Headless check: `godot --headless --path game --script res://addons/aaa_motion/hit_check.gd` (prints
  `BUILD HITREACTION {json}`; tested by `tests/test_hit_reaction.py`).

## State replication and bandwidth (`addons/aaa_net`, G19)

`AaaReplicator` is an opt-in RefCounted host/client replicator: no autoload or idle process hook.
Create one replicator per endpoint, register object types in the **same order and with the same field schema**
on host and clients, and bind a connected/connecting Godot `MultiplayerPeer` using a dedicated channel.
Only call `step_server(delta)` on the authority and `step_client(delta)` on clients.

```gdscript
var host := AaaReplicator.new(true)
host.tick_rate_hz = 20.0
host.bytes_per_tick_budget = 320
host.relevance_radius_m = 250.0
var fields: Array[Dictionary] = [
    AaaBitStream.field_pos3(&"pos", Vector3(-250, -20, -250), Vector3(250, 80, 250), 0.01, true),
    AaaBitStream.field_quat(&"rot", 10, true),
    AaaBitStream.field_int(&"value", 0, 100),
    AaaBitStream.field_bool(&"active"),
]
var type_id := host.register_type(&"object", fields)
host.reserve(1000)
host.bind_multiplayer_peer(enet_peer)
var object_id := host.spawn_object(type_id, Vector3.ZERO)
host.set_field(object_id, 1, Quaternion.IDENTITY)
host.set_field(object_id, 2, 20)
# Each client registers the identical schema and uses AaaReplicator.new(false).
# Host can set_client_view(peer_id, position) to update relevance.
# Client reads get_field_authoritative(object_id, field_index) or get_field_interpolated(...).
```

Call `reset_bandwidth_stats()` before sampling a fixed-rate, fixed-client-count window.
`get_bandwidth_report()` provides `per_client_kbps` (time-averaged snapshot payload),
`per_client_peak_kbps` and `peak_client_kbps` (maximum single-client tick-normalized payload rate
over the entire measurement, not just the retained graph), and `peak_client_mean_kbps`
(highest individual time average). `peak_tick_kbps_per_client` is the peak across ticks of the
**aggregate mean** over clients. Rate is kbit/s decimal; 320 bytes × 20 updates/s × 8 = 51.2 kbit/s.
These metrics include snapshot protocol headers/padding but **not** ENet/UDP/IP transport overhead or
client ACK traffic. Use a separate packet capture for total wire usage; no anti-cheat or prediction/rollback
is provided. A shared peer/channel must be polled by the application if other channels are queued.

Deterministic loss/reordering/jitter verification: `aaa build res://addons/aaa_net/net_check.gd`,
`pytest -q tests/test_net.py`. Real LAN smoke (eight independent ENet clients in one process on another
machine; choose an unused UDP port and use a private bind address):
```sh
godot --headless --max-fps 120 --path game --script res://addons/aaa_net/net_lan_check.gd -- server BIND_IP PORT
godot --headless --max-fps 120 --path game --script res://addons/aaa_net/net_lan_check.gd -- client SERVER_IP PORT
```
The LAN harness verifies exact final state for 8,000 object/client pairs and movement reception, not WAN loss or security.

## Shadow tuning (`AaaShadowTuning`) and contact shadows

**Which to use (measured 2026-12-23, software renderer).** Tune the sun's shadow map first: `AaaShadowTuning.tighten(sun)`
(`addons/aaa_render/shadow_tuning.gd`) sets a directional light's bias, normal bias and blur (0.06, 0.6, 0.6). Nothing
calls it by itself. On real assets (`slices/contact/assets_check.gd`: a railing, a fence, a ladder, a rack, a crate,
chairs and plants from `assets/polyhaven`, the pool sun's shadow settings, 4096 atlas, 960x540, no MSAA) it halves the
error on the pixels shadows change, as mean linear luminance error against a 16384 shadow map fitted to the view
(26,821 pixels; a reviewer reproduced these to the fourth digit):

| Setup | Shadow pixels | Whole frame |
|---|---|---|
| no effect | 0.0435 | 0.00239 |
| `AaaShadowTuning` only | **0.0197** | **0.00118** |
| engine contact shadows, length 0 / 1 / 2 | 0.0496 / 0.0532 / 0.0544 | 0.0036 to 0.0042 |
| engine, length 2, thickness 0.003 | 0.0449 | 0.00264 |
| engine, length 2, thickness 0.03 | 0.0636 | 0.00759 |
| engine, length 2, blur 0 / 4 | 0.0535 / 0.0528 | |

The engine's own contact shadows (this fork's master only: `rendering/lights_and_shadows/contact_shadow/enabled`, which
4.7.2 and `aaa/4.7` do not have) move the frame further from the reference than having none. On Thor's integrated AMD
GPU (RADV, 960x540, one process per case, 3 rounds, median, 2026-12-23) they cost 3.05 ms off, 6.19 ms at length 2
(+3.1) and 4.28 ms at length 0 (+1.2); they change 1.9% to 2.7% of the pixels and score 0.0471 (length 0) and 0.0611
(length 2) on the shadow pixels against 0.0386 with nothing. Do not switch them on to ground props; tune the shadow map.

A screen-space add-on (`AaaContactShadows`, a CompositorEffect marching a ray per pixel through the depth buffer) was
built for this and left out: on these assets it changed 0.07% of the pixels and the error stayed 0.0438; its only gain was
on a synthetic stair of 2 cm slats (0.088 to 0.040), at +0.8 to 1.0 ms on the iGPU. It can come back when a real scene
needs it (commit 8a44751d5b of the PR that carried it, fork #203). Picture of the cases:
`docs/images/contact-shadows-assets.png`.

Reproduce: one case per process, because toggling the engine's project setting in one process gave order-dependent frames:

    godot --path game --script res://slices/contact/assets_check.gd -- out.png '{"msaa":0,"tight":true}'

Case keys are in the script's header (`engine`, `length`, `thickness`, `blur`, `tight`, `reference`, `msaa`); it prints
`GPU_MS`. `slices/contact/assets_compare.py DIR off reference tight` scores the frames. `pytest tests/test_contact_shadows.py`
renders `off`, `tight` and `reference` and checks tuning closes at least 30% of the error.

llvmpipe leaves the depth buffer empty at 2x MSAA, so a screen-space effect does nothing there: use `"msaa":0`.

## Motion blur (`AaaMotionBlur`)

`AaaMotionBlur` (`addons/aaa_render/motion_blur.gd`) is a CompositorEffect that blurs each pixel along its own path on
screen, as a film camera's open shutter does. Put it on the Compositor after AaaAutoExposure and before AaaLens (the
grain must stay sharp). `shutter_angle` is how long the shutter is open: 180 is cinema's half frame, 0 is no blur, and
then the renderer is not asked for motion vectors either. `samples` (taps a pixel; AaaQuality takes at most 8 on LOW and
16 on MEDIUM), `max_blur` (longest smear each way, share of the frame's height), `camera_amount` and `object_amount`
(turn the camera's blur off for players who get motion sick and keep the objects'), `min_fps` (a hitch does not lengthen
the smear below it), `debug_view`. A camera that jumps is not smeared (`cut_distance`, `cut_angle`); a cut too small to
see that way needs `cut()`. Forward+ only.

It works from Godot's motion vectors and works out the ones Godot leaves out: the sky, and under FSR 2 everything that
does not itself move. Passes: prep (smear and distance per pixel) -> longest smear per tile, across then down -> longest
that can reach each tile -> gather. It runs before TAA and FSR 2.

`aaa motion-blur` measures it against the truth. At 32 px a frame, shutter 180, 640x360, llvmpipe, 2026-12-22, linear
error as a share of the unblurred frame's:

| Case | No AA | MSAA 4x | TAA | FSR 2 |
|---|---|---|---|---|
| object over a still board | 0.08 | 0.06 | 0.27 | 0.36 |
| object and board moving different ways | 0.09 | 0.08 | 0.28 | 0.29 |
| camera pan | 0.10 | 0.09 | 0.19 | 0.17 |
| pan behind something held to the camera | 0.11 | 0.09 | 0.22 | 0.20 |

What is left under TAA and FSR 2 is about the size of their own softening (TAA on the unblurred pan is 0.0053 from MSAA;
the blurred pan under TAA is 0.0047 from the truth), so running the blur after them would gain little. GHOST medians: 0 px,
FSR 2 -1 px. Pictures: `docs/images/motion-blur-vs-truth.jpg`, `motion-blur-pool.jpg` and `motion-blur-pool-pan.mp4`.

## Depth of field (`AaaDepthOfField`)

`AaaDepthOfField` (`addons/aaa_render/depth_of_field.gd`) is a CompositorEffect that blurs what is out of focus as a
camera lens does. The blur disc's diameter is the thin lens's: `(f / N) * f / (s - f) * |1 - s / d|` on the sensor, for
focal length f, f-stop N, focus distance s and subject distance d. Put it on the Compositor after AaaAutoExposure and
before AaaMotionBlur and AaaLens. Forward+ only; an orthographic camera is left alone.

- The lens: `f_stop`, `focus_distance` (metres along the view), `sensor_height` (24 mm: full frame), `focal_length`
  (0: from the camera's field of view, so blur and picture fit; else that lens's blur without changing the framing),
  `strength`. At `f_stop` 0 or `strength` 0 the frame is untouched, bit for bit. A wide lens has little blur: 68 degrees
  is an 18 mm lens, and at f/2 focused at 5 m the far distance blurs to a disc of 1.4 px
  in a 1080 line frame.
- Focus: animate `focus_distance` (an AnimationPlayer track, or code beside a camera path), `focus_on(camera, point)`
  for a raycast hit, or `autofocus` (median depth of a patch at `autofocus_point`, pulled in dioptres with time
  constant `autofocus_smoothing`; `cut()` jumps). Camera paths have no focus key yet (G18).
- Bokeh: `blades` (3 or more: a polygon of the same area), `blade_curvature`, `blade_rotation`, `cat_eye` (lights narrow
  towards the corners; the frame is not darkened), `highlight_clamp`.
- Cost: `rings` of taps (5 is 91 taps a half-resolution pixel; AaaQuality takes at most 3 on LOW, 4 on MEDIUM),
  `max_blur` (largest radius, share of the frame's height). `debug_view` shows near, far and in focus.

Passes: focus (1 pixel) -> setup (half resolution, split into behind, in front and in focus, each premultiplied) ->
shrink -> near blur per tile, spread across then down -> gather -> composite. A pixel behind the focus collects only from
what is also behind it, so an object in focus leaves no halo. What is in front of the focus is collected with an opacity
and laid over the rest. Taps read the shrunken layer that covers the gap between them, so there is no noise. Transparent
surfaces have no depth and blur as what is behind them.

`aaa dof` at 85 mm, f/1.4, focused at 2 m, 640x360, MSAA 4x, llvmpipe, 2026-12-22. Mean linear error against 256 points on
the lens (FLIP in brackets):

| Case | No blur | Godot's own | `AaaDepthOfField` |
|---|---|---|---|
| cards from 1.2 to 12 m | 0.0836 (0.397) | 0.0133 (0.125) | 0.0082 (0.086) |
| dark bar in focus, bright wall behind | 0.0689 (0.249) | 0.0058 (0.044) | 0.0034 (0.028) |
| blurred bar in front of a card in focus | 0.0144 (0.081) | 0.0092 (0.048) | 0.0020 (0.021) |
| floor through the focus | 0.0501 (0.217) | 0.0092 (0.080) | 0.0059 (0.054) |
| small bright lamps | 0.0172 (0.025) | 0.0105 (0.027) | 0.0069 (0.020) |

- Disc size: eight lamps from 1.2 to 30 m, 8 to 38 px by the formula, come out within 1.4 px (MSAA) and 2.1 px (no AA).
  Discs under 15 px have a soft rim (more `rings` sharpen it), so a lamp far over white looks a few pixels wider.
- Light kept, against the truth: 0.93 to 1.11 without AA, 0.78 to 0.99 with MSAA, 0.74 to 1.02 with TAA. Godot's own keeps
  0.16 to 0.45 of those within 4 m, because it averages instead of spreading.
- Halo beside the bar: 0.1 % of the wall's light without AA, 1.5 % with MSAA. Godot's own is 26 % darker in the worst
  column: it composites the bar's edge from half resolution.
- Godot's own draws a near object as opaque out to its rim; a lens sees round it. Its circle takes 1024 taps a
  half-resolution pixel at this quality with the lens-like curve (from its source: radius 32, step 0.5), against at most
  91 here with 2 to 4 reads each. No GPU time has been measured for either.

What a near object hides was never drawn: its surroundings are smeared in, which is the largest error left in the third
case. Pictures: `docs/images/depth-of-field-vs-truth.jpg`; `depth-of-field-pool.jpg` (pool views 2 and 5 on LOW, without and
with a 100 mm f/2 lens's blur and autofocus: the views' own 68 degree lens would show almost none). The scene opens as
`slices/dof/dof.tscn`.

Under MSAA 2x (the project's default and MEDIUM) llvmpipe hands compute shaders an empty depth buffer: the effect then
leaves the frame sharp, and Godot's own blurs all of it. Use LOW or MSAA 4x there. `--mode msaa2` checks a real GPU.

## Film grade and local exposure (`AaaGrade`)

`AaaGrade` (`addons/aaa_render/grade.gd`) is a CompositorEffect that grades the HDR frame, before the tonemapper. Put it
on the Compositor after AaaMotionBlur and before AaaLens. At its defaults the frame is untouched, bit for bit.

- `middle_grey`: the scene light that comes out as middle grey, 0.18 divided by the Environment's `tonemap_exposure`.
  Every zone is measured in stops from it, so set this first.
- `temperature`, `tint` (white balance in the eye's cone space), `contrast` (turns about middle grey).
  Use this contrast, never the Environment's `adjustment_contrast`: that one works on display values about 0.5, so 1.2
  cuts everything under 8 % to pure black. In the pool that was most of the near black (12.1 % of view 5 with it, 1.1 %
  without).
- `shadow_`, `midtone_` and `highlight_` `stops`, `tint` and `saturation`. Shadows are full at 5 stops under middle
  grey, highlights at 4 over it. A tint moves hue only.
- Local exposure: `local_highlights` and `local_shadows` bring each bright or dark region part of the way to middle
  grey (0.5: an area 4 stops over comes to 2 over), `local_detail` scales the contrast inside a region,
  `local_falloff` mixes in a plain blur (0: regions follow brightness edges exactly).

Passes: the frame's brightness into a bilateral grid (34 tiles down the frame, 32 brightness slabs) -> three small blurs
of the grid -> one full-size pass that reads it and grades. With local exposure at rest only the last pass runs.

Check (`addons/aaa_render/grade_check.gd`, `tests/test_grade.py`, llvmpipe, 2026-12-22): a frame half 4 stops under and
half 4 stops over middle grey, `local_highlights` 0.5. Every column of the bright half lands at +1.99 stops (+2 asked),
the one beside the edge included, and the dark half stays: no halo. With the default `local_falloff` 0.3 the bright half
varies by 0.57 stops. GPU cost is not measured yet. Picture: `docs/images/grade-pool.jpg`.

New compute effects extend `AaaComputeEffect` (`compute_effect.gd`): list the shaders in `_shaders()`, then `_dispatch()`.

## Auto exposure (`AaaAutoExposure`)

`AaaAutoExposure` (`addons/aaa_render/auto_exposure.gd`) is a CompositorEffect that brightens a dark room and darkens
a view into the light, within `max_brighten`/`max_darken` stops of the authored `tonemap_exposure`. It meters a
64-bin histogram of log2 luminance on a 64 x 64 grid, weighted to the centre (`centre_weight`), leaving out the
darkest `ignore_dark` and brightest `ignore_bright` (windows, lamps, sky); scales the HDR frame by
2^(`key` - metered) stops; eases at `speed` per second; and snaps on the first frame and when the camera jumps
(`snap_distance` m or `snap_angle` degrees in one frame), so teleported shots repeat. Nothing is read back. Put it
before AaaLens on the Compositor. Why not Godot's own auto exposure: it meters the linear mean of max(R, G, B) over
the whole frame (`luminance_reduce.glsl`), so a window sets the exposure, and it never snaps.

Calibrating `key`: meter the views the scene's exposure was tuned for and take their mean (the pool: hall views
-5.73 to -4.80, mean -5.3; entrance corridor -8.1; view into the sun -4.1).

Check (`addons/aaa_render/exposure_check.gd`, `tests/test_exposure.py`): a wall of known linear brightness through
an orthographic camera, stage by stage. Measured on an RTX 3080 (2026-12-20), stops applied: at the key 0.009; with a
window 50x the wall on 12 % of the frame 0.009 (Godot's own: -2.48); two stops under 1.502 (clamp 1.5); one frame
after a change without moving 1.482 (easing, speed 3 then; the test now uses 1), 2 s later 0.009; a jump with a change 1.502 (snapped).
In the pool (`docs/images/auto-exposure.jpg`, before left): view medians 3.7-110.7 of 255 become 25.3-72.3 (the
entrance corridor from near black to readable, the view into the sun from 110.7 to 63.3); two runs' shots differ by
0.00-0.03 of 255 on average (the grain). GPU cost: below the route's run-to-run noise (medians 5.22-6.21 ms with and
without at 1920x1080).

AaaPlanarReflection gives its mirror camera an empty compositor (a camera's compositor wins over the world's,
`RendererSceneCull::_render_get_compositor`): before, the world's effects also ran on the reflection, so sun shafts
and grain were applied twice in puddles, and auto exposure would have metered the mirror as a second view.

AaaPlanarReflection clips its mirror camera at the mirror's plane with the fork engine's oblique near plane
(`Camera3D.oblique_near_plane_enabled` and `oblique_plane`, engine PR on aaa/4.7), so a mirror can sit on a floor with
a slab or a deck underside between it and the mirror camera, and the receiving floor needs no special layer. Stock Godot
has no such camera property: the node falls back to the old method (the receiver layer is left out of the mirror).
`oblique_check.gd` (tests/test_oblique.py) renders the same mirror three ways; at 640x360 in the pool-like test scene
the mean absolute error inside the mirror against the layer method is 38.76 of 255 unclipped and 0.15 clipped
(llvmpipe; `docs/images/oblique-mirror.jpg`). Limits: perspective cameras, Forward+ and Mobile only; the clip is
applied to the rasterised projection, so a mirror camera should keep SSAO, SSR and depth fog off (the node does).

Volumetric fog multiple scattering (fork engine): `Environment.volumetric_fog_multiple_scattering` (0 to 1, default 0 =
the stock single scattering result, bit identical to stock Godot 4.7.2 in the test scene: 0 of 230,400 pixels differ on
the same llvmpipe, for the wall frame and the open frame, and the phase function is evaluated once per light as in stock).
The froxel light loop sums the single scattering term plus two extra octaves per light: weight (0.5 s)^n, phase
eccentricity g * 0.5^n, and 0.5^n of the shadow applies to octave n. It is not energy normalised: it adds up to
1 + 0.5 s + 0.25 s^2 times the light and fills hard shadows. `fog_scatter_check.gd` (tests/test_fog_scatter.py): a wall
shades half the view of a lamp in fog. Shadowed half, of 255: 0.0 / 21.3 / 38.8 at strength 0 / 0.5 / 1, which is
0 / 41 / 59 % of what the same region shows with the wall hidden (65.9 at strength 1 in the open), so shadows are
filled, not erased. (The lit strip at the left edge reads 4.8 / 22.3 / 36.1; it is a different place from the shadowed
half, so compare each region with its own open frame, not with each other.) Picture: `docs/images/fog-multiple-scattering.jpg`
(brightened x3 for display, as labelled). llvmpipe, 640x360. Not compared to a Cycles volume; cost on a real GPU is owed.

The pool has two puddle mirrors: the basin floor (`PuddleMirror`) and the deck (`DeckMirror`, receiving `tile_floor`,
whose puddles were already there but reflected only the sky probe). The deck mirror's camera sits below the deck, so it
needs the oblique near plane to see past the deck slabs and basin walls; on a stock Godot it would have to put the deck
on the mirror layer. Evidence `docs/images/wet-deck-before-after.jpg` (llvmpipe LOW, 1280x720, fork engine): view_2 and
view_4 change (mean abs diff 4.51 and 4.68 of 255, mean luma 91.3 to 91.1 and 88.7 to 88.2: darker where wet and
mirrored), views 5 and 7 and the entrance are unchanged. Cost on a real GPU is owed: it is a second extra scene render
each frame while the deck is on screen (half resolution).
`needs_oblique = true` on a mirror makes it stay off, with a warning, on a stock Godot that lacks the oblique near plane,
instead of drawing a wrong mirror (`tests/test_pool_mirrors.py` checks the pool has both mirrors, each on its own material).
The deck tile is wetter and glossier (`tile_floor` wetness 0.62 to 0.8, glaze roughness 0.22 to 0.14): view_4 changes by
a mean abs diff of 3.76 of 255 and view_2 by 1.53, mean luma unchanged (92.7 vs 92.8). Evidence
`docs/images/wet-puddle-coverage.jpg`.

## Decals

`aaa decal KAOS --seed 3` (MCP `make_graffiti_decal`) paints a graffiti tag into an RGBA PNG for a Decal node's
albedo: heavy-font letters tilted and sheared off the baseline, an outline, a fill fade, a highlight, overspray,
drips, and patchy ageing (`--age`). A seed gives the same image on any machine with the same font
(`AAA_DECAL_FONT`, else Inter Black, DejaVu Sans Bold, Liberation Sans Bold or Arial Bold where Debian, Windows and
macOS keep them, else the fork's own Inter Bold in `thirdparty/fonts`). The pool's six tags
are in `game/decals/`, placed by `build_pool.gd`'s GRAFFITI table.

`aaa poster "SWIMMING GALA" "SATURDAY 14 JUNE" --seed 5` (MCP `make_poster_texture`) draws an old notice into an
RGBA PNG: the first line is the title, the rest the body, set in the fork's own Inter Bold
(`thirdparty/fonts`, SIL OFL; outside the fork it falls back to `find_font`, so the picture then depends on the machine's font). `--style paper` prints a title band, a wave motif and
the body at one size, then ages it: sun fading towards yellow, fold creases, a damp tide mark at the bottom, edge
grime and a torn corner (alpha 0). `--style sign` is enamelled steel with a border: chips (dark steel rimmed with
rust) and rust runs below them, rounded corners. `--age` 0..1 scales the ageing; same seed, same picture. The
pool's four notices (`poster_*.png`) are placed by `build_pool.gd`'s POSTERS table, each with
`decals/flat_normal.png` and a matte `paper_orm.png` or glossy `enamel_orm.png`, so the decal hides the tile grout
and has its own roughness (albedo alone left the grout and the tile's gloss showing through).

`aaa glass --seed 3` (MCP `make_stained_glass`) draws a leaded stained-glass window into an RGBA PNG: irises on
sword leaves against pale streaky glass, a border of small panes, lead wherever two panes meet, mirrored left to
right. Alpha is opacity (lead 255, glass 240). The seed picks the flowers' colours, heights and the streaks; same
seed, byte-identical image. The pale glass adds up to a warm white and the leaves are dark, so the light in the room is
nearly neutral with colour in it. Give `--size` the window's own shape. Default path
`artifacts/decals/stained_glass_<seed>.png`.

`AaaStainedGlass` (`addons/aaa_render/stained_glass.gd`, a tool node) lets sunlight through `windows` in the colours of
`images` (used in turn). Their glass shows the images (glowing by `glow`) and joins the lightmap bake. At run time the
panes stop the sun and seven shadowed spot lights far behind the windows (`samples`, one is the cheap setting) shine
through them instead, each carrying a photograph of the windows taken from the light. So it is light, not a picture: it
shades what it lands on, objects and lead bars block it, and `scatter_degrees` makes it softer the farther it travels.
Each light has a shadow map over all the windows; the GPU cost is not measured yet. It needs a fixed sun, windows facing
one way, and two free render layers (`window_layer` and the next). The harness state reports
`stained_glass.<node>`: `ready`, `lit`, `lights`, `windows`, `landing`, `tint`. Clay mode leaves it out unless
`aaa reference --keep-glass`. The pool's is `Lighting/StainedGlass`, on all ten sun-side windows.

`aaa stain --seed 2` (MCP `make_stain_texture`) draws a water stain from a leak: broad tongues and thin runs
from a source along the top, three to five drying cycles overlapping, each a warm-brown damp area with a dark tide
line (sharp outside, soft inside) and a little salt here and there; `--streaks` sets how many runs; alpha zero at
every border. Every colour but the salt is darker than a dark concrete wall, so a stain darkens that too. `aaa crack --seed 2` (MCP `make_crack_texture`)
draws a branching crack, any rotation: a near-black gap that opens and pinches to a hairline, chipped spots with
paler dust, and a soft band of dirt that keeps it readable in the mipmaps. Use both at `albedo_mix` 1 (the
scatter's default). Transparent pixels carry the dirt's or damp's colour, because the decal atlas averages colour
without alpha. Evidence: `docs/images/decals-stain-crack.jpg`. Both are byte-identical per seed; the
pool's `game/decals/stain_1..4.png` are seeds 1-4 and `crack_1..3.png` seeds 1-3, at the default sizes.

`AaaDecalScatter` (`addons/aaa_dressing/decal_scatter.gd`) places such decals: it reads the triangles of every
MeshInstance3D under `target` (no physics: works headless and in the editor), keeps those facing the chosen way
(`WALLS`, `FLOORS`, `CEILINGS`), overlap its box (`region`, local, centred) and hold at least `min_face_area`
(default 0: dense scans work; raise it to keep decals off narrow faces such as wall ends), and picks points by
area with `scatter_seed`, `spacing` metres apart. A face partly outside the box counts only its share inside, so a
small box over a big floor still fills. Mirrored instances (negative scale) are handled. On walls `upright` keeps
a texture's top up (a stain runs down). It warns when it places fewer than `count`. The decals are built at
`_ready` and not saved with the scene, so the triangle scan runs on every load: point `target` at the group that
holds the surfaces, not a whole level. `placements()` lists them.

Following a player is cheap: each mesh's triangles are sorted once into a grid of small cells (cached for every
scatter and instance that uses the mesh, dropped on `Mesh.changed`, at most `CACHE_TRIANGLES` = 1.5 million
triangles, least recently used out first), and a re-scatter reads only the cells its box touches. Move the node,
then call `rebuild()`. Several property changes in a frame scatter once, at the end of the frame or when
`placements()` asks. `scan` tells what the last rebuild read, `AaaDecalScatter.clear_cache()` frees the grids.
Placements for a seed are the same as a full walk of the triangles gives. On a hilly ground of 150,152 triangles
with a 4 x 2 x 4 m box (CPU time in a 4-core cloud container, headless, not a game machine): first
scatter 44-57 ms (37-53 ms before, without a cache), later ones 1.2-2.3 ms (38-49 ms before), six properties
changed at once 1.3-1.9 ms (231-305 ms before); the mesh's grid takes 3.8 MB.
Test: `test_the_scatter_finds_what_a_full_walk_finds_and_reads_only_what_is_near`.

 The pool's three scatters (10 stains, 12 wall
cracks, 10 floor cracks) are in `build_pool.gd`'s DECALS table; cost on an RTX 3080: about 50 ms load, no
measurable frame time. Evidence:
`docs/images/decal-scatter.jpg`. Test: `test_dressing_generators_are_seeded_and_stay_on_their_wall`.

## Lighting reference

`aaa reference res://slices/pool/pool.tscn --view view_2_sunlight` (MCP `render_lighting_reference`) measures
the game's lighting against ground truth:

1. The platform's `gdscripts/scene_export.gd` writes the scene's geometry as glTF and a sidecar with the views
   (cameras in `aaa_view`), the first visible sun, the panorama sky, the tonemap exposure and the see-through
   materials. Lights, cameras, hidden nodes, MultiMesh scatter and nodes in `aaa_no_reference` are left out.
2. `blender_scripts/reference_render.py` path-traces the view in Cycles (AgX) with every surface 0.5 grey clay,
   see-through materials clear, the sun at Godot's irradiance (energy x pi) and the HDRI turned so its
   brightest spot sits on the sun (as the pool turns its sky).
   `--keep-glass` keeps stained glass, and the coloured light through it, in both renders; Cycles draws it as flat
   glass, so its light has sharper edges than the game's `scatter_degrees` gives.
3. `gdscripts/clay_scene.gd` saves `<scene>_clay.tscn` (the scene plus `addons/aaa_render/clay_override.gd`:
   every surface clay, see-through ones (glass, water) fully clear as Cycles draws them,
   its LightmapGI emptied), `aaa bake` bakes the variant's own clay lightmap (`--bake`: `scene` = its LightmapGI's
   settings, the default, or low/medium/high/ultra), and a shots-only playtest renders it; the variant and its
   four bake files (`<name>_clay.exr`, `.exr.import`, `.lmbake`, by name) are deleted afterwards, also when the
   bake fails. A scene with no LightmapGI is rendered without a bake. `--bake none` keeps the scene's own lightmap instead (baked with the real
   albedos: quicker, but the bounce light is not clay's). Without either, the variant would render with no baked
   light at all, which is what happened from PR 11 until this option (2026-12-21).
4. `reference.lighting_gap` matches the two frames' median brightness, then reports each grid cell's
   difference in stops (positive: the game is brighter there), the worst cells, the tint of each frame, and
   writes `side_by_side.png` (labelled), `gap.png` (tinted cells), `gap.json` and `evidence.png`: one
   sheet with both frames labelled, an edge overlay that proves the framing matches (game red, reference
   cyan), the stop heatmap, and a footer with the mean gap, the overall exposure difference and what
   rendered each side. Attach `evidence.png` to reports.
5. Every gap number comes with its exposure: `equal_exposure_stops` is the overall difference with both frames
   at the same exposure (the scene's `tonemap_exposure`, which both renders use). `framing` fits the game
   frame's edges to the reference's (scale 0.97 to 1.03, shift up to 6 px at 320 wide); `aligned: false` means
   the cameras differ and part of the gap is misalignment, so fix the camera before chasing that gap.

With `--bake none` the clay frame uses the game's own lightmap, baked with real albedos: rebake after geometry
changes, or stale bounce light shows up as a gap. 640x360 at 64 samples takes about a minute in Cycles on 4
CPU cores; the game run takes about 2.5 minutes on software Vulkan. On an RTX 3080 a whole run with the clay bake
(the pool at its own MEDIUM settings: 30 s) takes about 1.5 minutes.

To find which light is off, zero the others on both sides: the sun's `light_energy` or the sky's
`energy_multiplier` set to 0 in the scene reach Cycles too (the export reads them).

### Pool contrast pass

The pool's grade was washed out against the Afterlight article (mean luma 0.36 to 0.39 against 0.30 to 0.31). Haze density
0.004 to 0.0025, fog ambient inject 0.15 to 0.08, sky ambient 1.0 to 0.8, SSAO intensity 1.6 to 2.0, contrast 1.22 to
1.26, saturation 1.12 to 1.0. llvmpipe LOW, 1280x720, mean luma (0 to 1) 0.373 to 0.358 (view_2), 0.367 to 0.347
(view_3), 0.364 to 0.347 (view_4), 0.388 to 0.365 (view_5); near-black share (below 0.05) 0.05 to 0.09 on view_3. The
entrance stayed 90% near-black (not the software renderer: the RTX 3080 baseline is 89%; see Entrance exposure below). The yellow-green patch on the sunlit basin floor is not from this pass: master already has it since the soft stained-glass light (R5, 98b5c35f1e), and the haze, fog ambient, sky ambient and SSAO values, put back one at a time, leave this view unchanged. Before is the current master. Evidence `docs/images/contrast-before-after.jpg`.

### Film look (AaaLens)

`AaaLens` also does halation (`halation_intensity`, `_threshold`, `_cap`, `_radius`, `halation_tint`: light above the
threshold is blurred wide both ways in three stride pairs and added back red-orange, like colour negative), a vignette
(`vignette` in stops lost at the corner, `vignette_start`) and split toning (`split_tone`, `shadow_tint`,
`highlight_tint`: only the hue moves, blended by stops around middle grey). All are off at 0 and skipped, so the
streak, aberration and grain frames are unchanged. `tests/test_lens.py::test_lens_film_look`: the lamp's halation at
30 px is (+9, +4, +2) of 255 both sideways and up and down and nothing shows far from it; the vignette leaves the
centre alone and takes the corner below 60 % of its light; split toning keeps the grey background's brightness and turns
the white bar warm. The pool uses halation 0.35 (threshold 2), vignette 0.8 stops and split tone 0.3: corner luma on
the pool views 38 to 23, 12 to 5, 46 to 28 of 255, centre within 2. Evidence `docs/images/film-look.jpg` (llvmpipe LOW,
1280x720). GPU cost is owed on Thor: halation adds a bright pass and six half-resolution blur passes.

### Entrance exposure

view_1_entrance (the dark corridor) was 90.7% near-black (luma below 0.05) because the meter wants +6.2 stops there and
`AaaAutoExposure.max_brighten` defaulted to +1.5 (applied equals target, so not lag, `hold` or the renderer; SSAO off
changes nothing; contrast 1.0 instead of 1.26 only gets 65%). Exposure alone only brightens the little light there is:
the walls stay black and the doorway burns out (clamp sweep near-black 90.8, 80.1, 56.9, 35.2, 17.0, 9.5% at +1.5 to
+6.5, doorway blown-out share 0.24% to 1.75% at +4.5). The pool now sets `max_brighten = 2.5` and gives the corridor its
own light: a warm shadowed omni at the doorway (the hall's bounce spilling in, energy 1.6, range 5, attenuation 2.0).
The spill is a stand-in (group `stand_in_light`). The 2026-12-22 rebake does light the corridor, but too weakly to drop it:
without the spill view_1 is 30 to 38% near-black instead of 8 to 18%, and the doorway burns out (blown share 1.0 to 1.3%, not 0.2%).
Evidence `docs/images/pool-rebake-vs-afterlight.jpg` (all views) and `pool-rebake-window-wall.jpg`.
llvmpipe LOW 1280x720: view_1 mean luma 0.035 to 0.279, near-black 91% to 14%; views 2 to 7 mean luma unchanged to three
places. Article passage: mean 0.27, 30% near-black. Evidence `docs/images/entrance-vs-afterlight.jpg` (article, before,
after). Still far from the article: it has signage, wear and a baked bounce, ours is a clean tile box. Exposure easing
across a bright and dark edge is tested (`tests/test_exposure.py`, `exposure_check.gd threshold`): per-frame change
at most 0.0456 stops against a 0.0593 bound, no reversal, ends within 0.003 stop; faults (3x easing, snap at half the
distance, wobble, 0.3x easing) each fail it.
A second case, `exposure_check.gd corridor` (parametrised in the same test), is the pool's real jump: a wall 6.2 stops
under the key to one at it, with the pool's clamp of 2.5 stops (it fails on the default 1.5, which starts the walk at
+1.5). Largest change 0.0584 stops in a frame against the easing's bound of 0.0617; no reversal; ends 0.004 stop from the
target. Hovering stays under snap distance (0.9 m), where the dark side's target sits on the clamp and does not flip, so
the test asserts the exposure stays put instead of averaging a swing.

### TAA history rejection and `aaa ghost-trail`

With the engine's TAA history rejection (engine PR "TAA: reject the history of uncovered pixels"), `aaa ghost-trail` reads
`trail_px` 0 for TAA at 2 to 16 px a frame on llvmpipe (before 37, 53, 74, 158); the test asserts at most 2. A
transparent bar (`--alpha`) still trails 73 px (no motion vectors) and the test records it until reactive masks land.
Render scale 0.75 leaves 10 px and MSAA 2x with TAA 180 px (llvmpipe: the resolved depth is empty at 2x, stock too):
both to check on the RTX 3080. Evidence `docs/images/taa-history-rejection.png` (before and after). The RTX 3080 numbers
in the P1 spec (125, 245, 445) need re-measuring on the new engine.

### Moire and shimmer on tile and debris

`slices/shimmer/shimmer.tscn` (`aaa build res://slices/shimmer/build_shimmer.gd`) is a small floor to measure them on: the
pool's deck tile to the horizon, a wet patch in the sun's glare and a field of thin litter; no bake, no fog. Its views turn
a hair as they creep forward. The scene root's `surface_filter`, `anisotropy`, `mipmap_bias`, `msaa` and
`roughness_limiter` can be set with the harness's `set` op, to compare settings inside one run:

    aaa stability --scene res://slices/shimmer/shimmer.tscn --view view_1_floor --dolly 0.002 --resolution 640x360 --region 0,0.22,1,0.5

The tile is laid in the shader, so only its images (`aaa tile-wear`) have mipmaps; the joints, the choice of tile and the
puddles have none, and MSAA, anisotropy and the roughness limiter hardly touch their moire.
`addons/aaa_render/shaders/surface_filter.gdshaderinc` averages them over the pixel instead: joints by their exact share,
tiles (shade, wear, holes, tilt) by the share of each, noise octaves fading to their mean, puddles from four looks along
the stretched direction, the grime map behind the damage at the pixel's own level of detail; debris shrinks away between
2.5 and 1 pixels across. `surface_filter = 0` on a material is the look before it, pixel for pixel. The filter is also a quality setting: AaaQuality sets the global `aaa_surface_filter` (0 on LOW, 1 on MEDIUM and HIGH), so LOW pays nothing for it and renders as before. The puddles are not filtered: wet floors now come from `aaa_water`'s own map-based shader, which has its own fine noise. Joints are no longer
widened by the pixel, so distant floors are a little lighter and their grid fainter.

Medium preset (MSAA 2x + FXAA), llvmpipe, 640x360, 2 mm a frame, off to on; the region is `0,0.22,1,0.5`, the floor from
about 5 m:

| View | TSTAB, frame | TSTAB, region | Change a frame, region | Sharpness, region |
|---|---|---|---|---|
| view_1_floor | 0.9899 to 0.9921 | 0.9917 to 0.9964 | 1.07 to 0.61 | 0.0495 to 0.0436 |
| view_2_debris | 0.9713 to 0.9795 | 0.9622 to 0.9799 | 2.61 to 1.61 | 0.0673 to 0.0590 |
| view_3_wet | 0.9872 to 0.9910 | 0.9828 to 0.9929 | 1.66 to 0.86 | 0.0578 to 0.0489 |

What still changes is the outlines of the debris pieces over 2.5 pixels, which are geometry, and the floor moving. Checked by
`tests/test_shimmer.py`; before and after in `docs/images/shimmer-before-after.png`.
## IES profiles

`aaa ies FILE [--kind spot|omni] [--out PNG] [--spot-angle DEG] [--size PX]` (MCP `import_ies`, `ies.py`) parses
IESNA LM-63 photometric files of Types C, B and A (no header, `IESNA91` or any `IESNA:LM-63-<year>`; `TILT=NONE` and `TILT=INCLUDE`; 0, 90,
180 and 360 degree lateral symmetry; candela multiplier and ballast factor) and writes a peak-normalized,
sRGB-encoded projector PNG plus a JSON sidecar beside it (`peak_candela`, `total_lumens`, `beam_angle_deg`,
`field_angle_deg`, `spot_angle_deg`). Spot projectors are square perspective maps (`size x size`, half-angle
`spot_angle` below 90 degrees); omni projectors are 2:1 equirectangular panoramas (`2*size x size`, nadir at the top
row, zenith at the bottom) which Godot converts to dual-paraboloid when populating `decal_atlas_srgb`.

Types B (floodlights) and A (headlamps) measure from the beam, up to 90 degrees each way. The beam is
taken as nadir, so a spot light shines along it. A table that
starts at 0 is mirrored to the other side. `+V` is taken as up and `+H` as right; not every source does, so a file that is
not the same on all sides gets an `orientation_note`: a pattern upside down needs the light turned 180 degrees about its
beam; one mirrored left to right cannot be corrected that way. `beam_angle_deg` and `field_angle_deg` are full cones about
the axis: for a fan-shaped flood or a beam off the axis they are not the widths a data sheet gives. A wide, flat flood gets
a `spot_angle` near 85 degrees, where 256 pixels leave two rows for a 10 degree beam: use `--size 1024`.

Orientation convention (the same for both light types): for a light aimed straight down — an unrotated `OmniLight3D`,
or a `SpotLight3D` rotated `(-90, 0, 0)` degrees so its `-Z` points along `-Y` — IES vertical angle 0 degrees (nadir)
points along world `-Y`, and horizontal angle 0 degrees points along world `+X`, 90 along `-Z`, 180 along `-X` and
270 along `+Z`. Turning a fixture around Y aims an asymmetric profile the same way whichever light type is used.

`AaaIesLight` (`addons/aaa_render/ies_light.gd`, a `@tool` helper) reads that JSON sidecar and sets `light_projector`,
`shadow_enabled` (required by Godot's Forward+ projector path), `spot_angle`, `spot_angle_attenuation = 0.001` (so the
IES texture owns the angular falloff), inverse-square distance attenuation (`2.0`) and `light_energy` (or
`light_intensity_lumens` under physical light units) on its `SpotLight3D` or `OmniLight3D`. Verified in
`tests/test_ies.py` and `addons/aaa_render/ies_check.gd`. The render checks use Godot's default light energy; the physical units path
(lumens = peak candela x pi for a spot, x 4 pi for an omni) has no render test yet.

## Gaussian splats (`addons/aaa_splats`)

`aaa splats scan.ply --out res://splats/scan.splat --source URL --author NAME --licence "CC0 1.0"` (MCP
`import_splats`) validates a standard 3DGS binary little-endian PLY (degrees 0 to 3, logit opacity, log scales, wxyz
quaternions, channel-major `f_rest_*`), drops splats below `--min-opacity` (default 0.005), converts axes from 3DGS
(+X right, +Y down, +Z forward) to Godot (+X right, +Y up, -Z forward) by rotating positions, quaternions AND
spherical harmonics via `diag(1, -1, -1)` (parity sign flips on odd `y + z` SH bases), computes 3-sigma ellipsoid
bounds and writes the compact `ASP1` binary file with embedded provenance metadata.

`AaaSplatCloud` (`addons/aaa_splats/splat_cloud.gd`, extends `MultiMeshInstance3D`) loads an `ASP1` file into static
GPU attribute textures and draws camera-facing 3-sigma quads projected through the perspective Jacobian
(`shaders/splat.gdshader`), depth-tested against ordinary meshes with no depth writes. Back-to-front view-depth
sorting runs on a `WorkerThreadPool` thread (stable 2-pass 11-bit radix sort) whenever the camera turns past
`sort_angle_degrees` or moves past `sort_distance_m`, writing into an inactive double-buffered order texture before
swapping the shader uniform atomically. Because 3DGS spherical harmonics are trained in sRGB, the shader evaluates SH
in sRGB and converts to linear light (IEC 61966-2-1) before outputting `ALBEDO`. **This blends in linear light**
(Godot's HDR framebuffer) while standard 3DGS captures are trained for sRGB blending, so soft semi-transparent edges
differ a little from the reference rasterizer while opaque colours, tonemapping and ordinary meshes stay consistent.
**CPU sort limit:** one 150,000-splat GDScript radix sort took 35.5 to 43.9 ms on one `WorkerThreadPool` thread on an
AMD Ryzen 9 9950X3D (16-core). In practice, the CPU sort stays inside one 60 fps frame (~16.7 ms) up to roughly
50,000–65,000 splats and remains usable up to about 150,000 splats with 2–3 frames of async double-buffered lag on
camera turns; larger scans (towards R24's 3 million splat bar) need GPU compute sorting. Exports should include
`*.splat` in non-resource filters.

Checks (`tests/test_splats.py`, `addons/aaa_splats/splat_check.gd`): pure-Python round trip across degrees 0..3,
anisotropic axis and SH conversion, error cases and determinism; render-marked checks for the analytical isotropic
Gaussian profile (within 5 %), sRGB-to-linear mid-grey, 30-degree anisotropic principal axes straight and from the
side (within 2 degrees), back-to-front overlap compositing from front and behind, depth occlusion by opaque meshes,
SH view-dependence, a 50,000-splat draw without engine errors, and a textured Poly Haven scan (`Barrel_02`, 150,000
flat surface Gaussians vs the unshaded textured mesh at 1280 x 720 on llvmpipe: SSIM 0.8787 / 0.8800 against a 0.85
bar, silhouette IoU 0.9742 / 0.9738 against a 0.97 bar; set `AAA_KEEP_PICTURES` to a folder to keep `view1/mesh.png`,
`view1/splats.png`, `view2/mesh.png`, `view2/splats.png` and `closeup.png`).

## Smart objects (`addons/aaa_ai`)

Places in the world that advertise how AI agents can use them (`sit`, `hide`, `search`, `repair`, or any game-defined
tags), with exclusive slot claims, enter/exit poses, deterministic spatial queries and an on-demand 3D debug view (G15).

- `AaaSmartObject` (`smart_object.gd`, a `Node3D`): carries object-wide `tags`, `enabled`, an optional shared
  `AaaSmartObject.Kind` template (`kind`, one record shared by many objects), or bespoke local-space slots
  (`add_slot(pose, slot_tags, enter_pose, exit_pose, metadata)`), each with `world_pose`, `world_enter_pose` and
  `world_exit_pose`. Defines no `_process` or `_physics_process`; transform notifications stay off until registered in an
  index and turn back off on unregister, so unused objects cost nothing.
- `AaaSmartObjectIndex` (`smart_object_index.gd`, a `RefCounted`): supports both `AaaSmartObject` nodes (`register()`)
  and node-less packed places (`define_kind()` + `register_place()` / `move_place()` / `unregister_place()`), storing
  per-place and per-slot state in flat packed arrays on an XZ spatial hash (`cell_size` 12 m by default) with O(1)
  doubly-linked bucket updates, same-frame move detection (synchronous `NOTIFICATION_LOCAL_TRANSFORM_CHANGED` plus a
  deduplicated watched-parent table for moving ancestors), 64-bit tag bitmasks, generational 32-bit slot handles, and
  deterministic ordering (ascending 3D distance squared, ties broken by registration order). `query_into()` and
  `query_nearest()` run with zero hot-path allocation.
- Exclusive claims and lifecycle: `claim(handle, agent, timeout_sec)` reserves a `STATE_FREE` slot (`STATE_CLAIMED`),
  `begin_use(handle, agent, use_timeout_sec)` marks it `STATE_USED`, `renew_claim()` extends travel timeout, and
  `release()` / `release_all_for_agent()` free it. Agents are tracked by `Object.get_instance_id()` (no strong
  reference), so freed `Node` or `RefCounted` agents release automatically on query, claim, state check, `prune()` or
  deterministic `advance(delta_sec)`. Emits `slot_claimed`, `slot_used` and `slot_released(handle, obj, idx, reason)`.
- Debug view: `build_debug_mesh()` / `update_debug_mesh(target)` builds a single-draw-call unshaded `ArrayMesh` showing
  free (green), claimed (amber), used (red) and disabled (grey) slots, `-Z` facing arrows, height-coded beacons, and
  cyan/violet enter/exit markers. Costs nothing until created.
- Budget and checks (`tests/test_smart_objects.py`, `addons/aaa_ai/smart_object_check.gd`):
  - Target limit: 200 queries over 5,000 objects in <= 1.0 ms on one 2020 desktop core (test allows 2.0 ms).
  - Headless check: `godot --headless --path game --script res://addons/aaa_ai/smart_object_check.gd`.
  - Rendered debug picture: `godot --path game --script res://addons/aaa_ai/smart_object_check.gd -- debug <out_dir>`.

## State trees (`addons/aaa_ai`)

How a character decides. An `AaaStateTree` is a Resource, one for each kind of character: states nested in states, each
an `AaaStateTreeState` with enter conditions, tasks, transitions and children. All states from the root to the innermost
one are active together. What belongs to one agent is in its `AaaStateTreeRunner` (about 5 KB). Build trees in the inspector or in code
(`state_tree_example_guard.gd` is a whole one: 15 states, patrol, investigate, chase, search, return); there is no graph editor.

```gdscript
var run := manager.add(self, tree)              # an AaaStateTreeManager node in the scene; null if the tree is bad
run.blackboard.set_value(&"noise_at", place)    # any sense or script may write
run.send_event(&"noise")                        # seen by the agent's next tick only
run.history()                                   # last 16 changes: time, from, to, reason
```

- **Extend** `AaaStateTreeTask` (`enter`, `tick` -> RUNNING, SUCCEEDED or FAILED, `exit`), `AaaStateTreeCondition` (`test`),
  `AaaStateTreeScore` (`score`) and `AaaStateTreeEvaluator` (`update`, run first in each tick; where a sense plugs in). They are shared by all agents:
  what a task remembers for one agent goes in `run.memory[slot]`. Ready-made: `AaaStateTreeCall` and `AaaStateTreeCallEvaluator` (methods
  of the agent), `AaaStateTreeWait`, `AaaStateTreeCompare` (a blackboard value against a fixed one).
- **Transitions** fire when tasks succeed, fail or finish, on an event, or while conditions hold, each with a `priority` and a `delay`. Highest
  priority first, then the deepest state, then list order. A finished state that nothing answers for chooses again from the top.
  A condition whose target is already active is ignored, so "when I see you: chase" can sit on the root.
- **Children** are chosen in order, by best score (with `switch_margin` also while running) or at random by score.
- **Ticks**: 10 a second by default (`default_interval`, `set_interval` for one agent, say far away), spread over the frames by taking
  turns. The manager does not process without agents. A freed agent is dropped by itself, without `exit` calls.
- **Repeatable**: use `run.random()`, never `randf()`. The same `random_seed`, order of adding and frame times give the same decisions; set `in_physics`
  for fixed frame times.
- **`tree.validate()`** returns each problem with its state's path. Fatal, and refused by `add`: missing or ambiguous target, a
  loop of instant transitions within one tick, a state inside itself, bad names or settings. Only told: unreachable states,
  transitions never taken, unknown blackboard keys, a choice by score without children. A loop made by custom conditions is not foreseen; it is cut off
  after 8 changes a tick with a warning. Call `rebuild()` after changing a tree in code.
- **Debug view**: add an `AaaStateTreeLabel` (a `Label3D`) under the agent and set its `run`.

Check: `godot --headless --path game --script res://addons/aaa_ai/state_tree_check.gd -- <work dir>`; picture sheet:
`godot --path game --script res://addons/aaa_ai/state_tree_render_check.gd -- <out dir>`. Test: `tests/test_state_tree.py`
(set `AAA_KEEP_PICTURES` to keep the pictures).

Cost at 60 frames a second, 10 ticks a second an agent, the guard's 15 states and its simple sight, without moving bodies
(Xeon 2.30 GHz shared with an engine build, middle of five runs of 900 frames):

| Agents | mean a frame | p99 | longest |
|---|---|---|---|
| 100 | 0.12 ms | 0.17 to 0.19 ms | 0.2 to 1.0 ms |
| 1,000 | 1.4 to 1.5 ms | 2.2 to 2.4 ms | 5.5 to 5.7 ms |

Another shared machine (2.1 GHz) took about twice that: 0.29 ms (p99 0.50) for 100 agents, 3.2 ms (4.8) for 1,000.

The limit is 1 ms for 100 agents, mean and p99; the test allows twice that.

Not yet: a graph editor, saving a running agent, trees inside trees, ready-made movement tasks.

## Abilities, attributes and effects (`addons/aaa_abilities`)

Game-agnostic attribute, effect and ability framework with zero idle cost (no autoload; `_process` turns off whenever
no timed/repeating effect, cooldown or active timed ability is running).

- `attribute_set.gd` (`AaaAttributeSet`): named attributes (`base`, `current`, optional `min`/`max` and linked
  `max_attribute`) with `ADD`, `PERCENT_ADD`, `MULTIPLY` and priority-resolved `OVERRIDE` modifiers. Active modifier
  values are sorted before accumulation so evaluation is bit-for-bit order-independent and removing all modifiers
  restores the exact `base` value.
- `effect.gd` (`AaaEffect`): `Resource` for `INSTANT`, `TIMED` and `INFINITE` effects with optional phase-drift-free
  repeating ticks (`period`, `periodic_modifiers`), reference-counted `granted_tags`, `required_tags`, `blocked_tags`,
  `cancel_effects_with_tags` and stacking policies (`NONE`, `AGGREGATE_BY_SOURCE`, `AGGREGATE_BY_TARGET`; duration
  `REFRESH_ON_STACK`, `NEVER_REFRESH`, `EXTEND_ON_STACK`; expiration `CLEAR_ALL`, `REMOVE_SINGLE`; overflow `KEEP_MAX`,
  `REJECT`).
- `ability.gd` (`AaaAbility`): `Resource` with attribute `costs`, `cooldown` (and optional `cooldown_tag`),
  `active_duration`, `ability_tags`, `activation_required_tags`, `activation_blocked_tags`, `cancel_abilities_with_tags`,
  `block_abilities_with_tags` and `effects_on_activate`.
- `ability_owner.gd` (`AaaAbilityOwner`): `Node` per actor with an O(1) `_next_wake_time` fast path and chronological
  zero-allocation discrete-event `step(delta)`, re-entrancy-safe signal dispatch with snapshotted ability/cooldown
  tags, `WeakRef` source tracking safe across freed owners, atomic JSON-safe `save_state()`/`load_state()` (plus
  `aaa_save_state`/`aaa_load_state` for `AaaWorldState`), `get_recent_events(limit)` and opt-in co-op command
  recording (`record_events`, `set_event_sink`, `replay_events`).
- `debug_panel.gd` (`AaaAbilityDebugPanel`): signal-driven `PanelContainer` overlay showing attributes, tags, active
  effects, abilities/cooldowns and recent events (reading only the tail `max_event_lines`); `_process` stays off while
  hidden, unbound or idle.
- Headless check: `godot --headless --path game --script res://addons/aaa_abilities/abilities_check.gd` (or
  `-- --capture <png_path>` with a renderer to capture the debug panel proof image; `tests/test_abilities.py`),
  printing one `BUILD ABILITIES {json}` line with `cpu_ms`, `cpu_ms_p95`, `cpu_ms_max`, `memory_bytes` and the co-op
  `event_list`. Budget: 1,000 owners with 5 effects each within 1 ms on a 2020 desktop core (test allows 2 ms).

## Save and world state (`addons/aaa_save`)

- `save_file.gd` (`AaaSaveFile`): versioned `*.aaasave` container (`AAAS` magic, format version, game version, sorted
  JSON header with Unix time in s, play time in s, label and thumbnail size in px readable via `read_header` without
  loading section bodies, and compressed named sections with length caps and per-section SHA-256). Writes to `<path>.tmp`,
  flushes, rotates `.bak.1`..`.bak.N`, and renames into place; `load_file` falls back to the newest intact backup on
  damage and emits cloud-copy signals (`cloud_upload_ready`, `cloud_pull_requested`, `save_loaded`) with path and
  SHA-256. Accepts an optional `Image` thumbnail (encoded as lossless PNG in the `_thumbnail` section; readable without
  decompressing world sections via `read_thumbnail` or from a loaded result via `extract_thumbnail`). **`*.aaasave` holds
  no cryptographic signature: checksums find damage (truncation, bit flips), not tampering.** Plain-Variant binary
  decoding (no `str_to_var` or object decoding), length caps before decompression/allocation, and `allowed_scenes` keep
  untrusted files from running code or exhausting memory, but do not prove who wrote the data.
- `save_job.gd` (`AaaSaveJob`) is the handle returned by `AaaSaveFile.save_file_async(...)`. By default it snapshots
  mutable containers on the main thread, including packed arrays passed as entire sections. Packed arrays and thumbnail
  pixels use copy-on-write. Use `clone_sections = false` only when no caller will modify the sections or any nested
  data until the job finishes. The worker handles PNG
  encoding, Variant serialization, Zstd/Deflate compression, SHA-256 hashing, chunked `.tmp` and `.bak.1.tmp` writes,
  backup rotation and atomic rename on `WorkerThreadPool` through a self-contained worker with no back-reference.
  Use one `AaaSaveFile` per destination. Each instance runs one worker at a time, in submission order. A successful
  job produces the same bytes as `save_file()` and emits `cloud_upload_ready` and `job.finished` on the main thread
  when collected. Keep a handle and call `poll()` or `wait()` to finish earlier jobs in order even if the owner was
  dropped and an intervening job was cancelled.
  `cancel_pending()` marks all queued jobs cancelled before notifying their listeners. `shutdown()` also waits for
  the active worker. During shutdown, a callback that tries to save on the same instance gets `shutting_down`
  (a failed result or an already failed job). The instance accepts saves again after `shutdown()` returns.
  Cancellation during preparation leaves the primary and backups intact. Once backup rotation begins, cancellation
  cannot interrupt the rename sequence. An OS failure or process kill during that sequence can leave partial rotation.
  The shutdown guard is removed when idle. There is no autoload or polling node. Budget for a 20 MiB
  world: <= 2 ms main-thread work in any frame and <= 1 s load. `AaaSaveJob.render_frame_time_chart()` renders a
  before/after frame-time comparison PNG on demand.
- `save_migrations.gd` (`AaaSaveMigrations`): registry of `n -> n + 1` Callables; `newer_version`, `missing_step`, and
  `step_failed` each return their own error code and leave the file on disk untouched.
- `world_state.gd` (`AaaWorldState`): diff-based persistence for nodes in group `aaa_world_state` (`aaa_save_state` /
  `aaa_load_state`, keyed by stable ID). Stores only field-level diffs (`changed`, `removed`, allow-listed `spawned`
  with `parent_id` tracking), preserves unknown IDs across saves, and validates all removals, ID conflicts, parents,
  and scenes before mutating `world_root`.
- Headless checks: `godot --headless --path game --script res://addons/aaa_save/save_check.gd -- <work_dir> <main|fuzz>`
  (`tests/test_save.py`) and `godot --headless --path game --script res://addons/aaa_save/save_async_check.gd -- <work_dir> main`
  (`tests/test_save_async.py`).

## Tiled dynamic navigation (`addons/aaa_nav`)

Rebuilds only the navmesh tiles touched by destruction or landed debris, off the main thread (G15).

- `AaaNavTiles` (`nav_tiles.gd`, a `Node3D`): add under the world root, call `setup_grid(world_bounds)` to create a square
  grid of `NavigationRegion3D` tiles (`tile_size = 16.0` m by default, voxel-aligned Recast `border_size` and
  `filter_baking_aabb` so adjacent tile seams meet without gaps), then `bake_all(false)` for initial setup or
  `bake_all(true)` to bake asynchronously across frames.
- Automatically connects to `AaaFractureBody.broken` under the source root (`auto_watch_fractures = true`, plus
  `watch_fracture_body` / `watch_subtree`). Any node can mark a changed volume with `mark_dirty(world_aabb)`.
- Dirty boxes from the same frame are merged via fixed-point AABB union (`merge_dirty_boxes`), mapped to touched tiles
  (including the Recast agent-radius erosion margin), and deduplicated into a queue. For each dirty tile, source colliders
  (`StaticBody3D` and optional frozen `RigidBody3D` fracture chunks) are queried spatially via
  `PhysicsDirectSpaceState3D.intersect_shape` over only that tile's expanded baking AABB (O(colliders in tile), independent
  of total world size) and baked into a fresh staging `NavigationMesh` via
  `NavigationServer3D.bake_from_source_geometry_data_async`, swapping atomically on completion while untouched tiles keep
  their existing `NavigationMesh`.
- Zero cost when unused or idle: no autoload, `set_process(false)` whenever idle or waiting for worker slots, cached
  physics query objects (no per-frame allocation), and no debug nodes allocated until `debug_enabled = true`. With
  `debug_enabled = true`, draws the tile grid, per-tile navmesh polygons (rebuilt tiles highlighted), and the active path
  ribbon (`set_debug_path`); `make_top_view_camera()` builds an orthographic top-down camera framing the grid for
  before/after captures.
- Budgets: 16 m tile ready within 50 ms, main thread 0.5 ms or less in any frame (test allows 2x headroom).
- Headless check: `godot --headless --path game --script res://addons/aaa_nav/nav_check.gd` (`tests/test_nav.py`, emits
  `BUILD NAV {json}`).

## World streaming (`addons/aaa_world`)

Worlds bigger than memory: scene tiles on a square grid, loaded round moving points and let go behind them.

- `AaaWorldStreamer` (`world_streamer.gd`, a `Node3D`): put it under the world's root at the identity, give it a `source`
  and `add_focus(node)` (none: the current camera). A tile loads while a focus is within `load_radius` of its nearest edge
  and goes once every focus has been past `unload_radius` for `unload_delay` seconds. Files are read by `ResourceLoader`
  threads, scenes instantiated on a worker thread, and their nodes added a few at a time within `budget_ms` a frame
  (everything the node does counts, unloading too; it is sure of a quarter). A tile is hidden until it is whole. Near
  tiles come first, and of equally near ones those ahead (`look_ahead` seconds). `pool_size` keeps unloaded tiles for
  reuse. Signals: `tile_loaded`, `tile_unloading` (save its state now), `tile_unloaded`, `tile_failed`.
  `stats()` has loaded, loading, attaching, unloading, queue, pooled, failed, `last_instantiate_ms`,
  `worst_instantiate_ms`, `last_frame_ms`, `worst_frame_ms` and `over_budget_steps`; `clear_distance()` is the distance
  to the nearest tile still missing, which must stay beyond the camera's far plane.
- Only the children of plain, scriptless `Node3D` and `Node` nodes are added one by one. A mesh, a body, a skeleton or a node
  with a script goes in whole with all below it, so its `_ready` finds its children; a tile whose root has a script is
  therefore one step. Metadata `aaa_whole` on a node asks for the same.
- `AaaWorldSource` (`world_source.gd`): `from_manifest("tiles.json")`, JSON `{"cell_size": 128, "tiles": {"3,-7":
  "tile_3_-7.scn"}}`, and/or `procedural`, a `func(cell: Vector2i) -> Node` that runs on a worker thread. `remake(cells)` on the streamer has
  procedural tiles made again, pooled ones too, and so has setting another `source`.
- `AaaFloatingOrigin` (`floating_origin.gd`): a node beside the world's others. When `focus` is `threshold` metres out it
  moves every top-level node back in one physics tick, whole metres, and emits `shifted(shift, offset)`; `to_world` and
  `to_scene` convert (world positions are 64-bit). Characters and moving platforms are put in place at once in the
  physics server, and the streamer places its tiles from their cells. Plain `Node3D` folders at the identity are looked
  into; the groups `aaa_origin_folder` and `aaa_origin_fixed` force either way. The streamer moves at once only the tiles
  within `shift_near` (192 m) of a focus or in the frustum of any camera that draws this world, and the others within
  `budget_ms` in the frames after (7 of them at 60 fps with 80 tiles left). A tile left for later is, where it still is and
  where it belongs, outside every frustum, and its old place is beyond all loaded tiles; this is checked each frame and
  again right before drawing. For that the shift must be long: keep `threshold` at least twice `unload_radius` and three
  `cell_size` (1,920 m for 768 and 128; the default is 2,048), or more tiles move at once, in the worst case all, as before.
  `tile_at` puts a late tile in place before it returns it; `shift_near = INF` turns all this off. The game corrects any position it keeps
  itself, and shaders and particles that use world positions, on `shifted`.
- `AaaWorldGrid` (`world_grid.gd`): the grid arithmetic alone.

`aaa world-stream` flies triangular laps through a manifest or a synthetic city (`slices/world/build_city.gd`: 1,600 tiles of
265 nodes, 240 mesh boxes, 200 MultiMesh boxes and 8 bodies, 128 m each; written once into the artifacts, about 88 MB, never
committed). Frames are paced at 60 a second and the wait is not counted. An origin shift of
`--origin-threshold` metres is made every `--shift-every` seconds, back and forth, far more often than a game would need;
`shift_frames` has their number, median, p99 and worst ms, and how many tiles moved at once and later. A frame is measured
from one wait to the next, and the wait comes after the last `_process`: a shift, its upkeep and that frame's streaming are
in one frame. `passed`: `budget` (no frame over the budget and 4 ms
on instantiation, and at most 1 in 1,000 with the streamer as a whole over it), `pop_in` (no tile appeared or was missing
nearer than `--view`), `thrash` (none loaded and gone within `--thrash-seconds`), `shift` (no frame with a shift takes 16 ms more
than the median frame), `unload` (after leaving, the object count is
within 2 % of before and no node is orphaned) and `tiles` (none failed). `--naive` is the control: tiles instantiated on
the main thread and added without a budget. Headless, it measures the main thread only; `--rendered` draws too.

Measured headless on a 4-core cloud machine, 2026-12-22, view 512 m, load 640 m, unload 768 m, two 3 km laps at 60 m/s (naive:
with `--shift-near inf`):

| | budget 2 ms | naive |
|---|---|---|
| Instantiation a frame, p99 / worst | 1.9 / 2.5 ms | 4.0 / 5.6 ms |
| Streamer a frame, p99 / worst | 2.0 / 2.9 ms | 4.7 / 8.4 ms |
| Frames with the streamer over 6 ms | 0 of 5,914 | 14 of 5,910 |
| Whole frame, worst without an origin shift | 4.9 ms | 9.1 ms |
| Whole frame with one, median / worst of 38 | 8.0 / 11.0 ms | 19.1 / 25.2 ms |
| Frames over 16.7 ms (all with a shift) | 0 | 35 |
| Tiles settled / peak | 101 / 126 | 101 / 126 |
| Nearest a tile appeared | 628 m | 634 m |
| Thrash | 0 | 0 |
| Static memory empty / settled / peak / after leaving | 60 / 180 / 212 / 84 MB | 60 / 180 / 211 / 85 MB |
| Objects before / peak / after leaving | 1,546 / 68,530 / 1,548 | 1,546 / 68,454 / 1,548 |

The 25 MB left after leaving are unexplained; they do not build up (201.0 MB after lap 1, 201.4 after lap 2, recorder included).

What a shift costs (ms, same machine). `before` is the add-on that moved every tile in the shift's frame, on the same flights:

| | shifts | median | p99 | worst | worst frame without a shift |
|---|---|---|---|---|---|
| 60 m/s, before | 38 | 22.3 | 29.5 | 31.6 | 5.1 |
| 60 m/s, three runs | 38 each | 8.0 to 8.4 | 10.1 to 10.7 | 10.4 to 11.0 | 4.9 to 5.5 |
| 120 m/s, before | 18 | 22.8 | 26.2 | 26.3 | 5.6 |
| 120 m/s, three runs | 18 or 19 | 8.4 to 8.5 | 10.1 to 10.8 | 10.1 to 10.9 | 5.9 to 11.5 |

Where that time goes, 120 tiles moved at once and nothing else going on (`slices/world/shift_profile.gd`, medians of 20; run to
run the first row was 12.7 to 20.8 ms, so compare rows, not digits). `write` is setting the tiles' positions, `notify` Godot
telling each moved node that wants to know, `render` the rendering server's culling tree, `physics` the longer next step:

| Tiles | Nodes | Mesh instances | write | notify | render | physics | total |
|---|---|---|---|---|---|---|---|
| as they are | 31,680 | 29,160 | 2.3 | 9.9 | 2.2 | 0.2 | 14.6 |
| all under one parent, moved once | 31,680 | 29,160 | 2.1 | 9.6 | 2.2 | 0.2 | 14.1 |
| without bodies | 29,760 | 29,160 | 2.1 | 8.5 | 2.1 | 0.0 | 12.7 |
| bodies only | 2,520 | 0 | 0.2 | 0.6 | 0.0 | 0.2 | 1.0 |
| empty `Node3D`s in place of the meshes | 29,760 | 0 | 0.9 | 0.0 | 0.0 | 0.0 | 1.0 |
| hidden | 31,680 | 29,160 | 1.1 | 2.4 | 0.0 | 0.1 | 3.7 |
| a quarter of the tiles | 7,920 | 7,290 | 0.3 | 1.2 | 0.2 | 0.0 | 1.8 |
| boxes merged into 4 MultiMeshes a tile | 3,360 | 840 | 0.1 | 0.6 | 0.0 | 0.1 | 0.8 |

## Perception (`addons/aaa_perception`)

Game-agnostic creature sight, hearing, memory and lazy debug drawing (G15 step 1).

- `AaaPerceptionManager` (`perception_manager.gd`, a `Node`): schedules all `AaaPerceiver` sight looks and budgeted
  `AaaStimulus` (`perception_stimulus.gd`) noise events in deterministic node-path order within a hard per-frame ray
  budget (`max_rays_per_frame`, default 64). The test checks net object growth. Ray queries and paths can allocate.
  Sight resumes at the next sample after exhausting the budget. If a full frame cannot resolve the direct sound path,
  `incomplete_hearing_checks` counts it. An unresolved path does not establish audibility. Reports `last_rays_used`,
  `peak_rays_used`, `oldest_look_age_seconds`, `oldest_look_late_frames`, and `last_step_usec`; joins `aaa_state`.
  Buffers `noticed`, `lost`, and `heard` signals and flushes them after each `step(delta)` so callbacks may add or
  remove perceivers and targets safely.
- `AaaPerceiver` (`perceiver.gd`, a `Node3D`): looks down `-Z` in a cone (`fov_degrees`, `sight_range_m`) with an
  all-round close zone (`near_radius_m`). Notice rate scales with `(1 / base_notice_seconds) * visibility *
  (1 - d / sight_range_m)^distance_falloff_power * angle_factor * illumination` across target sample points on
  `sight_mask`. Hearing evaluates budgeted noise events (position, dB at 1 m, tag), taking the louder of the
  connected `navigation_map` path length and the straight line through walls, minus `wall_loss_db` per wall crossed on
  `hearing_mask`. Fixed-capacity packed-array memory stores last position, time and linearly fading certainty per
  target (`memory_duration_seconds`). Signals: `noticed`, `lost`, `heard` (also logged to `Harness` when present).
- `AaaPerceptionTarget` (`perception_target.gd`, a `Node3D`): sight sample points (`sample_offsets`), reported
  brightness (`illumination` 0 to 1, default 1), own-collider check, and `emit_noise(loudness_db, tag)`.
- `AaaPerceptionDebug` (`perception_debug.gd`): draws cone, near circle, latest sample rays, fading memory markers,
  and a billboarded state label. Off by default (`debug_draw = false`) and creates no nodes or per-frame work while off.
- Example scene: `res://examples/perception/perception_example.tscn` (lit corridor, central pillar, dark corner
  alcove, L-shaped navmesh, two perceivers and an intruder).
- Headless check: `godot --headless --path game --script res://addons/aaa_perception/perception_check.gd`
  (`tests/test_perception.py`).


So visiting nodes is cheap; each **visible mesh instance** that has to tell the rendering server is what costs. **Guideline:** for
a cheap shift build tiles of few `VisualInstance3D` nodes: merge repeated meshes into a `MultiMeshInstance3D` a tile and static
ones into one mesh (at the price of culling and LOD by the tile, not by the object). Folders, one common parent and bodies
hardly matter. Tried and dropped: sending each tile's transforms by hand (`force_update_transform`; within the noise, or slower),
touching the tiles' memory in the frames before (under 5 %), `--render-thread separate` (52 ms, not 21) and worker threads (Godot 4.7
refuses changes to nodes in the tree from other threads, and hands their notifications back to the main thread).

Precision (`world_check.gd`, corner of a box within 35 m of the camera, 40 km out on x and 24 km on z): 0.02 mm with the
origin moved, 11.7 mm without; 10 s of walking in steps of 23 mm comes out 0.09 mm wrong with it and 62.5 mm without.

Limits:

- An origin shift is still the longest frame: about 0.2 ms for each tile (265 nodes) in view or near, 42 of 120 here. It grows
  with the view distance, the field of view, a second camera and a steep pitch (a frustum is looked at 512 m up and down).
- For up to about ten frames after a shift, tiles that no camera sees and no focus is near are out of place, with their bodies: a ray
  shot 500 m backwards misses them. What leaves its tile (a car driven away) must be reparented, as for unloading. Not
  seen to: `ReflectionProbe`s that update always, and shadows of casters farther than `shift_near` (raise it for a low sun).
- 2 ms is not enough at 300 m/s with these tiles: tiles appeared at 18 to 108 m, with origin shifts or without, before and after
  this change, and shift frames took 13 to 16 ms (39 to 49 before). At that speed the 128 m between the radii take 0.4 s to
  cross: raise the budget, lower `--thrash-seconds` or widen the gap.
- The budget is per frame, so few frames a second stream less: at 10 frames a second (llvmpipe) tiles came as near as 397 m
  at 60 m/s.
- `max_loads` is 1: in Godot 4.7.2 without a renderer, `ResourceLoader` threads that load scenes at the same time now and then
  mix up RIDs ("Attempting to initialize the wrong RID", then "Parameter "material" is null"). Not seen with Vulkan. With one load at a time it still happened once in about 40
  flights here (a tile was being freed while another loaded), and `aaa world-stream` then fails with that error: run it again.
  Fixed on `aaa/4.7` by PR 193 (threads can create resources at the same time) for the several-loads case: with 144 city-like
  tiles of 264 nodes each (`slices/world/build_city.gd`, `ResourceLoader.load_threaded_request` only, no add-on, headless), the
  4.7.2-based build used until now failed 3 of 8 runs with 4 loads at once, and a build of `aaa/4.7` at 02ceca30ea gave 0 errors
  in 8 runs with 4 loads and 0 in 8 runs with 8 loads. Simple box tiles did not reproduce the error on either build. The
  one-load "material is null" above is neither reproduced nor claimed fixed. Use that build before raising `max_loads`; the
  default stays 1 until the flight tests have been rerun with more.
- A single node is never split, a load cannot be called off, and there is no memory budget and no far stand-in (HLOD) for
  tiles beyond the load radius.

## Subtitles and captions (`addons/aaa_text`)

Game-agnostic subtitle and closed-caption overlay with zero cost when unused (no autoload, `_process` disabled while
idle or stopped, pooled row widgets, zero per-frame heap allocation on steady active frames).

- `subtitle_track.gd` (`AaaSubtitleTrack`, extends `Resource`): timed cue track stored in parallel packed arrays sorted
  stably by start time with a running-maximum end prefix for O(log N + k) zero-allocation active queries
  (`fill_active`, `fill_constancy_window`). Imports SubRip (`load_srt` / `parse_srt`) and W3C WebVTT (`load_vtt` /
  `parse_vtt`, supporting `NOTE`/`STYLE`/`REGION` blocks, `<v Speaker>` voice spans, `<c.sfx>` sound captions, and cue
  settings) via `load_file` / `parse_text`; malformed files return `{"ok": false, "code", "line", "message"}` with the
  1-based line number and never crash. Includes deterministic balanced line wrapping (`wrap_lines`, default 42
  characters per line) and UAX #9 Unicode right-to-left detection (`is_rtl_text`).
- `subtitle_view.gd` (`AaaSubtitleView`, extends `Control`): binds to any `AudioStreamPlayer`, `AudioStreamPlayer2D`,
  or `AudioStreamPlayer3D` (`bind_audio`, `play_audio`, `pause_audio`, `seek_audio`, `stop_audio`, `sync_audio`) or a
  manual clock (`set_time`), keeping cues synchronized through play, pause (`stream_paused`), seek, and stop. Stacks
  overlapping speakers vertically (up to `max_visible_cues`, default 4) with per-speaker colours (custom or
  deterministic high-contrast palette), four viewport-scaled `TextSize` presets (`SMALL`, `DEFAULT`, `LARGE`,
  `EXTRA_LARGE`, enforcing `<= 42` visual characters per line at `DEFAULT`), four `BackgroundStyle` modes (`NONE`,
  `SHADOW_ONLY`, `TRANSLUCENT_BOX`, `SOLID_BOX`), configurable `reading_speed_cps` / `min_cue_duration_sec` extension
  (clamped so one speaker never self-overlaps), RTL layout and text direction, and directional sound captions
  (`push_sound_caption`, `compute_bearing_deg`, vector arrow rotating to static bearings or live `Node3D` sources).
  Setting `debug_overlay = true` draws the title-safe rectangle and row bounds for visual verification.
- Stated budget: `<= 0.1 ms/frame` with 4 lines shown on a 2,000-cue track (2020 desktop core; test gate 0.2 ms),
  `0.0 ms/frame` when idle.
- Headless check: `godot --headless --path game --script res://addons/aaa_text/subtitle_check.gd -- <work_dir> main`
  (`BUILD SUBTITLES {json}`, `tests/test_subtitles.py`).
- Rendered debug-view proof pictures (`1280x720` and `1280x800`, smallest and largest size; honours
  `AAA_KEEP_PICTURES`): `godot --path game --script res://addons/aaa_text/subtitle_check.gd -- <out_dir> render`
  (`BUILD SUBTITLES_RENDER {json}`).

## UI audit (`addons/aaa_harness/ui_audit.gd`)

`aaa ui-audit res://SCENE.tscn [--expansion 0.4] [--rendered] [--out DIR]` (MCP `ui_audit`) checks a UI scene for
gamepad navigation, localization and accessibility faults (G22, G23). `AaaUiAudit` is a `RefCounted` helper (not an
autoload; zero cost when unused), and its live debug overlay (`AaaUiAudit.create_overlay(report)`, `FocusOverlay`)
disables `_process` and `_physics_process` so it adds 0 ms/frame and zero per-frame allocations when idle.

Faults reported in `faults` (exit 1 when any fault is found, 0 on a clean menu):

| Kind | What it catches |
|---|---|
| `unreachable_control` | A visible enabled interactive `Control` that cannot be reached via D-pad (`ui_up`/`ui_down`/`ui_left`/`ui_right`) from the initial focus (`focus_mode != FOCUS_ALL`, disabled recursive focus, or broken focus neighbors) |
| `missing_initial_focus` | Opening the menu left no focus owner and pressing D-pad Down focused nothing (the audit then falls back to the first focusable control to inspect the rest of the focus graph) |
| `focus_trap` | Reachable controls forming a terminal strongly-connected component (Tarjan SCC) strictly smaller than the reachable set (1-node dead end / self-loop or multi-node cycle with no exit back to the rest of the menu) |
| `popup_focus_lost` | Closing a popup or modal overlay left the viewport without a visible focus owner. The audit checks newly revealed controls while the popup is open, including controls with no directional focus. |
| `popup_not_closed` | A popup stayed open after cancellation and any available Close, Cancel or Back action. The audit stops probing popups to avoid activating an unintended action. It never selects a dialog's confirmation button to dismiss it. |
| `clipped_label` | After deterministic pseudo-localization (Latin-1 accents, brackets `[...]`, `+40%` default expansion, preserving `%s`/`{0}` placeholders and BBCode tags), a `Label` (matching `autowrap_mode` break flags and `line_spacing`), `Button`, `LinkButton`, or `RichTextLabel` (horizontal overflow even when `scroll_active` is true) overflows its content box, an ancestor with `clip_contents`, or the viewport |
| `missing_screen_reader_name` | A focusable or interactive `Control` whose effective AccessKit screen-reader name is empty (no `accessibility_name`, no `accessibility_labeled_by_nodes` target with text, and no class fallback such as `Button.text`/`tooltip_text` or `LineEdit.placeholder_text`) |

`Range` values (`HSlider`/`VSlider`) and `TabBar` tabs mutated during D-pad traversal are restored afterwards, and
buttons whose name or text contains `quit` or `exit` (or metadata `aaa_audit_skip`) are skipped when probing popups.

Writes `ui_audit.json` and `focus_map.png` (control boxes, `START` marker, color-coded directed focus arrows, and
fault badges; with `--rendered`, overlaid directly over the rendered menu and alongside `focus_map_rendered.png` from
`FocusOverlay`). Budget: 60 s for a 50-control screen. Self-check headless:
`godot --headless --path game --script res://addons/aaa_harness/ui_audit_check.gd -- self <out_dir>`
(`tests/test_ui_audit.py`).

## Scene diff and merge (`aaa scene diff`, `aaa scene merge`, `scene_diff.py`)

Reads and writes Godot 4 text scenes (`.tscn`, format 3 and 4) directly in Python without starting Godot.

- **`aaa scene diff A B`** (MCP `scene_diff`): parses both scenes, normalizes `ExtResource` references to `(type, path)` and
  `SubResource` references to bottom-up structural digests, ignores declaration order, `load_steps` and regenerated node
  `unique_id`s, and reports each moved, renamed, added, removed or re-parented node and each changed resource once in plain
  words (`summary` and structured `changes`). Spatial moves on `transform` (`Transform3D` / `Transform2D`) or `position`
  report coordinates and distance. Renaming or re-parenting a parent node does not spam its descendants.
- **`aaa scene merge BASE OURS THEIRS [--out FILE]`** (MCP `scene_merge`): aligns `BASE -> OURS` and `BASE -> THEIRS`
  semantically and performs a three-way merge of nodes, properties, groups, `node_paths`, sibling child order, editable
  instance overrides, sub-resources, connections (including multi-bind) and editables. Concurrent edits to different nodes
  or different properties merge cleanly with non-colliding `ExtResource` / `SubResource` IDs, remapped `NodePath`s, preserved
  override `unique_id`s, pre-order node layout and topologically sorted sub-resources so every merged scene opens in Godot
  (`--out` is written atomically). Conflicting edits return `ok: false` (CLI exit 1) with named `conflicts` and leave
  `--out` untouched.
- **Cost (10,000-node scene, single core):** diff ~360 ms / ~37 MB peak; three-way merge ~660 ms / ~56 MB peak (budget: 2 s).
  Zero runtime cost in Godot (offline Python tool, no autoload).
- **Limits:** binary scenes (`.scn`) are not supported; without `unique_id`s, a node that is simultaneously renamed and has
  every one of its properties replaced cannot be distinguished from a remove plus add.

## Exploratory QA bot (`addons/aaa_harness/explorer.gd`, `aaa explore`)

An automated frontier-exploration bot (T12) that drives any game's `aaa_player` exclusively through real Godot inputs
(`move_forward`, `move_back`, `move_left`, `move_right`, `sprint`, `jump` and `InputEventMouseMotion`), visits
unexplored areas, and reports four classes of faults, each with a reproducible `--spot` and CLI `reproduce` command:

- **`fall_out_of_world`**: the player drops more than `fall_depth` (default 6.0 m) below the lowest confirmed safe floor
  while falling. The `--spot` points at the drop entry rim; the cell is marked as a hazard and the bot recovers to its
  last safe spot to keep exploring.
- **`hole`**: either a sheer floor pit drop (`>= 1.8` m below the floor, confirmed on two waist-guarded downward rays) or
  a narrow void seam/crack in the floor collider (confirmed 8 cm apart with solid floor across or on both sides, so
  zero-width modular tile seams never trigger false reports).
- **`stuck`**: when forward progress stalls for 1.1 s, the bot runs a five-phase real-input escape sequence (back,
  left+back+jump, right+back+jump, turn +90 deg + forward + jump, turn +180 deg + forward + jump, 3.25 s total). Normal
  walls and corners escape cleanly and only mark the blocked cell edge; only places where the player remains trapped
  within 0.85 m are reported as `stuck`.
- **`error`**: any engine or script error captured by `ErrorLog` during exploration, reported with the player's `--spot`
  and the error message.

**Efficiency and determinism:**
- Not an autoload: `explorer.gd` is instantiated only on demand and keeps `_process` and `_physics_process` disabled
  (with zero grid buffers allocated) until `begin()` is called.
- Zero per-frame heap allocation: flat pre-allocated `PackedByteArray` / `PackedInt32Array` / `PackedFloat32Array` grid
  (default 128 x 128 cells at 1.5 m = 192 m x 192 m, ~0.45 MB), generation-stamped BFS frontier planner, one reused
  `PhysicsRayQueryParameters3D`, and a 4-slot `InputEventMouseMotion` ring.
- Budget: 0.5 ms per physics tick for bot logic on a 2020 desktop core (test allows 2x = 1.0 ms); 20 seeded faults in
  10 minutes of game time.
- Same seed gives the same exploration path and fault list on fixed-step physics.
- Proof / debug view: `coverage_map.png` (annotated top-down map with visited cells, hazards, bot trail, spawn diamond,
  and color-coded fault pins `F`, `H`, `S`, `E`) plus `explore.json`.

Headless check (20 seeded faults, identical clean copy, spot reproduction, determinism, idle cost and CPU/memory budget):
`godot --headless --path game --script res://addons/aaa_harness/explorer_check.gd -- <work_dir>` (`tests/test_explore.py`).
