# Pieces ready to build

Each piece is one PR for one agent. This is a queue, not a second tracker: scores live in `docs/features/`, and who
holds what lives in `BOARD.md`. Take a piece by adding its `BOARD.md` row; the PR that merges it deletes it here.

Every piece shares these rules:

- An add-on goes in `aaa/game/addons/<name>/`, with a `*_check.gd` that runs headless and prints one `BUILD <NAME> {json}`
  line, and a `aaa/tests/test_<name>.py` that starts it as `tests/test_save.py` does. No game's names or paths.
- **It costs nothing when unused**: no autoload, no `_process` on idle nodes, no per-frame allocation.
- **The cost limit is a test.** The check measures it and the JSON carries `cpu_ms`, `memory_bytes` or `load_ms`. A
  limit is for one core of a 2020 desktop; the test allows twice that, so a slow test machine does not fail it.
  GPU limits are only claimed from a real card.
- Same seed, same result. A test that fails without the change comes with it.
- Proof in the PR: the check's JSON, and a picture or clip of its debug view for anything that can be seen.
- A section in `docs/COMMANDS.md`, and the feature's score in its three places.
- Written from the public idea and papers, never from another engine's code or documentation text.

## Batch 1 (with the Thor swarm, except piece 9: it needs a real graphics card)

### 1. G15: the navmesh follows destruction
When a wall breaks or a heap lands, only the tiles it touches are rebuilt, off the main thread.
- **Files:** `addons/aaa_nav/nav_tiles.gd` (tile grid over `NavigationRegion3D`, dirty boxes merged into a queue),
  `nav_check.gd`, `tests/test_nav.py`. Listens to `AaaFractureBody.broken`; any node can call `mark_dirty(aabb)`.
- **Tests:** an agent with no path through a wall has one after it breaks; blocking the hole takes it away again;
  untouched tiles keep the same mesh; 50 dirty boxes in one frame merge; freeing the node mid-bake is safe.
- **Limit:** a 16 m tile ready within 50 ms, main thread 0.5 ms or less in any frame.
- **Proof:** top view of the navmesh and the path, before and after.

### 2. G15: smart objects
Places that say how they can be used (sit, hide, search, repair), with slots an agent claims.
- **Files:** `addons/aaa_ai/smart_object.gd` (slots, tags, enter and exit poses), `smart_object_index.gd` (spatial hash,
  claim, release, timeout), `smart_object_check.gd`, `tests/test_smart_objects.py`.
- **Tests:** two agents never hold one slot; a freed agent's claim is released; a query returns the same order every run;
  moving objects are found where they are now.
- **Limit:** 200 queries over 5,000 objects in 1 ms.
- **Proof:** debug picture with free, claimed and used slots.

### 3. G13: physics benchmark
- **Files:** `addons/aaa_harness/physics_bench.gd`, `aaa physics-bench` in `cli.py`, `service.py` and `mcp_server.py`,
  `tests/test_physics_bench.py`. Scenes: falling boxes, a stacked wall, 50 ragdolls, 200 moving characters, ray casts.
- **Tests:** the count of active bodies is what was asked; a seeded extra load shows as slower; the report names the
  engine, processor and thread count.
- **Limit (what it measures):** 5,000 active bodies at 4 ms or less per 60 Hz step. Report the truth, pass or fail.
- **Proof:** table per scene and count, and a clip of the 5,000 body scene.

### 4. G21: saving off the main thread
- **Files:** `addons/aaa_save/save_job.gd`, changes to `save_file.gd`, `tests/test_save_async.py`.
- **Tests:** the file is byte-identical to a blocking save; changing the world during the save does not change the file;
  quitting or killing the process mid-save leaves the last good save; two saves queue; a thumbnail survives the trip.
- **Limit:** a 20 MB world costs the main thread 2 ms or less in any frame, and loads in 1 s or less.
- **Proof:** frame times around a save, before and after.

