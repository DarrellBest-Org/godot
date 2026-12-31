"""``aaa-mcp``: the platform as an MCP server (stdio), for agents. The same operations as the CLI, plus live
runs that stay open between calls so an agent can play, look and change the game step by step.

Tools return JSON objects; failures raise a tool error whose text is the same JSON the CLI prints
(``{"ok": false, "error": {"code", "message", ...}}``). Captures come back as images so a vision model sees
what the game rendered. Everything runs locally; the server opens no network port (live games listen on
127.0.0.1 only).
"""

from __future__ import annotations

import json
import os
import signal
import threading
from collections.abc import AsyncIterator, Callable
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, Literal, TypeVar

import anyio
from mcp.server.mcpserver import Image, MCPServer
from mcp.server.mcpserver.exceptions import ToolError

from aaa_platform import physics_bench, process
from aaa_platform.anim_audit import AuditConfig
from aaa_platform.errors import AaaError
from aaa_platform.service import SKY_DAY, Platform
from aaa_platform.world import Flight

T = TypeVar("T")

INSTRUCTIONS = """Tools for building and testing a Godot game with the AAA platform.
Typical loop: doctor -> kit_export / import_assets -> build_scene or scene_edit -> playtest (shots, route,
perf, smoke) -> look at the shots with view_image -> change materials, lights or scenes -> playtest again.
For hands-on work start a live run (run_start), then run_capture / run_input / run_device_input / run_look / run_place /
run_set / run_state, and run_stop when done. Cloud and software-rendered frame times are not real
performance numbers; read result.run.hardware.gpu_is_software before trusting perf."""

_platform: Platform | None = None
# Locks by resource, so a long bake does not hold up run_stop: one for operations that write the project or
# run its Godot, one per live run. Reads (doctor, compare, view_image, run_list) take none.
_project_lock = threading.Lock()
_run_locks: dict[str, threading.Lock] = {}
_run_locks_guard = threading.Lock()


def _run_lock(run_id: str) -> threading.Lock:
    with _run_locks_guard:
        return _run_locks.setdefault(run_id, threading.Lock())


def platform() -> Platform:
    global _platform
    if _platform is None:
        _platform = Platform()
    return _platform


async def _call(function: Callable[[], T], lock: threading.Lock | None = None) -> T:
    """Runs a blocking operation off the event loop under ``lock`` (if any), mapping AaaError to a tool error."""

    def guarded() -> T:
        if lock is None:
            return function()
        with lock:
            return function()

    try:
        return await anyio.to_thread.run_sync(guarded)
    except AaaError as error:
        raise ToolError(json.dumps(error.to_dict())) from None


@asynccontextmanager
async def _lifespan(_server: MCPServer) -> AsyncIterator[None]:
    try:
        yield
    finally:
        if _platform is not None:
            _platform.runs.stop_all()
            _platform.editor.stop_all()


server = MCPServer("aaa-platform", instructions=INSTRUCTIONS, lifespan=_lifespan)


# --- environment, assets, scenes ---------------------------------------------------------------------------------


@server.tool()
async def doctor() -> dict[str, Any]:
    """Checks Godot, Blender, the project and the display; lists what is missing and how to fix it."""
    return await _call(lambda: platform().doctor())


@server.tool()
async def kit_export(script: str, out: str, seed: int | None = None, blend: str | None = None) -> dict[str, Any]:
    """Runs a Blender kit script headless: writes one .glb per module to `out` (res:// or a path), seeded."""
    return await _call(lambda: platform().export_kit(script, out, seed, blend), _project_lock)


@server.tool()
async def blender_script(script: str, args: list[str] | None = None) -> dict[str, Any]:
    """Runs any Blender Python script headless with the given arguments."""
    return await _call(lambda: platform().blender_script(script, args), _project_lock)


@server.tool()
async def import_assets() -> dict[str, Any]:
    """Imports new and changed assets into the Godot project; fails on import errors."""
    return await _call(lambda: platform().import_assets(), _project_lock)


@server.tool()
async def build_scene(script: str, args: list[str] | None = None) -> dict[str, Any]:
    """Runs a headless SceneTree script from the project (res:// path), e.g. a scene builder."""
    return await _call(lambda: platform().build(script, args), _project_lock)


@server.tool()
async def scene_tree(scene: str, node: str = ".", depth: int = 3) -> dict[str, Any]:
    """The node tree of a saved scene (res:// path), from `node` down `depth` levels."""
    return await _call(
        lambda: platform().edit_scene(scene, [{"op": "tree", "node": node, "depth": depth}], save=False), _project_lock
    )


@server.tool()
async def scene_edit(
    scene: str,
    ops: list[dict[str, Any]],
    save: bool = True,
    create: bool = False,
    root_type: str = "Node3D",
    save_as: str | None = None,
) -> dict[str, Any]:
    """Applies ops to a scene file: tree, get, set, list_properties, add_node, instance_scene, delete_node,
    rename_node, reparent_node, duplicate_node, attach_script, connect_signal, add_to_group. All succeed and
    save, or nothing is saved. Values: `value` (JSON) or `value_text` (Godot literal, e.g. "Vector3(1,2,3)")."""
    return await _call(lambda: platform().edit_scene(scene, ops, save, create, root_type, save_as), _project_lock)


@server.tool()
async def scene_diff(a: str, b: str) -> dict[str, Any]:
    """Human-readable semantic diff of two Godot text scenes (.tscn), without launching Godot. Ignores reordered or
    renumbered ExtResource/SubResource IDs, load_steps and regenerated node unique_ids."""
    return await _call(lambda: platform().scene_diff(a, b))


@server.tool()
async def scene_merge(base: str, ours: str, theirs: str, out: str | None = None) -> dict[str, Any]:
    """Three-way semantic merge of Godot text scenes (.tscn) without launching Godot. Edits to different nodes or
    properties merge cleanly into a valid scene; edits to the same property return named conflicts."""
    return await _call(lambda: platform().scene_merge(base, ours, theirs, out=out), _project_lock if out else None)


@server.tool()
async def bake(scene: str, quality: str | None = None, texel_scale: float | None = None) -> dict[str, Any]:
    """Bakes a scene's LightmapGI in the editor. quality low|medium|high|ultra and texel_scale override the
    node for this bake only. Slow without a GPU (use low and texel_scale 0.25 for a preview)."""
    return await _call(lambda: platform().bake(scene, quality, texel_scale), _project_lock)


@server.tool()
async def blockout_bake(scene: str, out: str | None = None, node: str = "", texel_size: float = 0.1) -> dict[str, Any]:
    """Merges `AaaBlockout` nodes in `scene` (res:// path) into one static MeshInstance3D with ConcavePolygonShape3D
    collision, non-overlapping lightmap UV2 (at texel_size metres) and level-metre UV1, removing the source editor
    blockout nodes. Saves to `out` (res:// path, default overwrites `scene`)."""
    return await _call(lambda: platform().blockout_bake(scene, out, node=node, texel_size=texel_size), _project_lock)


