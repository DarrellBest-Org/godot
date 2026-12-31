"""``aaa``: the platform's command line. Every command prints one JSON object on stdout and exits 0 on
success, 1 when the operation ran and failed (a failed test, a failed bake), 2 for bad usage or a missing tool, 3 when
a performance gate cannot tell (too few or too noisy runs, no baseline).

Examples::

    aaa doctor
    aaa kit export blender/pool_kit.py game/kit/pool --seed 7
    aaa import
    aaa build res://slices/pool/build_pool.gd
    aaa scene edit res://slices/pool/pool.tscn ops.json
    aaa bake res://slices/pool/pool.tscn --quality low --texel-scale 0.25
    aaa export linux                  # packaged build into artifacts/exports/, then smoked
    aaa playtest --route --perf 20 --smoke 10
    aaa playtest --route --no-shots --record 15   # clip.mp4 + sheet.png of the walk
    aaa playtest --scene res://slices/pool/pool.tscn --spot=-11.2,0.05,-1,-90
    aaa seams --resolution 1280x720
    aaa fit-camera photo.jpg guess.json      # the game camera that sees what the photo sees
    aaa survey spots.json         # game renders vs real photos, gaps ranked across all spots
    aaa baseline check            # new shots-only run vs the approved frames
    aaa baseline approve RUN_ID --note "looked at all six"
    aaa perf-gate --scene res://slices/pool/pool.tscn --perf 10    # new runs vs the budget and the baseline
    aaa perf-gate RUN RUN RUN RUN RUN --against OLD OLD OLD OLD OLD
    aaa session requests.json
    aaa compare before.png after.png --mode pixel --threshold 0.95
"""

from __future__ import annotations

import argparse
import json
import signal
import sys
import threading
from collections.abc import Callable, Sequence
from pathlib import Path
from typing import Any

from aaa_platform import __version__, decal_gate, physics_bench, process
from aaa_platform.anim_audit import AuditConfig
from aaa_platform.errors import AaaError
from aaa_platform.service import (
    DOF_CASES,
    DOF_MODES,
    MOTION_BLUR_CASES,
    MOTION_BLUR_MODES,
    SKY_DAY,
    Platform,
    check_stability_args,
)
from aaa_platform.world import Flight

USAGE_CODES = {
    "godot_not_found",
    "blender_not_found",
    "cannot_start",
    "project_not_found",
    "bad_path",
    "bad_mode",
    "bad_quality",
    "bad_spot",
    "bad_epsilon",
    "no_seam",
    "bad_run",
    "no_run",
    "bad_manifest",
    "bad_texel_scale",
    "bad_request",
    "bad_licence",
    "size_mismatch",
    "missing_extra",
    "no_display",
    "bad_json",
    "no_scene",
    "bad_scene",
    "bad_budget",
    "unknown_pass",
    "perf_mismatch",
    "no_perf",
    "no_budget",
    "too_few_runs",
    "bad_key",
    "bad_report_id",
    "no_report",
    "bad_symbols",
}


def _resolution(text: str) -> tuple[int, int]:
    try:
        width, height = (int(part) for part in text.lower().split("x"))
    except ValueError:
        raise argparse.ArgumentTypeError(f"expected WIDTHxHEIGHT, got {text!r}") from None
    if width < 16 or height < 16:
        raise argparse.ArgumentTypeError("resolution too small")
    return width, height


def _region(text: str) -> tuple[float, ...]:
    try:
        return tuple(float(part) for part in text.split(","))
    except ValueError:
        raise argparse.ArgumentTypeError(f"expected LEFT,TOP,RIGHT,BOTTOM (0 to 1), got {text!r}") from None