### 5. G22: subtitles and captions
- **Files:** `addons/aaa_text/subtitle_track.gd` (cues, SRT and WebVTT import), `subtitle_view.gd` (speaker name and
  colour, size, background, reading speed, sound captions with a direction arrow), `tests/test_subtitles.py`.
- **Tests:** cues follow the audio's position through pause and seek; overlapping speakers stack; malformed files give an
  error with a line number, never a crash; no line over 42 characters at the default size; right-to-left text.
- **Limit:** 0.1 ms per frame with 4 lines shown, 0 when none is.
- **Proof:** pictures at 1280x720 and 1280x800, smallest and largest size.

### 6. G23, G22: every menu works with a pad, in every language
- **Files:** `addons/aaa_harness/ui_audit.gd`, `aaa ui-audit <scene>` in the CLI, service and MCP, `tests/test_ui_audit.py`.
  Walks focus with pad events; then swaps in pseudo-translated text (longer, accented) and looks for clipped labels.
- **Tests:** seeded faults are each found: an unreachable button, a focus trap, focus lost when a popup closes, a clipped
  label, text with no screen reader name. A clean menu reports none.
- **Limit:** 60 s for a 50-control screen.
- **Proof:** the focus map drawn over a menu, faults marked.

### 7. T12: a bot that explores
- **Files:** `addons/aaa_harness/explorer.gd`, `aaa explore <scene> --minutes`, `tests/test_explore.py`. Moves by real
  input, goes where it has not been, reports falls out of the world, stuck spots, holes and errors, each with a `--spot`.
- **Tests:** a test level with 20 seeded faults: 90% found, no false reports in the clean copy, and each reported spot
  reproduces its fault.
- **Limit:** bot logic 0.5 ms per frame; 20 faults in 10 minutes of game time.
- **Proof:** coverage map with the faults marked.

### 8. T15: scene changes people can read
- **Files:** `src/aaa_platform/scene_diff.py`, `aaa scene diff A B`, `aaa scene merge BASE OURS THEIRS`,
  `tests/test_scene_diff.py`. Reads text scenes itself; no Godot run needed.
- **Tests:** a moved, renamed, added and re-parented node, and a changed resource, each reported once in words;
  reordered ids are no change; two edits to different nodes merge; two to the same property are a named conflict; every
  merged scene opens in Godot.
- **Limit:** a 10,000-node scene in 2 s.
- **Proof:** a real scene's diff beside the raw git diff.

### 9. P10: the first time anything is seen
- **Files:** `addons/aaa_harness/first_run.gd`, `aaa first-run <scene>`, `tests/test_first_run.py`. Clears the shader and
  pipeline caches in a private folder, walks the route, then walks it again warm, and names the pipelines compiled late.
- **Tests:** a material shown only halfway round is named with its position; prewarming it removes it; the player's own
  cache is never touched.
- **Limit (what it measures):** no frame over 33 ms on a first run, on a real card.
- **Proof:** cold and warm frame graphs together.

### 10. G24: rumble and trigger patterns
- **Files:** `addons/aaa_input/haptic_pattern.gd` (curves per motor, layers, priority), `haptics_player.gd` (distance
  falloff, strength setting, stops on pause), `tests/test_haptics.py` with a recording fake device.
- **Tests:** patterns mix without passing full strength; pause, unplug and quit all stop the motors; strength 0 sends
  nothing; a pattern plays the same at 30 and 144 fps. Adaptive triggers are reported as unsupported until the engine can.
- **Limit:** 0.05 ms per frame with 8 patterns playing.
- **Proof:** plot of the motor strength sent for five patterns. Needs a feel check on a real pad.

## Batch 2

### 11. G10: hits that move the body
A hit bends the character through physics and gives it back to the animation.
- **Files:** `addons/aaa_motion/hit_reaction.gd` (a `SkeletonModifier3D`: per-bone springs, impulse in, blend out),
  `ragdoll_blend.gd` (full ragdoll and back up, with the pose matched to the get-up clip), `hit_check.gd`,
  `tests/test_hit_reaction.py`.
