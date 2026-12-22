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
| G18 | Shots on a timeline, step 3: a shot's length set in seconds, holds at a key, takes (alternative versions of a shot, chosen per run), and the frame after a cut checked for leftover history (exposure, TAA) | Claude (walkingcorpses) | in review | `claude/camera-takes` | #126 | 2026-12-22 09:10 | stacked on #78 |
| G18 | The trailer, step 4: `playtest --camera-path --record` cut to the path's own frames, pre-roll frames at each cut that the clip leaves out (a clean first frame after a cut), and the pool's 30 s trailer rendered at 4K from the CLI (the acceptance line) | Claude (walkingcorpses) | claimed | `claude/trailer-4k` | | 2026-12-22 13:20 | stacked on #126 |
| R7, R6, R3 | Lumen-class RT lighting, step 4 of 6: per-pixel final gather over the probes (runs, being tested). Then software fallback (6) | Claude (Angel's thread) | in progress | `feature/project-thread-da1fd0` | | 2026-12-22 11:40 | engine C++, base `aaa/4.7`; steps 1, 2, 3 and 5 merged (#76, #91, #120, #134); GPU evidence needs Thor's driver fixed (reboot) |
| G3 | Virtual geometry (Nanite-class): step 5: cluster pages loaded from disk so big scenes open fast (5a, #148), then one streaming budget for all nodes (5b). Compute raster for micro-triangles after it, once Thor's GPU can time it. Engine C++ on `aaa/4.7` | Claude (Angel's thread) | in review | `feature/project-thread-izm380` | #148 | 2026-12-22 12:17 | steps 1 to 4 merged (#72, #82, #107, #118, #130); GPU times owed on Thor |
| R2, R3, T3 | Baked light vs Cycles, step 1: the bake's sky light came from the opposite side on 4.7; fixed in `aaa_bake` for stock and `aaa/4.7`. Next: the pool's rebaked lightmap, every view measured against Cycles, the corridor's baked bounce | Claude (Angel's thread) | in review | `feature/project-thread-y51345` | | 2026-12-22 04:32 | |
| T1 | Follow-up to #95: the pool is still stopped as hung when its first frame takes over 240 s (cold shader cache, software renderer) | Claude (Angel's thread) | in review | `claude/first-frame-silence` | #129 | 2026-12-22 10:08 | |
| T8 | Engine defect: loading the pool freezes for ever when every worker thread blocks on a shader the main thread is compiling (`ShaderRD`) | Claude (Angel's thread) | in review | `claude/shader-compile-deadlock` | #141 | 2026-12-22 10:46 | on `aaa/4.7`; found by the pool architecture thread |
| T1, T8 | Full test suite on master with stock 4.7.2 and `aaa/4.7`, then the exported pool and portrait checked beside the editor; fixes for what fails | Claude (Angel's thread) | in progress | `claude/suite-fixes` | | 2026-12-22 12:35 | not the export of .hair and .rig files (people thread) |
| R2, T1 | `aaa bake` bakes every LightmapGI of a scene, not only the first; seams that share a name keep their own frames | Claude (Angel's thread) | in review | `claude/bake-every-lightmap` | #149 | 2026-12-22 12:18 | |
| G7, R10 | Pool architecture and props: a reusable civic-hall kit (columns with capitals, balcony, cornices, multi-pane arched windows, crumbling plaster over brick, enamel signs) and scanned furniture, in its own scripts and scene, instanced by the pool | Claude (Angel's thread) | claimed | `feature/project-thread-nx94c4` | | 2026-12-22 05:45 | not tiles and wear, debris, water, plants, the entrance corridor or engine features; `build_pool.gd` gets one hook |
| R10 | Room damage for any interior: broken drywall and lath with studs behind, worn tile, torn vinyl and carpet, fine cracks and damp marks, as plain shader functions that games include (City of No Angels interiors use them first) | Claude (Angel's thread, pool tiles) | in review | `wall-damage` | #101 | 2026-12-22 07:40 | follows #94  |
| R18, R13 | Wet floors and water: `aaa_water` add-on. Water solved into the floor's low spots (baked depth map), damp edges, soaked grout, silt and dust film, floating debris, reflections broken by grout and chips. Then deeper water: absorption, refraction, caustics, ripples | Claude (Angel's thread) | in review | `feature/project-thread-1ouajz` | #113 | 2026-12-22 05:42 | own add-on, scripts and scene; the tile thread owns `surface_tile.gdshader`, the hookup is one include; uses RT reflections when R6 lands them. #113 is the wet floors and sits on #94; deeper water follows in a second PR |
| G5, T13 | Texture streaming, step 4 of 4: virtual textures, then lightmaps. Engine C++ on `aaa/4.7` | Claude (Angel's thread) | claimed | `feature/project-thread-xh1kez` | | 2026-12-22 | steps 1 to 3 merged (#83, #93, #115, #125) |
| P1, P9 | Image sharpness: shimmering debris and tile moire, soft fine detail (gap 9 in GAPS.md): temporal stability and detail measures on the pool, checked with motion blur (#84) | Claude (Angel's thread) | claimed | `claude/image-sharpness` | | 2026-12-22 06:00 | entrance #86 in review |
| G8 | Rubble step 5: open the basin floor (debris set too wet and too much of it): drier, smaller heaps at the walls, tile shards and brick scattered over bare tile | Claude (Angel's thread) | in progress | `claude/open-basin` | | 2026-12-22 12:20 | steps 1 to 4 merged (#144); no lights, no plants |
| G9, G2 | Trees with distance versions (lit impostors past a distance set by tree size, no pop at the swap) and foliage density per `AaaQuality` preset; HIGH stays as it is | Claude (Angel's thread) | claimed | `feature/project-thread-tou0y2` | | 2026-12-22 09:45 | follow-ups from the review of #119 |
| R9, R18 | Night sky: moon with its real phase and place, moonlight through clouds, real stars and Milky Way, light pollution set by the game. Then weather states (clear, haze, broken, overcast, storm, mist) that blend | Claude (Angel's thread) | in progress | `feature/project-thread-igcsyh` | | 2026-12-22 11:10 | `addons/aaa_sky` only |
| G11 | Photoreal people, step 4: clean closed eyelids, wrinkles that follow the expression, warmer open mouth, `aaa export` keeps heads and hair | Claude (Angel's thread) | in progress | `feature/project-thread-nxvcqr` | | 2026-12-22 12:20 | steps 1 to 3 merged (#124, #133, #143) |
| G8 | Floor litter kit: paper, newspaper, cardboard and rubbish bags as an add-on any game can scatter (streets, rooms, the pool) | Claude (Angel's thread) | in progress | `claude/litter-kit` | | 2026-12-22 12:46 | no lights, no plants; pool placement comes with it |
| G8 | Loose cable and wire hanging out of heaps and lying on floors | Claude (Angel's thread) | in progress | `claude/loose-wire` | | 2026-12-22 12:46 | |
| G8 | Cheaper heaps: distant versions of planks, slabs and steel, and fewer multimeshes per pile | Claude (Angel's thread) | in progress | `claude/cheaper-heaps` | | 2026-12-22 12:46 | |
| G26 | Procedural placement, step 1: a rule graph for scatter that is the same cell by cell and keeps manual edits (new add-on `aaa_pcg`) | Gemini Neon swarm (Angel's thread) | in progress | `swarm/pcg-graph` | | 2026-12-22 13:00 | new files only |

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
