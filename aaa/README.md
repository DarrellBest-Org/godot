# Godot AAA platform

Tools for building high-end 3D games on Godot with agents doing the work: a Blender asset pipeline, a runtime
test harness, headless scene editing, lightmap baking, image comparison, and the same operations as a CLI
(`aaa`) and an MCP server (`aaa-mcp`). Game-agnostic: City of No Angels is the first game on it, and any Godot
project can use it by pointing `AAA_PROJECT` at it and adding the harness autoload.

```
aaa/
  blender/        asset scripts (pool_kit.py: 26 modules on a 2 m grid); tools may run but never write here
  sources/        editable asset sources the tools write (pool_kit.blend)
  game/           the reference Godot project (pool slice) and the reusable addons:
    addons/aaa_harness/   runtime harness: views, routes, perf, smoke, control port
    addons/aaa_bridge/    headless scene tool
    addons/aaa_bake/      command-line lightmap bake through the editor
    addons/aaa_assets/    import hook: material slots by name
    addons/aaa_render/    quality presets
    addons/aaa_audio/     footsteps from real movement, room tone and reverb zones
  engine/         build.sh and install.sh: the .NET editor and templates from a pinned engine ref (docs/ENGINE.md)
  src/aaa_platform/  Python: service layer, CLI, MCP server, Godot and Blender bridges, comparison
  tests/          unit, integration and acceptance tests (pytest)
  docs/           SETUP, ENGINE, COMMANDS (CLI, MCP tool catalog, control ops), BACKLOG, DECISIONS, logs
```

Start with [docs/SETUP.md](docs/SETUP.md), then [docs/COMMANDS.md](docs/COMMANDS.md). Current state and next
steps: [docs/HANDOFF.md](docs/HANDOFF.md). What is left: [docs/BACKLOG.md](docs/BACKLOG.md).

Quick check: `aaa doctor && aaa playtest --route --smoke 10`.
