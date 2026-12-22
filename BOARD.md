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
| R10 | Wear step 2: wear that reads in wide shots (larger-scale stains, water marks and tile loss driven by the volume, not only fine streaks), per-asset texel masks for close-ups, real-GPU cost of the wear read; move `pool_wear.png` to Git LFS from a machine that can push LFS | Claude (Angel's thread, pool tiles) | in review | `feature/project-thread-ivdmv5` | #94 | 2026-12-22 04:20 | after the rubble kit (#73) |
| R7, R6, R3 | Lumen-class RT lighting, step 2 of 6: surface cache (real materials at ray hits), RT reflections where SSR misses, MultiMesh and alpha cutouts in the TLAS. Next: RT sun shadows, screen-probe GI, ProbeGIVolume traced on the TLAS (3 and 5 are built, waiting for 2), software fallback | Claude (Angel's thread) | in review | `feature/project-thread-da1fd0` | #91 | 2026-12-22 03:05 | engine C++, base `aaa/4.7`; step 1 merged (#76); companion master change: skip the planar mirror in `surface_tile.gdshader` for orthographic captures; GPU evidence needs Thor's driver fixed (reboot) |
| G3 | Virtual geometry (Nanite-class), step 2 of 4: GPU cluster culling (frustum) and index compaction in compute with indirect draw, one vertex buffer per VirtualMesh shared by all instances, cut per camera. Then Hi-Z culling and compute raster for micro-triangles, then streaming. Engine C++ on `aaa/4.7` | Claude (Angel's thread) | claimed | `feature/project-thread-izm380` | | 2026-12-22 04:05 | steps 1 and 2 merged (#72, #82; G3 0 to 30); reviewer asks for step 3: Hi-Z and copy-level culling, GPU times on Thor, POP across level changes, probe-safe culling |
| R2, R3, T3 | Baked light vs Cycles, step 1: the bake's sky light came from the opposite side on 4.7; fixed in `aaa_bake` for stock and `aaa/4.7`. Next: the pool's rebaked lightmap, every view measured against Cycles, the corridor's baked bounce | Claude (Angel's thread) | in review | `feature/project-thread-y51345` | | 2026-12-22 04:32 | |
| R5, R15 | Stained glass step 3: the decals are replaced by real coloured light through the window (shades surfaces, shadowed by objects and lead bars, softer with distance), tint checked against Cycles | Claude (Angel's thread) | in progress | `feature/project-thread-y51345` | | 2026-12-22 04:32 | one branch, one PR at a time |
| T1 | The pool never reports ready on a software renderer: the harness watchdog stops a run that is still drawing its warm-up frames at 240 s, so every pool render test fails off a real GPU. Judge a hang by silence, not by total time | Claude (Angel's thread) | in review | `claude/ready-watchdog` | #95 | 2026-12-22 04:55 |  |
| G2 | Impostor trees render paler than the model (no shading inside the canopy); baker misses textures set as shader defaults and cuts holes in opaque textures that keep data in alpha | Claude (Angel's thread) | in review | `claude/impostor-canopy` | #98 | 2026-12-22 04:55 | defects noted in #14, #15 and the #43 review |
| R11 | Decal defects seen in CONA: stains read as pale streaks, cracks barely show, the scatter's triangle scan hitches | Claude (Angel's thread) | in review | `claude/decal-defects` | #99 | 2026-12-22 06:55 | |
| P4 | Auto exposure defects only: `hold` is lost when the render buffers are rebuilt (resize), state kept for freed viewports, the hold test. Not the key, the look or the pool | Claude (Angel's thread) | in review | `claude/exposure-hold` | #97 | 2026-12-22 04:55 | entrance exposure is a separate row |
| T6, T1 | Bug pass over the `aaa` tools: confirmed defects with a failing test each, master's lint errors, stale doc lines | Claude (Angel's thread) | in review | `claude/tool-bugs` | #96 | 2026-12-22 04:55 |  |
| G9, R12 | Realistic plants: `aaa_foliage` add-on (growth-simulated vines from cracks and openings, translucent leaf shader, moss, weeds and leaf litter placed by light and water, scanned trees outside the windows), used by the pool in its own scripts | Claude (Angel's thread) | in progress | `feature/project-thread-tou0y2` | | 2026-12-22 05:40 | replaces `AaaIvy`; waits on `claude/impostor-canopy` for the impostor baker |
| G7, R10 | Pool architecture and props: a reusable civic-hall kit (columns with capitals, balcony, cornices, multi-pane arched windows, crumbling plaster over brick, enamel signs) and scanned furniture, in its own scripts and scene, instanced by the pool | Claude (Angel's thread) | claimed | `feature/project-thread-nx94c4` | | 2026-12-22 05:45 | not tiles and wear, debris, water, plants, the entrance corridor or engine features; `build_pool.gd` gets one hook |
| R10 | Room damage for any interior: broken drywall and lath with studs behind, worn tile, torn vinyl and carpet, fine cracks and damp marks, as plain shader functions that games include (City of No Angels interiors use them first) | Claude (Angel's thread, pool tiles) | in progress | `feature/project-thread-ivdmv5` | | 2026-12-22 07:40 | follows #94 on the same branch |
| R18, R13 | Wet floors and water: `aaa_water` add-on. Water solved into the floor's low spots (baked depth map), damp edges, soaked grout, silt and dust film, floating debris, reflections broken by grout and chips. Then deeper water: absorption, refraction, caustics, ripples | Claude (Angel's thread) | claimed | `feature/project-thread-1ouajz` | | 2026-12-22 05:42 | own add-on, scripts and scene; the tile thread owns `surface_tile.gdshader`, the hookup is one include; uses RT reflections when R6 lands them |
| G5, T13 | Texture streaming, step 2 of 4: GPU sampler feedback, so shaders report the mips they really sample (custom shaders, MultiMesh, particles) instead of the CPU estimate; one-time warning when the budget is below what must stay loaded. Then arrays, lightmaps, fades; then virtual textures. Engine C++ on `aaa/4.7` | Claude (Angel's thread) | in review | `feature/project-thread-xh1kez` | #93 | 2026-12-22 05:55 | step 1 merged (#83) |
| P1, P9 | Image sharpness: shimmering debris and tile moire, soft fine detail (gap 9 in GAPS.md): temporal stability and detail measures on the pool, checked with motion blur (#84) | Claude (Angel's thread) | claimed | `claude/image-sharpness` | | 2026-12-22 06:00 | entrance #86 in review |
| P3 | Film grade and local exposure: `AaaGrade` (lift, gamma, gain, saturation, curves, white balance, exposure per region so windows keep detail and shadows stay deep), then the pool's haze, glow and grade retuned against the Afterlight frames by whole-frame numbers. Post settings only: no lights, bakes, materials or auto exposure key | Claude (Angel's thread) | claimed | `feature/project-thread-mgv832` | | 2026-12-22 06:45 | after motion blur (#84); P1 and P9 sharpness is a separate row |
| G11, R12, G12 | Photoreal people, step 1: `aaa_character` add-on (any game). Skin with measured diffusion profiles, transmission, two-lobe specular and pore detail; refracting wet eyes; strand-lit hair cards; cloth with fuzz and weave. A test head on a freely licensed scan, measured against Cycles under the same light. Next: the profile pass in the engine on `aaa/4.7`, then hair and cloth motion | Claude (Angel's thread) | claimed | `feature/project-thread-nxvcqr` | | 2026-12-22 06:55 | R12 here is skin only; leaves stay with the plants row (G9, R12) |
| R9, R8 | Physical sky and air: `aaa_sky` add-on. Atmosphere from Rayleigh, Mie and ozone tables, sun colour through the day, volumetric clouds that shade the ground, distance haze that takes its colour from the sky, one time-of-day node any game can drive. Checked against real sky photos at the same sun height | Claude (Angel's thread) | claimed | `feature/project-thread-igcsyh` | | 2026-12-22 06:55 | own add-on, scenes and scripts; leaves froxel fog and the pool's grade alone; CONA's daylight uses it next |
| G8 | Rubble step 2: broken timber and big tiled slabs lying on the heaps (`large_debris.gd` in `aaa_rubble`), and why the pool loads slower since the debris | Claude (Angel's thread) | in progress | `claude/heap-timber` | | 2026-12-22 07:12 | debris only; step 1 merged (#73) |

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