- **Tests:** the pose returns to the animation within 0.5 s and 1 mm; two hits add up; joints stay inside their limits;
  30 and 144 fps agree within 5 mm; no bone jumps more than 5 cm in a frame when the ragdoll hands back.
- **Limit:** 0.05 ms for a hit character, 0 for one that is not.
- **Proof:** clip of a shoulder, leg and head hit, and a fall and get-up.

### 12. G10: animation audit
- **Files:** `addons/aaa_motion/anim_audit.gd`, `aaa anim-audit <scene or folder>`, `tests/test_anim_audit.py`. Reports
  feet that slide while planted, feet through the ground, loops that do not close, joints past their limits, pops.
- **Tests:** a clean generated walk passes; the same walk with each fault seeded is caught with the clip, bone and time;
  a slide of 2 cm fails, 1 cm passes.
- **Limit:** a 10 s clip in 2 s.
- **Proof:** plot of foot height and speed for a good and a bad clip.

### 13. G13: vehicles that drive well
- **Files:** `addons/aaa_vehicle/vehicle.gd` (ray or shape suspension, tyre slip curve, engine, gears, brakes,
  anti-roll), `vehicle_setup.gd` (shared Resource), `vehicle_check.gd`, `tests/test_vehicle.py`.
- **Tests:** at rest it does not creep on a 10 degree slope; 0 to 100 km/h, braking distance and turning circle are
  within 5% of the setup's own figures; it does not flip on a flat turn; a parked vehicle sleeps.
- **Limit:** 0.05 ms per step while driving, 0 asleep; 40 driving in 2 ms.
- **Proof:** clip of a test course, and speed, slip and suspension plots.

### 14. G17: sound events
One name to play, with everything behind it in data.
- **Files:** `addons/aaa_audio/sound_event.gd` (layers, random pitch and level, no repeats, loops with intro and outro),
  `voice_pool.gd` (limits per event and in total, priority, virtual voices that rejoin at the right moment), `ducking.gd`,
  `tests/test_sound_events.py`.
- **Tests:** 200 requests hold the limit and keep the most important; a virtual voice comes back within 20 ms of where it
  should be; ducking recovers; the same seed picks the same takes; a recorded mix stays in the loudness target.
- **Limit:** 0.3 ms per frame with 500 requested and 64 playing; no player nodes made during play.
- **Proof:** voice timeline picture and a recorded clip. Needs a listen.

### 15. G26, G6: things that follow a curve
- **Files:** `addons/aaa_spline/spline_mesh.gd` (bends a piece along `Curve3D`, with caps and joins), `spline_scatter.gd`
  (posts, lamps), `ground_follow.gd`, an editor plugin that rebuilds as points move, `tests/test_spline.py`.
- **Tests:** no gap over 1 mm at joins; no flipped piece on a loop; the same curve gives the same mesh; collision matches
  the mesh within 1 cm; only the changed span is rebuilt.
- **Limit:** 1 km of fence in 50 ms off the main thread, one draw call per material and 100 m span.
- **Proof:** picture of a road with kerb, fence and cable over a hill.

### 16. T6: block out a level in the editor
- **Files:** `addons/aaa_blockout/` (editor plugin: draw a room, push and pull faces, cut doors and windows, stairs,
  ramps), `blockout_mesh.gd` (pure mesh logic, no editor), `aaa blockout bake`, `tests/test_blockout.py`.
- **Tests:** every operation leaves a closed mesh with outward faces; undo and redo give back identical bytes; a baked
  room is one mesh with collision, lightmap UVs and level metres; a door cut through two walls opens both.
- **Limit:** a push or pull on a 200-face room in 5 ms; nothing of it ships in an export.
- **Proof:** clip or stills of a house going from an empty scene to walkable.

