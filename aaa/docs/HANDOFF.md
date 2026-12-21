# Handoff: Godot AAA platform, milestone 1

Branch `claude/project-thread-6b6lfz` on DarrellBest-Org/godot (continues `claude/project-thread-5dtmak`).
Everything is under `aaa/`; the engine tree is untouched and milestone 1 runs on stock Godot 4.7.2.

## State (2026-12-19, end of second session)

All eight steps have working code and tests; what remains needs other hardware or a person.

1. Repo: done. Issues are disabled on the fork, so the backlog is `docs/BACKLOG.md`.
2. Blender kit: done, byte-identical exports per seed, clean import.
3. Pool slice: done. MEDIUM lightmap committed (2026-12-20, `claude/pool-medium-bake`), baked on a contributor's
   Windows PC with an RTX 3080, not on Thor: **owner to decide whether a Thor bake is still owed** (the bake is
   deterministic on that GPU; whether Thor's would match is not known).
4. Harness: seven views, 10-checkpoint route, smoke pass. Frame times on the RTX 3080 are in DEVELOPMENT_LOG
   (2026-12-20); **Thor's are still owed** if Thor is the target machine.
5. CLI, MCP server (41 tools), Blender bridge, scene tool: done. Catalog with test coverage in COMMANDS.md.
6. Comparison: pixel and look modes, wrong-camera review flag. LPIPS/DINOv2 deferred.
7. Acceptance: seeded visual and gameplay defects caught and fixed, failure cases, MCP end to end over stdio. 46 tests, run from a fresh clone.
8. Docs: README, SETUP, COMMANDS, BACKLOG, DECISIONS, LESSONS_LEARNED, DEVELOPMENT_LOG.

## Next, in order

0. (2026-12-21, `claude/reference-clay-bake`) `aaa reference` gaps before this branch were tool bugs (no baked
   light, then real materials in the clay bake). Fixed: every pool view is within 1 stop of Cycles except view_3's
   window glass (DEVELOPMENT_LOG table; view_6's framing is 2 px off). Then glass made clear in clay mode
   (`claude/reference-clear-glass`) and the pool's sky turned to face its Sun (`claude/pool-sky-yaw`, 164 degrees
   off, MEDIUM rebaked, baselines re-approved): all regions within 1 stop but view_2's basin seam, closed next
   (`claude/pool-deck-seam`: a 0.65 m slit in the deck): every region of every view within 1 stop. Engine items
   wait for Darrell's call on PR 19.

1. On Thor (one Godot at a time): `pytest -q tests`, perf route at 1440p high, and the MEDIUM bake if still owed
   (see 3 above); record the numbers in DEVELOPMENT_LOG with the GPU name. Done on the RTX 3080 (Windows) on
   2026-12-20, with the first GPU baselines (`game/baselines/`, profile rtx-3080-medium-1280x720).
2. Review the look at `--quality high` against reference photos of abandoned pools (`aaa compare --mode look`);
   first visible issues: plaster blotches too large and contrasty, basin water reads flat.
3. Audio P0 (ambience, footsteps, room echo) and the Afterlight seam and bug-report-position items.
4. Fork build pipeline (Linux, Windows, macOS editor and templates, .NET) on a pinned 4.7.x branch; then CONA
   adopts the harness, and the CONA street-view comparison (BACKLOG, owner asks).
