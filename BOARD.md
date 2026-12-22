# BOARD.md: who is working on what

The one place that says what is in flight on this fork. Rules are in `AGENTS.md` ("Tracking" and "The
workflow"); feature IDs and ratings are in its "AAA feature catalog".

1. **Before starting:** fetch `origin/master`, read this board and the open PRs. Never take work that a row
   already holds.
2. **Claim:** add a row (status `claimed`) and push that commit, `BOARD.md` only, straight to `master`, message
   `board: claim <ID> <title>`. Then start work.
3. **Keep the row true:** `claimed` (no branch yet), `in progress` (branch pushed), `in review` (PR ready, with
   visual evidence), `blocked` (say on what), `stale` (no commit for 3 days; anyone may take it after a note).
4. **Finish:** the PR that merges the work deletes its row and updates the feature's score everywhere it is
   written: the feature's spec in `aaa/docs/features/` (rating and "Rating basis"), the `features/README.md` index,
   and the `AGENTS.md` summary table (one line each). If any of these conflicts with master, take master's version
   and reapply your own lines.
5. **Stacked PRs** name their base in Notes. When a base merges, the author retargets the next PR to `master`.
6. **No feature leaves the board below 100 (owner, 2026-12-21).** A feature is not done, parked, deferred or moved
   to `BACKLOG.md` until its score is 100 against its own acceptance criteria. Merging a PR that raises a score
   below 100 deletes that PR's row only; the feature stays an active target and gets a new row for its next step
   (or is open for anyone to claim). `stale` rows are re-claimed, never dropped. `BACKLOG.md` may hold small items
   and what is owed on hardware for a feature, never the feature itself.

7. **No log files (owner, 2026-12-21).** `DEVELOPMENT_LOG.md`, `LESSONS_LEARNED.md` and `HANDOFF.md` are gone and ignored;
   put the same content in the PR description. See "Writing it down" in `AGENTS.md`.

Times are UTC. One row per branch or PR; a stacked PR names what it sits on.

## In flight

| Feature | Work | Who | Status | Branch | PR | Claimed | Notes |
|---|---|---|---|---|---|---|---|
| G1 | LOD gate: `aaa lod-gate` runs lod-pop over every LOD model under folders, fails over 0.02; the pool's 62 pass | Claude (walkingcorpses) | in review | `claude/lod-gate` | #64 | 2026-12-21 23:45 | |
| G18 | Camera paths: `playtest --camera-path` plays a fly-through (constant speed, eased ends, no frame inside a wall); the pool's flythrough | Claude (walkingcorpses) | in review | `claude/camera-path` | #63 | 2026-12-21 23:10 | |
| G18 | Shots on a timeline, step 2: fov and focus distance per camera-path key (zooms, focus pulls), and a sequence node that cuts between camera paths; `playtest --camera-path` plays it; a pool trailer sequence | Claude (walkingcorpses) | in review | `claude/camera-shots` | #78 | 2026-12-22 04:08 | stacked on #63 |
| G18 | Shots on a timeline, step 3: a shot's length set in seconds, holds at a key, takes (alternative versions of a shot, chosen per run), and the frame after a cut checked for leftover history (exposure, TAA) | Claude (walkingcorpses) | in progress | `claude/camera-takes` | #126 | 2026-12-22 09:10 | stacked on #78; draft until review and fresh-clone QA |
| R7, R6, R3 | Lumen-class RT lighting, step 5 of 6: ProbeGIVolume traced on the engine's scene (built and tested, PR next). Then screen-probe GI (4), software fallback (6) | Claude (Angel's thread) | in progress | `feature/project-thread-da1fd0` | | 2026-12-22 10:20 | engine C++, base `aaa/4.7`; steps 1 to 3 merged (#76, #91, #120); GPU evidence needs Thor's driver fixed (reboot) |
| G3 | Virtual geometry (Nanite-class): step 4: cluster page streaming by screen error. Compute raster for micro-triangles after it, once Thor's GPU can time it. Engine C++ on `aaa/4.7` | Claude (Angel's thread) | in review | `feature/project-thread-izm380` | #130 | 2026-12-22 10:16 | steps 1, 2, 3a and 3b merged (#72, #82, #107, #118); retuning the error metric was tried and dropped: no better picture per triangle; GPU times owed on Thor |
| R2, R3, T3 | Baked light vs Cycles, step 1: the bake's sky light came from the opposite side on 4.7; fixed in `aaa_bake` for stock and `aaa/4.7`. Next: the pool's rebaked lightmap, every view measured against Cycles, the corridor's baked bounce | Claude (Angel's thread) | in review | `feature/project-thread-y51345` | | 2026-12-22 04:32 | |
| T8 | Engine defect: the engine never closes when low priority worker tasks are still queued at quit (`WorkerThreadPool`) | Claude (Angel's thread) | in review | `claude/worker-pool-quit` | #132 | 2026-12-22 09:56 | on `aaa/4.7`; found by the CONA load time thread |
| T1 | Follow-up to #95: the pool is still stopped as hung when its first frame takes over 240 s (cold shader cache, software renderer) | Claude (Angel's thread) | in progress | `claude/first-frame-silence` | #129 | 2026-12-22 10:08 | |
| G7, R10 | Pool architecture and props: a reusable civic-hall kit (columns with capitals, balcony, cornices, multi-pane arched windows, crumbling plaster over brick, enamel signs) and scanned furniture, in its own scripts and scene, instanced by the pool | Claude (Angel's thread) | claimed | `feature/project-thread-nx94c4` | | 2026-12-22 05:45 | not tiles and wear, debris, water, plants, the entrance corridor or engine features; `build_pool.gd` gets one hook |
| R10 | Room damage for any interior: broken drywall and lath with studs behind, worn tile, torn vinyl and carpet, fine cracks and damp marks, as plain shader functions that games include (City of No Angels interiors use them first) | Claude (Angel's thread, pool tiles) | in review | `wall-damage` | #101 | 2026-12-22 07:40 | follows #94  |
| R10 | Pool wall tile: keep more tiles on the wall in views 4 and 6 (tile loss cap and tile_wall damage only) | Claude (Angel's thread, pool tiles) | in review | `feature/project-thread-ivdmv5` | #135 | 2026-12-22 10:50 | follows #94 |
| R18, R13 | Wet floors and water: `aaa_water` add-on. Water solved into the floor's low spots (baked depth map), damp edges, soaked grout, silt and dust film, floating debris, reflections broken by grout and chips. Then deeper water: absorption, refraction, caustics, ripples | Claude (Angel's thread) | in review | `feature/project-thread-1ouajz` | #113 | 2026-12-22 05:42 | own add-on, scripts and scene; the tile thread owns `surface_tile.gdshader`, the hookup is one include; uses RT reflections when R6 lands them. #113 is the wet floors and sits on #94; deeper water follows in a second PR |
| G5, T13 | Texture streaming, step 4 of 4: virtual textures, then lightmaps. Engine C++ on `aaa/4.7` | Claude (Angel's thread) | claimed | `feature/project-thread-xh1kez` | | 2026-12-22 | steps 1 to 3 merged (#83, #93, #115, #125) |
| P1, P9 | Image sharpness: shimmering debris and tile moire, soft fine detail (gap 9 in GAPS.md): temporal stability and detail measures on the pool, checked with motion blur (#84) | Claude (Angel's thread) | claimed | `claude/image-sharpness` | | 2026-12-22 06:00 | entrance #86 in review |
| G8 | Rubble step 4: big grey chunks too light up close (wet and dry), then twisted metal, sheet and rebar in the rubble kit, usable outside the pool | Claude (Angel's thread) | in progress | `claude/debris-chunks`, `claude/debris-metal` | | 2026-12-22 10:35 | step 3 merged (#122); two PRs, no lights |
| R9, R8, R5 | Cloud shadows that move over the ground: a mask texture on DirectionalLight3D (surfaces and volumetric fog), fed by `aaa_sky`'s cloud shadow map. Engine C++ on `aaa/4.7`, then the add-on on `master` | Claude (Angel's thread) | in review | `feature/project-thread-igcsyh` | #127 | 2026-12-22 08:47 | small edit in the directional light loop; the RT sun shadows (R7 step 3) edit the same shader |
| G9, G2 | Trees with distance versions (lit impostors past a distance set by tree size, no pop at the swap) and foliage density per `AaaQuality` preset; HIGH stays as it is | Claude (Angel's thread) | claimed | `feature/project-thread-tou0y2` | | 2026-12-22 09:45 | follow-ups from the review of #119 |
| G11, R12, G12 | Photoreal people, step 2: hair, sky light, shadow edges and ear glow against the path-traced head; MIT notice; scores after review. Next: expressions | Claude (Angel's thread) | in review | `feature/project-thread-nxvcqr` | | 2026-12-22 09:40 | step 1 merged (#124) |

## Free to claim (highest impact first)

From the catalog's build order. Claim one by adding a row above.

- T5, T2: frame times and GPU baselines on Thor for the pool and CONA
- R3, R4: dynamic GI and probe volumes
- T8: first engine patches (script-bound lightmap bake, froxel fog resolution)
- R7: hardware ray-traced reflections
- G6: large-world streaming layer
- R14, R13: terrain and water
- G14: destruction
- G18, G16: cinematics sequencer, VFX graph