### 17. T6: what is wasting space and time
- **Files:** `src/aaa_platform/audit.py`, `aaa audit`, `tests/test_audit.py`. Extends `aaa validate`. Finds assets nobody
  uses, duplicate files, textures larger than they can show, missing mipmaps or compression, meshes with no LOD, too
  many materials, scripts with `_process` that do nothing. Each finding has its size and the fix.
- **Tests:** each fault seeded once is found once; a clean project gives none; an asset loaded by a computed path is
  listed as unsure, never as unused.
- **Limit:** 10,000 files in 20 s cold, 3 s with its cache.
- **Proof:** the report for this repository's pool, with the bytes it would save.

### 18. T5: a timeline of what every frame did
- **Files:** `addons/aaa_harness/trace.gd` (`begin` and `end` by name, counters, worker threads),
  `src/aaa_platform/trace.py`, `aaa trace` (writes the open Chrome trace format, and a summary of the worst frames),
  `tests/test_trace.py`.
- **Tests:** scopes nest and add up to their parent; threads are kept apart; an unclosed scope is named; a seeded slow
  function is the top line of the report.
- **Limit:** 1 microsecond per scope when recording, 0.1 when not; 60 s of 500 scopes a frame under 200 MB.
- **Proof:** picture of a trace opened in a public viewer.

### 19. G29 (new): abilities, attributes and effects
- **Files:** `addons/aaa_abilities/` (`attribute_set.gd`, `effect.gd` for instant, timed and repeating changes that stack,
  `ability.gd` with cost, cooldown, tags that block or cancel, `ability_owner.gd`), `tests/test_abilities.py`.
- **Tests:** adding and removing any mix of 1,000 effects gives back the exact start values; stacking rules; order does not
  matter; an owner freed mid-effect is safe; the state saves, loads and replays from a list of events for co-op.
- **Limit:** 1,000 owners with 5 effects each in 1 ms; nothing runs while no effect is timed.
- **Proof:** debug panel picture and the run's event list.

### 20. G30 (new): gameplay cameras
- **Files:** `addons/aaa_camera/` (`camera_brain.gd` picks the live rig by priority and blends, `follow_rig.gd`,
  `orbit_rig.gd`, `wall_avoid.gd`, `shake.gd`), `tests/test_gameplay_camera.py`. Trailers and camera paths are G18, not
  this.
- **Tests:** never inside a wall over a run of 1,000 seeded corridors; blends have no jump in position or speed; 30 and
  144 fps agree within 1 cm; a freed target hands over to the next rig; shake can be turned down to 0.
- **Limit:** 0.05 ms per frame; one shape cast a frame.
- **Proof:** clip of a third-person run through a narrow building.

### 21. T17 (new): game data in tables
- **Files:** `addons/aaa_data/` (`table_schema.gd`, `table.gd`), `src/aaa_platform/tables.py`, `aaa data check|build`,
  `tests/test_tables.py`. CSV or JSON in, typed and checked, one compact binary out, reloaded live in a running game.
- **Tests:** wrong type, range, duplicate key and a link to a missing row are each named by file, row and column;
  spreadsheet quoting and other languages survive a round trip; a bad reload keeps the old table.
- **Limit:** 100,000 rows load in 100 ms; a lookup in 1 microsecond.
- **Proof:** the error list for a broken table, and load times.

### 22. T18 (new): small updates and add-on content
- **Files:** `src/aaa_platform/patch.py`, `addons/aaa_packs/pack_loader.gd`, `aaa patch make|apply|check`,
  `tests/test_patch.py`. Content split into packs, updates that carry only what changed, each signed and checksummed.
- **Tests:** old build plus patch equals the new build byte for byte; a cut, altered or wrong-version patch is refused and
  the old game still starts; power loss at any step leaves one working version; a pack cannot replace files outside its
  own folder.
- **Limit:** changing one 2 MB texture in a 1 GB build gives a patch under 3 MB; mounting a pack in 50 ms.
- **Proof:** table of sizes and times for three kinds of change.
