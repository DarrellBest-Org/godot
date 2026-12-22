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
| G1 | LOD gate: `aaa lod-gate` runs lod-pop over every LOD model under folders, fails over 0.02; the pool's 62 pass | Claude (walkingcorpses) | in review (draft) | `claude/lod-gate` | #64 | 2026-12-21 23:45 | |
| G18 | Camera paths: `playtest --camera-path` plays a fly-through (constant speed, eased ends, no frame inside a wall); the pool's flythrough | Claude (walkingcorpses) | in review (draft) | `claude/camera-path` | #63 | 2026-12-21 23:10 | |
| R8 | Multiple scattering approximation for volumetric fog (engine C++ on aaa/4.7): octave sum in the froxel shader, `Environment.volumetric_fog_multiple_scattering`; halo test scene | Claude (Angel's thread) | claimed | `claude/fog-multiple-scattering` | | 2026-12-21 23:30 | engine PR targets `aaa/4.7`; companion master PR carries the test, evidence and scores |
| R5 | Soft stained-glass light: the projected patch gets a penumbra that grows with distance from the window, a broad scattered skylight halo and a coloured bounce (game-agnostic `AaaStainedGlass` addon); fixes owner's "too sharp on the ground" | Claude (Angel's thread) | claimed | `claude/soft-stained-glass` | | 2026-12-21 23:40 | |
| R18, R10 | Wet floors in the pool (Angel's Afterlight comparison, GAPS.md gap 1): one wetness field over the deck driving darker albedo, low roughness and puddles in low spots, so the floor reads glossy like the article | Claude (Angel's thread) | claimed | `claude/wet-floors` | | 2026-12-22 00:40 | master-only (materials and shader), no engine change |


## Free to claim (highest impact first)

From the catalog's build order. Claim one by adding a row above.

- T5, T2: frame times and GPU baselines on Thor for the pool and CONA
- R3, R4: dynamic GI and probe volumes
- T8: first engine patches (script-bound lightmap bake, froxel fog resolution)
- G5: texture streaming
- G3: virtual geometry (G2 HLOD first)
- R7: hardware ray-traced reflections
- G6: large-world streaming layer
- R14, R13: terrain and water
- G14: destruction
- G11, G12: digital humans, cloth and hair
- G18, G16: cinematics sequencer, VFX graph
