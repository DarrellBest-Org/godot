# Development log

## 2026-12-19 (second session)
Picked up milestone 1 from the first session (stopped for a model switch). Cloud container, 4 CPUs, no GPU,
llvmpipe Vulkan under xvfb.

- Kit export made byte-identical (verified 3 runs, 26 modules). Kit re-exported, imported cleanly.
- First route run failed at the doorway: a 0.3 m hole under the door (fixed with a threshold), then the runner
  spinning at 3 fps (fixed: one turn per rendered frame). Route passes all 10 checkpoints in 36 s game time.
- Six shots checked by eye: correct, no pause overlay. Plaster blotches read as camouflage at room scale (art
  follow-up).
- Preview bake: `--aaa-bake-quality=low --aaa-bake-texel-scale=0.25`, 870 s, 296 lightmapped meshes, one
  1.1 MB EXR. Baked vs unbaked shots show warm bounce from the sun patches (view_2 SSIM 0.72 against unbaked).
- Wrote `blender.py`, `compare.py`, `service.py`, `cli.py`, `mcp_server.py` (21 tools), and tests. Ruff, ruff
  format and strict mypy clean.
- Acceptance: a magenta tile material fails the pixel check while two clean runs match; a dead work lamp fails
  the route at the breaker (state now reports lamps lit, not just the switch); a bad override, a missing scene,
  a broken launch, a timeout and a killed game all return the right error codes and leave no processes.
- MCP end to end (`tests/test_mcp_e2e.py`): doctor, Blender export, scene edit saved and reopened, live run
  with capture, place, interact, pause, resume, reset, a seeded defect caught then a clean rerun, compare.
  Found and fixed: the scene tool could not save into a new folder.
- Full suite: 37 passed in 6 min.
- Not done: Thor frame times and MEDIUM bake, a Codex session check, audio, reference-image review of the look.
