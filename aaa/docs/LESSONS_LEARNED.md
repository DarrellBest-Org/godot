# Lessons learned

- **glTF export from Blender is not byte-stable by default.** The exporter's own n-gon fill and element order
  after bmesh extrude/delete vary between runs. Triangulate in bmesh with fixed methods and sort verts and faces
  by position before export; bmesh `sort()` takes only numeric keys, so sort by rank.
- **Parsed input arrives once per rendered frame, physics ticks can be many per frame.** A route runner that
  sends a turn every physics tick overshoots at low frame rates (3 fps on software Vulkan) and spins. Send at
  most one turn per process frame.
- **Floors that stop at wall faces leave a gap under doorways.** Door modules need their own threshold slab.
  Only a walked route found this; the screenshots looked fine.
- **The editor bakes everything under the LightmapGI's parent.** Keep the LightmapGI directly under the scene
  root, or only that subtree gets lightmaps.
- **A LOW lightmap bake of a 24 x 12 m hall takes about 15 minutes on llvmpipe** (4 CPUs, texel scale 0.25).
  MEDIUM did not finish in 10 minutes. Bake for real on a GPU.
- **In a container whose init does not reap, orphans stay zombies.** `killpg(pgid, 0)` succeeds on zombies, so
  "processes left" checks must read `/proc/*/stat` and ignore state Z. `xvfb-run` exits before Xvfb does: kill
  the whole group even after the leader has exited.
- **One control request, one reply.** A `quit` that replied early and then again let two JSON lines reach the
  client in one read; the client now reads one line and checks the reply id.
- **`ResourceSaver.save` does not create folders.** The scene tool makes the target folder first.
- **Rebuilt `.tscn` files churn ext_resource ids** (several hundred changed lines per rebuild) even when nothing
  changed. Avoid committing a rebuild that changed nothing.
- **MCP Python SDK 2.x renamed FastMCP to `MCPServer`** (`mcp.server.mcpserver`), and tool errors come back as
  text prefixed "Error executing tool NAME: ".
- **Godot's `type_convert` from Array to Vector3 or Color returns zero, and any string to an Object returns
  null**, both silently. Convert arrays component by component and only accept `res://` paths for resources.
- **`Path(project) / "/etc/x"` is `/etc/x`.** A `res://` check that only looks for `..` lets absolute paths out;
  resolve and check `is_relative_to`.
- **Global `class_name`s exist only after an import has built the class cache.** An autoload that uses one
  fails to compile on a fresh clone and the game runs on without it. Preload scripts by path in anything that
  must work before an import (harness, scene tool), and watch for a readiness line instead of waiting for exit.
- **Always test from a fresh clone.** The local checkout had an import cache, so 40 tests passed while a clean
  checkout hung.
- **Shadow casting and baked GI are per node in Godot, not per surface.** Switching them off for a node because
  one of its surfaces is glass took the whole timber roof out of shadows and the lightmap: the sun lit the
  hall straight through it for a day of look work, and no screenshot made it obvious. The kit importer now
  splits glass into its own child node. A path-traced clay reference (`aaa reference`) showed it in one run.
- **Godot's directional light energy is multiplied by pi outside physical light units** (light_storage.cpp),
  so energy E is an irradiance of pi * E. A Blender sun of strength E is pi times too dim next to the same
  sky, which looks like "Godot over-lights its sunny side" until it is corrected.
- **When two renders seem not to line up, overlay them before chasing the camera.** A side by side of two
  differently lit frames looked like a different viewpoint; the red/cyan overlay showed the edges matched.
- **`PackedScene.pack()` of an instantiated scene saves an inherited scene.** Anything that writes next to "the
  scene" (the lightmap bake) may then write the base scene's files. Make standalone copies for variants.
- **Check exposure before chasing missing light.** Pushing a dark frame +4 stops showed the bounce light was
  there; the interior was under-exposed, not unlit.
- **On Windows, `Path("/etc/passwd").is_absolute()` is False** (no drive), and `folder / "/etc/passwd"` is the drive
  root. Check `Path(name).anchor` and that the resolved result stays inside the folder.
- **Python on Windows reads and writes text as cp1252 unless told otherwise.** Godot writes UTF-8: name
  `encoding="utf-8"` on every `read_text`, `write_text`, `open` and `text=True` pipe.
- **A Godot window cannot be opened off-screen with `--position`** (it is clamped onto a screen), and moving another
  process's window waits until that process reads its messages, which Godot does not do while it loads. Start it
  minimized (STARTUPINFO) and restore it to where you want it.
- **A venv's `python.exe` on Windows is a launcher**: the interpreter runs as a child with another pid. A test that
  watches a child process's windows must start `sys._base_executable`.
- **A window bigger than the screen is shrunk on Windows**, so `--resolution 2560x1440` on a 1440p monitor draws
  2560x1421. Read the size from the run record, never from the request.
- **Godot 4.7.2 on Windows sometimes crashes (0xC0000005) at the end of `--import` on a fresh project, or hangs in it
  printing nothing.** A rerun finishes the import; `aaa import` does that by itself. Judge an import by its exit
  code and its files, not by the last line of the log (the crashing runs' logs end normally).
- **`material_override` beats `set_surface_override_material`.** The impostor baker's normal pass drew nothing
  useful on models with an override until it cleared the override after reading its colour.
- **Godot already flips NORMAL on back faces** for `cull_disabled` before `fragment()` runs; a shader that also
  tests `FRONT_FACING` flips it back. Read the engine's shader source (`scene_forward_clustered.glsl`) before
  adding a step the engine might already do.
- **Check far-view tools from far.** An impostor compared at a 30 degree lens from 4 radii was scored on
  perspective the method never claims; the same impostor from 20 radii (6 degrees) scored as it is used.
- **`Camera3D.h_offset` and `v_offset` move the camera's render transform**, not the picture: a check that
  wants a model off-centre in an orthographic camera must widen the picture and crop it.
- **Alpha-tested foliage thins out with distance** (averaged alpha in small mips falls under the cut). Scale alpha
  by mip level and measure the coverage against the meshes, do not eyeball it.
- **`Environment.background_color` (and every `Color` in a scene) is sRGB.** `Color(0.18)` is linear 0.027, not
  mid-grey. Pick test backgrounds by their sRGB value, and measure an effect defined in stops in linear light
  after converting the 8-bit frame back, not in levels.
- **A SubViewport camera without its own compositor runs the world's** (WorldEnvironment.compositor). Mirrors,
  security cameras and minimaps get every post effect too: give such cameras an empty `Compositor.new()`.
- **A bright-pass needs a cap.** Thresholds do not stop a specular glint thousands of times brighter than the room;
  a wide blur turns one such pixel into a line across the frame. Cap what one pixel can contribute.
- **A rebuilt pool.tscn is not byte-stable across machines.** It embeds imported prop meshes; a rebuild on another
  PC changed 635 hunks with no source change. To add nodes, build to a temporary file and splice the new nodes in.
- **Look at a decal from 2-3 m in the game before judging it.** On a contact sheet over grey the stains looked
  fine; on the pool's brown plaster they vanished.
- **A fast bake can race the editor's own reimports.** Opening a scene makes the editor reimport textures it now
  sees used in 3D; a bake that finishes first cannot import its lightmap. Wait for an idle filesystem and check the
  imported copy's md5, never trust BAKE OK alone. A slow bake (llvmpipe) hides it.
- **Check baselines from a fresh clone, not the tree they were approved in.** Ignored downloads import as 2D in a
  clone until an editor detects 3D use; the author's tree had the detected settings, so SSIM was 1.0 there and
  0.967 in a clone.
