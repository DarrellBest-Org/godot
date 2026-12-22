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
| G18 | The trailer, step 4: `playtest --camera-path --record` cut to the path's own frames, pre-roll frames at each cut that the clip leaves out (a clean first frame after a cut), and the pool's 30 s trailer rendered at 4K from the CLI (the acceptance line) | Claude (walkingcorpses) | in review | `claude/trailer-4k` | #160 | 2026-12-22 13:20 | stacked on #126; 4K run passed (3840x2160, 907 frames, 52 min), cold review fixed, fresh-clone QA in the PR |
| G18 | Camera rigs, step 5: handheld shake on a camera path (seeded, per shot: amplitude and speed), measured in the run's record; the pool trailer's fifth shot is handheld | Claude (walkingcorpses) | in review | `claude/camera-rigs` | #164 | 2026-12-22 14:05 | stacked on #160; cold review fixed, fresh-clone QA in the PR; the amount of shake is Darrell's call |
| G18 | Camera rigs, step 5b: a camera that follows a target: a camera path's `aim_at` (a node, with an offset) keeps the camera aimed at it while it moves along the path, also when the target moves; the aim measured in the run's record | Claude (walkingcorpses) | in progress | `claude/camera-follow` | #224 | 2026-12-22 21:56 | stacked on #164 |
| T2 | Measured default thresholds for the FLIP and LPIPS verdicts of `aaa baseline check --metric`: the pool's run-to-run noise and a one-stop lighting change measured per view, defaults set between them, so `--metric flip` and `--metric lpips` work without `--threshold` | Claude (walkingcorpses) | in review | `claude/metric-thresholds` | #213 | 2026-12-22 20:02 | RTX 3080 numbers; Thor baselines (step 1) not touched; cold review fixed, fresh-clone QA in the PR |
| R3 | Ray traced lighting, open items from the reviews of #227: the bright edge the screen space gather leaves behind large objects, SSAO and SSIL counted twice with a gather, the pool without ray tracing beside a reference | Claude (Angel's thread) | in progress | `feature/project-thread-da1fd0` | | 2026-12-22 22:32 | engine C++, base `aaa/4.7`; GPU times owed on Thor |
| G3 | Virtual geometry (Nanite-class): step 7b: a budget for all memory (#231). Next, already written: GPU skinning. Compute raster for micro-triangles once Thor's GPU can time it. Engine C++ on `aaa/4.7` | Claude (Angel's thread) | in review | `feature/project-thread-izm380` | #231 | 2026-12-22 23:00 | steps 1 to 7a merged (#72, #82, #107, #118, #130, #148, #171, #184, #200, #208); GPU times owed on Thor |
| R2, R3, T3 | Baked light vs Cycles, step 1: the bake's sky light came from the opposite side on 4.7; fixed in `aaa_bake` for stock and `aaa/4.7`. Next: the pool's rebaked lightmap, every view measured against Cycles, the corridor's baked bounce | Claude (Angel's thread) | in review | `feature/project-thread-y51345` | | 2026-12-22 04:32 | |
| T1 | Follow-up to #95: the pool is still stopped as hung when its first frame takes over 240 s (cold shader cache, software renderer) | Claude (Angel's thread) | in review | `claude/first-frame-silence` | #129 | 2026-12-22 10:08 | |
| T1 | `aaa validate` calls the depth of field shaders unused, which fails the validate test | Claude (Angel's thread) | in progress | `claude/dof-shader-paths` | | 2026-12-22 23:20 | on `master` |
| G8, G14 | Rubble at a broken wall leaks its collision when the wall is removed before the pile is finished | Claude (Angel's thread) | in progress | `claude/fracture-leftover-shapes` | | 2026-12-22 23:20 | on `master` |
| T8 | Take the lock off `Object::set` and `Object::get` by name; crash when textures are listed while others load (`RID_Owner`) | Claude (Angel's thread) | in progress | `claude/class-info-lookup` | | 2026-12-22 23:20 | on `aaa/4.7`; follows #229 |
| R5 | Contact shadows and shadow softness: screen-space contact shadows from depth (game-agnostic compositor effect) so props, debris and tile edges ground themselves where shadow maps are too coarse, with a penumbra that widens with distance from the caster | Claude (Angel's thread, Opus subagent) | claimed | `claude/contact-shadows` | | 2026-12-22 13:10 | needs no engine build |
| R9, R18 | Sky, step 6: the storm's light and dark as in its photo (PR first); step 7: fair-weather clouds of all sizes in groups instead of even rows | Claude (Angel's thread) | in progress | `feature/project-thread-igcsyh` | | 2026-12-22 18:05 | `addons/aaa_sky` and its tests only |
| G6 | Large-world streaming layer, step 1: an add-on that streams scene tiles in and out around a moving point (cells on a grid, async load with a per-frame budget, hysteresis, a floating origin so coordinates stay precise 20 km out), measured by hitches and memory on a synthetic city and a test for no popping at the cell edge | Claude (Angel's thread, Opus subagent) | claimed | `claude/world-streaming` | | 2026-12-22 20:50 | add-on only; no engine build |
| G6 | Large-world streaming, step 2: the floating origin shift hitches 17 to 27 ms; profile where it goes and cut it (batching, spreading over frames, or off the main thread), measured with `aaa world-stream` | Claude (Angel's thread, Opus subagent) | claimed | `claude/world-origin-hitch` | | 2026-12-22 22:30 | stacked on PR 226 |
| P3, G8 | Near black in the pool's basin: soil, rubble concrete and heap timber at measured reflectances, the final contrast moved out of the clipping adjustment into the grade, one vignette instead of two | Claude (Angel's thread) | in progress | `feature/project-thread-y51345` | | 2026-12-22 22:50 | after #220 |
| G8 | Scanned pieces, step 2: concrete and block up to 1.9 m, all shapes of a set in one draw; then broken timber and roof tile, one PR each | Claude (Angel's thread) | in progress | `claude/rubble-concrete` | | 2026-12-22 22:44 | |
| G11, R12 | Photoreal people, step 8: eyes, mouths, cheeks and short hair that hold up at arm's length in daylight | Claude (Angel's thread) | in progress | `feature/project-thread-nxvcqr` | | 2026-12-22 22:48 | `aaa_character` and `blender/character` only |
| T7 | `build.sh` on a Windows machine: refuses a checkout too deep for MSVC's 259-character object paths before downloading anything, runs without a real `python3` or `scons` on PATH; the 4.7.2 .NET editor built and smoked on Windows 11 | Claude (Devin Nix) | in review | `claude/windows-engine-build` | #240 | 2026-12-22 23:19 | Windows: needs the owner's yes before merge; no claim was pushed to master first |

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
