# BOARD.md: who is working on what

The one place that says what is in flight on this fork. Rules are in `AGENTS.md` ("Tracking" and "The
workflow"); feature IDs and ratings are in its "AAA feature catalog".

1. **Before starting:** fetch `origin/master`, read this board and the open PRs. Never take work that a row
   already holds.
2. **Claim:** add a row (status `claimed`) and push that commit, `BOARD.md` only, straight to `master`, message
   `board: claim <ID> <title>`. Then start work.
3. **Keep the row true:** `claimed` (no branch yet), `in progress` (branch pushed), `in review` (PR ready, with
   visual evidence), `blocked` (say on what), `stale` (no commit for 3 days; anyone may take it after a note).
4. **Finish:** the PR that merges the work deletes its row and changes the feature's rating in the catalog's
   summary table (one line). If either conflicts with master, take master's version and reapply your own lines.
5. **Stacked PRs** name their base in Notes. When a base merges, the author retargets the next PR to `master`.

Times are UTC. One row per branch or PR; a stacked PR names what it sits on.

## In flight

| Feature | Work | Who | Status | Branch | PR | Claimed | Notes |
|---|---|---|---|---|---|---|---|
| All | Full specs for every catalog feature (bar, sub-features, budgets, evidence), missing features added | claude (Angel) | claimed | `claude/feature-specs` | | 2026-12-21 | |
| R2 | Bake waits for the editor's reimports and checks its lightmap | walkingcorpses | in review | `claude/bake-import-race` | 8 | 2026-12-20 | Base of the stack. Its base is `claude/windows-support` (merged #7): retarget to `master`. Open review item: a doc fix |
| R10 | Keep Poly Haven `.import` files in git | walkingcorpses | in review | `claude/polyhaven-imports` | 9 | 2026-12-20 | On 8 |
| R2, T2 | Pool MEDIUM lightmap and first RTX 3080 baselines | walkingcorpses | in review | `claude/pool-medium-bake` | 10 | 2026-12-20 | On 9; owner approved |
| R2 | Regression test for the clay-bake bug | walkingcorpses | in review | `claude/bake-saves-its-scene` | 12 | 2026-12-20 | On 8 |
| R11 | Water stains, cracks, `AaaDecalScatter` | walkingcorpses | in review | `claude/decal-scatter` | 13 | 2026-12-20 | Base is `claude/windows-support` (merged #7): retarget to `master` |
| G2 | Octahedral impostors (`aaa impostor`) | walkingcorpses | in review | `claude/impostors` | 14 | 2026-12-20 | Base is `claude/windows-support` (merged #7): retarget to `master`. Open review item: declare scipy |
| G2, G9 | Jacaranda trees outside the pool as impostors | walkingcorpses | in review | `claude/pool-trees` | 15 | 2026-12-20 | On 14 |
| P7 | `AaaLens`: streaks, aberration, grain | walkingcorpses | in review | `claude/lens-effects` | 16 | 2026-12-20 | On 14. Open review item: `lens.gd` cleanup race |
| P4 | `AaaAutoExposure` for interiors | walkingcorpses | in review | `claude/auto-exposure` | 17 | 2026-12-20 | On 16 |
| T3 | `aaa reference` fixes: baked light, clay bake | walkingcorpses | in review | `claude/reference-clay-bake` | 18 | 2026-12-20 | On 10 |
| T3 | Clay mode: glass and water fully clear | walkingcorpses | in review | `claude/reference-clear-glass` | 20 | 2026-12-20 | On 18 |
| R9, R2 | Pool sky faces its sun, MEDIUM rebake | walkingcorpses | in review | `claude/pool-sky-yaw` | 21 | 2026-12-20 | On 20; owner approved |
| R2 | Close the pool deck slit; every view within 1 stop of Cycles | walkingcorpses | in review | `claude/pool-deck-seam` | 22 | 2026-12-20 | On 21; owner approved |
| G8 | Rubble collision | walkingcorpses | in review | `claude/rubble-collision` | 23 | 2026-12-21 | On 22 |
| T4 | Sky-only vs baked lighting A/B | walkingcorpses | in review | `claude/lighting-ab` | 24 | 2026-12-21 | On 23 |
| P9 | True 4K capture on any screen; 4K route measured | walkingcorpses | in review | `claude/native-4k` | 25 | 2026-12-21 | On 24 |
| R11, R2 | Stained-glass window from one image: glass, bake, projected patch (`aaa glass`, `AaaStainedGlass`) | walkingcorpses | in review | `claude/stained-glass` | 28 | 2026-12-21 | On 25. Open review items: flaky 4K route test (from 25), lightmap files to Git LFS (10) |

## Free to claim (highest impact first)

From the catalog's build order. Claim one by adding a row above.

- T5, T2: frame times and GPU baselines on Thor for the pool and CONA
- R3, R4: dynamic GI and probe volumes
- T8: first engine patches (script-bound lightmap bake, oblique near plane, froxel fog resolution)
- G5: texture streaming
- G3: virtual geometry (G2 HLOD first)
- R7: hardware ray-traced reflections
- G6: large-world streaming layer
- R14, R13: terrain and water
- G14: destruction
- G11, G12: digital humans, cloth and hair
- G18, G16: cinematics sequencer, VFX graph
