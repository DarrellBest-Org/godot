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

## Batch 1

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