def _json_file(text: str) -> Any:
    try:
        return json.loads(Path(text).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise AaaError("bad_json", f"Cannot read JSON from {text}: {error}.") from None


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="aaa", description="Agent-driven tools for the Godot AAA platform.")
    parser.add_argument("--version", action="version", version=f"aaa-platform {__version__}")
    commands = parser.add_subparsers(dest="command", required=True)

    commands.add_parser("doctor", help="check the tools, the project and the display")

    kit = commands.add_parser("kit", help="Blender asset scripts").add_subparsers(dest="kit_command", required=True)
    export = kit.add_parser("export", help="run a kit script: modules to .glb files")
    export.add_argument("script")
    export.add_argument("out")
    export.add_argument("--seed", type=int)
    export.add_argument("--blend", help="also save the editable .blend here")
    script = kit.add_parser("run", help="run any Blender script, with arguments after --")
    script.add_argument("script")
    script.add_argument("args", nargs=argparse.REMAINDER)

    commands.add_parser("import", help="import new and changed assets into the Godot project")

    build = commands.add_parser("build", help="run a headless SceneTree script (e.g. a scene builder)")
    build.add_argument("script", help="res:// path")
    build.add_argument("args", nargs=argparse.REMAINDER)

    scene = commands.add_parser("scene", help="headless scene editing").add_subparsers(
        dest="scene_command", required=True
    )
    edit = scene.add_parser("edit", help="apply a JSON list of ops; all succeed and save, or nothing saves")
    edit.add_argument("scene", help="res:// path")
    edit.add_argument("ops", help="JSON file: a list of ops (docs/COMMANDS.md)")
    edit.add_argument("--dry-run", action="store_true", help="apply but do not save")
    edit.add_argument("--create", action="store_true", help="start a new scene")
    edit.add_argument("--root-type", default="Node3D")
    edit.add_argument("--save-as")
    tree = scene.add_parser("tree", help="print a scene's node tree")
    tree.add_argument("scene")
    tree.add_argument("--depth", type=int, default=3)
    sdiff = scene.add_parser("diff", help="human-readable semantic diff of two .tscn files (no Godot needed)")
    sdiff.add_argument("a", help="before .tscn (res:// or file path)")
    sdiff.add_argument("b", help="after .tscn (res:// or file path)")
    smerge = scene.add_parser("merge", help="three-way semantic merge of .tscn files (no Godot needed)")
    smerge.add_argument("base", help="common ancestor .tscn")
    smerge.add_argument("ours", help="our .tscn")
    smerge.add_argument("theirs", help="their .tscn")
    smerge.add_argument("--out", help="write the merged .tscn here when there are no conflicts")

    bake = commands.add_parser("bake", help="bake a scene's LightmapGI in the editor (needs a GPU or xvfb)")
    bake.add_argument("scene")
    bake.add_argument("--quality", choices=("low", "medium", "high", "ultra"))
    bake.add_argument("--texel-scale", type=float)

    blk = commands.add_parser("blockout", help="editor level blockout tools").add_subparsers(
        dest="blockout_command", required=True
    )
    blk_bake = blk.add_parser(
        "bake",
        help="merge AaaBlockout nodes in a scene into one static mesh with collision, lightmap UVs and level metres",
    )
    blk_bake.add_argument("scene", help="res:// scene containing AaaBlockout node(s)")
    blk_bake.add_argument("--out", help="res:// output scene path (default: overwrite scene in place)")
    blk_bake.add_argument("--node", default="", help="node path relative to scene root (default: merge all)")
    blk_bake.add_argument(
        "--texel-size", type=float, default=0.1, metavar="M", help="lightmap UV2 texel size in metres (default 0.1)"
    )

    export = commands.add_parser("export", help="export a packaged build and smoke it where it can run")
    export.add_argument("target", nargs="?", default="linux", choices=("linux", "windows", "macos"))
    export.add_argument("--mode", choices=("release", "debug"), default="release")
    export.add_argument("--preset", help="a preset in the project's export_presets.cfg")
    export.add_argument("--smoke", type=float, default=3.0, metavar="SECONDS", help="smoke length (0 skips)")
    commands.add_parser("templates", help="show where the editor reads export templates and which are installed")

    loud = commands.add_parser("loudness", help="LUFS and peak of a WAV or a recording's clip.mp4, against a target")
    loud.add_argument("file")
    loud.add_argument("--target", type=float, default=-24.0, metavar="LUFS", help="default -24 (console and PC)")
    loud.add_argument("--tolerance", type=float, default=2.0, metavar="LU")
    loud.add_argument("--peak-ceiling", type=float, default=-1.0, metavar="DBFS")

    lip = commands.add_parser("lipsync", help="audio-to-viseme curves (.visemes.json) for AaaLipSync (G25)")
    lip.add_argument("audio", help="WAV file to analyze")
    lip.add_argument("--text", default="", help="optional English transcript for DTW forced alignment")
    lip.add_argument("-o", "--out", help="output .visemes.json path (default: artifacts/lipsync/<name>.visemes.json)")
    lip.add_argument("--fps", type=int, default=60, help="curve sample rate in Hz (default 60)")

    decal = commands.add_parser("decal", help="procedural decal textures (graffiti tags)")
    decal.add_argument("text", help="the tag, 1-12 letters or digits")
    decal.add_argument("--seed", type=int, default=0)
    decal.add_argument("--out", help="PNG path (default: artifacts/decals/graffiti_<text>_<seed>.png)")
    decal.add_argument("--size", type=int, nargs=2, default=(1024, 512), metavar=("W", "H"))
    decal.add_argument("--age", type=float, default=0.5, help="0 fresh .. 1 faded and patchy")

    impostor = commands.add_parser(
        "impostor", help="bake an octahedral impostor of a model (a far-away model as one quad)"
    )
    impostor.add_argument("model", help="res:// scene or mesh")
    impostor.add_argument("--out", help="res:// prefix (default res://impostors/<model name>)")
    impostor.add_argument("--frames", type=int, default=12, help="views per side of the hemisphere grid")
    impostor.add_argument("--frame-size", type=int, default=256, help="pixels per view")
    impostor.add_argument(
        "--shade-density",
        type=float,
        default=0.0,
        help="trees: how fast light dies behind the crown's first leaves (4-7)",
    )

    reduce = commands.add_parser("foliage-reduce", help="light .glb from a heavy scanned plant (leaf cards, less wood)")
    reduce.add_argument("source", help=".gltf or .glb of the scanned plant")
    reduce.add_argument("out", help="the .glb to write")
    reduce.add_argument("--alpha", help="the leaves' alpha map, when the source's colour has none")
    reduce.add_argument("--only", default="", help="only the objects whose name contains this")
    reduce.add_argument("--leaf-triangles", type=int, default=80_000)
    reduce.add_argument("--wood-triangles", type=int, default=30_000)
    reduce.add_argument("--seed", type=int, default=0)

    glass = commands.add_parser("glass", help="procedural stained-glass window texture (RGBA, alpha = opacity)")
    glass.add_argument("--seed", type=int, default=0)
    glass.add_argument("--out", help="PNG path (default: artifacts/decals/stained_glass_<seed>.png)")
    glass.add_argument("--size", type=int, nargs=2, default=(512, 1024), metavar=("W", "H"))

    ies = commands.add_parser("ies", help="IESNA LM-63 profile (Types A, B, C) to a Godot light projector PNG and JSON")
    ies.add_argument("source", help="IESNA LM-63 .ies file")
    ies.add_argument("--kind", choices=("spot", "omni"), default="spot", help="projector layout: spot or omni")
    ies.add_argument("--out", help="PNG path (default: artifacts/ies/<name>_<kind>.png); writes .json beside it")
    ies.add_argument(
        "--spot-angle",
        type=float,
        metavar="DEG",
        help="SpotLight3D half-angle in degrees (1-89; default from profile)",
    )
    ies.add_argument("--size", type=int, default=256, metavar="PX", help="spot side or omni height in pixels")
    leaf = commands.add_parser("leaf", help="procedural ivy leaf texture (RGBA) for foliage cards")
    leaf.add_argument("--seed", type=int, default=0)
    leaf.add_argument("--out", help="PNG path (default: artifacts/decals/leaf_<seed>.png)")
    leaf.add_argument("--size", type=int, default=256)

    atlas = commands.add_parser("leaf-atlas", help="cut an atlas of leaves out of scanned plant textures by a recipe")
    atlas.add_argument("recipe", help="JSON recipe (see foliage.py), e.g. sources/foliage/vine_leaves.json")
    atlas.add_argument("--out", required=True, help="path prefix; writes <out>_albedo.png and <out>_normal.png")

    grown = commands.add_parser("grow-tree", help="grow a tree of a species nobody has scanned from a JSON recipe")
    grown.add_argument("recipe", help="JSON recipe (see treegrow.py), e.g. sources/trees/white_alder.json")
    grown.add_argument("--out", required=True, help="the .glb to write")
    grown.add_argument("--seed", type=int, default=0, help="another seed is another tree of the species")

    ghost = commands.add_parser("ghost-trail", help="GHOST in pixels: a moving bar's trail per AA mode (P1)")
    ghost.add_argument("--speed", type=float, default=8.0, help="pixels a frame (0-16, default 8)")
    ghost.add_argument(
        "--mode", action="append", choices=["off", "taa", "fxaa", "smaa"], help="repeatable (default all)"
    )
    ghost.add_argument("--alpha", action="store_true", help="a transparent bar (no motion vectors)")
    ghost.add_argument("--out", help="folder for the frames (default: artifacts/ghost_trail)")
    tile_wear = commands.add_parser(
        "tile-wear", help="worn ceramic tile for tile_surface.gdshaderinc: 64 tiles from sound to gone, and a grime map"
    )
    tile_wear.add_argument("prefix", help="res:// or file prefix; writes <prefix>_shape.png, _look.png and _grime.png")
    tile_wear.add_argument("--seed", type=int, default=0)
    tile_wear.add_argument("--tile-pixels", type=int, default=256, help="pixels per tile: 64, 128, 256 or 512")
    tile_wear.add_argument("--grime-pixels", type=int, default=2048, help="side of the grime map, 256 to 4096")

    scan_mat = commands.add_parser(
        "scan-material",
        help="de-light, range-check and tile a photo-scanned material (albedo + optional normal, height, roughness)",
    )
    scan_mat.add_argument("albedo", help="scanned albedo image (8- or 16-bit)")
    scan_mat.add_argument("out", help="res:// or file prefix; writes <out>_albedo.png, optional maps and <out>.json")
    scan_mat.add_argument("--normal", help="tangent-space normal map (same size as albedo)")
    scan_mat.add_argument("--height", help="height / displacement map (same size as albedo)")
    scan_mat.add_argument("--roughness", help="roughness map (passed through the same tile cut, never invented)")
    scan_mat.add_argument("--source", required=True, help="where the scan came from (URL or capture record)")
    scan_mat.add_argument("--author", required=True, help="author / creator for attribution")
    scan_mat.add_argument("--licence", required=True, help="licence: only CC0 or CC BY accepted")
    scan_mat.add_argument(
        "--max-clamp",
        type=float,
        default=0.15,
        help="maximum share of pixels allowed outside the valid albedo range (0..1, default 0.15)",
    )
    scan_mat.add_argument("--no-tile", action="store_true", help="skip seamless tiling (de-light and range-check only)")
    blur = commands.add_parser("motion-blur", help="AaaMotionBlur against the true exposure, per case and AA mode (P6)")
    blur.add_argument("--case", action="append", choices=MOTION_BLUR_CASES, help="repeatable (default all)")
    blur.add_argument("--mode", action="append", choices=MOTION_BLUR_MODES, help="repeatable (default all)")
    blur.add_argument("--speed", type=float, default=32.0, help="pixels a frame (0-64, default 32)")
    blur.add_argument("--shutter", type=float, default=180.0, help="shutter angle in degrees (0-360, default 180)")
    blur.add_argument("--samples", type=int, help="the effect's samples (default: the effect's own)")
    blur.add_argument("--out", help="folder for the frames (default: artifacts/motion_blur)")
    dof = commands.add_parser("dof", help="AaaDepthOfField against the mean of many points on the lens (P5)")
    dof.add_argument("--case", action="append", choices=DOF_CASES, help="repeatable (default all)")
    dof.add_argument("--mode", action="append", choices=DOF_MODES, help="repeatable (default all but msaa2)")
    dof.add_argument("--f-stop", type=float, default=1.4, help="aperture (1-32, default 1.4)")
    dof.add_argument("--points", type=int, default=256, help="points on the lens in the truth (16-1024, default 256)")
    dof.add_argument("--out", help="folder for the pictures (default: artifacts/dof)")
    wear = commands.add_parser(
        "wear", help="bake a scene's geometry-driven wear volume (crevices, run-off, rust, sky) for its shaders"
    )
    wear.add_argument("scene", help="res:// scene (its AaaWearVolume gives the box and voxel)")
    wear.add_argument("--out", help="res:// prefix (default: the scene's path + _wear)")
    wear.add_argument("--voxel", type=float, help="voxel edge in meters (default: the volume node's)")
    wetness = commands.add_parser(
        "wetness", help="solve where rain water stands on a scene's level floors (puddles, damp, silt) for its shaders"
    )
    wetness.add_argument("scene", help="res:// scene (its AaaWetnessMap nodes give the floors and the rainfall)")
    wetness.add_argument("--out", help="res:// prefix (default: the scene's path + _wetness)")

    splat = commands.add_parser(
        "splats", help="convert a 3DGS binary PLY to a compact Godot-space .splat file for AaaSplatCloud (R24)"
    )
    splat.add_argument("ply", help="binary little-endian 3DGS .ply file")
    splat.add_argument("--out", help="res:// or file path (default: artifacts/splats/<name>.splat)")
    splat.add_argument("--min-opacity", type=float, default=0.005, help="drop splats below this opacity (0..1)")
    splat.add_argument("--source", default="", help="source URL or pack name recorded in metadata")
    splat.add_argument("--author", default="", help="author credit recorded in metadata")
    splat.add_argument("--licence", default="", help="licence string (e.g. 'CC0 1.0', 'CC BY 4.0') in metadata")

    data = commands.add_parser("data", help="typed game data tables: check CSV/JSON and build .aaatab binaries")
    data_commands = data.add_subparsers(dest="data_command", required=True)
    data_check = data_commands.add_parser("check", help="validate tables against their schema and cross-table refs")
    data_check.add_argument("manifest", help="table manifest JSON (res:// or file path)")
    data_build = data_commands.add_parser("build", help="validate and compile tables into one compact .aaatab binary")
    data_build.add_argument("manifest", help="table manifest JSON (res:// or file path)")
    data_build.add_argument("--out", help="res:// or file path (default: artifacts/tables/<name>.aaatab)")

    swap = commands.add_parser("impostor-swap", help="POP at a model-to-impostor swap (camera dolly through it)")
    swap.add_argument("model", help="res:// scene of the model")
    swap.add_argument("impostor", help="res:// scene of its impostor (aaa impostor)")
    swap.add_argument(
        "--fade",
        choices=["off", "self", "dependencies"],
        default="off",
        help="Godot's fade mode: hard swap, impostor fades, or both crossfade",
    )
    swap.add_argument("--out", help="folder for the frames (default: artifacts/impostor_swap/<model>_<fade>)")

    people = commands.add_parser("body-bench", help="how many build_body.py people fit into a frame, by level (G11)")
    people.add_argument("bodies", nargs="+", help="folders that build_body.py wrote")
    people.add_argument("--counts", type=int, nargs="+", default=[1, 10, 25, 50], help="sizes of the crowds")
    people.add_argument("--seconds", type=float, default=4.0, help="for each measurement")
    people.add_argument("--size", type=int, nargs=2, default=[1920, 1080], metavar=("WIDTH", "HEIGHT"))
    people.add_argument("--no-jumps", action="store_true", help="leave out the pictures at each change of level")
    people.add_argument("--out", help="folder for its project and pictures (default: artifacts/body_bench)")

    lod_pop = commands.add_parser("lod-pop", help="POP at a mesh's automatic LOD switches on a dolly (G1)")
    lod_pop.add_argument("model", help="res:// model: an imported .glb/.gltf/.obj, a scene or a mesh resource")
    lod_pop.add_argument("--threshold", type=float, default=1.0, help="LOD threshold in pixels (Godot's default 1)")
    lod_pop.add_argument("--out", help="folder for the frames (default: artifacts/lod_pop/<model>)")
    lod_gate = commands.add_parser("lod-gate", help="lod-pop for every model with LODs under folders; fail over budget")
    lod_gate.add_argument("paths", nargs="+", help="res:// folders or models")
    lod_gate.add_argument("--max-drop", type=float, default=0.02, help="worst switch_drop allowed (G1's POP budget)")
    lod_gate.add_argument("--threshold", type=float, default=1.0, help="LOD threshold in pixels (Godot's default 1)")

    world = commands.add_parser(
        "world-stream", help="hitches, pop-in, thrash and memory of a camera flown through a streamed world (G6)"
    )
    world.add_argument("--manifest", help="tile manifest to fly through (default: a synthetic city, made once)")
    world.add_argument("--cells", type=int, default=40, help="the synthetic city's cells a side")
    world.add_argument("--cell-size", type=float, default=128.0, help="the synthetic city's cell, metres")
    world.add_argument("--speed", type=float, default=60.0, help="metres a second")
    world.add_argument("--distance", type=float, default=3000.0, help="metres a lap (a triangle round the middle)")
    world.add_argument("--laps", type=int, default=2)
    world.add_argument("--view", type=float, default=512.0, help="view distance: no tile may appear nearer than this")
    world.add_argument("--load-radius", type=float, help="metres (default: the view distance and one cell)")
    world.add_argument("--unload-radius", type=float, help="metres (default: the load radius and one cell)")
    world.add_argument("--budget-ms", type=float, default=2.0, help="the streamer's main-thread time a frame")
    world.add_argument("--thrash-seconds", type=float, default=2.0, help="loaded and gone within this is thrash")
    world.add_argument("--origin-threshold", type=float, default=2048.0, help="floating origin, metres (0: none)")
    world.add_argument(
        "--shift-every", type=float, default=2.5, help="an origin shift on purpose every so many seconds (0: none)"
    )
    world.add_argument("--shift-near", type=float, help="tiles this near move at once (inf: all; default 192)")
    world.add_argument("--naive", action="store_true", help="the control: whole tiles on the main thread, no budget")
    world.add_argument("--rendered", action="store_true", help="draw it too (default: headless)")
    world.add_argument("--out", help="folder for the report, frames and plot (default: artifacts/world_stream)")

    phys = commands.add_parser(
        "physics-bench",
        help="60 Hz 3D physics benchmark (falling_boxes, stacked_wall, ragdolls, characters, ray_casts) (G13)",
    )
    phys.add_argument("--scene", action="append", choices=physics_bench.SCENES, help="repeatable (default all five)")
    phys.add_argument(
        "--count",
        action="append",
        type=int,
        help="repeatable count override per scene (e.g. --count 500 --count 2000 --count 5000)",
    )
    phys.add_argument("--seed", type=int, default=physics_bench.DEFAULT_SEED)
    phys.add_argument("--steps", type=int, default=physics_bench.DEFAULT_STEPS, help="measured 60 Hz steps")
    phys.add_argument(
        "--warmup-steps", type=int, default=physics_bench.DEFAULT_WARMUP_STEPS, help="warmup steps before timing"
    )
    phys.add_argument(
        "--limit-ms", type=float, default=physics_bench.DEFAULT_LIMIT_MS, help="pass bar in ms/step at 5,000 bodies"
    )
    phys.add_argument(
        "--limit-bodies", type=int, default=physics_bench.DEFAULT_LIMIT_BODIES, help="body count for the pass bar"
    )
    phys.add_argument("--rendered", action="store_true", help="draw the debug view (default: headless)")
    phys.add_argument("--record", type=int, metavar="FPS", help="record the debug view: clip.mp4 and sheet.png")
    phys.add_argument("--keep-frames", action="store_true", help="keep Movie Maker PNG frames")
    phys.add_argument(
        "--out", help="folder for physics_bench.json, SUMMARY.md and clip (default: artifacts/physics_bench)"
    )

    audit = commands.add_parser(
        "anim-audit",
        help="audit animations in a scene or folder: foot slide, penetration, open loops, joint limits, pops (G10)",
    )
    audit.add_argument("target", help="res:// scene/model or folder inside the project")
    audit.add_argument("--fps", type=float, default=60.0, help="sample rate in Hz (default 60)")
    audit.add_argument("--ground-y", type=float, default=0.0, help="ground plane height in metres")
    audit.add_argument("--foot-sole-offset", type=float, default=0.0, help="bone-to-sole offset in metres")
    audit.add_argument("--plant-height-cm", type=float, default=2.0, help="plant detection clearance in cm (default 2)")
    audit.add_argument("--max-slide-cm", type=float, default=1.5, help="max planted foot slide in cm (default 1.5)")
    audit.add_argument(
        "--max-penetration-cm", type=float, default=0.5, help="max ground penetration in cm (default 0.5)"
    )
    audit.add_argument("--max-loop-pos-cm", type=float, default=1.0, help="max loop position gap in cm (default 1)")
    audit.add_argument("--max-loop-deg", type=float, default=2.0, help="max loop rotation gap in degrees (default 2)")
    audit.add_argument("--pop-pos-cm", type=float, default=4.0, help="max linear pop jump in cm (default 4)")
    audit.add_argument("--pop-deg", type=float, default=15.0, help="max rotational pop jump in degrees (default 15)")
    audit.add_argument("--foot-bone", action="append", default=[], help="foot bone name (repeatable; auto if omitted)")
    audit.add_argument(
        "--stride-velocity",
        type=float,
        nargs=3,
        default=(0.0, 0.0, 0.0),
        metavar=("VX", "VY", "VZ"),
        help="in-place clip travel velocity in m/s",
    )
    audit.add_argument("--limits", help="JSON file of per-bone joint limits in degrees")
    audit.add_argument("--no-default-limits", action="store_true", help="disable default humanoid anatomical limits")
    audit.add_argument("--no-root-motion", action="store_true", help="require root XZ to close on looping clips")
    audit.add_argument("--no-plot", action="store_true", help="skip writing foot height/speed PNG plots")
    audit.add_argument("--out", help="output folder for report.json and plots (default: artifacts/anim_audit/<name>)")

    sky_day = commands.add_parser("sky-day", help="POP of the sky over a day, sunrise to moonrise (R9)")
    sky_day.add_argument("--date", default=SKY_DAY, help="YYYY-MM-DD, in Los Angeles")
    sky_day.add_argument("--day-seconds", type=float, default=3600.0, help="how long the game's day lasts")
    sky_day.add_argument("--frames", type=int, default=160, help="consecutive frames round each moment")
    sky_day.add_argument("--cover", type=float, default=0.35, help="cloud cover, 0 to 1")
    sky_day.add_argument("--look", type=float, nargs=2, default=(12.0, 250.0), metavar=("ELEVATION", "BEARING"))
    sky_day.add_argument("--out", help="folder for the frames (default: artifacts/sky_day/<date>)")

    stain = commands.add_parser("stain", help="procedural water-stain decal texture (RGBA), leak at the top")
    stain.add_argument("--seed", type=int, default=0)
    stain.add_argument("--out", help="PNG path (default: artifacts/decals/stain_<seed>.png)")
    stain.add_argument("--size", type=int, nargs=2, metavar=("W", "H"), default=[512, 768])
    stain.add_argument("--streaks", type=float, default=0.5, help="0..1: how many runs below the stain")

    poster = commands.add_parser("poster", help="procedural aged paper poster or enamel sign decal texture (RGBA)")
    poster.add_argument("lines", nargs="+", help="the title, then the body lines")
    poster.add_argument("--style", choices=["paper", "sign"], default="paper")
    poster.add_argument("--seed", type=int, default=0)
    poster.add_argument("--out", help="PNG path (default: artifacts/decals/poster_<seed>.png)")
    poster.add_argument("--size", type=int, nargs=2, metavar=("W", "H"), default=[512, 724])
    poster.add_argument("--age", type=float, default=0.5, help="0..1: fading, creases, tide mark, tear or chips")

    crack = commands.add_parser("crack", help="procedural plaster/concrete crack decal texture (RGBA)")
    crack.add_argument("--seed", type=int, default=0)
    crack.add_argument("--out", help="PNG path (default: artifacts/decals/crack_<seed>.png)")
    crack.add_argument("--size", type=int, default=512)
    crack.add_argument("--branches", type=int, default=3)

    ref = commands.add_parser(
        "reference", help="path-trace a view in clay (Blender Cycles) and measure the game's lighting gap in stops"
    )
    ref.add_argument("scene", help="res:// scene")
    ref.add_argument("--view", required=True, help="a camera in the scene's aaa_view group")
    ref.add_argument("--size", type=int, nargs=2, default=(640, 360), metavar=("W", "H"))
    ref.add_argument("--samples", type=int, default=64)
    ref.add_argument("--out", help="folder (default: artifacts/reference/<scene>-<view>-<id>)")
    ref.add_argument("--grid", type=int, nargs=2, default=(6, 8), metavar=("ROWS", "COLS"))
    ref.add_argument(
        "--bake",
        default="scene",
        help="bake the clay variant first: scene (its LightmapGI's settings), low, medium, high, ultra; none keeps "
        "the scene's own real-albedo lightmap (quicker, not like for like)",
    )
    ref.add_argument("--keep-glass", action="store_true", help="keep stained glass and its coloured light in both")

    validate = commands.add_parser(
        "validate", help="find broken references, files that fail to load, oversize textures and stale imports"
    )
    validate.add_argument("folders", nargs="*", metavar="RES_FOLDER", help="res:// folders (default: whole project)")
    validate.add_argument("--max-texture", type=int, default=4096, metavar="PX", help="largest allowed texture side")

    ui_audit_cmd = commands.add_parser(
        "ui-audit",
        help="walk pad focus, test popup focus restore, pseudo-localize for clipped labels, check screen-reader names",
    )
    ui_audit_cmd.add_argument("scene", help="res:// UI scene to audit")
    ui_audit_cmd.add_argument(
        "--expansion", type=float, default=0.4, help="pseudo-localization length expansion (0.0 to 2.0, default 0.4)"
    )
    ui_audit_cmd.add_argument("--rendered", action="store_true", help="render the menu and overlay the focus map on it")
    ui_audit_cmd.add_argument("--out", help="folder for ui_audit.json and focus_map.png (default: artifacts/ui_audit)")
    audit = commands.add_parser(
        "audit",
        help="find what wastes disk space, VRAM and frame time (extends validate, Godot-free with incremental cache)",
    )
    audit.add_argument("folders", nargs="*", metavar="RES_FOLDER", help="res:// folders (default: whole project)")
    audit.add_argument("--max-texture", type=int, default=4096, metavar="PX", help="largest allowed texture side")
    audit.add_argument(
        "--max-materials", type=int, default=8, metavar="N", help="maximum material slots per model or mesh node"
    )
    audit.add_argument(
        "--max-texels-per-meter",
        type=float,
        default=2048.0,
        metavar="PX",
        help="3D texel density ceiling used to flag textures larger than they can show",
    )
    audit.add_argument("--no-cache", action="store_true", help="ignore and skip updating the incremental audit cache")
    audit.add_argument("--strict", action="store_true", help="exit 1 when any actionable finding is reported")

    play = commands.add_parser("playtest", help="run the game with the harness: shots, route, perf, smoke")
    play.add_argument("--no-shots", action="store_true")
    play.add_argument("--route", nargs="?", const="", default=None, help="walk a route (default: the first)")
    play.add_argument(
        "--camera-path",
        nargs="?",
        const="",
        default=None,
        help="play a camera path or sequence after the shots (default: the first)",
    )
    play.add_argument(
        "--camera-preroll",
        type=int,
        metavar="FRAMES",
        help="with --camera-path: draw each shot's first pose this many frames before it starts, and cut a "
        "recording's clip to the path's own frames (a trailer)",
    )
    play.add_argument(
        "--camera-samples",
        type=int,
        default=1,
        metavar="N",
        help="with --camera-path and --record: draw N frames per clip frame and average those inside the shutter "
        "(true motion blur; 16 is a good start)",
    )
    play.add_argument(
        "--camera-shutter", type=float, default=180.0, metavar="DEGREES", help="shutter of --camera-samples (180)"
    )
    play.add_argument(
        "--camera-fstop",
        type=float,
        metavar="F",
        help="with --camera-samples: true depth of field at this f-stop, focused by the path's focus keys",
    )
    play.add_argument("--perf", type=float, metavar="SECONDS", help="record frame times (during the route if any)")
    play.add_argument("--smoke", type=float, metavar="SECONDS")
    play.add_argument("--quality", default="medium")
    play.add_argument("--resolution", type=_resolution, default=(1280, 720))
    play.add_argument("--set", action="append", default=[], metavar="NODE:PROPERTY=VALUE")
    play.add_argument("--set-shader", action="append", default=[], metavar="RES:PARAM=VALUE")
    play.add_argument("--headless", action="store_true", help="no rendering: logic only")
    play.add_argument(
        "--timeout", type=float, help="cap on the whole run, seconds (default: 1800 to start, then 1800 + perf + smoke)"
    )
    play.add_argument("--scene", help="res:// scene to run instead of the main scene")
    play.add_argument("--spot", help="start the player at x,y,z,yaw[,pitch] (a bug report's spot)")
    play.add_argument(
        "--exposure-hud", action="store_true", help="draw each AaaAutoExposure's readout on screen (recordings)"
    )
    play.add_argument("--record", type=int, metavar="FPS", help="record the run: clip.mp4 and sheet.png")
    play.add_argument("--keep-frames", action="store_true", help="keep the recording's PNG frames")

    explore = commands.add_parser(
        "explore", help="run the exploratory QA bot on a scene to find falls, stuck spots, holes and errors (T12)"
    )
    explore.add_argument("scene", nargs="?", help="res:// scene to explore (default: main scene)")
    explore.add_argument("--minutes", type=float, default=10.0, help="game time budget in minutes (default 10)")
    explore.add_argument("--seed", type=int, default=0, help="deterministic exploration seed")
    explore.add_argument("--cell", type=float, default=1.5, metavar="M", help="coverage grid cell size in metres")
    explore.add_argument("--fall-depth", type=float, default=6.0, metavar="M", help="fall depth below floor in metres")
    explore.add_argument("--stop-when-explored", action="store_true", help="stop once all reachable cells are visited")
    explore.add_argument("--quality", default="medium")
    explore.add_argument("--resolution", type=_resolution, default=(1280, 720))
    explore.add_argument("--headless", action="store_true", help="no rendering; steps 60 Hz physics at full CPU speed")
    explore.add_argument("--out", help="folder to also write coverage_map.png and explore.json")
    explore.add_argument("--timeout", type=float, help="wall-clock timeout cap in seconds")

    session = commands.add_parser("session", help="start a live run, send a JSON list of requests, stop")
    session.add_argument("requests", help="JSON file: a list of control requests (docs/COMMANDS.md)")
    session.add_argument("--quality", default="medium")
    session.add_argument("--resolution", type=_resolution, default=(1280, 720))
    session.add_argument("--headless", action="store_true")
    session.add_argument("--keep-going", action="store_true")

    stability = commands.add_parser(
        "stability", help="temporal stability of a view: TSTAB (mean consecutive SSIM) and POP (worst pair drop)"
    )
    stability.add_argument("--view", default="", help="harness view (default: the game camera)")
    stability.add_argument("--frames", type=int, default=30)
    stability.add_argument("--dolly", type=float, default=0.0, help="metres a frame along the view (0: still)")
    stability.add_argument(
        "--region", type=_region, help="also measure this part of the frame: LEFT,TOP,RIGHT,BOTTOM, 0 to 1"
    )
    stability.add_argument("--scene", help="res:// scene to run instead of the main scene")
    stability.add_argument("--resolution", type=_resolution, default=(1280, 720))
    stability.add_argument("--quality", default="medium")

    seams = commands.add_parser("seams", help="cross each aaa_seam threshold both ways; frames must match")
    seams.add_argument("--seam", help="only this seam (marker name)")
    seams.add_argument("--scene", help="res:// scene to run instead of the main scene")
    seams.add_argument("--resolution", type=_resolution, default=(1280, 720))
    seams.add_argument("--quality", default="medium")
    seams.add_argument("--epsilon", type=float, default=1e-5, help="meters either side of the threshold")
    seams.add_argument("--threshold", type=float, default=0.98, help="lowest passing SSIM")

    decal = commands.add_parser(
        "decal-gate",
        help="hold decals to R11's bars: repeatable placement, none stretched or cut at a seam, GPU cost (--cost): "
        "exit 0 pass, 1 fail, 3 cannot tell",
    )
    decal.add_argument("--scene", default="", help="res:// scene to check (default: a level of named seams)")
    decal.add_argument("--seed", type=int, default=1, help="scatter seed of the built-in level")
    decal.add_argument("--naive", action="store_true", help="the control: scatter without looking at the seams")
    decal.add_argument("--pictures", action="store_true", help="draw each seam of the built-in level")
    decal.add_argument("--cost", action="store_true", help="time --count decals too (needs a GPU)")
    decal.add_argument("--count", type=int, default=decal_gate.DEFAULT_COUNT)
    decal.add_argument("--resolution", type=_resolution, default=decal_gate.DEFAULT_SIZE)
    decal.add_argument("--rounds", type=int, default=6, help="times shown and hidden are compared")
    decal.add_argument("--seconds", type=float, default=2.0, help="recording a side of each round")
    decal.add_argument("--limit-ms", type=float, default=decal_gate.DEFAULT_LIMIT_MS)
    decal.add_argument(
        "--gpu", default=decal_gate.DEFAULT_GPU, help="the GPU the limit is for (its model, such as RTX 3080)"
    )
    decal.add_argument("--out", help="folder for the report (default: artifacts/decal_gate)")

    survey = commands.add_parser("survey", help="render each spot of a manifest and compare with its real photo")
    survey.add_argument("manifest", help="JSON: spots with id, reference photo and camera (survey.py)")
    survey.add_argument("--scene", help="res:// scene to run instead of the main scene")
    survey.add_argument("--resolution", type=_resolution, default=(1280, 720))
    survey.add_argument("--quality", default="medium")
    survey.add_argument("--out", help="folder for the report (default: artifacts/surveys/<run>)")

    fit = commands.add_parser("fit-camera", help="find the game camera that matches a photo, from a rough guess")
    fit.add_argument("reference", help="the photo")
    fit.add_argument("camera", help='JSON file: {"position": [x,y,z], "rotation_degrees": [p,y,r], "fov": 60}')
    fit.add_argument("--budget", type=int, default=60, help="most frames to render")
    fit.add_argument("--keep-position", action="store_true", help="fit only yaw, pitch and fov")
    fit.add_argument("--scene", help="res:// scene to run instead of the main scene")
    fit.add_argument("--resolution", type=_resolution, default=(640, 360))
    fit.add_argument("--quality", default="medium")
    fit.add_argument("--out")

    baseline = commands.add_parser("baseline", help="approved frames: check a run against them, approve, list")
    baseline_commands = baseline.add_subparsers(dest="baseline_command", required=True)
    check = baseline_commands.add_parser("check", help="compare shots with the approved baselines")
    check.add_argument("--run", help="a finished run id (default: start a shots-only run)")
    check.add_argument(
        "--metric",
        choices=["ssim", "dinov2", "flip", "lpips"],
        default="ssim",
        help="score the verdict is made on (dinov2 and lpips need the perceptual extra)",
    )
    check.add_argument(
        "--threshold",
        type=float,
        help="passing score: lowest for ssim (0.97) and dinov2 (0.99), highest for flip (0.05) and lpips (0.013)",
    )
    check.add_argument("--scene", help="res:// scene to run instead of the main scene")
    check.add_argument("--quality", default="medium")
    check.add_argument("--resolution", type=_resolution, default=(1280, 720))
    approve = baseline_commands.add_parser("approve", help="make a run's shots the baselines (after looking)")
    approve.add_argument("run")
    approve.add_argument("--view", action="append", help="only this view (repeatable)")
    approve.add_argument("--note", default="", help="what was checked")
    baseline_commands.add_parser("list", help="the approved baselines")

    gate = commands.add_parser(
        "perf-gate",
        help="hold --perf runs to the scene's budget and approved baseline: exit 0 pass, 1 fail, 3 cannot tell",
    )
    gate.add_argument("runs", nargs="*", metavar="RUN", help="finished --perf runs of one setup (default: make them)")
    gate.add_argument("--budget", help="budget file, TOML or JSON (default: <project>/perf/budgets/<scene>.toml)")
    gate.add_argument("--against", nargs="+", metavar="RUN", help="compare with these runs, not the approved baseline")
    gate.add_argument("--no-baseline", action="store_true", help="judge the budget alone")
    gate.add_argument("--approve", action="store_true", help="make the runs the baseline, judging nothing")
    gate.add_argument("--note", default="", help="with --approve: what was checked")
    gate.add_argument("--repeats", type=int, help="runs to make (default 7, with --approve 10)")
    gate.add_argument("--perf", type=float, default=10.0, metavar="SECONDS", help="how long each records (default 10)")
    gate.add_argument("--route", nargs="?", const="", default=None, help="record along a route (default: the first)")
    gate.add_argument("--scene", help="res:// scene to run instead of the main scene")
    gate.add_argument("--quality", default="medium")
    gate.add_argument("--resolution", type=_resolution, default=(1280, 720))
    gate.add_argument("--headless", action="store_true", help="no rendering: the main thread's work and load time only")
    gate.add_argument("--out", help="folder for the report and chart (default: artifacts/perf_gate/<last run>)")

    diff = commands.add_parser("compare", help="compare a render with a reference image")
    diff.add_argument("reference")
    diff.add_argument("candidate")
    diff.add_argument("--out")
    diff.add_argument("--mode", choices=("pixel", "look"), default="pixel")
    diff.add_argument("--mask", help="white = compare (pixel mode)")
    diff.add_argument("--align", action="store_true", help="correct a small camera shift first (pixel mode)")
    diff.add_argument("--threshold", type=float, help="pixel: lowest passing SSIM; look: highest passing gap")

    patch = commands.add_parser("patch", help="signed binary delta patches and scoped add-on content packs (T18)")
    patch_cmds = patch.add_subparsers(dest="patch_command", required=True)
    p_make = patch_cmds.add_parser("make", help="create a signed delta patch between two build directories")
    p_make.add_argument("old", help="old build directory")
    p_make.add_argument("new", help="new build directory")
    p_make.add_argument("out", help="output .aaapatch file")
    p_make.add_argument("--key", required=True, help="RSA private key PEM file")
    p_make.add_argument("--from-version", default="1.0.0", help="source build version label")
    p_make.add_argument("--to-version", default="1.0.1", help="target build version label")
    p_apply = patch_cmds.add_parser("apply", help="verify and atomically apply a signed patch to a build directory")
    p_apply.add_argument("patch", help=".aaapatch file")
    p_apply.add_argument("build", help="target build directory")
    p_apply.add_argument("--key", required=True, help="RSA public key PEM file")
    p_apply.add_argument("--dry-run", action="store_true", help="verify compatibility without modifying files")
    p_check = patch_cmds.add_parser("check", help="verify a patch's signature, checksums and optional build match")
    p_check.add_argument("patch", help=".aaapatch file")
    p_check.add_argument("--key", required=True, help="RSA public key PEM file")
    p_check.add_argument("--build", help="optional build directory to check against the patch")
    p_keygen = patch_cmds.add_parser("keygen", help="generate an RSA signing keypair (private and public PEM)")
    p_keygen.add_argument("private_out", help="output private key PEM path")
    p_keygen.add_argument("public_out", help="output public key PEM path")
    p_keygen.add_argument("--bits", type=int, default=2048, help="RSA modulus size in bits (default 2048)")
    p_pack = patch_cmds.add_parser("pack", help="build a folder-scoped .pck archive and signed .aaapack.json manifest")
    p_pack.add_argument("source", help="directory of pack content")
    p_pack.add_argument("out", help="output .pck path (writes .aaapack.json beside it)")
    p_pack.add_argument("--id", required=True, dest="pack_id", help="pack identifier (ASCII letters, digits, -, _)")
    p_pack.add_argument("--version", required=True, help="pack version string")
    p_pack.add_argument("--key", required=True, help="RSA private key PEM file")
    p_pack.add_argument("--game-version", default="1.0.0", help="compatible game version")
    p_pack.add_argument("--folder", help="allowed res:// subfolder (default: packs/<id>)")

    rep_cmds = commands.add_parser(
        "reports", help="crash and error report collector (serve, list, show)"
    ).add_subparsers(dest="reports_command", required=True)
    rep_serve = rep_cmds.add_parser("serve", help="run the HTTP crash/error collector (stdlib only)")
    rep_serve.add_argument("--store", help="storage directory (default: artifacts/reports_store)")
    rep_serve.add_argument("--host", default="127.0.0.1", help="bind address (default 127.0.0.1)")
    rep_serve.add_argument("--port", type=int, default=8765, help="TCP port (default 8765)")
    rep_serve.add_argument("--max-bytes", type=int, default=262_144, help="max POST body size in bytes")
    rep_serve.add_argument("--rate-limit", type=int, default=30, help="max reports per minute per client")
    rep_list = rep_cmds.add_parser("list", help="list report groups by fingerprint with counts per version")
    rep_list.add_argument("--store", help="storage directory (default: artifacts/reports_store)")
    rep_list.add_argument("--version", help="filter to a game version")
    rep_list.add_argument("--kind", choices=("crash", "error"), help="filter by report kind")
    rep_show = rep_cmds.add_parser("show", help="show a report or group, optionally symbolising its backtrace")
    rep_show.add_argument("id", help="report_id or fingerprint")
    rep_show.add_argument("--store", help="storage directory (default: artifacts/reports_store)")
    rep_show.add_argument("--symbols", help="binary, .debug file or directory of <build_id> symbols for addr2line")
    return parser