@server.tool()
async def export(
    target: str = "linux", mode: str = "release", preset: str | None = None, smoke_seconds: float | None = 3.0
) -> dict[str, Any]:
    """Exports a packaged build (target linux|windows|macos, mode release|debug) with the installed export
    templates, into artifacts/exports/<run_id>/. Where this machine can run the build, it is smoked through its
    own harness (smoke_seconds None skips); smoke.status is pass, fail, blocked or skipped. Without a preset the
    project gets a temporary minimal one, unless it has its own export_presets.cfg."""
    return await _call(lambda: platform().export(target, mode, preset, smoke_seconds), _project_lock)


@server.tool()
async def export_templates() -> dict[str, Any]:
    """Where the editor reads export templates (its version's folder) and which targets and modes are installed."""
    return await _call(lambda: platform().export_templates())


@server.tool()
async def make_graffiti_decal(
    text: str, seed: int = 0, out: str | None = None, width: int = 1024, height: int = 512, age: float = 0.5
) -> dict[str, Any]:
    """Paints a spray-can graffiti tag (1-12 letters or digits) as an RGBA PNG for a Decal node's albedo:
    tilted letters, outline, fill fade, highlight, overspray, drips, and ageing (age 0 fresh .. 1 faded). The
    same seed gives the same image. Default path: artifacts/decals/graffiti_<text>_<seed>.png."""
    return await _call(lambda: platform().graffiti(text, seed, out, (width, height), age))


@server.tool()
async def make_leaf_texture(seed: int = 0, out: str | None = None, size: int = 256) -> dict[str, Any]:
    """Draws an ivy leaf (five lobes, veins, mottling, a few bites) as an RGBA PNG. For AaaVine or your
    own plants; the stalk is at the bottom centre. Default path: artifacts/decals/leaf_<seed>.png."""
    return await _call(lambda: platform().leaf(seed, out, size))


@server.tool()
async def make_tile_wear(
    prefix: str, seed: int = 0, tile_pixels: int = 256, grime_pixels: int = 2048
) -> dict[str, Any]:
    """Makes the textures a worn ceramic tile material needs (aaa_render's tile_surface.gdshaderinc): two texture
    arrays of 64 tiles running from sound through chipped, cracked and broken to the bare mortar bed (slope, height,
    glaze; cracks, tone, ceramic, roughness), and a tileable grime map (dirt film, run-off streaks, settlement cracks,
    pitting). Writes <prefix>_shape.png, _look.png and _grime.png with import settings. Same seed, same bytes; about
    a minute at the default size."""
    return await _call(lambda: platform().tile_wear(prefix, seed, tile_pixels, grime_pixels))


@server.tool()
async def scan_material(
    albedo: str,
    out: str,
    source: str,
    author: str,
    licence: str,
    normal: str | None = None,
    height: str | None = None,
    roughness: str | None = None,
    max_clamp: float = 0.15,
    tile: bool = True,
) -> dict[str, Any]:
    """Turns a photo-scanned material (albedo, plus optional normal, height and roughness maps of the same size)
    into a de-lit, albedo-range-checked, seamlessly tiled material at `out` (res:// or file prefix): writes
    `<out>_albedo.png`, any provided maps through the same minimum-error cut (normals renormalised, roughness
    never invented) and `<out>.json` with provenance. Only CC0 and CC BY licences are accepted."""
    return await _call(
        lambda: platform().scan_material(
            albedo,
            out,
            source=source,
            author=author,
            licence=licence,
            normal=normal,
            height=height,
            roughness=roughness,
            max_clamp=max_clamp,
            tile=tile,
        )
    )


@server.tool()
async def make_leaf_atlas(recipe: str, out: str) -> dict[str, Any]:
    """Cuts leaves out of scanned plant texture sheets (Poly Haven ids or local files) into an atlas for foliage
    cards: each leaf turned stalk down in its own cell, neighbours removed, its normals turned with it, colour bled
    past the edge, optionally dried to brown. The JSON recipe names the sheets and each leaf's tip, stalk and cell
    (format in foliage.py, examples in sources/foliage/). Writes <out>_albedo.png and <out>_normal.png."""
    return await _call(lambda: platform().leaf_atlas(recipe, out))


@server.tool()
async def grow_tree(recipe: str, out: str, seed: int = 0) -> dict[str, Any]:
    """Grows a tree of a species nobody has scanned and writes it as a .glb. The JSON recipe (format in treegrow.py,
    examples in sources/trees/) gives the trunk, the crown's envelope, how branches compete for light, a Poly Haven
    bark scan and photographs of the leaves with their outlines. Another seed is another tree of the species. Place it
    with AaaTreeStand; make its distance version with the impostor tool."""
    return await _call(lambda: platform().grow_tree(recipe, out, seed))


@server.tool()
async def bake_wear(scene: str, out: str | None = None, voxel: float | None = None) -> dict[str, Any]:
    """Bakes a scene's geometry-driven wear volume: its triangles on a voxel grid give, per point near a surface,
    how many surfaces are close (crevices, edges), water run-off from openings and see-through roofs, rust
    run-off below metal and sky exposure. Writes <out>.png (a lossless Texture3D), its .import and <out>.json;
    the scene's AaaWearVolume hands it to every shader that includes the aaa_render wear.gdshaderinc. Headless,
    seconds. Default prefix: the scene's path + _wear."""
    return await _call(lambda: platform().wear(scene, out, voxel), _project_lock)


@server.tool()
async def bake_wetness(scene: str, out: str | None = None) -> dict[str, Any]:
    """Solves where rain water stands on a scene's level floors, so puddles sit in real low spots. Each
    AaaWetnessMap node (addons/aaa_water) names one floor area and its settlement, fall and rainfall; rain comes in
    where the sky shows, runs downhill, fills the depressions and spills over open edges. Writes
    <out>_<node name>.png per node (RGBA8: fine and coarse water clearance, soak, silt), its .import and one
    <out>.json with the puddle statistics. Headless, seconds. Default prefix: the scene's path + _wetness."""
    return await _call(lambda: platform().wetness(scene, out))


@server.tool()
async def import_splats(
    ply: str,
    out: str | None = None,
    min_opacity: float = 0.005,
    source: str = "",
    author: str = "",
    licence: str = "",
) -> dict[str, Any]:
    """Converts a standard 3DGS binary little-endian .ply file to a compact Godot-space .splat (ASP1) binary for
    AaaSplatCloud: validates fields and finiteness, rotates positions, quaternions and spherical harmonics (degrees
    0..3) from 3DGS (+Y down, +Z forward) to Godot (+Y up, -Z forward), drops splats under min_opacity, writes
    3-sigma bounds and embeds source/author/licence metadata. Default out: artifacts/splats/<name>.splat."""
    return await _call(lambda: platform().splats(ply, out, min_opacity, source, author, licence))


