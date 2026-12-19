# Decisions

## 2026-12-19: stock Godot 4.7.2 for milestone 1, platform code under `aaa/`
The fork's master is 4.9-dev and CONA ships on 4.7.2 .NET. Milestone 1 changes no engine code, so it runs on the
official 4.7.2 build and lives in `aaa/` beside the engine tree. Engine changes come later, one at a time, each
with a measured reason (first candidate: script-bound `LightmapGI.bake()`). Alternative: build the fork now;
rejected because nothing yet needs it and every engine build multiplies export-template upkeep.

## 2026-12-19: one service layer, two interfaces
`service.Platform` holds every operation; `cli.py` and `mcp_server.py` only parse and print. Same results either
way, one place to test. The MCP server owns live runs (they outlive a call); the CLI gets `aaa session` for the
same work in one process.

## 2026-12-19: our own MCP server instead of a community Godot MCP
The handoff allowed an existing server if it passed the contract. None found offers run IDs, a gameplay harness,
frame capture from fixed views, all-or-nothing scene batches and structured errors together, and a community
server would be a moving dependency that executes code. Ours is small, loopback-only, and tested. Revisit if a
maintained server covers the contract.

## 2026-12-19: scene edits on files, headless
`scene_tool.gd` opens the scene the way the editor does (instances stay instances), applies ops, saves only if
all pass. No running editor needed, so agents and CI can use it. Cost: no live editor selection or undo; a
live editor bridge is in the backlog.

## 2026-12-19: tests drive input actions, not node positions
The route runner turns with mouse-motion events and walks with `move_forward`, so a passing route proves the
controls, collision and level together. It caught a real hole under the doorway.

## 2026-12-19: comparison has two modes
Pixel metrics (SSIM) only mean something for the same viewpoint. Street photos never line up with a render, so
`look` mode compares image statistics and ranks gaps with advice. A frame pair whose edges disagree is flagged
for review instead of scored. LPIPS/DINOv2 are deferred (PyTorch and weights).

## 2026-12-19: issues tracked in `docs/BACKLOG.md`
The fork has issues disabled and repository settings cannot be changed from the agent's environment. Move to
issues when they are enabled.
