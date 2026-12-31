# Godot AAA platform

Tools for building high-end 3D games on Godot with agents doing the work: a Blender asset pipeline, a runtime
test harness, headless scene editing, lightmap baking, image comparison, and the same operations as a CLI
(`aaa`) and an MCP server (`aaa-mcp`). Game-agnostic: City of No Angels is the first game on it, and any Godot
project can use it by pointing `AAA_PROJECT` at it and adding the harness autoload.

```
aaa/
  blender/        asset scripts: pool_kit.py (26 modules on a 2 m grid), rubble, and the civic hall in three kits
                  (hall_shell_kit, hall_gallery_kit, hall_props_kit: 39 modules on arch_core.py, signs painted
                  by hall_signs.py); tools may run but never write here
  sources/        editable asset sources the tools write (pool_kit.blend)
  game/           the reference Godot project (pool slice) and the reusable addons:
    addons/aaa_harness/   runtime harness: views, routes, perf, smoke, control port
    addons/aaa_bridge/    headless scene tool
    addons/aaa_bake/      command-line lightmap bake through the editor
    addons/aaa_live_edit/ undoable edits in an open editor, over an authenticated loopback port
    addons/aaa_assets/    import hook: material slots by name
    addons/aaa_render/    quality presets, sun shafts, planar reflections, clay mode for lighting checks
    addons/aaa_character/ people: skin scattering, eyes, strand hair, cloth (slice: slices/portrait/)
    addons/aaa_audio/     footsteps from real movement, room tone and reverb zones
    addons/aaa_crowd/     crowds: animation baked to textures, a walking simulation on a worker thread, instanced bodies
    addons/aaa_pcg/       rule-based procedural placement graph (sources, filters, transforms, pruning, edits)
    addons/aaa_destruction/ Voronoi fracture and breakable physics bodies (`AaaFractureBody`)
  engine/         build.sh and install.sh: the .NET editor and templates from a pinned engine ref (docs/ENGINE.md)
  src/aaa_platform/  Python: service layer, CLI, MCP server, Godot and Blender bridges, comparison, the
                     platform's own Godot (gdscripts/) and Blender (blender_scripts/) scripts
  tests/          unit, integration and acceptance tests (pytest)
  docs/           SETUP, ENGINE, COMMANDS (CLI, MCP tool catalog, control ops), BACKLOG, DECISIONS, logs
```

Start with [docs/SETUP.md](docs/SETUP.md), then [docs/COMMANDS.md](docs/COMMANDS.md). Current state and next
steps: the merged PR descriptions. What is left: [docs/BACKLOG.md](docs/BACKLOG.md).

Quick check: `aaa doctor && aaa playtest --route --smoke 10`.

## Where the look stands

The pool slice (`game/slices/pool/`) against the frames in OpenAI's
[Building Afterlight with Astra](https://developers.openai.com/blog/building-afterlight-with-astra) post, the
target the owner set on 2026-12-20 ("more powerful than the reference images"). Afterlight frames are OpenAI's,
shown for comparison with a link to the source. All of ours are cloud renders on a software GPU (llvmpipe)
with a LOW lightmap bake, so they undersell what a real GPU and a MEDIUM bake give.

**Starting point** (left: Afterlight; right: the pool before any look work):

![Afterlight vs the pool at the start](docs/images/afterlight-vs-pool.jpg)

**First pass** (scanned materials, the basin floor uncovered, real lighting balance):

![Afterlight, the pool two hours earlier, the pool after the first pass](docs/images/pool-progress-1.jpg)

**Second pass** (sun shafts and starburst, bunting, scanned plaster and props):

![Afterlight vs the pool after the second pass](docs/images/pool-progress-2.jpg)

**Third pass** (graffiti decals, procedural ivy, hanging lamps, puddle reflections):

![Afterlight vs the pool after the third pass](docs/images/pool-progress-3.jpg)

**Fourth pass** (the roof casts its shadow now, and the camera exposes for the interior the way a photographer
would, so sun patches and windows burn out and the bounce-lit hall reads):

![Afterlight vs the pool after the fourth pass](docs/images/pool-progress-4.jpg)

**Measured, not eyeballed.** `aaa reference` path-traces a view in Blender Cycles with every surface the same
grey clay and compares it with the game's own clay frame, region by region in stops. Its first run found the
roof casting no shadow (any kit mesh containing glass had shadows and baked light switched off), which no
screenshot had made obvious. After that fix the bounce light was there but sat about four stops under the sun,
so the pool now exposes for the interior. Next: a like-for-like clay bake and a MEDIUM bake on a real GPU
(docs/BACKLOG.md, "Beyond Afterlight").

![Game clay frame before and after the roof fix, next to the path-traced reference](docs/images/reference-clay-v2.jpg)