@server.tool()
async def generate_lipsync(
    audio: str,
    out: str | None = None,
    text: str = "",
    fps: int = 60,
) -> dict[str, Any]:
    """Analyzes a WAV file into coarticulated 12-viseme curves (.visemes.json) for AaaLipSync: acoustic formant and
    band classification from audio alone, or English G2P + DTW forced alignment when text is given, with full
    bilabial closure (p, b, m) and a biomechanical jaw speed limit. Default: artifacts/lipsync/<name>.visemes.json."""
    return await _call(lambda: platform().lipsync(audio, out, text, fps))


@server.tool()
async def bake_impostor(
    model: str, out: str | None = None, frames: int = 12, frame_size: int = 256, shade_density: float = 0.0
) -> dict[str, Any]:
    """Bakes an octahedral impostor of a model (res:// scene or mesh): frames x frames views over the upper
    hemisphere into an albedo and a normal atlas, and a scene (<out>.tscn) that draws the model as one quad with
    the aaa_render addon's impostor shader, shadows included. For trees and props seen only far off, or as the
    far level of detail. shade_density: for a tree, how fast light dies behind the first leaves of its crown
    (4 to 7, matched to the model by eye or measure). Needs a renderer. Default prefix: res://impostors/<model name>."""
    return await _call(lambda: platform().impostor(model, out, frames, frame_size, shade_density), _project_lock)


@server.tool()
async def reduce_foliage(
    source: str,
    out: str,
    alpha: str | None = None,
    only: str = "",
    leaf_triangles: int = 80_000,
    wood_triangles: int = 30_000,
    seed: int = 0,
) -> dict[str, Any]:
    """Makes a light .glb from a heavy scanned plant (millions of triangles): a seeded share of the leaves as small
    curved cards scaled up to hold the crown's cover, decimated wood, origin at the foot of the trunk. alpha is the
    leaves' alpha map when the source's colour has none; only picks one plant of a set by name. Same seed, same model.
    Place the result with AaaTreeStand. Needs Blender."""
    return await _call(
        lambda: platform().foliage_reduce(source, out, alpha, only, leaf_triangles, wood_triangles, seed)
    )


@server.tool()
async def make_stained_glass(
    seed: int = 0, out: str | None = None, width: int = 512, height: int = 1024
) -> dict[str, Any]:
    """Draws a leaded stained-glass window (irises on opalescent glass, mirrored, lead lines) as an RGBA PNG whose
    alpha is opacity, for AaaStainedGlass: it colours the glass, the bake's light through it and the sunlight
    patch on the floor. Same seed, same image. Default path: artifacts/decals/stained_glass_<seed>.png."""
    return await _call(lambda: platform().stained_glass(seed, out, (width, height)))


@server.tool()
async def import_ies(
    source: str,
    kind: Literal["spot", "omni"] = "spot",
    out: str | None = None,
    spot_angle: float | None = None,
    size: int = 256,
) -> dict[str, Any]:
    """Imports an IESNA LM-63 photometric profile (Types A, B, C) (.ies) into an sRGB-encoded projector PNG for Godot's
    SpotLight3D (square perspective cone) or OmniLight3D (2:1 equirectangular panorama) and a JSON sidecar with
    peak_candela, total_lumens, beam_angle_deg, field_angle_deg and spot_angle_deg for AaaIesLight. Default path:
    artifacts/ies/<name>_<kind>.png."""
    return await _call(lambda: platform().ies(source, kind, out, spot_angle, size))


@server.tool()
async def measure_ghost_trail(
    speed: float = 8.0, modes: list[str] | None = None, alpha: bool = False, out: str | None = None
) -> dict[str, Any]:
    """GHOST in pixels: a thin bar slides over a striped board at speed pixels a frame, once per anti-aliasing mode
    (off, taa, fxaa, smaa; default all); trail_px is how far behind the bar its last moving frame differs from the
    same pose once history settled. alpha makes the bar transparent (no motion vectors). Needs a renderer."""
    return await _call(lambda: platform().ghost_trail(speed, modes, alpha, out), _project_lock)


@server.tool()
async def measure_motion_blur(
    cases: list[str] | None = None,
    modes: list[str] | None = None,
    speed: float = 32.0,
    shutter: float = 180.0,
    samples: int | None = None,
    out: str | None = None,
) -> dict[str, Any]:
    """AaaMotionBlur against the true exposure (32 poses averaged over the open shutter): cases object, cross, pan,
    foreground, still and cut, modes off, msaa, taa and fsr2 (default all), at speed pixels a frame. error_ratio
    below 1 means the blur is closer to the truth than the sharp frame; ghost is pixels past the true smear's end
    (2 or less is the bar); max_change must be 0 where nothing moves. Needs a renderer."""
    return await _call(lambda: platform().motion_blur(cases, modes, speed, shutter, samples, out), _project_lock)


@server.tool()
async def body_bench(
    bodies: list[str],
    counts: list[int] | None = None,
    seconds: float = 4.0,
    width: int = 1920,
    height: int = 1080,
    jumps: bool = True,
    out: str | None = None,
) -> dict[str, Any]:
    """Crowds of build_body.py people (folders) walking at 1.6 m and beyond: frame, GPU and CPU times, triangles and
    video memory with the full body, the finest level, each its own level by size on the screen, and with the joint
    helpers on for everybody; and the SSIM lost at each change of level. software is true when no real GPU drew it:
    then its times mean nothing. Needs a renderer."""
    return await _call(
        lambda: platform().body_bench(bodies, counts, seconds, (width, height), jumps, out), _project_lock
    )


@server.tool()
async def measure_lod_pop(model: str, threshold: float = 1.0, out: str | None = None) -> dict[str, Any]:
    """POP at a mesh's automatic LOD switches: the camera dollies away from the model at the LOD threshold (pixels,
    Godot's default 1) and again with LODs off; switches are where the triangle count changes, and switch_drop is
    the SSIM a switch loses against the same frames at full detail. Needs a renderer."""
    return await _call(lambda: platform().lod_pop(model, threshold, out), _project_lock)


@server.tool()
async def lod_gate(paths: list[str], max_drop: float = 0.02, threshold: float = 1.0) -> dict[str, Any]:
    """The LOD gate: measure_lod_pop for every model under paths (res:// folders or models) imported with automatic
    LODs; ok is false when any model's worst switch_drop is over max_drop (0.02) or its run failed. Worst first.
    Needs a renderer; about 7 s a model once warm (62 pool models: 7 min 20 s on an RTX 3080)."""
    return await _call(lambda: platform().lod_gate(paths, max_drop, threshold), _project_lock)


