# Handoff: Godot AAA platform, milestone 1

Branch `claude/project-thread-6b6lfz` on DarrellBest-Org/godot (continues `claude/project-thread-5dtmak`).
Everything is under `aaa/`; the engine tree is untouched and milestone 1 runs on stock Godot 4.7.2.

## State (2026-12-19, end of second session)

All eight steps have working code and tests; what remains needs other hardware or a person.

1. Repo: done. Issues are disabled on the fork, so the backlog is `docs/BACKLOG.md`.
2. Blender kit: done, byte-identical exports per seed, clean import.
3. Pool slice: done (lens streaks, fringe and grain: `AaaLens`, branch `claude/lens-effects`; auto exposure: `AaaAutoExposure`, branch `claude/auto-exposure`); LOW preview lightmap committed (`slices/pool/pool.exr`). **Owed: MEDIUM bake on Thor**
   (`aaa bake res://slices/pool/pool.tscn`), then commit the new `.exr`/`.lmbake`/`.tscn`.
4. Harness: six views, 10-checkpoint route, smoke pass. **Owed: frame times on Thor**
   (`aaa playtest --route --perf 30 --quality high`); cloud numbers are software rendering.
5. CLI, MCP server (42 tools), Blender bridge, scene tool: done. Catalog with test coverage in COMMANDS.md.
6. Comparison: pixel and look modes, wrong-camera review flag. LPIPS/DINOv2 deferred.
7. Acceptance: seeded visual and gameplay defects caught and fixed, failure cases, MCP end to end over stdio. 46 tests, run from a fresh clone.
8. Docs: README, SETUP, COMMANDS, BACKLOG, DECISIONS, LESSONS_LEARNED, DEVELOPMENT_LOG.

## Next, in order

1. On Thor (one Godot at a time): MEDIUM bake, `pytest -q tests`, perf route at 1440p high; record the numbers
   in DEVELOPMENT_LOG with the GPU name.
2. Review the look at `--quality high` against reference photos of abandoned pools (`aaa compare --mode look`);
   first visible issues: plaster blotches too large and contrasty, basin water reads flat.
3. Audio P0 (ambience, footsteps, room echo) and the Afterlight seam and bug-report-position items.
4. Fork build pipeline (Linux, Windows, macOS editor and templates, .NET) on a pinned 4.7.x branch; then CONA
   adopts the harness, and the CONA street-view comparison (BACKLOG, owner asks).
