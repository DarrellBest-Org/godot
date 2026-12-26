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
| G18 | Camera rigs, step 5b: a camera that follows a target: a camera path's `aim_at` (a node, with an offset) keeps the camera aimed at it while it moves along the path, also when the target moves; the aim measured in the run's record | Claude (walkingcorpses) | in review | `claude/camera-follow` | #224 | 2026-12-22 21:56 | stacked on #164; cold review fixed, fresh-clone QA in the PR; no pool shot uses it yet |
| G18 | Offline accumulation, step 4b: `playtest --camera-path --record FPS --camera-samples N` draws N frames per clip frame and averages those inside the shutter in linear light, so everything that moves gets true motion blur | Claude (walkingcorpses) | in review | `claude/camera-samples` | #348 | 2026-12-26 10:36 | stacked on #224; cold review fixed, fresh-clone QA in the PR |
| T1 | Fix: the pool's walkthrough route is stuck on the cubicles' open door since #287 | Claude (walkingcorpses) | in review | `claude/pool-route-door` | #349 | 2026-12-26 11:14 | two route markers, no score change |
| T9 | Fix: eight tests that fail on Windows (rubble scripts under desktop Blender, save and verdict tests) | Claude (walkingcorpses) | in review | `claude/desktop-blender-args` | #350 | 2026-12-26 12:17 | no score change |
| P5, G18 | Accumulated depth of field (P5 step 3): `--camera-samples N --camera-fstop F` draws each sample from its own point on the lens, focus from the camera path's `focus` keys | Claude (walkingcorpses) | in review | `claude/camera-lens` | #351 | 2026-12-26 12:40 | stacked on #348 |
| G18 | Offline accumulation, step 4c: `--camera-samples` averages while the run draws and deletes the samples it has used, so a long 4K recording fits on the disk | Claude (walkingcorpses) | in review | `claude/camera-stream` | #352 | 2026-12-26 13:49 | stacked on #351 |
| G18 | Camera rigs, step 5c: `aim_frame` on a camera path keeps the followed target off-centre (rule of thirds), horizon level, through zooms | Claude (walkingcorpses) | in review | `claude/camera-framing` | #353 | 2026-12-26 14:12 | stacked on #352 |
| R15 | `aaa ies` reads Type A and Type B photometry (headlamps, floodlights), resampled to Type C about the beam | Claude (walkingcorpses) | in review | `claude/ies-types` | #355 | 2026-12-26 15:24 | |
| G26 | Procedural content, step 2: placement cells evaluated on worker threads around a moving player, spawned within a frame budget | Claude (walkingcorpses) | in review | `claude/pcg-stream` | #356 | 2026-12-26 15:35 | |
| G26 | Procedural content, step 3: rules that read buildings (along walls, at corners, beside entrances of footprints) | Claude (walkingcorpses) | in review | `claude/pcg-buildings` | #357 | 2026-12-26 15:57 | on #356 |
| T2 | Measured default thresholds for the FLIP and LPIPS verdicts of `aaa baseline check --metric`: the pool's run-to-run noise and a one-stop lighting change measured per view, defaults set between them, so `--metric flip` and `--metric lpips` work without `--threshold` | Claude (walkingcorpses) | in review | `claude/metric-thresholds` | #213 | 2026-12-22 20:02 | RTX 3080 numbers; Thor baselines (step 1) not touched; cold review fixed, fresh-clone QA in the PR |
| R9, R18 | Group fair-weather clouds, soften their bases and preserve the storm transition | Codex | claimed | `codex/r9-fair-sky` | | 2026-12-26 18:04 | Continuing Claude’s stale step 7 from `feature/project-thread-igcsyh` (`ce51af4b4b`, Dec 22). Step 6 landed in #197. `addons/aaa_sky` and tests. |
| R4 | Keep the light from probe volumes proportional as the sky dims | Codex | claimed | `codex/probe-energy` | | 2026-12-26 21:06 | Investigate the reproducible half-energy failure in `tests/test_sky_energy.py` on `aaa/4.7` at `15939729d0`. Gray ball 0.0257 vs 0.0226 after 100 frames, 5/5 repeats. Check relighting in both directions without relaxing the test. Engine branch if needed, with evidence on `codex/r4-energy`. |
| G15 | Perception add-on: sight, hearing, memory, debug view | Antigravity swarm (Angel, on Thor) | claimed | `aaa/perception` | | 2026-12-23 04:43 | |
| G17 | Sound through rooms and doorways, reverb from the room | Antigravity swarm (Angel, on Thor) | claimed | `aaa/acoustics` | | 2026-12-23 04:43 | |
| R14 | Terrain add-on | Antigravity swarm (Angel, on Thor) | claimed | `aaa/terrain` | | 2026-12-23 09:15 | |
| T11 | Crash reports and telemetry | Antigravity swarm (Angel, on Thor) | claimed | `aaa/telemetry` | | 2026-12-23 09:15 | |
| T13 | Memory and load budgets | Antigravity swarm (Angel, on Thor) | claimed | `aaa/budgets` | | 2026-12-23 09:15 | |
| G25 | Lip sync from recorded speech | Antigravity swarm (Angel, on Thor) | claimed | `aaa/lipsync` | | 2026-12-23 09:15 | |
| G19 | Networking add-on | Antigravity swarm (Angel, on Thor) | claimed | `aaa/netcode` | | 2026-12-23 09:15 | |
| G11 | Hair and the resting face | Antigravity swarm (Angel, on Thor) | claimed | `aaa/hair` | | 2026-12-23 09:15 | |
| G9 | Valley oak, toyon, elderberry and dead trees | Antigravity swarm (Angel, on Thor) | claimed | `aaa/trees` | | 2026-12-23 09:15 | |
| G10 | Motion matching in C++: pose database, search, inertialization; foot slide measured | Claude (Angel's thread) | in review | `claude/motion-matching`, `claude/motion-matching-tests` | #278, #279 | 2026-12-23 09:20 | engine C++, base `aaa/4.7` |
| G15 | The navmesh follows destruction (piece 1) | Antigravity swarm (Angel, on Thor) | in progress | `aaa/nav-tiles` | | 2026-12-23 09:20 | |
| G15 | Smart objects (piece 2) | Antigravity swarm (Angel, on Thor) | in progress | `aaa/smart-objects` | | 2026-12-23 09:20 | |
| G13 | Physics benchmark (piece 3) | Antigravity swarm (Angel, on Thor) | in progress | `aaa/physics-bench` | | 2026-12-23 09:20 | |
| G21 | Saving off the main thread (piece 4) | Antigravity swarm (Angel, on Thor) | in progress | `aaa/save-async` | | 2026-12-23 09:20 | |
| G22 | Subtitles and captions (piece 5) | Antigravity swarm (Angel, on Thor) | in progress | `aaa/subtitles` | | 2026-12-23 09:20 | |
| G23, G22 | Menus work with a pad and in every language (piece 6) | Antigravity swarm (Angel, on Thor) | in progress | `aaa/ui-audit` | | 2026-12-23 09:20 | |
| T12 | A bot that explores (piece 7) | Antigravity swarm (Angel, on Thor) | in progress | `aaa/explorer` | | 2026-12-23 09:20 | |
| T15 | Scene diffs and merges people can read (piece 8) | Antigravity swarm (Angel, on Thor) | in progress | `aaa/scene-diff` | | 2026-12-23 09:20 | |
| G24 | Rumble patterns (piece 10) | Antigravity swarm (Angel, on Thor) | in progress | `aaa/haptics` | | 2026-12-23 09:20 | |
| G21 | Keep async save snapshots stable and queued writes in order through cancellation and shutdown | Codex | claimed | `codex/g21-save-queue` | | 2026-12-26 14:38 | Stacked on #291 (`aaa/save-async`) |

## Free to claim (highest impact first)

From the catalog's build order. Claim one by adding a row above.

- T5, T2: frame times and GPU baselines on Thor for the pool and CONA
- R3, R4: dynamic GI and probe volumes
- T8: first engine patches (script-bound lightmap bake, froxel fog resolution)
- R7: hardware ray-traced reflections
- G6: large-world streaming layer
- R13: water
- G18, G16: cinematics sequencer, VFX graph