@server.tool()
async def measure_world_stream(
    manifest: str | None = None,
    speed: float = 60.0,
    distance: float = 3000.0,
    laps: int = 2,
    view: float = 512.0,
    load_radius: float | None = None,
    unload_radius: float | None = None,
    budget_ms: float = 2.0,
    origin_threshold: float = 2048.0,
    shift_every: float = 2.5,
    naive: bool = False,
    rendered: bool = False,
    out: str | None = None,
) -> dict[str, Any]:
    """A camera flown through a streamed world (addons/aaa_world) at speed m/s, laps of distance metres: worst and p99
    frame time, the streamer's share against budget_ms, tiles, memory, pop_in_m (how near a tile appeared; must be
    beyond view), thrash and shift_frames: the frames in which the floating origin moved, one every shift_every seconds
    by origin_threshold metres. manifest is a tile manifest; without one a synthetic city is made. naive is the control
    without a budget. passed gives each gate. Headless unless rendered."""
    flight = Flight(
        speed=speed,
        distance=distance,
        laps=laps,
        view=view,
        load_radius=load_radius,
        unload_radius=unload_radius,
        budget_ms=budget_ms,
        origin_threshold=origin_threshold,
        shift_every=shift_every,
        naive=naive,
    )
    return await _call(lambda: platform().world_stream(flight, manifest, rendered=rendered, out=out), _project_lock)


@server.tool()
async def measure_physics_bench(
    scenes: list[str] | None = None,
    counts: list[int] | None = None,
    seed: int = physics_bench.DEFAULT_SEED,
    warmup_steps: int = physics_bench.DEFAULT_WARMUP_STEPS,
    steps: int = physics_bench.DEFAULT_STEPS,
    limit_ms: float = physics_bench.DEFAULT_LIMIT_MS,
    limit_bodies: int = physics_bench.DEFAULT_LIMIT_BODIES,
    rendered: bool = False,
    record_fps: int | None = None,
    keep_frames: bool = False,
    out: str | None = None,
) -> dict[str, Any]:
    """Benchmarks 60 Hz 3D physics (G13, addons/aaa_harness/physics_bench.gd) across falling_boxes, stacked_wall,
    ragdolls, characters and ray_casts. Reports median/p95/max step_ms, active body counts, memory_bytes, setup
    load_ms, engine, physics_engine, processor, thread_count, a Markdown table and limit_check against the
    5,000-body 4 ms/step bar (reporting the truth, pass or fail). Headless unless rendered or record_fps is set;
    record_fps captures clip.mp4 and sheet.png of the speed-colored MultiMesh debug view."""
    return await _call(
        lambda: platform().physics_bench(
            scenes=scenes,
            counts=counts,
            seed=seed,
            warmup_steps=warmup_steps,
            steps=steps,
            limit_ms=limit_ms,
            limit_bodies=limit_bodies,
            rendered=rendered,
            record_fps=record_fps,
            keep_frames=keep_frames,
            out=out,
        ),
        _project_lock,
    )


@server.tool()
async def audit_animation(
    target: str,
    sample_fps: float = 60.0,
    ground_y: float = 0.0,
    foot_sole_offset: float = 0.0,
    plant_height_cm: float = 2.0,
    max_slide_cm: float = 1.5,
    max_penetration_cm: float = 0.5,
    max_loop_pos_cm: float = 1.0,
    max_loop_deg: float = 2.0,
    pop_pos_cm: float = 4.0,
    pop_deg: float = 15.0,
    stride_velocity: list[float] | None = None,
    foot_bones: list[str] | None = None,
    joint_limits: dict[str, dict[str, Any]] | None = None,
    use_default_limits: bool = True,
    allow_root_motion_xz: bool = True,
    plot: bool = True,
    out: str | None = None,
) -> dict[str, Any]:
    """Audits every Skeleton3D animation clip in a res:// scene/model or folder (addons/aaa_motion/anim_audit.gd):
    reports planted foot slide, feet through the ground, loops that do not close, joints past limits, pops and
    non-finite keyframes, and writes foot height/speed PNG plots. Headless."""
    sv: tuple[float, float, float]
    if stride_velocity is None:
        sv = (0.0, 0.0, 0.0)
    elif len(stride_velocity) != 3:
        raise ToolError(json.dumps(AaaError("bad_request", "stride_velocity must be [vx, vy, vz] in m/s.").to_dict()))
    else:
        sv = (stride_velocity[0], stride_velocity[1], stride_velocity[2])
    cfg = AuditConfig(
        sample_fps=sample_fps,
        ground_y=ground_y,
        foot_sole_offset=foot_sole_offset,
        plant_height_m=plant_height_cm / 100.0,
        max_foot_slide_m=max_slide_cm / 100.0,
        max_penetration_m=max_penetration_cm / 100.0,
        max_loop_pos_m=max_loop_pos_cm / 100.0,
        max_loop_rot_deg=max_loop_deg,
        allow_root_motion_xz=allow_root_motion_xz,
        max_pop_pos_m=pop_pos_cm / 100.0,
        max_pop_rot_deg=pop_deg,
        stride_velocity=sv,
        foot_bones=tuple(foot_bones or ()),
        joint_limits=joint_limits or {},
        use_default_limits=use_default_limits,
        include_traces=plot,
    )
    return await _call(lambda: platform().anim_audit(target, cfg, out=out, plot=plot), _project_lock)


@server.tool()
async def measure_sky_day(
    date: str = SKY_DAY, day_seconds: float = 3600.0, frames: int = 160, cover: float = 0.35, out: str | None = None
) -> dict[str, Any]:
    """POP of the physical sky (addons/aaa_sky) over a whole day that lasts day_seconds, filmed at 30 fps round sunrise,
    noon, sunset, moonrise, moonset and the switches of the lamp between sun and moon; the budget is 0.02. step is
    the largest jump of the picture's mean (levels of 255). Needs a renderer."""
    return await _call(lambda: platform().sky_day(date, day_seconds, frames, cover, out), _project_lock)


@server.tool()
async def measure_impostor_swap(model: str, impostor: str, fade: str = "off", out: str | None = None) -> dict[str, Any]:
    """POP where a model hands over to its impostor (visibility ranges): the camera dollies through the swap
    distance and each frame pair is scored with SSIM; POP is the worst pair's drop below the median, swap_window
    the frames where Godot swaps (fade "off") or crossfades (fade "self"). Needs a renderer."""
    return await _call(lambda: platform().impostor_swap(model, impostor, fade, out), _project_lock)


@server.tool()
async def make_stain_texture(
    seed: int = 0, out: str | None = None, width: int = 512, height: int = 768, streaks: float = 0.5
) -> dict[str, Any]:
    """Draws a water stain from a leak (damp patch, darker nested tide lines, runs below it) as an RGBA PNG for a
    wall Decal, leak at the top; AaaDecalScatter places such decals. Default path: artifacts/decals/stain_<seed>.png."""
    return await _call(lambda: platform().stain(seed, out, (width, height), streaks))


