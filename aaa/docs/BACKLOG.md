# Backlog

[GitHub Issues](https://github.com/DarrellBest-Org/godot/issues) tracks all live work, claims, history and evidence.
Use this page for technical context and ranking. Follow the [issue workflow](../../AGENTS.md#github-issues-workflow).

Goal (owner, 2026-12-19): a game-agnostic Godot platform that produces truly AAA content and is driven entirely
by agents. City of No Angels (CONA) is the first game on it; everything built here must help any later game.

Goal (owner, 2026-12-21): every feature in the AAA feature catalog (`AGENTS.md`) reaches 100, the agent tooling
included. Record outstanding hardware checks on the relevant issue.

Status: **done** (built and exercised by a test), **partial**, **open**, **blocked** (with the cause).
Priorities from the handoff: P0 first slice, P1 production, P2 game-dependent, R research.

## Current implementation and verification priorities (2026-12-31)

This checkpoint supplements the earlier dated snapshots below; it does not replace their evidence.
The catalogue still has 85 features at an overall rating of 42. GitHub Issues is the live tracker for
claims, dependencies, acceptance and evidence. Passing a test or improving a screenshot is not the
same as completing a feature or shipping a game.

| Order | Scope | Current status and next gate |
|---|---|---|
| 1 | T7 [#442](https://github.com/DarrellBest-Org/godot/issues/442), custom engine releases | Partial: local custom 4.7.2 .NET builds have been exercised. Pin exact editor/template provenance and verify the supported platform matrix on authorized local machines before any release. Stock Godot is not the substitute; no paid CI. |
| 2 | G11 [#434](https://github.com/DarrellBest-Org/godot/issues/434), wardrobe | Partial: a T-shirt cut and sewn to the body [#435](https://github.com/DarrellBest-Org/godot/pull/435) merged, with the mesh retention during repeated wardrobe changes fixed and [independently retested](https://github.com/DarrellBest-Org/godot/pull/435#issuecomment-8245148858). A strip of suit at the hem in deep crouches, sharp lap folds when seated and a collar peak remain; cloth motion is tracked in [#432](https://github.com/DarrellBest-Org/godot/issues/432). |
| 3 | T5 [#443](https://github.com/DarrellBest-Org/godot/issues/443), native performance gate | Partial: feature-specific native measurements exist; the approved reference-hardware baseline, real seeded GPU regression and noisy-run verdict are still owed. Then qualify first-run pipeline hitches (P10) and native scene streaming (G6). |
| 4 | R14 [#384](https://github.com/DarrellBest-Org/godot/issues/384), terrain | [#309](https://github.com/DarrellBest-Org/godot/pull/309) remains open. The corrected CPU streaming hot paths are measured; matched production-material, steep-terrain, collision and full-game native performance still need proof before approval. |
| 5 | G11/G12 [#433](https://github.com/DarrellBest-Org/godot/issues/433), digital humans | Body generation, native limb correction, and static hair improvements merged. Hair defaults to quarter density with full strands an explicit close-up choice. Dynamic hair LOD, load latency and a real dressed crowd with hair remain open. |
| 6 | R4 [#389](https://github.com/DarrellBest-Org/godot/issues/389), probe relighting | Paired test and engine drafts [#359](https://github.com/DarrellBest-Org/godot/pull/359), [#360](https://github.com/DarrellBest-Org/godot/pull/360) have functional evidence; final optimized native street cost is outstanding. |
| 7 | T1 [#444](https://github.com/DarrellBest-Org/godot/issues/444), agent tooling | Existing headless scene and live gameplay operations are built. A scoped live-editor transaction with undo/redo, authentication, replay receipt and a real Codex acceptance run is open. |
| 8 | G25 [#382](https://github.com/DarrellBest-Org/godot/issues/382), facial animation | Audio-to-viseme runtime merged with corrected lip closure and targeted native evidence; a distinct rig, independent hand-keyed reference accuracy, capture and cleanup remain open. |

Each priority uses its feature spec's named AAA reference and metric, not a generic quality claim. For
visual reviews, use the same camera pose/FOV, lighting/exposure, resolution and quality, with licensed
reference material or a repeatable path-traced comparison where applicable. Inspect actual matched
in-engine frames and motion, record mismatches and frame-time budgets, and distinguish native GPU from
software/headless tests. Keep synthetic/reference scene results separate from actual downstream gameplay.
Feature-specific tests, screenshots, or a faster CPU microbenchmark do not establish a whole-game
performance improvement. Numerical ratings change only through the normal three-file evidence process.

## Owner asks added 2026-12-19

- **open, P1** Build the fork's editor and export templates for Linux, Windows and macOS with GitHub
  Actions, install the editor on Thor, and use it to work on CONA. The fork's master is 4.9-dev while CONA
  ships on 4.7.2 .NET, so cut a pinned release branch (a 4.7.x base, or a tested 4.9 move for CONA) instead of
  tracking master. Needs the .NET (mono) build for CONA. CONA itself still ships on Windows and Linux only;
  macOS is for the editor and tools.
- **open, P1** CONA reality check: pick random spots on the map, render the game camera at each spot's real
  coordinates and heading, fetch a street-level photo of the same place, compare side by side with
  `aaa compare --mode look`, and rank what to work on next by the gaps that repeat across many spots
  (fixes must improve the whole map, not one corner). Needs: a geo-to-game camera mapping from CONA's
  world bake, a photo source whose license allows it (Mapillary is already in CONA's sources list), and a
  batch command that writes one report per spot plus a summary.
  Platform side done 2026-12-19 (`aaa survey`, MCP `survey`); CONA's spot picker and photo fetch still open.

## Windows (walkingcorpses' PC: Windows 11, RTX 3080), added 2026-12-20

AGENTS.md puts Windows off limits unless the owner says otherwise: these run on a contributor's Windows PC and
need the owner's yes before they merge.

- **done** (merged as PR 7, 2026-12-21) Platform runs on Windows (branch
  `claude/windows-support`): test windows kept off the desktop (`AAA_OFFSCREEN=1`), UTF-8 for every text file and
  pipe, an asset include like `/etc/passwd` no longer lands on the drive root, a warning when a window was shrunk to
  fit the screen, an import that Godot crashes at the end of or hangs in is run again, Windows twins of Linux-only
  tests.
- **done** (merged as PR 8, 2026-12-21) Bake race: a fast GPU bake ended while
  the editor was still reimporting textures, could not import its own lightmap ("reimport_files() recursively") and
  still printed BAKE OK. The bake now waits for an idle filesystem, reimports and checks the imported md5.
- **done** (merged as PR 9, 2026-12-21) Fresh clones imported the Poly Haven textures as 2D (no
  mipmaps, no VRAM compression) until an editor opened a scene, so a game run from a clone looked different from
  the author's: their `.import` files are now in git.
- **done** (merged as PR 10, 2026-12-21) Pool MEDIUM lightmap and the first GPU baselines (RTX
  3080, medium, 1280x720). `pool.exr` and `pool.lmbake` are in Git LFS from here on (Angel's condition, 2026-12-21).
- **triaged 2026-12-21, upstream editor, not ours** Editor prints "Can't use get_node() with absolute paths from
  outside the active scene tree" (`node.cpp:1910`) when it quits. It happens when the reopened scene has a selected
  node, saved in `.godot/editor/<scene>-editstate-<md5>.cfg` (`$selected_nodes`).
  - It reproduces in a bare project (one Node3D scene, one selected child) on the official 4.7.2 editor.
  - The pool with nothing selected quits clean.
  - Not the cause: the `aaa_bake` plugin, the autoloads, the scene's scripts (all stripped, still errors) and the
    scene's content (an unchanged copy with no saved selection is clean).
  - Harmless: the editor quits with exit code 0, and a bake's verdict does not read it.
  - Finding the exact editor call needs a debug build of the editor (a stack at the error). Report upstream once
    it is found.

## Milestone 1 (foundation and visual slice): state on 2026-12-19

| Item | Status |
|---|---|
| Pin Godot 4.7.2 and Blender 5.2; command-line execution | done |
| Blender kit script, editable .blend, byte-identical GLB per seed, Godot import | done |
| Pool slice: golden-hour sun, AgX, SSR, SSAO, SSIL, volumetric fog, reflection probes, wet tile, procedural materials | done (look not yet reviewed against a reference; the default `medium` preset turns SSR and SSIL off, so review shots at `--quality high`) |
| LightmapGI bake from the command line | partial: LOW preview baked in the cloud; MEDIUM bake owed on Thor |
| Six fixed views, scripted route with real input, smoke | done |
| Frame times on reference hardware | blocked: only a software renderer here; run `aaa playtest --route --perf 30` on Thor |
| CLI, MCP server, Blender bridge, scene tool | done (see the catalog in COMMANDS.md for what each test covers) |
| Pixel and photo-vs-render comparison, wrong-camera flag | done |
| Seeded visual and gameplay defects caught, fixed, rerun | done (`tests/test_acceptance.py`) |
| Missing asset, disconnected game, failed launch, timeout | done |
| Verify from Codex itself | open: the MCP server is tested with the MCP SDK client; no Codex session here |

## Unsupported in milestone 1 (cause, follow-up)

- **Live editor bridge** (select nodes, undo/redo in an open editor): scene edits work on files headless. A
  running-editor plugin with a loopback port is the follow-up (P1).
- **Perceptual verdict**: LPIPS and DINOv2 are reported (2026-12-21, `perceptual` extra); the baseline verdict can be
  made on any of them (`--metric`, #59); FLIP and LPIPS need a measured default threshold (part of T2).
- **Scripted lightmap bake API**: `LightmapGI.bake()` is not script-bound in 4.7. We press the editor's
  button from a plugin. A tiny engine patch exposing it is a good first fork change (R, small).
- **Many lights on a real GPU** (R16): GPU-MS of `aaa/engine/many_lights` (street, 500 lights) at 1440p on Thor or the RTX 3080
  (goal 16.6 ms), and a look at the same pictures there. Only lavapipe so far. Also a run on a
  driver with no ray query.
- **Leaves that sparkle** (G9, antialiasing): trees 8 m and more behind the pool's broken panes still glitter in motion at 1080p.
  Temporal antialiasing cut one-frame blinks there by 28% only (video of the walk, 2026-12-23). Next: fade far leaves
  into their distance version by pixel size, not by distance alone, and measure with the tour (`walk/tour.gd`).
- **Roof boards at grazing angles**: one row of dots is left above the pool's windows, at 0:43 of the tour.
- **Motion blur on a real GPU** (P6): PASS-MS of `AaaMotionBlur` at 1440p on Thor or the RTX 3080 (budget 0.5 ms), and a look
  at a fast turn in play. Owed.
- **OS-level input and controllers**: partly done 2026-12-20: `device` and `bindings` live-run requests press
  real key, pad button, stick and mouse events through the project's bindings and report binding coverage.
  Still engine-level (Input.parse_input_event); a true OS adapter (uinput, a virtual pad) is open (P1).
- **Screen recording of motion**: done 2026-12-20 for scripted runs (`playtest --record FPS`: Movie Maker,
  mp4 with audio, contact sheet). Follow-up: record a span of a live run (start and stop requests) (P1).
- **Camera search for an unknown reference pose**: done 2026-12-20 for the view (`fit-camera`: yaw, pitch, fov
  within 0.5 degrees on the pool). Position from one photo is unreliable at 1 m error (P1: more views, or
  depth from the photo).
- **Approved baselines in version control with review**: done 2026-12-19 (`aaa baseline check/approve/list`).
  Still owed: approve the pool's baselines on Thor's GPU at 1280x720 and commit them (cloud llvmpipe frames
  were not committed: they only match other llvmpipe runs).

## From the PR 1 re-check (2026-12-19)

- **done 2026-12-19** (`ReadyClock`: 5x the slowest of the last five ready times plus 30 s, 60 to 240 s; full
  240 s on the first run and after an import) The readiness watchdog waited 240 s by default before calling a run `not_ready` (the tests use
  30 s). Make it adapt: short once a machine's first-load time is known, long only for the first run after an
  import.
- **done 2026-12-19** (skips hidden and `.gdignore` folders, as Godot does) `needs_import()` walked the whole project on every Godot call. Fine for the pool slice, too slow
  for CONA's tree: keep a per-directory mtime index or rely on Godot's own `.import` files.
- **done 2026-12-19** (project, artifacts, `aaa/sources/`, `AAA_WRITE_PATHS`; script directories never writable) Writes were allowed anywhere under `aaa/` (so kit exports can land in `aaa/game/` and `.blend`
  sources in `aaa/blender/`). Narrow to the project, the artifacts directory and the asset source folders.

## Beyond Afterlight (owner, 2026-12-20: "more powerful than the reference images")

Matching Afterlight's frames is the floor. Where Godot 4.7 cannot reach them, the platform adds the feature (as a
game-agnostic addon first, in the fork's C++ when it needs engine access). Ranked by what the side by sides show.

Done
- Screen-space sun shafts and a depth-gated lens starburst: `AaaSunShafts` (addons/aaa_render), compute, half res.
- Scanned CC0 materials through the asset manifest (Poly Haven), anti-tiling world projection.
- Dressing: `AaaBunting` catenary pennants with backlit fabric; 20 scanned props; rubble and litter fields.
- Planar reflections for puddles (`AaaPlanarReflection`); procedural graffiti decals (`aaa decal`); procedural
  ivy (`AaaIvy`, `aaa leaf`); pendant lamps.
- Measured lighting: `aaa reference` path-traces a view in clay (Cycles) and reports the game's gap per region
  in stops. Its first run found the roof casting no shadow (kit import, fixed).

Next (in order)
1. Reflections: an oblique near plane for Camera3D in the fork (C++), so a mirror can sit on a floor with
   geometry below it (the deck); today the receiver must be on a layer the mirror skips.
2. Light quality: MEDIUM/HIGH lightmap bake with more bounces on Thor (cloud LOW only), then `aaa reference`
   on every view until no region is more than a stop off. Measured with a clay bake (LOW, llvmpipe): the game's
   interior is about 1.4 stops darker than Cycles at equal exposure, mean gap 1.1 stops. Try more bounces and
   MEDIUM first. **Done apart from window glass** (branch
   `claude/reference-clay-bake`). The gap was in the tool, twice: `aaa reference` rendered the clay variant with no
   baked light (since PR 11), and the variant's bake saw the real materials on everything inside instanced scenes
   (362 of 478 surfaces). With both fixed, every pool view at the committed MEDIUM bake, 4 bounces, RTX 3080:
   mean gap 0.16-0.51 stops, equal exposure within 0.25, every region within 1 stop except view_3's window glass
   (+1.14, +1.13: the game's glass reads milky where Cycles shows the trees). view_6 (a blank wall close up) fits
   its framing 2 px off and reads "not aligned", so its numbers are the least like for like. No bounce or energy tuning needed.
   Then (2026-12-21, `claude/reference-clear-glass`, `claude/pool-sky-yaw`): see-through is clear in both renders,
   and the pool's sky turned to face its Sun (it was 164 degrees off). Every region of every view is now within
   1 stop except one: view_2's basin wall by a deck seam (+1.61). Then (`claude/pool-deck-seam`) the seam closed:
   **every region of every pool view is within 1 stop of Cycles** (worst +0.85, view_7). Owed: Linux/Thor runs.
   - **done** (`claude/pool-deck-seam`) Pool: the deck had a 0.65 m slit behind the coping along both long sides
     (the basin edge is off the 2 m grid). Closed with a 2 x 1 m deck piece (`pool_floor_2x1`); view_2's wall
     +1.61 -> +0.76. `tests/test_pool_deck.py` casts rays over the deck: 504 holes before, 0 after.
   - **open** Auto exposure key (PR 17) was calibrated under the old sky: re-measure it once both are merged.
   - **done** (2026-12-22, `aaa_bake`) Baked sky light came from the wrong side: Godot 4.7's lightmapper samples the
     sky 180 degrees off about its Y axis (fixed upstream in 4.8, commit `1333bd6012`; no 4.7.x nor our `aaa/4.7` has it). The bake
     plugin now turns the sky by the other half for the bake only, on engines with the bug.
     `tests/test_bake_sky.py`: the baked bright side was -174 degrees from the real-time one, now 2 to 3 degrees at
     five yaws and 1.5 with a tilted sky. A LightmapGI's custom sky (`environment_mode` Custom Sky) is not
     corrected; the bake prints a warning. Baking by hand in a 4.7 editor still has the bug.
     The pool is rebaked (2026-12-22). Owed: new RTX 3080 baselines, Cycles numbers for every view.
   - **owed** (PR 94, Thor) Move to Git LFS: `materials/tiles/worn_{grime,look,shape}.png` (21.5 MB, 2048 px, regenerable with
     `aaa tile-wear`) and `slices/pool/pool_wear.png` (2.9 MB); the cloud cannot push LFS. Then re-measure the pool on a GPU.
3. Decals: posters, water stains and cracks; a decal scatter tool (graffiti is done). Partly done, needs review (branch `claude/decal-scatter`): `aaa stain`, `aaa crack`,
   `AaaDecalScatter`, 32 decals in the pool. Open: posters (need sourced art), a normal map for crack depth.
4. Vegetation: trees outside the windows (Poly Haven island_tree is 3.7M tris: needs LODs
   or impostors first, so an impostor baker belongs to the platform).
5. Camera: physical exposure (EV), auto exposure tuned for interiors, film grain, chromatic aberration, anamorphic
   streaks; HDR output on displays that have it.
6. Engine (fork C++): froxel fog resolution and temporal reprojection for sharper volumetric shafts; contact
   shadows; a reflection probe blend that does not leak sunlight indoors.

## Afterlight capabilities to add (from the post, not in the original handoff)

1. Runtime flashlight one-bounce GI (lit patches become small lights near the beam) and a sky-only vs baked
   A/B toggle with exposure held fixed (P1). The A/B is done 2026-12-21 (branch `claude/lighting-ab`): the `lighting` op (`sky_only`/`baked`), through `aaa session` and MCP
   `run_request`. Open: the flashlight GI; holding a scripted auto exposure (PR 17's AaaAutoExposure) during the A/B.
2. Flat-lit albedo from image models, with gloss, grout and roughness kept in shaders (P1).
3. Rubble generator at millions of fragments, culling hidden and tiny pieces, only large ones in shadows and
   bake: done 2026-12-20 except the bake (`addons/aaa_rubble`; LightmapGI does not bake MultiMesh, so large
   pieces take probe light). Collision done 2026-12-21 (branch
   `claude/rubble-collision`): the pile's surface plus a hull per loose large piece; the player now stands on the
   pool's deck heap (0.701 m, its top is 0.7) instead of sinking to the deck. Open: merged meshes for baking large pieces (P1).
4. One image driving stained-glass colour, the bake filter and the projected floor pattern (P2): done 2026-12-21 (branch `claude/stained-glass`): `aaa glass` and
   `AaaStainedGlass`. Real coloured light since 2026-12-22 (R5): shadowed lights carrying a photograph of the windows,
   in place of the decals, on all ten sun-side windows. Owed: its GPU cost on real hardware.
5. HDR output on capable displays, a native-resolution setting, 4K checks (P1). 4K checks done 2026-12-21 (branch `claude/native-4k`): a run renders and captures the
   `--resolution` asked for even when the window cannot fit the screen (3840x2160 came up 3840x1421 before), and
   the pool's route at 4K is measured. Open: HDR output; a native-resolution (fullscreen at the display's size)
   setting for players (not done: testing it would make a window cover the owner's whole screen).
6. Ambience with per-room echo and footsteps timed to real post-collision movement: done 2026-12-19
   (`addons/aaa_audio`, recorded CC0 room tone rather than synthesized). Camera bob from the same movement: done 2026-12-19 (`player.gd`, `bob_enabled` to turn it off).
7. Seam test: done 2026-12-19 (`aaa seams`, MCP `seam_test`, `aaa_seam` markers).
8. Bug reports carrying position and facing, and a launch argument that opens that spot: done 2026-12-19
   (`report` op, MCP `run_report`, `--spot`). CONA's F9 reports can adopt the same spot format.
9. Rebake budget planning (sun or geometry change forces a rebake); separate shadow map for moving objects
   over baked light (P1).
10. Domain agents (rooms, water, lighting, sound) after a room-by-room walkthrough (process, P1).

Also from the post: CPU path-traced bake (768 spp, 5 bounces), light probe grid, planar puddle reflections from
a mirrored camera, Z-fighting fix verified from three positions, auto exposure.

## Handoff backlog by area (open unless marked)

1. **Rendering and lighting**: P0 quality presets (partial: low/medium/high in `aaa_render`), bake workflow
   (partial), SDFGI and VoxelGI evaluated on the same scene, planar reflection prototype, contact shadows and
   exposure checks. P1 SSR stability and probe fallbacks, compositor effects with GPU cost. P2 ray/path
   tracing with fallback. R renderer changes when benchmarks justify them.
2. **Materials**: P0 PBR templates (partial: procedural tile, masonry, metal, glass, wood, water; no texture
   maps yet), wear, decals, edge damage, rust, stains. P1 layered and triplanar materials, texture arrays,
   validation, grazing-angle tests. P2 terrain blend, snow, mud, skin, hair, foliage, subsurface.
3. **Geometry**: P0 mesh LOD (on at import), visibility ranges, MultiMesh, occlusion culling. P1 HLOD, batching,
   collision simplification, draw-call and pop-in tracking. R GPU culling, virtual geometry.
4. **Worlds**: P0 naming, units, kit rules (partial: 2 m grid kit). P1 async loading, cells, streaming,
   memory budgets, world tools, seeded placement, traversal and teleport tests. P2 distant terrain, origin
   rebasing, double precision (CONA's 1:1 Los Angeles needs these).
5. **Blender production**: P0 done for one kit. P1 UV checks, texture baking, LODs, collision, import presets,
   preview sheets, license and provenance tracking. P2 rigging, retargeting, batch validation.
6. **Animation and characters**: P0 player controller (done, with collision and route tests). P1 state
   machines, blend spaces, root motion, IK, foot sliding tests. P2 motion matching, faces, cloth, hair, crowds.
7. **Simulation and gameplay**: P0 interaction (done: breaker), input remapping, saveable state, test harness
   (done). P1 physics benchmarks, navigation, AI perception and debug views. P2 destruction, fluids, vehicles,
   multiplayer as its own workstream.
8. **Audio**: P0 done in the cloud 2026-12-19 (`addons/aaa_audio`: footsteps from movement, box zones with room
   tone and reverb, buses, event log); owed: listening on Thor and setting levels by ear. P1 occlusion, loudness
   checks (LUFS of a captured mix; done 2026-12-20, `aaa loudness`), one-shot scatter (drips, creaks; done 2026-12-21, `one_shot_scatter.gd`). P2 acoustic simulation.
9. **Cinematics and UI**: P1 camera paths (done 2026-12-21: `camera_path.gd`, `playtest --camera-path`; 2026-12-22: fov and focus per key, cuts between paths with `camera_sequence.gd`, shot lengths, holds and takes), timelines, subtitles, themes, controller navigation, localization,
   accessibility. P2 offline high-resolution capture.
10. **Editor tooling**: P0 scene assembly (done: builder scripts and scene ops), asset validation (done
    2026-12-20: `aaa validate`), lighting
    presets, screenshots (done), performance overlay. P1 asset catalog, templates, bulk import, reviewable scene
    diffs (note: rebuilt .tscn files churn resource ids), diagnostics for missing resources and oversize
    textures (done 2026-12-20, same command; open: unused files, meshes without LODs, audio formats). P2 collaborative editing.
11. **Performance**: P0 reference hardware and packaged-build frame times, memory, load times (blocked here).
    P1 worst-case profiling, shader stalls, resolution scaling, long sessions, automated exports (done 2026-12-19 for Linux: `aaa export`, smoked; Windows and macOS exports
    need their templates, which the engine workflow builds). P2 upscalers,
    consoles.
12. **Testing and autonomy**: P0 views, route, smoke, visual checks (done). P1 frame-time distributions on
    hardware, regression baselines, agent loop budgets (time, iterations, usage) and saved traces,
    exploratory agent runs kept apart from regression tests.

## Milestones (handoff)

1. Foundation: done except the Codex check and Thor numbers.
2. Visual slice: cloud parts done 2026-12-19 (spots and reports, seam test, audio P0, baselines). Owed on
   Thor: MEDIUM bake, frame times, GPU baselines, listening.
3. Production toolkit: started (addons are game-agnostic; extract into a reusable addon pack).
4. World expansion: open (driven by CONA).
5. Engine research: open (first candidate: script-bound lightmap bake).

## Owed or small, from the R7 step 1 review (PR 76)

- Owed on Thor: GPU timings of the BLAS builds, TLAS build and debug pass (PASS-MS); a card without ray query support must start with RT enabled and print the "no ray query support" notice.
- Ray tracing heaps only grow; add shrink or compaction for levels that peaked high.
- `mesh_create_arrays_from_surface_data` runs on the render thread for every surface added with RT on; time it for big streamed meshes.
- Add a scene-level test (add/free 600 meshes: stats return to 0, heap capacity stable, no errors).

## Owed or small, from the R7 step 2 review (PR 91)

- Owed on Thor: GPU time and memory of the card captures and the reflection pass; whether the real driver prints `OpTypeRayQueryKHR is not supported yet.` at startup, as lavapipe does twice.
- `aaa playtest` waits 240 s for `HARNESS READY`; with RT on the pool can miss that on a software renderer. Allow a longer first run.
- With texture streaming on, check whether a card can keep a low mip of a texture that was not resident when it was captured.

## Owed or small, from the R7 step 3 review (PR 120)

- Owed on Thor: GPU time of the sun shadow passes, and a clip with a moving camera (motion is the weak spot).
- Skip the sun's shadow map for opaque surfaces when nothing else needs it; until then the traced shadow is extra cost.
- The pool takes 200 to 270 s to load on a software renderer with a cold shader cache and ray tracing on.

## Owed or small, from the R7 step 5 review (PR 134)

- Owed on Thor: GPU time of the traced probe update, and settle time after the sun moves.
- The nearest pool columns come out darker with traced probes than in the bake. Their albedo is about 3 %; the cause is not proven. Try a wider or taller volume first.
- Measure what the any-hit test of non-opaque instances (alpha cutouts, glass, GI mode Disabled) costs the other ray traced passes.

## Owed or small, from the R7 step 4 review (PR 201)

- Owed on Thor: GPU time of the four gather passes, and the pool with its plants (3 to 5 minutes a frame on a software renderer).
- Moving objects build no history; it needs motion vectors.
- The history does not compare normals, so light can smear across a sharp edge for a few frames.
- For about ten frames after the sun goes off, the old bounce colour still shows.
- Every ray hit traces a shadow ray per light of its volume; sample a few lights instead when there are many.
- Compare the gather with a reference from another renderer (Cycles). The one used so far is our own path tracer.
- The TLAS stops at 131072 instances, which the pool with plants exceeds. The rest are not traced.

## Owed or small, from the ray traced characters, upkeep and fallback (PRs 218, 222, 227 and 251)

- Owed on Thor: GPU time of the character refits, the material recaptures and the screen space gather.
- Without ray tracing the pool's view 5 stays 0.79 stops off a path traced reference with probes alone, against 0.35 with ray tracing
  (view 2: 0.52 against 0.55). The cause is not known. Measured with PRs 251 and 262, plants hidden, exposure, glow and grade off.

### Bounce light: next steps, ready to pick up

Engine C++ and GLSL on `aaa/4.7`. The gather is `servers/rendering/renderer_rd/shaders/environment/ray_tracing_gather.glsl`, driven by
`environment/ray_tracing_scene.cpp`; the probes are `scene/3d/probe_gi_volume.cpp`. For each: measure before and after with
[`aaa/engine/gi_compare`](../engine/gi_compare/README.md), run the engine tests (`--headless --test`, from the engine's folder) and look at
the pool. Pictures with ray tracing off must stay identical when only ray tracing changes, and the other way round.

1. **Time everything on a real GPU.** None of the ray traced passes, the screen space gather or `rebuild_geometry()` has a GPU time. Done
   when each pass has a time at 1440p in its feature's spec. Needs a real graphics card.
2. **Contacts without ray tracing are too bright.** A lost screen space ray falls back to the coarse probes (`MODE_TRACE`). Try a short
   ray in the probes' triangle BVH there instead. Done when `sun_gather` gets closer to the reference, at the worst 5% too.
3. **Light history for moving objects.** `MODE_TEMPORAL` finds the last frame's light by position only, so moving things start over every
   frame. Reproject them with motion vectors. Done when a moving box has no more grain than a still one and leaves no trail.
4. **Compare normals in the light history.** `fetch_history` checks depth only, so light smears across sharp edges for a few frames.
   Done when a moving camera leaves no smear at the table edge and a still picture is no worse.
5. **Many lights (R16)** (`feature/project-thread-vgrkr6`). Every ray hit traces a shadow ray to
   each light of its volume (the `light_count` loop); the aim is a fixed number of shadow rays at the same average.
6. **Cheaper `rebuild_geometry()`.** It renders every shader material again (PR 262): about 6 ms in a small room and 2 s in the pool on
   a software driver. Keep the colours of meshes and materials that have not changed. Done when rebuilding after moving one wall
   renders nothing, and changing a material still shows. Extend `tests/scene/test_probe_gi_volume.cpp`.

## Owed or small, from the G5 reviews (PRs 83, 93, 115, 125, 142 and 196)

- Owed on Thor: time to settle after a camera jump (target 0.5 s), frame cost, swap cost and
  the cost of the feedback pass and of fades (one more uniform check per lookup) of texture streaming.
- Owed on a real GPU: frame cost of virtual texture lookups, and slanted virtual surfaces with anisotropic filtering against
  normal ones (the software renderer ignores anisotropy there, PR 142).
- The D3D12 copy of compressed mips smaller than one block (PR 115) was never compiled or run. Check it on a Windows build.
- One run with `--render-thread separate` aborted with `munmap_chunk(): invalid pointer` before PR 125 was finished. It didn't come
  back in about 65 runs. PR 125 locks two stock lists that could explain it, unproven. A thread sanitizer build would tell.
- Each load of a texture embedded in a model opens the scene file and reads all of that texture's bytes, also for a small mipmap
  (PR 196). 635 loads in CONA took 32 ms on average and 311 ms at most on worker threads. Time it on a real disk.
- Lead: each feedback pixel reports one texture, chosen by a slot number that favours a material's first texture. The others
  get few samples on small objects. No blur was seen from it; choosing among the material's own textures would be fair.

## Owed, from the T8 loading and import fixes (PRs 194 and 211)

- Owed on a real GPU: loading ray traced meshes on threads (PR 194). Before the fix, 24 meshes gave 74 errors and a crash on
  the software renderer. The reviewer's software run never finished a frame, so nobody else has seen it fail or work. Also
  time the upload, which now happens in the frame after the load.
- Owed on Thor: importing VRAM compressed textures from an empty cache (PR 211). Before the fix about half the runs hung on the
  author's 4 cores, and none of 8 on the reviewer's. Run it several times on 32 threads.

## Owed, from the G8 debris review (PR 73)

- Pool load time (found): `load_ms` counts 30 warm-up frames and the first compile of about 230 pipelines. Loading and generating take about 13 s; drawing takes the rest. The debris took 2.3 s of a 4.0 s frame on llvmpipe, now 1.0 of 2.3 s. Measure on Thor.
- **done** (2026-12-22) Pool rebaked with the new hall, stained glass, floors and debris: MEDIUM, texel scale 0.5, 16 probe
  cells along the hall, 188 meshes in 8 layers of 512 x 512.
- **open** `aaa bake` opens the whole scene in the editor, which needs over 13 GB for the pool. The rebake used a copy with only the
  baked meshes, their glass and the lights (peak 4 GB, 44 min in software); make that an option of `aaa bake`.
- Owed on Thor: GPU cost of the soil (`aaa_drift`, about 207k triangles drawn twice, plus its clods and chips) and of the rubble's multimeshes (one per kind, shape, size class and cell).
- Owed on Thor: look at the wet debris (`wetness`) in sun and shade, and time the pool's three banks (0.46 M triangles near by, on top of 1.3 M for the rest of the debris and soil).

## Owed or small, from the R9 sky work

- Owed on Thor: GPU cost of the sun's picture (`light_projector`, PR 127): one texture read per lit pixel and per fog cell.
- Surfaces seen in ray traced reflections, baked light and ProbeGI get the sun without the picture, so no cloud shadows.
- Measure the complete `aaa_sky` cost at 1440p against 1 ms on an RTX 3080, including haze and drawing the sky.
  #358 timed the compute passes on an RTX PRO 6000 Blackwell. Check the full sky under TAA and FSR2 and on Mobile.
- Owed: look at the clouds' shadows fading from one map to the next on the fork's engine (only stock Godot was run).
- Cloud types: anvils on storm towers.
- Owed on Thor: GPU cost of `AaaRain` (40,000 drops, 6,000 splashes, the roof map) and of the finer haze grid (3.75 times the cells).
- Rain: rings on puddles, drips from edges, drops on the lens, no splashes on water; check it and the roofs moving fast.
- Rain shafts that follow the wind; flashes that light the clouds' own shape; the haze's stability while the camera moves.
- `test_the_rendered_sky_and_sun_match_the_spectral_model` failed once with "script failed (exit 0)" beside another Godot run and has
  passed since. Cause unknown.

## Owed or small, from the first photoreal head (G11, R12, G12)

- **open, P1** GPU times on Thor for `AaaSkinScatter`, 72,000 strands and the eye shader at 1440p (R12 wants 0.5 ms).
- **open, P1** Look at it moving: TAA and FSR 2 on skin and strands, and lamps that sweep across the face.
- **open, P2** Light through the ear rim and nose is still weaker than in Cycles (nose 0.4 stops of red in the side view).
- **open, P2** Strands ignore the add-on's quality level: `hair_density` is set by hand, with no distance steps.

## Owed or small, from the tree distance versions (G9, G2)

- Owed on Thor: GPU time of the pool on each preset, plants shown and hidden; what the dissolve's overdraw costs.
- Owed on Thor (the cloud cannot push Git LFS): move `foliage/trees/tree_small_02.glb` back to LFS, with its line in `aaa/.gitattributes`.
- Owed on Thor: GPU time of `slices/grove` (the oak is 152,000 triangles before its distance version): the leaf shader's hashed cut and the stand-ins' flecked shade add to it. The oak's swap with TAA on is checked in software only.
- Small: a stand-in's shaded side keeps its few sun flecks inside another object's shadow (`impostor.gdshaderinc`, `light()`).
- Next species for `aaa grow-tree`: valley oak, an old wide coast live oak, laurel sumac, lemonade berry, dead trees.
- `aaa grow-tree` makes no flowers or fruit: toyon has no red berries, redbud no spring blossom, elderberry no flower heads.
- A lighter middle version and a shadow-only version of each grown tree (about a third and a sixth of the triangles) for games with their own swap distances.
- Small: the grown trees' bark is the nearest Poly Haven scan, not the species' own.
- Small: the ground cover and vines rebuild their MultiMeshes when a preset changes, a hitch in a settings screen (not timed).
- Small: about 50 pipelines on HIGH still compile in the first frames, probably the mirrors' (no MSAA); not isolated.

## Owed, from the material sheet (R10)

- Owed on the RTX 3080: `aaa material-sheet --cost` (five material layers at 1440p, 0.5 ms or less).
- Owed: a CC0 or CC BY photo of the same patch of each of the ten surfaces under one of the sheet's lights.
- Owed on the RTX 3080, from the high quality import (#530) and the plain normal map mipmaps (#532): `aaa baseline check` and `aaa playtest --route --perf` on the pool, which
  now holds 123 MiB more of texture; the approved frames were taken with the default compression.
