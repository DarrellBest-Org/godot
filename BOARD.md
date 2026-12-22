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
| G18 | Shots on a timeline, step 2: fov and focus distance per camera-path key (zooms, focus pulls), and a sequence node that cuts between camera paths; `playtest --camera-path` plays it; a pool trailer sequence | Claude (walkingcorpses) | in progress | `claude/camera-shots` | #78 | 2026-12-22 04:08 | stacked on #63; draft until review and fresh-clone QA |
| G8, R10 | Film-grade rubble: fractured brick, concrete, plaster and tile-shard fragments with scanned faces and broken cores, a dust and soil bed, contact darkening | Claude (Angel's thread) | in review | `claude/rubble-kit` | #73 | 2026-12-22 02:55 | after the wear volume |
| R10 | Wear step 2: wear that reads in wide shots (larger-scale stains, water marks and tile loss driven by the volume, not only fine streaks), per-asset texel masks for close-ups, real-GPU cost of the wear read; move `pool_wear.png` to Git LFS from a machine that can push LFS | Claude (Angel's thread) | claimed | `claude/wear-step-2` | | 2026-12-22 04:20 | after the rubble kit (#73) |
| R7, R6, R3 | Lumen-class RT lighting, step 1 of 6: scene BVH in the engine (BLAS per mesh surface, TLAS per frame, ray-query capability, RT debug view). Next: RT reflections with hit lighting, RT sun shadows, screen-probe GI over the ProbeGIVolume radiance cache, ProbeGI traced on the TLAS, denoiser | Claude (Angel's thread) | in review | `feature/project-thread-da1fd0` | #76 | 2026-12-22 03:05 | engine C++, base `aaa/4.7`; GPU evidence needs Thor's driver fixed (reboot) |
| G3 | Virtual geometry (Nanite-class), step 2 of 4: GPU cluster culling (frustum) and index compaction in compute with indirect draw, one vertex buffer per VirtualMesh shared by all instances, cut per camera. Then Hi-Z culling and compute raster for micro-triangles, then streaming. Engine C++ on `aaa/4.7` | Claude (Angel's thread) | in review | `feature/project-thread-izm380` | #82 | 2026-12-22 04:05 | step 1 merged (#72, G3 0 to 20); reviewer asks for step 2: moving-camera update + upload cost, >65,536-vertex and UV-seam tests |
| P4 | Entrance exposure: the pool's entrance corridor is 90% near-black on the renderer; find why auto exposure leaves it dark, fix it and the threshold flicker with a test | Claude (Angel's thread) | claimed | `claude/entrance-exposure` | | 2026-12-22 04:30 | film look #74 merged |
| R2, R3, T3 | Baked light vs Cycles: sky light in the bake comes from about 180 degrees off (known engine bug, `test_bake_sky.py`); fix it, measure every pool view against Cycles in one run, close the largest bounce gaps | Claude (Angel's thread) | in progress | `feature/project-thread-y51345` | | 2026-12-22 04:32 | touches `aaa_bake`, `reference.py`, the pool's lightmap |
| R5, R15 | Stained glass step 3: the window's lead bars and mullions shadow the patch, and its tint is checked against Cycles; stays soft and diffused | Claude (Angel's thread) | claimed | `claude/glass-bar-shadows` | | 2026-12-22 04:32 | follows #77 |
| G5, T13 | Texture streaming, step 1 of 4: mip streaming in the engine for imported textures within a fixed memory budget (per-texture wanted mip from camera distance and texel density, async loads, memory stats). Then GPU sampler feedback, then arrays/lightmaps/MultiMesh coverage, then virtual textures. Engine C++ on `aaa/4.7` | Claude (Angel's thread) | in review | `feature/project-thread-xh1kez` | #83 | 2026-12-22 04:30 | base `aaa/4.7`; touches texture and material storage, not mesh storage (G3, R7) |
| P6 | Motion blur: `AaaMotionBlur` compositor effect, per-object and camera blur from motion vectors (tile max, neighbour max, depth-aware gather), correct with MSAA, TAA and FSR 2, shutter and quality presets, with a test scene, an edge-ghosting check and pan video | Claude (Angel's thread) | in review | `feature/project-thread-mgv832` | #84 | 2026-12-22 04:35 | add-on in `aaa_render`; ports CONA's idea (its PR 1076) |
| T1 | The pool never reports ready on a software renderer: the harness watchdog stops a run that is still drawing its warm-up frames at 240 s, so every pool render test fails off a real GPU. Judge a hang by silence, not by total time | Claude (Angel's thread) | claimed | `claude/ready-watchdog` | | 2026-12-22 04:55 |  |
| G2 | Impostor trees render paler than the model (no shading inside the canopy); baker misses textures set as shader defaults and cuts holes in opaque textures that keep data in alpha | Claude (Angel's thread) | claimed | `claude/impostor-canopy` | | 2026-12-22 04:55 | defects noted in #14, #15 and the #43 review |
| P4 | Auto exposure defects only: `hold` is lost when the render buffers are rebuilt (resize), state kept for freed viewports, the hold test. Not the key, the look or the pool | Claude (Angel's thread) | claimed | `claude/exposure-hold` | | 2026-12-22 04:55 | entrance exposure is a separate row |
| T6, T1 | Bug pass over the `aaa` tools: confirmed defects with a failing test each, master's lint errors, stale doc lines | Claude (Angel's thread) | claimed | `claude/tool-bugs` | | 2026-12-22 04:55 |  |
| G9, R12 | Realistic plants: `aaa_foliage` add-on (growth-simulated vines from cracks and openings, translucent leaf shader, moss, weeds and leaf litter placed by light and water, scanned trees outside the windows), used by the pool in its own scripts | Claude (Angel's thread) | in progress | `feature/project-thread-tou0y2` | | 2026-12-22 05:40 | replaces `AaaIvy`; waits on `claude/impostor-canopy` for the impostor baker |
| G7, R10 | Pool architecture and props: a reusable civic-hall kit (columns with capitals, balcony, cornices, multi-pane arched windows, crumbling plaster over brick, enamel signs) and scanned furniture, in its own scripts and scene, instanced by the pool | Claude (Angel's thread) | claimed | `feature/project-thread-nx94c4` | | 2026-12-22 05:45 | not tiles and wear, debris, water, plants, the entrance corridor or engine features; `build_pool.gd` gets one hook |
| R18, R13 | Wet floors and water: `aaa_water` add-on. Water solved into the floor's low spots (baked depth map), damp edges, soaked grout, silt and dust film, floating debris, reflections broken by grout and chips. Then deeper water: absorption, refraction, caustics, ripples | Claude (Angel's thread) | claimed | `feature/project-thread-1ouajz` | | 2026-12-22 05:42 | own add-on, scripts and scene; the tile thread owns `surface_tile.gdshader`, the hookup is one include; uses RT reflections when R6 lands them |
| P1, P9 | Image sharpness: shimmering debris and tile moire, soft fine detail (gap 9 in GAPS.md): temporal stability and detail measures on the pool, checked with motion blur (#84) | Claude (Angel's thread) | claimed | `claude/image-sharpness` | | 2026-12-22 06:00 | entrance #86 in review |

## Free to claim (highest impact first)

From the catalog's build order. Claim one by adding a row above.

- T5, T2: frame times and GPU baselines on Thor for the pool and CONA
- R3, R4: dynamic GI and probe volumes
- T8: first engine patches (script-bound lightmap bake, froxel fog resolution)
- R7: hardware ray-traced reflections
- G6: large-world streaming layer
- R14, R13: terrain and water
- G14: destruction
- G11, G12: digital humans, cloth and hair
- G18, G16: cinematics sequencer, VFX graph