@server.tool()
async def make_poster_texture(
    lines: list[str],
    style: str = "paper",
    seed: int = 0,
    out: str | None = None,
    width: int = 512,
    height: int = 724,
    age: float = 0.5,
) -> dict[str, Any]:
    """Draws an old notice as an RGBA PNG for a wall Decal: lines[0] is the title, the rest the body. style "paper"
    (title band, sun fading, creases, damp tide mark, a torn corner) or "sign" (enamelled steel, chips, rust runs);
    age 0..1. Same seed, same picture. Default path: artifacts/decals/poster_<seed>.png."""
    return await _call(lambda: platform().poster(lines, style, seed, out, (width, height), age))


@server.tool()
async def make_crack_texture(
    seed: int = 0, out: str | None = None, size: int = 512, branches: int = 3
) -> dict[str, Any]:
    """Draws a branching plaster or concrete crack as an RGBA PNG for a Decal (any rotation fits); AaaDecalScatter
    places such decals. Default path: artifacts/decals/crack_<seed>.png."""
    return await _call(lambda: platform().crack(seed, out, size, branches))


@server.tool()
async def render_lighting_reference(
    scene: str,
    view: str,
    width: int = 640,
    height: int = 360,
    samples: int = 64,
    out: str | None = None,
    rows: int = 6,
    cols: int = 8,
    bake: str = "scene",
    keep_glass: bool = False,
) -> dict[str, Any]:
    """Measures the game's lighting against ground truth for one view. Exports the scene's geometry, sun and sky,
    path-traces it in Blender Cycles with every surface the same grey clay, renders the game's own clay frame of
    the same view (the aaa_render addon's clay override) and compares them cell by cell in stops after matching
    their median brightness: positive cells are too bright in the game, negative too dark. worst lists the
    largest gaps; side_by_side and heatmap are PNGs to look at. Needs Blender and a display; takes a few
    minutes (most of it the game run). bake: the clay variant's lightmap is baked first (scene = its
    LightmapGI's settings, or low, medium, high, ultra), so its bounce light is clay's; none uses the scene's own
    real-albedo lightmap instead (quicker, not like for like). keep_glass keeps stained glass (AaaStainedGlass) and
    the coloured light through it in both frames; without it that glass is clear."""
    return await _call(
        lambda: platform().reference(scene, view, (width, height), samples, out, (rows, cols), bake, keep_glass),
        _project_lock,
    )


@server.tool()
async def measure_loudness(
    path: str, target: float = -24.0, tolerance: float = 2.0, peak_ceiling: float = -1.0
) -> dict[str, Any]:
    """Loudness of a mix (ITU-R BS.1770): integrated LUFS, the loudest 3 s window and the sample peak of a WAV
    or any file ffmpeg decodes, such as a recording's clip.mp4. ok is false when the mix is silent, outside
    target +- tolerance LUFS, or peaks over peak_ceiling dBFS. Defaults are the console/PC game reference
    (-24 LUFS +- 2, peaks at or under -1 dBFS); mobile games use about -18. Recorded playtests report this
    already under recording.loudness."""
    return await _call(lambda: platform().loudness(path, target, tolerance, peak_ceiling))


@server.tool()
async def validate_assets(folders: list[str] | None = None, max_texture: int = 4096) -> dict[str, Any]:
    """Checks the project (or the given res:// folders) for references to files that do not exist, scenes,
    resources and scripts that fail to load (parse errors included), textures with a side over max_texture,
    VRAM-compressed textures whose sides are not multiples of 4, and .import files whose source is gone. ok is
    false when any issue has severity error; warnings are reported but pass. Read-only."""
    return await _call(lambda: platform().validate(folders, max_texture), _project_lock)


@server.tool()
async def ui_audit(
    scene: str,
    out: str | None = None,
    expansion: float = 0.4,
    rendered: bool = False,
) -> dict[str, Any]:
    """Audits a UI scene (res:// path) for gamepad navigation and localization/accessibility faults (G22, G23):
    walks focus with D-pad events to find unreachable controls and focus traps, checks popup close focus
    restoration, checks AccessKit screen-reader names, swaps in accented expanded pseudo-localized text to detect
    clipped labels, and writes ui_audit.json plus a focus_map.png proof image with faults marked. ok is false
    when any fault is found."""
    return await _call(lambda: platform().ui_audit(scene, out, expansion, rendered), _project_lock)


@server.tool()
async def audit_assets(
    folders: list[str] | None = None,
    max_texture: int = 4096,
    max_materials: int = 8,
    max_texels_per_meter: float = 2048.0,
    use_cache: bool = True,
    strict: bool = False,
) -> dict[str, Any]:
    """Audits the project (or the given res:// folders) for wasted disk space, VRAM and frame time without
    starting Godot (cached by mtime+size): unused assets (with computed-path matches listed separately as
    unsure, never unused), duplicate files, textures larger than they can show, missing mipmaps or VRAM
    compression, meshes without LODs, too many materials per model/node, and scripts with empty _process or
    _physics_process callbacks. Each finding carries its size in bytes, savings and fix."""
    return await _call(
        lambda: platform().audit(
            folders,
            max_texture=max_texture,
            max_materials=max_materials,
            max_texels_per_meter=max_texels_per_meter,
            use_cache=use_cache,
            strict=strict,
        ),
        _project_lock,
    )


# --- scripted runs ---------------------------------------------------------------------------------------------


@server.tool()
async def playtest(
    shots: bool = True,
    route: str | None = "",
    perf_seconds: float | None = None,
    smoke_seconds: float | None = None,
    quality: str = "medium",
    width: int = 1280,
    height: int = 720,
    overrides: list[str] | None = None,
    headless: bool = False,
    scene: str | None = None,
    spot: str | None = None,
    record_fps: int | None = None,
    camera_path: str | None = None,
    camera_preroll: int | None = None,
    camera_samples: int = 1,
    camera_shutter: float = 180.0,
    camera_fstop: float | None = None,
) -> dict[str, Any]:
    """Runs the game once with the harness: fixed-view shots, a route walked with real input (route=null
    skips it, "" walks the first), frame times, a smoke soak. scene: a res:// scene instead of the main one.
    spot: "x,y,z,yaw[,pitch]" starts the player there (the spot a bug report carries).
    record_fps (e.g. 15): records the run at that fixed rate; result.recording has clip.mp4 (with audio) and
    sheet.png, eight timed frames in one image to open with view_image. Not with headless or perf_seconds.
    camera_path: plays that camera path or sequence of paths ("" the first) after the shots; every frame's shot,
    pose, fov and focus are in camera_path.json,
    and with record_fps the clip is the fly-through. camera_samples (1 to 64, with record_fps) draws that many frames
    per clip frame and averages those inside the shutter (camera_shutter degrees) into true motion blur: slow, for final
    footage; camera_fstop also draws each from its own point
    on the lens (true depth of field; needs focus keys). camera_preroll (0 to 600 frames) makes it a trailer: each
    shot's first pose is drawn that many frames before the shot starts (exposure, fog and reflections settle), and
    the clip and sheet hold the path's own frames only.
    Returns status pass/fail, each step, the error log and the artifacts directory (shots/*.png: open them
    with view_image)."""
    return await _call(
        lambda: platform().playtest(
            shots=shots,
            route=route,
            perf_seconds=perf_seconds,
            smoke_seconds=smoke_seconds,
            quality=quality,
            resolution=(width, height),
            overrides=overrides,
            headless=headless,
            scene=scene,
            spot=spot,
            record_fps=record_fps,
            camera_path=camera_path,
            camera_preroll=camera_preroll,
            camera_samples=camera_samples,
            camera_shutter=camera_shutter,
            camera_fstop=camera_fstop,
        ),
        _project_lock,
    )