def dispatch(platform: Platform, args: argparse.Namespace) -> dict[str, Any]:
    handlers: dict[str, Callable[[], dict[str, Any]]] = {
        "doctor": platform.doctor,
        "import": platform.import_assets,
        "build": lambda: platform.build(args.script, _rest(args.args)),
        "bake": lambda: platform.bake(args.scene, args.quality, args.texel_scale),
        "export": lambda: platform.export(args.target, args.mode, args.preset, args.smoke or None),
        "templates": platform.export_templates,
        "decal": lambda: platform.graffiti(args.text, args.seed, args.out, tuple(args.size), args.age),
        "leaf": lambda: platform.leaf(args.seed, args.out, args.size),
        "leaf-atlas": lambda: platform.leaf_atlas(args.recipe, args.out),
        "grow-tree": lambda: platform.grow_tree(args.recipe, args.out, args.seed),
        "impostor": lambda: platform.impostor(args.model, args.out, args.frames, args.frame_size, args.shade_density),
        "foliage-reduce": lambda: platform.foliage_reduce(
            args.source, args.out, args.alpha, args.only, args.leaf_triangles, args.wood_triangles, args.seed
        ),
        "glass": lambda: platform.stained_glass(args.seed, args.out, tuple(args.size)),
        "ies": lambda: platform.ies(args.source, args.kind, args.out, args.spot_angle, args.size),
        "ghost-trail": lambda: platform.ghost_trail(args.speed, args.mode, args.alpha, args.out),
        "tile-wear": lambda: platform.tile_wear(args.prefix, args.seed, args.tile_pixels, args.grime_pixels),
        "scan-material": lambda: platform.scan_material(
            args.albedo,
            args.out,
            source=args.source,
            author=args.author,
            licence=args.licence,
            normal=args.normal,
            height=args.height,
            roughness=args.roughness,
            max_clamp=args.max_clamp,
            tile=not args.no_tile,
        ),
        "motion-blur": lambda: platform.motion_blur(
            args.case, args.mode, args.speed, args.shutter, args.samples, args.out
        ),
        "dof": lambda: platform.dof(args.case, args.mode, args.f_stop, args.points, args.out),
        "wear": lambda: platform.wear(args.scene, args.out, args.voxel),
        "wetness": lambda: platform.wetness(args.scene, args.out),
        "splats": lambda: platform.splats(args.ply, args.out, args.min_opacity, args.source, args.author, args.licence),
        "impostor-swap": lambda: platform.impostor_swap(args.model, args.impostor, args.fade, args.out),
        "body-bench": lambda: platform.body_bench(
            args.bodies, args.counts, args.seconds, (args.size[0], args.size[1]), not args.no_jumps, args.out
        ),
        "lod-pop": lambda: platform.lod_pop(args.model, args.threshold, args.out),
        "lod-gate": lambda: platform.lod_gate(args.paths, args.max_drop, args.threshold),
        "world-stream": lambda: platform.world_stream(
            Flight(
                speed=args.speed,
                distance=args.distance,
                laps=args.laps,
                view=args.view,
                load_radius=args.load_radius,
                unload_radius=args.unload_radius,
                budget_ms=args.budget_ms,
                thrash_seconds=args.thrash_seconds,
                origin_threshold=args.origin_threshold,
                shift_every=args.shift_every,
                shift_near=args.shift_near,
                naive=args.naive,
            ),
            args.manifest,
            cells=args.cells,
            cell_size=args.cell_size,
            rendered=args.rendered,
            out=args.out,
        ),
        "decal-gate": lambda: platform.decal_gate(
            args.scene,
            seed=args.seed,
            naive=args.naive,
            pictures=args.pictures,
            cost=decal_gate.CostConfig(args.count, args.resolution, args.rounds, args.seconds, args.limit_ms, args.gpu)
            if args.cost
            else None,
            out=args.out,
        ),
        "physics-bench": lambda: platform.physics_bench(
            scenes=args.scene,
            counts=args.count,
            seed=args.seed,
            warmup_steps=args.warmup_steps,
            steps=args.steps,
            limit_ms=args.limit_ms,
            limit_bodies=args.limit_bodies,
            rendered=args.rendered,
            record_fps=args.record,
            keep_frames=args.keep_frames,
            out=args.out,
        ),
        "anim-audit": lambda: platform.anim_audit(
            args.target,
            AuditConfig(
                sample_fps=args.fps,
                ground_y=args.ground_y,
                foot_sole_offset=args.foot_sole_offset,
                plant_height_m=args.plant_height_cm / 100.0,
                max_foot_slide_m=args.max_slide_cm / 100.0,
                max_penetration_m=args.max_penetration_cm / 100.0,
                max_loop_pos_m=args.max_loop_pos_cm / 100.0,
                max_loop_rot_deg=args.max_loop_deg,
                allow_root_motion_xz=not args.no_root_motion,
                max_pop_pos_m=args.pop_pos_cm / 100.0,
                max_pop_rot_deg=args.pop_deg,
                stride_velocity=tuple(args.stride_velocity),
                foot_bones=tuple(args.foot_bone),
                joint_limits=_json_file(args.limits) if args.limits else {},
                use_default_limits=not args.no_default_limits,
                include_traces=not args.no_plot,
            ),
            out=args.out,
            plot=not args.no_plot,
        ),
        "sky-day": lambda: platform.sky_day(
            args.date, args.day_seconds, args.frames, args.cover, args.out, tuple(args.look)
        ),
        "stain": lambda: platform.stain(args.seed, args.out, tuple(args.size), args.streaks),
        "poster": lambda: platform.poster(args.lines, args.style, args.seed, args.out, tuple(args.size), args.age),
        "crack": lambda: platform.crack(args.seed, args.out, args.size, args.branches),
        "reference": lambda: platform.reference(
            args.scene,
            args.view,
            tuple(args.size),
            args.samples,
            args.out,
            tuple(args.grid),
            args.bake,
            args.keep_glass,
        ),
        "loudness": lambda: platform.loudness(args.file, args.target, args.tolerance, args.peak_ceiling),
        "lipsync": lambda: platform.lipsync(args.audio, args.out, args.text, args.fps),
        "validate": lambda: platform.validate(args.folders or None, args.max_texture),
        "ui-audit": lambda: platform.ui_audit(args.scene, args.out, args.expansion, args.rendered),
        "audit": lambda: platform.audit(
            args.folders or None,
            max_texture=args.max_texture,
            max_materials=args.max_materials,
            max_texels_per_meter=args.max_texels_per_meter,
            use_cache=not args.no_cache,
            strict=args.strict,
        ),
        "playtest": lambda: platform.playtest(
            shots=not args.no_shots,
            route=args.route,
            camera_path=args.camera_path,
            camera_preroll=args.camera_preroll,
            camera_samples=args.camera_samples,
            camera_shutter=args.camera_shutter,
            camera_fstop=args.camera_fstop,
            perf_seconds=args.perf,
            smoke_seconds=args.smoke,
            quality=args.quality,
            resolution=args.resolution,
            headless=args.headless,
            timeout=args.timeout,
            scene=args.scene,
            spot=args.spot,
            record_fps=args.record,
            keep_frames=args.keep_frames,
            overrides=[f"--aaa-set={v}" for v in args.set]
            + [f"--aaa-set-shader={v}" for v in args.set_shader]
            + (["--aaa-exposure-hud"] if args.exposure_hud else []),
        ),
        "explore": lambda: platform.explore(
            args.scene,
            minutes=args.minutes,
            seed=args.seed,
            cell_size=args.cell,
            fall_depth=args.fall_depth,
            stop_when_explored=args.stop_when_explored,
            quality=args.quality,
            resolution=args.resolution,
            headless=args.headless,
            out=args.out,
            timeout=args.timeout,
        ),
        "session": lambda: platform.session(
            _json_file(args.requests),
            quality=args.quality,
            resolution=args.resolution,
            headless=args.headless,
            keep_going=args.keep_going,
        ),
        "compare": lambda: platform.compare(
            args.reference, args.candidate, args.out, args.mode, args.mask, args.align, args.threshold
        ),
    }
    if args.command == "kit":
        if args.kit_command == "export":
            return platform.export_kit(args.script, args.out, args.seed, args.blend)
        return platform.blender_script(args.script, _rest(args.args))
    if args.command == "data":
        if args.data_command == "check":
            return platform.data_check(args.manifest)
        return platform.data_build(args.manifest, args.out)
    if args.command == "blockout":
        return platform.blockout_bake(args.scene, args.out, node=args.node, texel_size=args.texel_size)
    if args.command == "scene":
        if args.scene_command == "tree":
            return platform.edit_scene(args.scene, [{"op": "tree", "depth": args.depth}], save=False)
        if args.scene_command == "diff":
            return platform.scene_diff(args.a, args.b)
        if args.scene_command == "merge":
            return platform.scene_merge(args.base, args.ours, args.theirs, out=args.out)
        return platform.edit_scene(
            args.scene,
            _json_file(args.ops),
            save=not args.dry_run,
            create=args.create,
            root_type=args.root_type,
            save_as=args.save_as,
        )
    if args.command == "survey":
        run_id = platform.runs.start(quality=args.quality, resolution=args.resolution, scene=args.scene)["run_id"]
        return platform.survey(run_id, args.manifest, args.out)
    if args.command == "baseline":
        if args.baseline_command == "check":
            return platform.baseline_check(
                args.run,
                threshold=args.threshold,
                metric=args.metric,
                quality=args.quality,
                resolution=args.resolution,
                scene=args.scene,
            )
        if args.baseline_command == "approve":
            return platform.baseline_approve(args.run, args.view, args.note)
        return platform.baseline_list()
    if args.command == "perf-gate":
        setup = {
            "seconds": args.perf,
            "route": args.route,
            "quality": args.quality,
            "resolution": args.resolution,
            "scene": args.scene,
            "headless": args.headless,
            **({} if args.repeats is None else {"repeats": args.repeats}),
        }
        if args.approve:
            return platform.perf_approve(args.runs, args.note, **setup)
        report = platform.perf_gate(
            args.runs,
            budget=args.budget,
            against=args.against,
            use_baseline=not args.no_baseline,
            out=args.out,
            **setup,
        )
        print("\n".join(report["report"]), file=sys.stderr)  # for a person; stdout stays one JSON object
        return report
    if args.command == "fit-camera":
        run_id = platform.runs.start(quality=args.quality, resolution=args.resolution, scene=args.scene)["run_id"]
        return platform.fit_camera(
            run_id,
            args.reference,
            _json_file(args.camera),
            budget=args.budget,
            move_position=not args.keep_position,
            out=args.out,
        )
    if args.command == "stability":
        check_stability_args(args.frames, args.dolly, args.region)
        run_id = platform.runs.start(quality=args.quality, resolution=args.resolution, scene=args.scene)["run_id"]
        try:
            return platform.stability(run_id, args.view, frames=args.frames, dolly=args.dolly, region=args.region)
        finally:
            platform.runs.stop(run_id)
    if args.command == "seams":
        run_id = platform.runs.start(quality=args.quality, resolution=args.resolution, scene=args.scene)["run_id"]
        return platform.seam_test(run_id, args.seam, epsilon=args.epsilon, threshold=args.threshold)
    if args.command == "patch":
        if args.patch_command == "make":
            return platform.patch_make(
                args.old,
                args.new,
                args.out,
                key_path=args.key,
                from_version=args.from_version,
                to_version=args.to_version,
            )
        if args.patch_command == "apply":
            return platform.patch_apply(args.patch, args.build, key_path=args.key, dry_run=args.dry_run)
        if args.patch_command == "check":
            return platform.patch_check(args.patch, key_path=args.key, build_dir=args.build)
        if args.patch_command == "keygen":
            return platform.patch_keygen(args.private_out, args.public_out, bits=args.bits)
        return platform.patch_pack(
            args.source,
            args.out,
            pack_id=args.pack_id,
            version=args.version,
            key_path=args.key,
            game_version=args.game_version,
            allowed_folder=args.folder,
        )
    if args.command == "reports":
        if args.reports_command == "serve":
            return platform.reports_serve(
                args.store, host=args.host, port=args.port, max_bytes=args.max_bytes, rate_limit=args.rate_limit
            )
        if args.reports_command == "list":
            return platform.reports_list(args.store, version=args.version, kind=args.kind)
        return platform.reports_show(args.id, store=args.store, symbols=args.symbols)
    return handlers[args.command]()


