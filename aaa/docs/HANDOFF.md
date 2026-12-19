# Handoff: Godot AAA platform, milestone 1 (stopped 2026-12-19, work in progress)

Branch `claude/project-thread-5dtmak` on DarrellBest-Org/godot. Everything lives under `aaa/`; the engine
tree is untouched (standard Godot 4.7.2 is the target; the fork's master is 4.9-dev and is not used yet).
Goal (owner): a game-agnostic platform any game can adopt, CONA first, driven fully by agents.

## Pinned tools (as used)
- Godot 4.7.2 stable (official Linux build, `~/tools/godot/godot`). Forward+ on Vulkan.
- Blender 5.2 LTS, here as the `bpy` 5.2.6 pip module in a venv (`~/tools/bpyenv`); the script also runs in a
  desktop Blender: `blender -b -P aaa/blender/pool_kit.py -- --out aaa/game/kit/pool --blend aaa/blender/pool_kit.blend`.
- Cloud box: 4 CPUs, no GPU; rendering is llvmpipe software Vulkan under xvfb (all frame times are meaningless here).

## Status (8 steps)
1. Done: repo check (fork of godotengine/godot, issues disabled, so GitHub issues cannot be filed there).
2. Mostly done: `blender/pool_kit.py` exports 26 modules (2 m grid, UV0 in metres, `-convcolonly` colliders,
   ramp hull for the steps, seeded broken ceiling/glass/debris). Godot import is clean; `addons/aaa_assets/kit_post_import.gd`
   swaps materials by slot name.
3. In progress: `slices/pool/build_pool.gd` builds `pool.tscn` (24 x 12 m hall, 16 x 6 m basin, golden-hour sun,
   AgX, SSR/SSAO/SSIL, volumetric fog, 3 reflection probes, LightmapGI, breaker box switching two lamps, pause).
   Procedural material library in `materials/` (tile, masonry, metal, glass, wood, water; wetness/puddles,
   waterline band and algae). Renders: first unbaked shots looked right (sun patches through windows).
   **Lightmap bake not working yet**: `addons/aaa_bake` drives the editor's Bake button (LightmapGI.bake() is
   not script-bound in 4.7). First try: "wrote no lightmap" (LightmapGI was under `Lighting`, so only that
   subtree was baked: now moved under the root). Second try ran 10+ min on llvmpipe at MEDIUM and was stopped
   for this handoff. Next: bake at LOW quality / larger texel size in the cloud, MEDIUM on Thor.
4. In progress: `addons/aaa_harness` (autoload): six `aaa_view` cameras, route runner that drives input actions,
   perf recorder (median/p95/p99, render CPU/GPU, memory), smoke, error logger that fails the run, result.json.
   Six shots work. Route, perf and smoke are written but not yet run. Known bug just fixed: pause screen type.
   Note: the first shot set showed the PAUSE overlay on every view: check the fix removes it.
5. In progress: `addons/aaa_harness/control_server.gd` (loopback JSON control of a live run: status, state, capture,
   input, look, place, route, perf, pause/resume/reset, tree/get/set, set_shader, quality, log, quit) and
   `addons/aaa_bridge/scene_tool.gd` (headless scene editing: tree, get/set, add/instance/delete/rename/reparent/
   duplicate nodes, attach script, connect signal, groups; all-or-nothing batches). Python package
   `src/aaa_platform` started (config, errors, process, godot.py with RunManager). Not written yet: `cli.py`,
   `mcp_server.py`, `blender.py` bridge, tests.
6. Not started: reference image comparison (SSIM via scikit-image, optional LPIPS, alignment, masks, report).
7. Not started: acceptance run (seeded visual + gameplay defects, fix, rerun; missing asset, disconnected bridge,
   failed launch, timeout cases).
8. Not started: docs (SETUP, commands, tool catalog), backlog issues (need an issues-enabled repo), quality check, PR.

## Afterlight capabilities missing from the handoff (from the post itself)
Add to the backlog; the cheap ones belong in milestone 1:
1. Runtime flashlight one-bounce GI (second view from the light, lit patches as small lights, grid near the beam) and
   a toggle between sky-only and baked bounce for A/B screenshots (hold exposure fixed when comparing).
2. Flat image-model albedo ("flat uniform diffuse light, no shine or shadows") with gloss/grout/roughness in shaders.
3. Rubble generator at millions of fragments (2.4 M), culling hidden/tiny ones, only large pieces in shadows and bake.
4. One image driving stained-glass colour, the bake filter and the projected floor pattern (cookie tied to the bake).
5. HDR output on capable displays, native-resolution setting, 4K checks (their cap was 2.35 MP vs 8.3 MP at 4K).
6. Synthesized ambience with per-room echo; footsteps and camera bob timed to real post-collision movement.
7. Seam test: camera 10 micrometres either side of a room threshold, motion/grain off, compare frames, both directions.
8. Bug reports carrying position and facing, and a launch argument that opens that spot.
9. Planned rebake budget (sun or geometry change forces a rebake: plan day/night and destruction up front);
   separate shadow map for moving objects while baked light stays.
10. Work split across domain agents (rooms, water, lighting, sound) after a room-by-room design walkthrough;
    Persistent-mode steering; Playwright-style inspection of the running game (our harness plays that role).
Also in the post: CPU path-traced bake (768 spp, 5 bounces, ~41 min), light probe grid, planar puddle reflections
from a mirrored camera, Z-fighting fix verified from three positions, auto exposure.

## Next
Run the route/perf/smoke steps; get a bake (LOW in the cloud); write cli.py, mcp_server.py (wrapping godot.py,
scene_tool, the control server and a Blender bridge), the comparison module and tests; then the acceptance run,
docs and a draft PR. Decide where backlog issues live (the fork has issues disabled).