@server.tool()
async def explore(
    scene: str | None = None,
    minutes: float = 10.0,
    seed: int = 0,
    cell_size: float = 1.5,
    fall_depth: float = 6.0,
    stop_when_explored: bool = False,
    headless: bool = True,
    out: str | None = None,
) -> dict[str, Any]:
    """Runs the exploratory QA bot (addons/aaa_harness/explorer.gd) on a scene for up to `minutes` of game time
    using real inputs, going where it has not been and reporting falls out of the world, stuck spots, floor holes
    and errors, each with a reproducible `--spot`, plus a coverage map PNG with the faults marked."""
    return await _call(
        lambda: platform().explore(
            scene,
            minutes=minutes,
            seed=seed,
            cell_size=cell_size,
            fall_depth=fall_depth,
            stop_when_explored=stop_when_explored,
            headless=headless,
            out=out,
        ),
        _project_lock,
    )


@server.tool()
async def baseline_check(
    run_id: str | None = None,
    threshold: float | None = None,
    metric: str = "ssim",
    quality: str = "medium",
    width: int = 1280,
    height: int = 720,
    scene: str | None = None,
) -> dict[str, Any]:
    """Compares a finished run's shots (or, without run_id, a new shots-only run) with the approved baselines of
    its scene and profile (renderer, GPU, quality, resolution). Each view: pass, fail, review or new, judged on
    metric (ssim, default threshold 0.97; dinov2, 0.99; flip, 0.05 and lpips, 0.013: lower is better). Look at the
    side-by-sides with view_image before approving anything."""
    return await _call(
        lambda: platform().baseline_check(
            run_id, threshold=threshold, metric=metric, quality=quality, resolution=(width, height), scene=scene
        ),
        _project_lock,
    )


@server.tool()
async def baseline_approve(run_id: str, views: list[str] | None = None, note: str = "") -> dict[str, Any]:
    """Makes a finished run's shots (all, or `views`) the approved baselines. Only after looking at them; say
    what was checked in `note`. Refuses a run that logged errors."""
    return await _call(lambda: platform().baseline_approve(run_id, views, note), _project_lock)


@server.tool()
async def baseline_list() -> dict[str, Any]:
    """The approved baselines: scene, profile, view, the run and revision they came from, the note."""
    return await _call(lambda: platform().baseline_list())


@server.tool()
async def perf_gate(
    runs: list[str] | None = None,
    budget: str | None = None,
    against: list[str] | None = None,
    use_baseline: bool = True,
    repeats: int = 7,
    seconds: float = 10.0,
    route: str | None = None,
    quality: str = "medium",
    width: int = 1280,
    height: int = 720,
    scene: str | None = None,
    headless: bool = False,
) -> dict[str, Any]:
    """Holds finished perf runs of one setup (or, without `runs`, `repeats` new ones) to the scene's budget file and
    its approved baseline (or the runs in `against`, e.g. from before a change). status: pass, fail or cannot_tell
    (too few or too noisy runs: never a pass). `report` is the text, one line per limit; view chart.png too. On a
    software renderer GPU limits stay not_checked. Refuses to mix hardware, resolution, quality or engine builds."""
    return await _call(
        lambda: platform().perf_gate(
            runs,
            budget=budget,
            against=against,
            use_baseline=use_baseline,
            repeats=repeats,
            seconds=seconds,
            route=route,
            quality=quality,
            resolution=(width, height),
            scene=scene,
            headless=headless,
        ),
        _project_lock,
    )


@server.tool()
async def perf_approve(runs: list[str], note: str = "") -> dict[str, Any]:
    """Makes finished perf runs (5 or more of one setup, 10 is better) the performance baseline of their scene and
    profile. Only when their speed is accepted; say why in `note`."""
    return await _call(lambda: platform().perf_approve(runs, note), _project_lock)


@server.tool()
async def compare_images(
    reference: str,
    candidate: str,
    mode: str = "pixel",
    mask: str | None = None,
    align: bool = False,
    threshold: float | None = None,
    out: str | None = None,
) -> dict[str, Any]:
    """Compares a render with a reference. pixel: same viewpoint (SSIM, PSNR, worst tiles, heat map).
    look: a photo vs a render of the same place (brightness, contrast, saturation, warmth, detail gaps,
    ranked, with what to work on next)."""
    return await _call(lambda: platform().compare(reference, candidate, out, mode, mask, align, threshold))


@server.tool()
async def view_image(path: str, max_width: int = 1280) -> Image:
    """Returns an image file (a shot, heat map or side-by-side) so you can look at it."""

    def read() -> bytes:
        from io import BytesIO

        from PIL import Image as PilImage

        file = platform().readable(path)
        if not file.is_file():
            raise AaaError("no_image", f"No image at {file}.")
        with PilImage.open(file) as opened:
            picture = opened.convert("RGB")
        if picture.width > max_width:
            picture = picture.resize((max_width, round(picture.height * max_width / picture.width)))
        buffer = BytesIO()
        picture.save(buffer, "PNG")
        return buffer.getvalue()

    return Image(data=await _call(read), format="png")


# --- live runs -------------------------------------------------------------------------------------------------


@server.tool()
async def run_start(
    quality: str = "medium",
    width: int = 1280,
    height: int = 720,
    headless: bool = False,
    overrides: list[str] | None = None,
    scene: str | None = None,
    spot: str | None = None,
) -> dict[str, Any]:
    """Starts the game and keeps it running for run_* tools. Returns run_id. Stop it with run_stop.
    scene: a res:// scene instead of the main one. spot: "x,y,z,yaw[,pitch]" starts the player there."""
    return await _call(
        lambda: platform().runs.start(
            quality=quality,
            resolution=(width, height),
            headless=headless,
            overrides=overrides,
            scene=scene,
            spot=spot,
        )
    )


@server.tool()
async def run_list() -> list[dict[str, Any]]:
    """The live runs this server started."""
    return await _call(lambda: platform().runs.list())