def _rest(values: list[str]) -> list[str]:
    return values[1:] if values and values[0] == "--" else values


def _terminated(signum: int, _frame: object) -> None:
    raise SystemExit(128 + signum)


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if getattr(args, "exposure_hud", False) and getattr(args, "perf", None) is not None:
        # The HUD reads the exposure back from the GPU every frame, a sync that would inflate the timings.
        parser.error("--exposure-hud and --perf do not go together: the HUD's GPU readback skews the frame times")
    if args.command == "perf-gate" and args.approve and (args.budget or args.against or args.no_baseline or args.out):
        parser.error("--approve judges nothing: it goes without --budget, --against, --no-baseline and --out")
    if threading.current_thread() is threading.main_thread():
        # `timeout 100 aaa ...` or a job runner's stop ends only this process: end what it started too (below).
        signal.signal(signal.SIGTERM, _terminated)
    platform = Platform()
    try:
        result = dispatch(platform, args)
    except AaaError as error:
        print(json.dumps(error.to_dict(), indent=2))
        return 2 if error.code in USAGE_CODES else 1
    except KeyboardInterrupt:
        return 130
    finally:
        process.stop_running()
        platform.runs.stop_all()
    print(json.dumps(result, indent=2))
    if result.get("status") == "cannot_tell":
        return 3
    passed = (
        result.get("ok", True)
        and result.get("status", "pass") == "pass"
        and result.get("passed") is not False
        and result.get("verdict") != "review"
    )
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
