# Decisions

## 2026-12-26 · GitHub Issues for ownership, history and evidence

Issues are enabled. The [workflow](../../AGENTS.md#github-issues-workflow) supersedes the file-based tracking
decisions of December 19 and 21. Append dated issue comments to preserve claims, handoffs, review decisions
and verification across branches. Link evidence for each revision from the PR. This avoids conflicts over
a shared file and preserves the history after a merge. The [migration](https://github.com/DarrellBest-Org/godot/issues/361)
links the original snapshot and the imported work.

## 2026-12-31: normal maps are BC5 with plain mipmaps, encoded on the CPU everywhere

All downloaded normal maps now share one setting: `compress/normal_map=2` (Disabled), `compress/channel_pack=1`
(Optimized) and `process/channel_remap/blue=9` (Zero). Godot then builds plain mipmaps and still picks BC5, at the same 8 bits
a texel. Its own normal map mode renormalises every mipmap: the slopes that averaging had flattened become steep again.
`brown_mud_dry` no longer needs an exception (#532).

Mean SSIM of the ten materials against Cycles, and the lowest material (always `brown_mud_dry`), in Godot 4.7.2 on llvmpipe with
32 Cycles samples. 256 pixels a panel is what `aaa material-sheet` draws; 128 and 64 are the same surface two and four times as
far away.

| Mipmaps, BC5 encoder | Pixels | oblique | raking | overcast |
|---|---|---|---|---|
| renormalised, CPU (before) | 256 | 0.984, 0.969 | 0.976, 0.954 | 0.959, **0.894** |
| renormalised, GPU | 256 | 0.985, 0.972 | 0.977, 0.958 | 0.960, 0.908 |
| **plain, CPU (now)** | 256 | 0.983, 0.959 | 0.976, 0.955 | 0.963, 0.926 |
| plain, GPU | 256 | 0.983, 0.954 | 0.976, 0.952 | 0.963, 0.928 |
| renormalised, CPU (before) | 128 | 0.981, 0.953 | 0.968, 0.918 | 0.961, 0.930 |
| **plain, CPU (now)** | 128 | 0.981, 0.952 | 0.971, 0.939 | 0.963, 0.940 |
| renormalised, CPU (before) | 64 | 0.974, 0.923 | 0.952, **0.873** | 0.961, 0.942 |
| renormalised, GPU | 64 | 0.976, 0.930 | 0.958, **0.886** | 0.961, 0.943 |
| **plain, CPU (now)** | 64 | 0.974, 0.930 | 0.961, 0.920 | 0.961, 0.942 |

`docs/images/normal-map-mipmaps.jpg` shows both failures beside Cycles.

Price: up to 0.010 under the oblique sun for `brown_mud_dry` close by, 0.001 on average.

`compress_with_gpu` is off in `project.godot`. Godot's GPU encoder is the more exact one, but it only runs where Godot draws,
so an editor and the headless `aaa import` wrote different files. Now they are the same byte for byte. With plain mipmaps the
better encoder is worth 0.005 at most in any mean, at any of the three sizes. Price: an editor compresses HDR textures on the CPU too, 14 s for the
pool's lightmap after a bake on 4 cores, as every `aaa import` already did.

Checked on the whole project: a headless and a drawn first import gave the same 349 textures, lightmap and HDR panorama
included. Scenes (`.scn`) differ between any two imports, headless ones too. Twelve maps of the ground plants, the leaf litter and one wall
still waited for an editor to draw them before they became 3D textures; now they are from the start.

Rejected:

- `aaa import` with a renderer where there is one: the files would depend on the machine.
- Lost slope into roughness (`roughness/mode` with `src_normal`): 0.001 or less in any mean at 256 and 128 pixels, 0.0015 at 64,
  for a second setting on every `arm` map. The most any panel gained is 0.012 (`brown_mud_dry`, oblique, 64).
- High quality (BPTC) with plain mipmaps: 0.954 instead of 0.976 under the raking sun, and slower to import.

## 2026-12-31: Poly Haven maps are imported in high quality, normal maps are not

Every downloaded map but the normal maps has `compress/high_quality=true` (BPTC, 8 bits a texel) in its tracked `.import`,
where Godot's default is BC1 (4 bits). With the default, 7 of the 10 materials of `aaa material-sheet` missed SSIM 0.90
against Cycles with the same maps (#530). The models' maps have it too: they lost as much (34 to 36 dB against their
files on average, 44 to 49 dB now).

Price, all measured without a GPU: the 129 maps in use take 280 instead of 140 MiB; the pool refers to 123 MiB more, 3 % of
the 4 GB a scene may take (G5). Importing the 129 maps takes 514 instead of 19 s on 4 cores, once per clone: Godot 4.7 encodes
BPTC on the CPU only. A first `aaa import` took over 15 minutes on a busy 4-core machine, so it may now take 40 instead of 15.

Normal maps keep BC5, which already takes 8 bits a texel. High quality made 9 of 10 materials worse in both sunlit
panels (mean SSIM 0.984 to 0.981 and 0.976 to 0.969) and gained 0.001 under the even sky. How they are imported is the entry
above.

Rejected: high quality as the project's default for textures (it would reach every normal map and 2D picture), and
uncompressed maps (32 bits a texel).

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

## 2026-12-19 · File tracking (superseded 2026-12-26)
The fork has issues disabled and repository settings cannot be changed from the agent's environment. Move to
issues when they are enabled.

## 2026-12-19: footsteps from distance actually moved
Steps come from the body's position change after `move_and_slide`, not from input or a timer, so a body held
against a wall is silent and a slowed one steps slower. Alternatives: animation events (no skeleton yet, and
they still fire when the body is blocked) and input-based timers (fire against walls).

## 2026-12-19: audio zones are boxes, not Area3D
Zones are transformed boxes checked by point containment each physics frame. No physics layers to set up,
deterministic in headless tests, and the listener (the camera) needs no collider. Cost: only boxes; a convex
shape can be added when a level needs one.

## 2026-12-19: sounds for the sample slice live in the public fork
The pool's sounds come from the owner's own packs; every file is CC0 (sources in `game/audio/CREDITS.md`), so
committing them to the public fork is allowed. Only the files used are copied (1.2 MB), never whole packs.

## 2026-12-19: baselines keyed by hardware profile, judged by camera pose
Software and GPU renderers, and each quality preset and size, draw different frames, so baselines are stored
per profile and never compared across them. A baseline view's camera pose is recorded at approval; when it
still matches, the SSIM verdict stands even for a large change (a lamp that went out is a failure, not a
"different viewpoint"), and when it moved the view goes to review. The generic compare's edge check is for
reference photos, where the pose is unknown.

## 2026-12-19: agents may approve baselines themselves
The platform is meant to be driven by agents end to end, so `baseline_approve` has no human gate. The record
says who approved and why (`note`), which run and revision the frames came from, and the engine, renderer and
graphics API they were rendered with; `aaa baseline list` shows them all. A person can review that list, or the
baselines folder in a pull request, and revert an approval like any other change.

## 2026-12-19: release builds are smoked without the harness
Release exports carry no test interface (harness.gd ignores `--aaa-*` unless the build is debug or has the
`aaa_harness` feature), so `aaa export` smokes a release build by running it for the smoke time and requiring a
clean exit with no engine errors, and a debug build through the harness smoke step. Alternative: add the
`aaa_harness` feature to the temporary preset, which would test a build players never get. Tradeoff: the
release smoke checks start-up, loading and shutdown but no game logic; the debug export covers that.

## 2026-12-20: recordings use Movie Maker, not real-time capture
Capturing the viewport as the game runs records what this machine managed to draw: on llvmpipe a few frames a
second, with the game's clock running on. Movie Maker steps the game by a fixed 1/FPS per frame and writes each
frame and the audio, so a recording from the cloud shows the same motion as one from Thor; it only takes longer.
Cost: no frame-time data during a recording (perf is refused with it), and the run is slower than real time.

## 2026-12-20: rubble is generated at load, never stored
A heap's fragments come from its settings and seed when the scene loads (0.05 s for 40,000 requested), so the
scene file holds one node per heap and a change is a reviewable number, not megabytes of transforms. Cost:
the work repeats on every load, and the lightmap cannot include fragments (LightmapGI skips MultiMesh). For a
heap that must be baked, merge its large pieces into a mesh at build time (open).

## 2026-12-20: checker scripts ship with the platform, not the game

`aaa validate` needs a Godot-side script. Putting it under the game's `addons/` would mean copying it into every
game and keeping the copies in step. Godot runs a `--script` from an absolute path outside the project (checked on
4.7.2), so the platform's own SceneTree scripts live in `src/aaa_platform/gdscripts/` and run through
`Godot.run_tool`, which returns engine errors instead of raising, because a checker's job is to look at broken
files. Game-side code that a running game needs (the harness, audio, rubble) stays an addon.

## 2026-12-21: test windows on Windows are hidden, not off-screen (supersedes the next entry)

With `AAA_OFFSCREEN=1` Godot starts hidden (`SW_HIDE`) and bakes run the editor `--windowed`; a window shown anyway
is hidden again. Why: a minimized window still has a taskbar button, which pops the taskbar up over a full-screen
game, and the maximized editor showed itself on the primary monitor for 2.6 s before the off-screen move landed.
The 2026-12-20 reason against hiding was wrong: Godot draws unless the window is minimized (`window_can_draw`,
`display_server_windows.cpp`), and the whole rendered suite passes hidden. A bake restores the editor layout file
afterwards, so the person's editor does not reopen windowed.

## 2026-12-20: test windows on Windows go off-screen, opt-in

Rendered runs need a real window on Windows (no xvfb). On a PC someone is using, `AAA_OFFSCREEN=1` starts Godot
minimized without focus and restores it left of every monitor; frames are unchanged. Opt-in, because a person
watching a run wants to see it, and off by default keeps the old behaviour everywhere. Alternatives: a second Windows
desktop (`CreateDesktop`; GPU presentation there is unreliable), a hidden window (Godot stops drawing), or Godot's
`--position` (clamped onto a screen).

## 2026-12-20: far models as hemi-octahedral impostors with depth

Trees and other far props are drawn as baked impostors, not decimated LOD meshes: a tree's leaves cannot be
decimated without losing the canopy, and one quad per copy costs nothing (400 shrubs 2.34 -> 0.21 ms). Hemisphere,
not full octahedron: things are seen from the side or above; full sphere halves the resolution per frame for views
from below. Depth rides in the normal atlas's alpha (no third texture) because without it neighbouring frames
disagree on anything deep (shrub IoU 0.40-0.62 -> 0.72-0.80). The baker is a platform script (any project), the
shader is in the aaa_render addon (the game ships it). Alternatives: Godot's automatic mesh LOD (guessed, not
measured: it cannot merge leaf cards, so the count stays high), billboard cross-quads (visible from above, no parallax), and a C++ impostor node (not
needed: a shader does it).
## 2026-12-20: keep the Poly Haven downloads' `.import` files in git

The downloads stay out of git (`aaa fetch` gets them, CC0, cached), but their `.import` files are committed like
every other asset's. Godot decides a texture's 3D settings (mipmaps, VRAM compression, normal map, roughness
filter) only when an editor sees it used, so without them a fresh clone rendered 2D imports. Writing the settings
from the map names was rejected: Godot's rule depends on the material (30 of 32 normal maps got roughness
filtering), and copying its own output cannot drift from it. A new download, or a new use of one, needs an
editor session (`aaa bake`, or opening the scene) and the changed `.import` files committed. The files are in
Godot 4.7.2's format (the pinned editor); another version rewrites them when it opens the project. In a tree
where the downloads were fetched and then deleted (`git clean -fdX`, by hand), the editor deletes these files
too: run `aaa fetch` before opening it, or `git checkout -- assets/polyhaven` to get them back.
## 2026-12-21: ACCEPTED (Angel): engine changes are built in the engine, on a pinned `aaa/4.7` branch

Replaces the proposal in PR 19. Engine work (BACKLOG Look items 1 and 6: oblique near plane, froxel fog, contact
shadows) needs renderer internals no GDExtension exposes, so we change the engine itself. Until now
`aaa_engine.yml` checked out `godotengine/godot` at an upstream ref, so a change that exists only in this fork
could not be built at all.

Decision: a pinned engine branch in this fork, `aaa/4.7`, cut from upstream `4.7.2-stable` (the release CONA ships
on). Engine changes are small reviewed PRs into `aaa/4.7`, never into `master` (4.9-dev), under the same review as
master. The workflow checks out this repository instead of upstream when the engine ref starts with `aaa/`
(`workflow_dispatch` with `engine-ref: aaa/4.7`); tag names cannot hold `/`, so a tag build of such a branch is
`aaa-engine-aaa_4.7-<n>` (the `_` stands for `/`). Moving to a newer Godot is a rebase of `aaa/4.7` onto the new
tag, one commit per change, which also shows what to upstream.

Alternatives not taken: patch files under `aaa/engine/patches/` (hard to develop, debug and re-make after upstream
moves); engine commits on `master` (4.9-dev moves under a game on 4.7.2); GDExtension (preferred whenever the engine
exposes the hook, but these items need renderer internals).

Status (2026-12-21): the branch is cut: `aaa/4.7` is at `ed1daf0bf0`, upstream `4.7.2-stable`. The workflow
builds it (`engine-ref: aaa/4.7`).

## 2026-12-21 · Board claims (superseded 2026-12-26)

Owner: "you claim a feature, push it to master, then start working on the feature, do a pr, and submit visual
evidence." A claim only counts once every agent can see it, and a claim inside a PR is invisible until merge, so a
claim is one commit to `BOARD.md` pushed directly to `master` before any code. Everything else still goes through a
PR. `BOARD.md` holds work in flight; the "AAA feature catalog" in `AGENTS.md` holds every feature with its 0-100
rating and what 100 means; `BACKLOG.md` keeps the smaller items. Alternatives: GitHub issues (disabled on the fork),
claims in `BACKLOG.md` (mixes the ranked list with who holds what), draft PRs as claims (no row before code exists).

## 2026-12-20: the pool's trees: impostors only, north side, atlases committed

Seven Poly Haven jacaranda trees (https://polyhaven.com/a/jacaranda_tree, CC0) stand 25-52 m from the hall's
north wall as impostors, with no mesh LOD: the player is inside and never within 25 m of a trunk, and seven meshes (2.2M triangles) cost 11.35 ms GPU p95 on the route against
3.27 ms for impostors and 3.20 ms for no trees (RTX 3080, MEDIUM). North because the sun is south: tree shadows
stay outside and the baked lightmap is unchanged (`gi_mode` 0 keeps them out of the next bake too). The baked
atlases (`game/impostors/`, 13 MB of PNG) are committed like the lightmaps: baking needs a GPU renderer and the
fetched 300 MB source; the alternative, baking on a fresh clone, would add minutes and a GPU to every setup.
Owner's call at merge if 13 MB is too much: 128 px frames are 3.5 MB but blurry at these distances (the trees
are already drawn at about twice the frame's resolution).

## 2026-12-22: impostors light the spread of their normals and shade themselves from their own depth

Impostor trees looked paler than their meshes. Two causes, measured with `impostor_check.gd light`: a far pixel
averages leaves that face different ways, and one face along the mean is too bright with the sun behind the camera
and black against it; and past the sun's shadow distance nothing shades the canopy (+0.95 stops). The averaged
normal's length already says how far the normals spread, and the depth frames around the sun's direction already are
its shadow maps, so no new atlas data is needed and old atlases can change over without a rebake. Rejected: a baked
sky-visibility or directional-occlusion texture (reasoned, not measured: another atlas, smooth where the shade is
sharp, and it would darken twice under a real shadow map). A second shader, not a switch: older impostors must render bit for bit as before.