@server.tool()
async def run_request(run_id: str, request: dict[str, Any], timeout_seconds: float | None = None) -> dict[str, Any]:
    """Sends any control request to a live run, e.g. {"op": "views"}, {"op": "perf", "seconds": 5},
    {"op": "tree", "node": ".", "depth": 2}, {"op": "get", "node": "Lighting/Sun", "property": "light_energy"},
    {"op": "reset"}, {"op": "log"} (docs/COMMANDS.md lists them all)."""
    return await _call(lambda: platform().runs.request(run_id, request, timeout_seconds), _run_lock(run_id))


@server.tool()
async def run_state(run_id: str) -> dict[str, Any]:
    """The game's state: player position and facing, scene state from aaa_state nodes, errors so far."""
    return await _call(lambda: platform().runs.request(run_id, {"op": "state"}), _run_lock(run_id))


@server.tool()
async def run_capture(run_id: str, view: str = "", name: str = "") -> Image:
    """Renders and returns a frame: from the named fixed view, or (empty) from the player's camera. The PNG
    and a JSON of the camera are kept in the run's artifacts."""

    def capture() -> bytes:
        manager = platform().runs
        shot = manager.request(run_id, {"op": "capture", "view": view, "path": f"live/{name or 'capture'}.png"})
        return Path(shot["path"]).read_bytes()

    return Image(data=await _call(capture, _run_lock(run_id)), format="png")


@server.tool()
async def run_input(run_id: str, action: str, seconds: float = 0.1) -> dict[str, Any]:
    """Holds an input action (move_forward, interact, jump, flashlight, ...) for `seconds`, like a key press."""
    return await _call(
        lambda: platform().runs.request(run_id, {"op": "input", "action": action, "seconds": seconds}),
        _run_lock(run_id),
    )


@server.tool()
async def run_device_input(
    run_id: str,
    device: Literal["key", "pad_button", "pad_axis", "mouse_button", "mouse_motion"],
    key: str | None = None,
    button: str | int | None = None,
    axis: str | int | None = None,
    value: float = 1.0,
    seconds: float = 0.1,
    x: float | None = None,
    y: float | None = None,
) -> dict[str, Any]:
    """Presses a real control through the game's bindings, then releases it: device "key" (key "W", "Space",
    "Shift"), "pad_button" (button "a", "start", "dpad_up", ... or an index), "pad_axis" (axis "left_y",
    "right_x", "trigger_left", ... with value -1..1) or "mouse_button" (button "left", "right", "middle",
    "wheel_up", "wheel_down" or an index) or "mouse_motion" (the mouse moved x, y screen pixels, sent once).
    Returns the actions the control triggered: an empty list means nothing is bound to it."""
    request: dict[str, Any] = {"op": "device", "device": device, "value": value, "seconds": seconds}
    request.update(
        {k: v for k, v in (("key", key), ("button", button), ("axis", axis), ("x", x), ("y", y)) if v is not None}
    )
    return await _call(lambda: platform().runs.request(run_id, request), _run_lock(run_id))


@server.tool()
async def run_bindings(run_id: str) -> dict[str, Any]:
    """Every gameplay action with its bindings, plus the actions with no keyboard/mouse binding and with no
    controller binding (what a Steam Deck or console port needs covered)."""
    return await _call(lambda: platform().runs.request(run_id, {"op": "bindings"}), _run_lock(run_id))


@server.tool()
async def run_look(run_id: str, yaw_degrees: float = 0.0, pitch_degrees: float = 0.0) -> dict[str, Any]:
    """Turns the player's view by the given angles (positive yaw turns left, positive pitch looks up)."""
    return await _call(
        lambda: platform().runs.request(
            run_id, {"op": "look", "yaw_degrees": yaw_degrees, "pitch_degrees": pitch_degrees}
        ),
        _run_lock(run_id),
    )


@server.tool()
async def run_place(run_id: str, x: float, y: float, z: float, yaw_degrees: float = 0.0) -> dict[str, Any]:
    """Teleports the player to a position facing yaw_degrees (0 looks down -Z)."""
    return await _call(
        lambda: platform().runs.request(run_id, {"op": "place", "position": [x, y, z], "yaw_degrees": yaw_degrees}),
        _run_lock(run_id),
    )


@server.tool()
async def run_capture_at(
    run_id: str,
    x: float,
    y: float,
    z: float,
    pitch_degrees: float = 0.0,
    yaw_degrees: float = 0.0,
    fov: float = 0.0,
    name: str = "",
) -> Image:
    """Renders and returns a frame from any camera pose without moving the player (a temporary camera with the
    game camera's settings; fov 0 keeps its fov). Yaw 0 looks down -Z. The PNG and camera JSON stay in the run's
    artifacts. For chosen viewpoints, matching a reference photo's view, and seam checks."""

    def capture() -> bytes:
        shot = platform().runs.request(
            run_id,
            {
                "op": "capture_at",
                "position": [x, y, z],
                "rotation_degrees": [pitch_degrees, yaw_degrees, 0.0],
                "fov": fov,
                "path": f"live/{name or 'capture_at'}.png",
            },
        )
        return Path(shot["path"]).read_bytes()

    return Image(data=await _call(capture, _run_lock(run_id)), format="png")


@server.tool()
async def measure_stability(
    run_id: str, view: str = "", frames: int = 30, dolly: float = 0.0, region: list[float] | None = None
) -> dict[str, Any]:
    """Temporal stability of a view in a rendered live run: `frames` consecutive frames, still or moving `dolly`
    metres a frame. Returns TSTAB (mean SSIM of each frame against the next; 1 = no flicker) and POP (the worst
    pair's drop below the median pair: a LOD swap, light switch or hitch), with the worst pair's side by side.
    `region` (left, top, right, bottom, 0 to 1) measures a part of the frame as well."""
    box = tuple(region) if region else None
    return await _call(
        lambda: platform().stability(run_id, view, frames=frames, dolly=dolly, region=box), _run_lock(run_id)
    )


@server.tool()
async def seam_test(
    run_id: str, seam: str | None = None, epsilon: float = 1e-5, threshold: float = 0.98
) -> dict[str, Any]:
    """Crosses each threshold the scene marks (group aaa_seam; or only `seam`) both ways in a rendered live run:
    frames epsilon meters before and after must match (SSIM >= threshold). A failing crossing names its frames,
    side-by-side and heat map; look at them with view_image."""
    return await _call(
        lambda: platform().seam_test(run_id, seam, epsilon=epsilon, threshold=threshold), _run_lock(run_id)
    )


@server.tool()
async def run_events(run_id: str, category: str = "", since: int = 0) -> dict[str, Any]:
    """What game systems logged in a live run (footstep, audio_zone, ...) from index `since`; pass the returned
    `next` as `since` to get only newer ones. Each event has its index, category, physics frame and time."""
    return await _call(
        lambda: platform().runs.request(run_id, {"op": "events", "category": category, "since": since}),
        _run_lock(run_id),
    )


