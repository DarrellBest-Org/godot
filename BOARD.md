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
| P4 | Auto exposure readout for agents (metered and applied stops), pool key retuned for the turned sky, exposure-hold test for the lighting op | Claude (walkingcorpses) | in review | `claude/exposure-readout` | #36 | 2026-12-21 10:35 | |
| T1 | AAA_OFFSCREEN test windows never shown: hidden start, editor bakes `--windowed`, fallback hides (no taskbar button over a full-screen game) | Claude (walkingcorpses) | in review | `claude/hidden-test-windows` | #48 | 2026-12-21 18:35 | owner asked: tests must not cover their game |
| backlog | Triage the editor's get_node error on quit: upstream editor, any saved selection, reproduces in a bare project | Claude (walkingcorpses) | in review | `claude/triage-get-node-quit` | #49 | 2026-12-21 19:55 | docs only |
| G17 | Pool mix to the loudness target: Master -9 dB (was -14.91 LUFS, steps clipping), recorded route test | Claude (walkingcorpses) | in review | `claude/pool-mix-level` | #50 | 2026-12-21 20:20 | base #48; needs a listen |
| G1 | `aaa validate` warns about meshes imported without LODs (`no_lods`) | Claude (walkingcorpses) | in review (draft) | `claude/no-lod-check` | #51 | 2026-12-21 20:45 | |
| T2 | DINOv2 feature similarity (`dinov2`) in compare and baseline reports | Claude (walkingcorpses) | in review (draft) | `claude/dinov2-metric` | #52 | 2026-12-21 22:05 | base #42 |
| backlog | Baked sky research: turned 180 degrees at every yaw, not twice (measured; xfail test) | Claude (walkingcorpses) | in review (draft) | `claude/sky-double-turn` | #53 | 2026-12-21 23:00 | base #48; pool rebake is Darrell's call |
| T6 | `aaa validate` warns about unused assets (T6 55 -> 58) | Claude (walkingcorpses) | in review (draft) | `claude/unused-file-check` | #54 | 2026-12-21 23:40 | base #51; QA held for #48 |
| T6 | `aaa validate` warns about material values no real surface has (T6 58 -> 62) | Claude (walkingcorpses) | in review (draft) | `claude/material-ranges` | #55 | 2026-12-22 00:20 | base #54; QA held for #48 |
| G1 | `aaa lod-pop`: POP at each automatic LOD switch against full detail (G1 50 -> 53) | Claude (walkingcorpses) | in review (draft) | `claude/lod-pop` | #58 | 2026-12-21 22:00 | base #47; QA held for #48 |
| T2 | `aaa baseline check --metric`: verdict on SSIM, DINOv2, FLIP or LPIPS (T2 69 -> 71) | Claude (walkingcorpses) | in review (draft) | `claude/baseline-verdict-metric` | #59 | 2026-12-21 22:25 | base #52; QA held for #48 |
| P1 | `aaa ghost-trail`: AA test scene, GHOST in pixels (P1 54 -> 57) | Claude (walkingcorpses) | in review (draft) | `claude/ghost-trail` | #60 | 2026-12-21 23:30 | base #46; QA held for #48 |
| G2, T1 | Restore `aaa impostor`, MCP `bake_impostor` and `build(rendered=)` that the #28 squash dropped (master's test_exposure, test_lens, test_impostors fail) | Claude (walkingcorpses) | in review | `claude/restore-impostor-command` | #35 | 2026-12-21 12:20 | |
| T2 | FLIP perceptual error (NVIDIA FLIP, BSD) in `aaa compare` pixel mode and in `aaa baseline check` reports, with its error map | Claude (walkingcorpses) | in review | `claude/flip-metric` | #38 | 2026-12-21 14:00 | |
| T2, P1 | TSTAB and POP metrics: `aaa stability` captures consecutive frames (static or slow dolly) from a view; mean and worst consecutive SSIM | Claude (walkingcorpses) | in review | `claude/stability-metrics` | #40 | 2026-12-21 14:50 | base #36 |
| T5 | PASS-MS: GPU time per render pass in `--perf` (Godot's own RenderingDevice timestamps via --gpu-profile), median and p95 per pass and viewport | Claude (walkingcorpses) | in review | `claude/pass-timings` | #41 | 2026-12-21 15:15 | base #40 |
| T2 | LPIPS (learned perceptual distance, the optional `perceptual` extra) in `aaa compare` and baseline reports when torch is installed | Claude (walkingcorpses) | in review | `claude/lpips-metric` | #42 | 2026-12-21 16:20 | base #38 |
| P4 | Exposure HUD in recordings (`--exposure-hud`), game-time adaptation, walk video of the pool route with the readout | Claude (walkingcorpses) | in review | `claude/exposure-walk` | #44 | 2026-12-21 16:55 | base #36 |
| R11 | Pool posters and signs: procedural aged paper posters and enamel signs (`aaa poster`), placed as decals in the pool | Claude (walkingcorpses) | in review (draft) | `claude/pool-posters` | #45 | 2026-12-21 17:20 | base #36 |
| P1 | GHOST: what temporal history still lags under camera motion (last moving frame vs the same pose settled), in `aaa stability` | Claude (walkingcorpses) | in review (draft) | `claude/ghost-metric` | #46 | 2026-12-21 17:30 | base #40 |
| G2 | POP at the model-to-impostor swap: `impostor_check.gd swap` dollies through the swap distance, POP scored per fade mode | Claude (walkingcorpses) | in review (draft) | `claude/impostor-swap-pop` | #47 | 2026-12-21 18:15 | base #40 |
| T8, R6 | Oblique near plane for Camera3D (engine C++ on aaa/4.7): clip plane in camera projection, so the planar mirror can sit on a floor with geometry below it | Claude (Angel's thread) | claimed | `claude/oblique-near-plane` | | 2026-12-21 21:20 | engine PR targets `aaa/4.7`; companion master PR switches `AaaPlanarReflection` to it |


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