@server.tool()
async def run_fit_camera(
    run_id: str,
    reference: str,
    position: list[float],
    rotation_degrees: list[float],
    fov: float = 75.0,
    budget: int = 60,
    move_position: bool = True,
) -> dict[str, Any]:
    """Finds the camera that sees what a reference photo sees, starting from a rough guess (a photo's GPS and
    compass): searches yaw, pitch, fov and, unless move_position is false, position, rendering at most `budget`
    frames in the live run. Scores structure (edges), not color or lighting. Returns the best camera (use it
    in a survey manifest), its score and the start's (1 = same structure), and a side_by_side to view."""
    camera = {"position": position, "rotation_degrees": rotation_degrees, "fov": fov}
    return await _call(
        lambda: platform().fit_camera(run_id, reference, camera, budget=budget, move_position=move_position),
        _run_lock(run_id),
    )


@server.tool()
async def survey(run_id: str, manifest: str, out: str | None = None) -> dict[str, Any]:
    """Renders every spot of a manifest (id, reference photo, camera) in a rendered live run, compares each with
    its real photo in look mode, and ranks the gaps that repeat: `map_wide` lists what half the spots or more miss
    the same way, the work that improves the whole map. Open SUMMARY.md's side-by-sides with view_image."""
    return await _call(lambda: platform().survey(run_id, manifest, out), _run_lock(run_id))


@server.tool()
async def run_report(run_id: str, note: str, name: str = "") -> dict[str, Any]:
    """Files a bug report from the live run: the note, the player's spot (position and facing), the frame they
    see, game state and error log, and the command that reopens the game at that spot. Kept under the run's
    artifacts in reports/<name>/."""
    return await _call(
        lambda: platform().runs.request(run_id, {"op": "report", "note": note, "name": name}), _run_lock(run_id)
    )


@server.tool()
async def run_set(run_id: str, target: str, name: str, value: str, shader: bool = False) -> dict[str, Any]:
    """Changes a value while the game runs: a node property (target = node path, name = property) or, with
    shader=true, a ShaderMaterial parameter (target = res:// material). value is a Godot literal."""
    request = (
        {"op": "set_shader", "resource": target, "parameter": name, "value": value}
        if shader
        else {"op": "set", "node": target, "property": name, "value": value}
    )
    return await _call(lambda: platform().runs.request(run_id, request), _run_lock(run_id))


@server.tool()
async def run_stop(run_id: str) -> dict[str, Any]:
    """Quits a live run, makes sure its processes are gone, and returns its result. Never waits behind a
    long request on the same run (it takes no run lock): that request then fails as disconnected."""
    return await _call(lambda: platform().runs.stop(run_id))


# --- live edit -------------------------------------------------------------------------------------------------------

Vector = list[float] | None


@server.tool()
async def editor_start(scene: str, headless: bool = False) -> dict[str, Any]:
    """Opens a scene (res:// path) in a Godot editor for the editor_* tools and returns its session id and state.
    One editor per project; stop it with editor_stop. Edits are in the editor's own undo history and reach the scene
    file only with editor_save. A receipt of every action is kept in the session's artifacts."""
    return await _call(lambda: platform().editor.start(scene, headless=headless), _project_lock)


@server.tool()
async def editor_state(session: str, node: str | None = None) -> dict[str, Any]:
    """The open scene: revision, unsaved or not, the nodes selected in the editor, the node types editor_create takes,
    and `node` (a path from the scene root, "." the root) with its children when given."""
    return await _call(lambda: platform().editor.request(session, {"op": "state", "node": node}))


@server.tool()
async def editor_create(
    session: str,
    parent: str,
    type: str,
    name: str,
    position: Vector = None,
    rotation_degrees: Vector = None,
    scale: Vector = None,
    revision: str | None = None,
) -> dict[str, Any]:
    """Creates one 3D node under `parent` as one undoable transaction; returns its state and the transaction id. Pass
    the `revision` you last read to have the edit refused if the scene changed since. If anything but the new node
    changed, the edit is taken back and fails."""
    request = {
        "op": "create",
        "parent": parent,
        "type": type,
        "name": name,
        "position": position,
        "rotation_degrees": rotation_degrees,
        "scale": scale,
        "revision": revision,
    }
    return await _call(lambda: platform().editor.request(session, request))


@server.tool()
async def editor_move(
    session: str,
    node: str,
    position: Vector = None,
    rotation_degrees: Vector = None,
    scale: Vector = None,
    revision: str | None = None,
) -> dict[str, Any]:
    """Moves, turns or scales one 3D node (values relative to its parent) as one undoable transaction; returns its
    state before and after and the transaction id. `revision` and failures as in editor_create."""
    request = {
        "op": "move",
        "node": node,
        "position": position,
        "rotation_degrees": rotation_degrees,
        "scale": scale,
        "revision": revision,
    }
    return await _call(lambda: platform().editor.request(session, request))


@server.tool()
async def editor_undo(session: str, transaction: str | None = None) -> dict[str, Any]:
    """Undoes the newest transaction, through the editor's own undo. Refused when the newest action in the scene is
    someone else's, or not `transaction` when given."""
    return await _call(lambda: platform().editor.request(session, {"op": "undo", "transaction": transaction}))


@server.tool()
async def editor_redo(session: str, transaction: str | None = None) -> dict[str, Any]:
    """Redoes the transaction undone last, on the same terms as editor_undo."""
    return await _call(lambda: platform().editor.request(session, {"op": "redo", "transaction": transaction}))


@server.tool()
async def editor_save(session: str) -> dict[str, Any]:
    """Saves the open scene to its file, with everything unsaved in it, a person's edits included."""
    return await _call(lambda: platform().editor.request(session, {"op": "save"}), _project_lock)


@server.tool()
async def editor_replay(receipt: str, scene: str | None = None, headless: bool = False) -> dict[str, Any]:
    """Runs a session's receipt.json again in a new editor and compares each outcome and scene revision with it. The
    scene must be as it was when that session began; it is never saved."""
    return await _call(lambda: platform().live_edit_replay(receipt, scene=scene, headless=headless), _project_lock)


@server.tool()
async def editor_stop(session: str, discard: bool = False) -> dict[str, Any]:
    """Closes the editor. Refused while there are unsaved edits, unless discard is true."""
    return await _call(lambda: platform().editor.stop(session, discard=discard))


def _terminated(signum: int, _frame: object) -> None:
    """A client that quits closes stdin, waits about 2 s and terminates the server, which may still be waiting for a
    playtest or a bake: end every game it started, at once (a polite stop takes longer than the client waits)."""
    process.stop_running()
    if _platform is not None:
        _platform.runs.kill_all()
        _platform.editor.kill_all()
    os._exit(128 + signum)


def main() -> None:
    for signum in (signal.SIGTERM, signal.SIGINT):
        signal.signal(signum, _terminated)
    server.run("stdio")


if __name__ == "__main__":
    main()
