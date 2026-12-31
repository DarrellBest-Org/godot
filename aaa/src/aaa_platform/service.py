"""The platform's operations, in one place. The CLI and the MCP server are thin layers over this class, so an
operation behaves the same whichever way an agent or a person calls it. Every method returns a JSON-ready dict
and raises AaaError on failure.
"""

from __future__ import annotations

import dataclasses
import hashlib
import json
import math
import shutil
import tempfile
from pathlib import Path
from typing import Any

import numpy as np

from aaa_platform import anim_audit as motion_audit
from aaa_platform import (
    assets,
    blockout,
    decals,
    depth_of_field,
    foliage,
    glass,
    impostors,
    motion_blur,
    posefit,
    recording,
    reports,
    scan,
    splats,
    tables,
    tilewear,
    treegrow,
    wear,
    wetness,
    world,
)
from aaa_platform import body_bench as people_bench
from aaa_platform import compare as image_compare
from aaa_platform import decal_gate as decal_checks
from aaa_platform import explore as qa_explore
from aaa_platform import ies as ies_profiles
from aaa_platform import lipsync as audio_lipsync
from aaa_platform import loudness as audio_loudness
from aaa_platform import patch as patch_tools
from aaa_platform import physics_bench as phys_bench
from aaa_platform import reference as lighting_reference
from aaa_platform import scene_diff as scene_diff_mod
from aaa_platform import survey as reality
from aaa_platform import ui_audit as ui_auditor
from aaa_platform.audit import DEFAULT_MAX_MATERIALS, DEFAULT_MAX_TEXELS_PER_METER, AssetAuditor
from aaa_platform.baselines import BaselineStore
from aaa_platform.blender import Blender
from aaa_platform.config import PINNED_BLENDER, PINNED_GODOT, Settings
from aaa_platform.errors import AaaError
from aaa_platform.export import Exporter
from aaa_platform.godot import (
    BAKE_QUALITIES,
    DEFAULT_RESOLUTION,
    Godot,
    RunManager,
    lfs_message,
    lfs_pointers,
    new_run_id,
    require_lfs_files,
)
from aaa_platform.perf_gate import DEFAULT_BASELINE_REPEATS, DEFAULT_REPEATS, PerfGate, load_budget
from aaa_platform.validate import DEFAULT_MAX_TEXTURE, AssetValidator

SEAM_EPSILON = 1e-5  # 10 um: far below anything a player could see move
SEAM_THRESHOLD = 0.98
STABILITY_FRAMES = 30  # half a second at 60 fps: TAA history and grain cycles play out
GHOST_SETTLE_FRAMES = 30  # GHOST holds the last dolly pose this long before it takes the settled frame
# GHOST in pixels: the trail behind the test bar is where the moving frame differs from the settled one by more
# than GHOST_LEVEL, columns averaged over the bar's height and smoothed over the board's stripe period (6 px: a
# light stripe the trail crosses can match by chance).
GHOST_PERIOD = 6
GHOST_LEVEL = 0.02
SKY_DAY = "2026-10-28"  # two days after full moon: it is up at dawn and rises in the evening, so the lamps switch twice
MOTION_BLUR_CASES = ("object", "cross", "pan", "foreground", "still", "cut", "camera_off", "object_off")
MOTION_BLUR_MODES = ("off", "msaa", "taa", "fsr2")
DOF_CASES = ("ramp", "lamps", "bar", "near", "ground")
DOF_MODES = ("off", "msaa2", "msaa", "taa")


def pair_ssim(paths: list[Path]) -> tuple[list[float], Any]:
    """Luminance SSIM of each frame against the next (float32: a third of the work of RGB SSIM, and flicker shows
    in brightness), and the last frame's luminance."""
    from skimage.metrics import structural_similarity

    previous = image_compare.luminance(image_compare.load(paths[0])).astype(np.float32)
    pairs: list[float] = []
    for path in paths[1:]:
        current = image_compare.luminance(image_compare.load(path)).astype(np.float32)
        pairs.append(float(structural_similarity(previous, current, data_range=1.0)))  # type: ignore[no-untyped-call]
        previous = current
    return pairs, previous


def pair_pop(pairs: list[float]) -> dict[str, Any]:
    """POP: how far the worst pair's SSIM lies below the median pair's."""
    median, worst = float(np.median(pairs)), int(np.argmin(pairs))
    return {
        "pop": round(max(0.0, median - pairs[worst]), 5),
        "median_pair_ssim": round(median, 5),
        "worst_pair": [worst, worst + 1],
        "worst_pair_ssim": round(pairs[worst], 5),
    }


def check_stability_args(frames: int, dolly: float, region: tuple[float, ...] | None = None) -> None:
    """Refuses stability arguments before a run is started for them. Three frames at least: POP compares a pair
    with the median of the others."""
    if not 3 <= frames <= 600:
        raise AaaError("bad_frames", "frames must be 3 to 600.")
    if not 0.0 <= dolly <= 1.0:
        raise AaaError("bad_dolly", "dolly is metres a frame: 0 (still) to 1.")
    if region is not None and not (
        len(region) == 4 and 0.0 <= region[0] < region[2] <= 1.0 and 0.0 <= region[1] < region[3] <= 1.0
    ):
        raise AaaError("bad_region", "region is left, top, right, bottom as shares of the frame, 0 to 1.")


class Platform:
    def __init__(self, settings: Settings | None = None) -> None:
        self.settings = settings or Settings.load()
        self.godot = Godot(self.settings)
        self.blender = Blender(self.settings)
        self.runs = RunManager(self.settings)
        self.baselines = BaselineStore(self.settings)
        self.gate = PerfGate(self.settings)
        self.exporter = Exporter(self.settings, self.godot)
        self.validator = AssetValidator(self.settings, self.godot)
        self.auditor = AssetAuditor(self.settings)

    # --- environment ----------------------------------------------------------------------------------------

    def doctor(self) -> dict[str, Any]:
        """What is installed and found, and what is missing, without failing on the first gap."""
        checks: dict[str, Any] = {}

        def check(name: str, probe: Any) -> None:
            try:
                checks[name] = {"ok": True, "value": probe()}
            except AaaError as error:
                checks[name] = {"ok": False, "code": error.code, "message": error.message}

        check("godot", self.godot.version)
        check("blender", self.blender.version)
        check("project", lambda: str(self.settings.require_project()))
        if checks["project"]["ok"] and (pointers := lfs_pointers(self.settings.require_project(), needed_only=True)):
            checks["git_lfs"] = {"ok": False, "code": "lfs_pointers", "message": lfs_message(pointers)}
        checks["display"] = {
            "ok": self.settings.display == "native" or shutil.which("xvfb-run") is not None,
            "value": self.settings.display,
        }
        godot_version = checks["godot"].get("value", "")
        if checks["godot"]["ok"] and not str(godot_version).startswith(PINNED_GODOT):
            checks["godot"]["warning"] = f"pinned version is {PINNED_GODOT}"
        blender_version = checks["blender"].get("value", "")
        if checks["blender"]["ok"] and not str(blender_version).removeprefix("Blender ").startswith(PINNED_BLENDER):
            checks["blender"]["warning"] = f"pinned version is {PINNED_BLENDER}"
        return {
            "ok": all(c["ok"] for c in checks.values()),
            "checks": checks,
            "root": str(self.settings.root),
            "artifacts": str(self.settings.artifacts),
        }

    # --- assets and scenes ----------------------------------------------------------------------------------

    def export_kit(self, script: str, out: str, seed: int | None = None, blend: str | None = None) -> dict[str, Any]:
        return self.blender.export_kit(
            self._script(script),
            self._path(out, write=True),
            seed=seed,
            blend=self._path(blend, write=True) if blend else None,
        )

    def blender_script(self, script: str, args: list[str] | None = None) -> dict[str, Any]:
        return self.blender.run_script(self._script(script), args)

    def validate(self, under: list[str] | None = None, max_texture: int = DEFAULT_MAX_TEXTURE) -> dict[str, Any]:
        """Broken references, files that fail to load, textures over budget, stale imports."""
        return self.validator.validate(under, max_texture)

    def ui_audit(
        self,
        scene: str,
        out: str | None = None,
        expansion: float = ui_auditor.DEFAULT_EXPANSION,
        rendered: bool = False,
    ) -> dict[str, Any]:
        """Walks gamepad focus across a UI scene, checks popup focus restoration, swaps in pseudo-localized text to
        catch clipped labels, checks screen-reader names, and draws a focus map with faults marked (G22, G23)."""
        folder = (
            self._path(out, write=True)
            if out
            else self.settings.artifacts / "ui_audit" / Path(scene.removeprefix("res://")).stem
        )
        return ui_auditor.audit_scene(self.godot, scene, folder, expansion=expansion, rendered=rendered)

    def audit(
        self,
        under: list[str] | None = None,
        *,
        max_texture: int = DEFAULT_MAX_TEXTURE,
        max_materials: int = DEFAULT_MAX_MATERIALS,
        max_texels_per_meter: float = DEFAULT_MAX_TEXELS_PER_METER,
        use_cache: bool = True,
        strict: bool = False,
    ) -> dict[str, Any]:
        """Space- and time-waste audit extending validate: unused/unsure assets, duplicates, oversized or
        uncompressed/unmipmapped textures, meshes without LODs, too many materials, and empty _process scripts."""
        return self.auditor.audit(
            under,
            max_texture=max_texture,
            max_materials=max_materials,
            max_texels_per_meter=max_texels_per_meter,
            use_cache=use_cache,
            strict=strict,
        )

    def import_assets(self) -> dict[str, Any]:
        # Fetch first, as every other Godot command does (Godot.ensure_imported): a fresh clone has the downloads'
        # tracked .import files but not the downloads, and the import fails on each of them until they are fetched.
        require_lfs_files(self.settings.require_project())  # before the downloads: they would be wasted
        if assets.missing(self.settings.require_project()):
            assets.AssetLibrary(self.settings).fetch()
        return self.godot.import_assets()

    def build(self, script: str, args: list[str] | None = None, *, rendered: bool = False) -> dict[str, Any]:
        return self.godot.run_script(script, args, rendered=rendered)

    def edit_scene(
        self,
        scene: str,
        ops: list[dict[str, Any]],
        save: bool = True,
        create: bool = False,
        root_type: str = "Node3D",
        save_as: str | None = None,
    ) -> dict[str, Any]:
        return self.godot.edit_scene(scene, ops, save, create=create, root_type=root_type, save_as=save_as)

    def scene_diff(self, a: str, b: str) -> dict[str, Any]:
        """Human-readable semantic diff of two Godot text scenes (.tscn), without launching Godot."""
        return scene_diff_mod.diff_files(self._path(a), self._path(b))

    def scene_merge(self, base: str, ours: str, theirs: str, out: str | None = None) -> dict[str, Any]:
        """Three-way semantic merge of Godot text scenes (.tscn); writes ``out`` only when there are no conflicts."""
        out_path = self._path(out, write=True) if out is not None else None
        result = scene_diff_mod.merge_files(self._path(base), self._path(ours), self._path(theirs), out=out_path)
        if out_path is not None and result.get("ok"):
            result.pop("merged", None)
        return result

    def bake(self, scene: str, quality: str | None = None, texel_scale: float | None = None) -> dict[str, Any]:
        return self.godot.bake(scene, quality=quality, texel_scale=texel_scale)

    def blockout_bake(
        self,
        scene: str,
        out: str | None = None,
        *,
        node: str = "",
        texel_size: float = blockout.DEFAULT_TEXEL_SIZE,
    ) -> dict[str, Any]:
        """Merges `AaaBlockout` nodes in `scene` into one static mesh with collision, lightmap UVs and level metres."""
        return blockout.bake(self.godot, scene, out, node=node, texel_size=texel_size)

    def export(
        self, target: str = "linux", mode: str = "release", preset: str | None = None, smoke_seconds: float | None = 3.0
    ) -> dict[str, Any]:
        return self.exporter.export(target, mode=mode, preset=preset, smoke_seconds=smoke_seconds)

    def export_templates(self) -> dict[str, Any]:
        return self.exporter.templates()

    # --- runs -----------------------------------------------------------------------------------------------

    def playtest(
        self,
        *,
        shots: bool = True,
        route: str | None = "",
        perf_seconds: float | None = None,
        smoke_seconds: float | None = None,
        quality: str = "medium",
        resolution: tuple[int, int] = DEFAULT_RESOLUTION,
        overrides: list[str] | None = None,
        headless: bool = False,
        timeout: float | None = None,
        scene: str | None = None,
        spot: str | None = None,
        record_fps: int | None = None,
        keep_frames: bool = False,
        camera_path: str | None = None,
        camera_preroll: int | None = None,
        camera_samples: int = 1,
        camera_shutter: float = 180.0,
        camera_fstop: float | None = None,
    ) -> dict[str, Any]:
        return self.godot.playtest(
            camera_path=camera_path,
            camera_preroll=camera_preroll,
            camera_samples=camera_samples,
            camera_shutter=camera_shutter,
            camera_fstop=camera_fstop,
            shots=shots,
            route=route,
            perf_seconds=perf_seconds,
            smoke_seconds=smoke_seconds,
            quality=quality,
            resolution=resolution,
            overrides=overrides,
            headless=headless,
            timeout=timeout,
            scene=scene,
            spot=spot,
            record_fps=record_fps,
            keep_frames=keep_frames,
        )

    def explore(
        self,
        scene: str | None = None,
        *,
        minutes: float = 10.0,
        seed: int = 0,
        cell_size: float = 1.5,
        fall_depth: float = 6.0,
        stop_when_explored: bool = False,
        quality: str = "medium",
        resolution: tuple[int, int] = DEFAULT_RESOLUTION,
        headless: bool = False,
        out: str | None = None,
        timeout: float | None = None,
    ) -> dict[str, Any]:
        """Runs the exploratory QA bot (`addons/aaa_harness/explorer.gd`) on `scene` for up to `minutes` of game
        time, renders the annotated coverage map PNG with marked faults, and returns the report."""
        qa_explore.check_args(minutes, cell_size, fall_depth)
        if scene is not None:
            self.settings.inside_project(scene)
        out_dir = self._path(out, write=True) if out else None
        run_report = self.godot.explore(
            scene=scene,
            minutes=minutes,
            seed=seed,
            cell_size=cell_size,
            fall_depth=fall_depth,
            stop_when_explored=stop_when_explored,
            quality=quality,
            resolution=resolution,
            headless=headless,
            timeout=timeout,
        )
        artifacts = Path(run_report["artifacts"])
        explore_json = artifacts / "explore.json"
        if not explore_json.is_file():
            raise AaaError("explore_failed", "The explore run wrote no explore.json.", artifacts=str(artifacts))
        explore_data: dict[str, Any] = json.loads(explore_json.read_text(encoding="utf-8"))
        destination = out_dir if out_dir is not None else artifacts
        destination.mkdir(parents=True, exist_ok=True)
        coverage_map = qa_explore.render_coverage_map(
            explore_data,
            destination / "coverage_map.png",
            title=f"Explore: {scene or 'main'} (seed {seed})",
        )
        if out_dir is not None and out_dir != artifacts:
            shutil.copy2(explore_json, out_dir / "explore.json")
            explore_json = out_dir / "explore.json"
        return qa_explore.summarize(
            run_report,
            explore_data,
            scene=scene,
            minutes=minutes,
            coverage_map=coverage_map,
            explore_json=explore_json,
        )

    def session(
        self,
        requests: list[dict[str, Any]],
        *,
        quality: str = "medium",
        resolution: tuple[int, int] = DEFAULT_RESOLUTION,
        headless: bool = False,
        keep_going: bool = False,
    ) -> dict[str, Any]:
        """Starts a live run, sends ``requests`` in order, stops it. Stops at the first failure unless
        ``keep_going``. For callers that cannot hold a run open between calls (the CLI)."""
        started = self.runs.start(quality=quality, resolution=resolution, headless=headless)
        run_id = started["run_id"]
        replies: list[dict[str, Any]] = []
        ok = True
        try:
            for request in requests:
                try:
                    replies.append({"op": request.get("op"), "ok": True, "result": self.runs.request(run_id, request)})
                except AaaError as error:
                    ok = False
                    replies.append({"op": request.get("op"), **error.to_dict()})
                    if not keep_going:
                        break
        finally:
            stopped = self.runs.stop(run_id)
        return {"ok": ok, "run_id": run_id, "replies": replies, "stopped": stopped}

    # --- images ---------------------------------------------------------------------------------------------

    def graffiti(
        self, text: str, seed: int = 0, out: str | None = None, size: tuple[int, int] = (1024, 512), age: float = 0.5
    ) -> dict[str, Any]:
        """A spray-painted tag as an RGBA decal texture (see decals.graffiti)."""
        name = f"graffiti_{text.lower()}_{seed}.png"
        destination = self._path(out, write=True) if out else self.settings.artifacts / "decals" / name
        return decals.graffiti(text, seed, destination, size=size, age=age)

    def leaf(self, seed: int = 0, out: str | None = None, size: int = 256) -> dict[str, Any]:
        """An ivy leaf as an RGBA texture for foliage cards (see decals.leaf)."""
        destination = self._path(out, write=True) if out else self.settings.artifacts / "decals" / f"leaf_{seed}.png"
        return decals.leaf(seed, destination, size)

    def leaf_atlas(self, recipe: str, out: str) -> dict[str, Any]:
        """An albedo and a normal leaf atlas cut from scanned plant sheets by a JSON recipe (see foliage.build);
        ``out`` is a path prefix."""
        return foliage.build(self._path(recipe), self._path(out, write=True))

    def grow_tree(self, recipe: str, out: str, seed: int = 0) -> dict[str, Any]:
        """Grows a tree of a species nobody has scanned from a JSON recipe (treegrow.py) and writes it as a .glb."""
        target = self._path(out, write=True)
        if target.suffix != ".glb":
            raise AaaError("bad_request", "out must be a .glb path.")
        return treegrow.build(self._path(recipe), target, seed)

    def impostor(
        self,
        model: str,
        out: str | None = None,
        frames: int = impostors.DEFAULT_FRAMES,
        frame_size: int = impostors.DEFAULT_FRAME_SIZE,
        shade_density: float = 0.0,
    ) -> dict[str, Any]:
        """Bakes an octahedral impostor of a model (impostors.py): atlases and a scene at ``out`` (a res:// prefix,
        default res://impostors/<model name>)."""
        prefix = out or "res://impostors/" + Path(model.removeprefix("res://")).stem
        return impostors.bake(self.godot, model, prefix, frames, frame_size, shade_density)

    def tile_wear(self, prefix: str, seed: int = 0, tile_pixels: int = 256, grime_pixels: int = 2048) -> dict[str, Any]:
        """Worn ceramic tile (tilewear.py) for tile_surface.gdshaderinc: ``<prefix>_shape.png`` and
        ``<prefix>_look.png`` (texture arrays of 64 tiles, sound to gone) and ``<prefix>_grime.png``."""
        # The files land beside the prefix, so it is their folder and names that must be in scope, not only the prefix.
        path = self._path(prefix, write=True)
        self.settings.writable(path.with_name(path.name + "_shape.png"))
        return tilewear.generate(path, seed, tile_pixels, grime_pixels)

    def scan_material(
        self,
        albedo: str,
        out: str,
        *,
        source: str,
        author: str,
        licence: str,
        normal: str | None = None,
        height: str | None = None,
        roughness: str | None = None,
        max_clamp: float = scan.DEFAULT_MAX_CLAMP,
        tile: bool = True,
    ) -> dict[str, Any]:
        """Turns a photo-scanned material (scan.py) into de-lit, range-checked, tileable PNGs and a provenance
        JSON record at ``out`` (a res:// or file prefix)."""
        albedo_path = self._path(albedo)
        normal_path = self._path(normal) if normal else None
        height_path = self._path(height) if height else None
        roughness_path = self._path(roughness) if roughness else None
        prefix = self._path(out, write=True)
        # The files land beside the prefix, so their folder and sibling names must stay inside writable scope.
        self.settings.writable(prefix.with_name(prefix.name + "_albedo.png"))
        return scan.ingest(
            albedo_path,
            prefix,
            source=source,
            author=author,
            licence=licence,
            normal=normal_path,
            height=height_path,
            roughness=roughness_path,
            max_clamp=max_clamp,
            tile=tile,
        )

    def splats(
        self,
        ply: str,
        out: str | None = None,
        min_opacity: float = splats.DEFAULT_MIN_OPACITY,
        source: str = "",
        author: str = "",
        licence: str = "",
    ) -> dict[str, Any]:
        """Converts a standard 3DGS binary PLY to Godot-space ``ASP1`` binary format (splats.py), rotating positions,
        quaternions and spherical harmonics to Godot's axes and dropping splats below ``min_opacity``."""
        ply_path = self._path(ply)
        destination = (
            self._path(out, write=True) if out else self.settings.artifacts / "splats" / f"{ply_path.stem}.splat"
        )
        return splats.convert_ply(
            ply_path, destination, min_opacity=min_opacity, source=source, author=author, licence=licence
        )

    def data_check(self, manifest: str) -> dict[str, Any]:
        """Validates every CSV/JSON game data table in ``manifest`` against its schema and cross-table links."""
        manifest_path = self._path(manifest)
        return tables.check_tables(manifest_path, readable=self.settings.readable)

    def data_build(self, manifest: str, out: str | None = None) -> dict[str, Any]:
        """Validates every table in ``manifest`` and compiles them into one compact ``.aaatab`` binary."""
        manifest_path = self._path(manifest)
        destination = (
            self._path(out, write=True)
            if out
            else self.settings.writable(self.settings.artifacts / "tables" / f"{manifest_path.stem}.aaatab")
        )
        return tables.build_tables(manifest_path, destination, readable=self.settings.readable)

    def foliage_reduce(
        self,
        source: str,
        out: str,
        alpha: str | None = None,
        only: str = "",
        leaf_triangles: int = 80_000,
        wood_triangles: int = 30_000,
        seed: int = 0,
    ) -> dict[str, Any]:
        """A light game model (.glb) from a heavy scanned plant (.gltf or .glb): a seeded share of its leaves as small
        curved cards scaled up to hold the crown's cover, decimated wood, the origin at the foot of the trunk.
        ``alpha`` is the leaves' alpha map when the source leaves it out (Poly Haven's glTF does), ``only`` picks one
        plant of a set by part of its name."""
        if leaf_triangles < 4 or wood_triangles < 1:
            raise AaaError("bad_request", "leaf_triangles must be 4 or more and wood_triangles 1 or more.")
        target = self._path(out, write=True)
        if target.suffix != ".glb":
            raise AaaError("bad_request", "out must be a .glb path.")
        args = ["--source", str(self._path(source)), "--out", str(target), "--object", only, "--seed", str(seed)]
        args += ["--leaf-triangles", str(leaf_triangles), "--wood-triangles", str(wood_triangles)]
        if alpha:
            args += ["--alpha", str(self._path(alpha))]
        report = self.blender.run_script(self.settings.root / "blender" / "foliage_reduce.py", args)
        line = next((text for text in report["lines"] if text.startswith("ASSET ")), None)
        if line is None:
            raise AaaError("foliage_empty", "foliage_reduce.py wrote no model.", log=report["log"])
        stats = {key: float(value) for key, value in (part.split("=") for part in line.split() if "=" in part)}
        return {"ok": True, "model": str(target), "seconds": report["seconds"], "log": report["log"], **stats}

    def wear(self, scene: str, out: str | None = None, voxel: float | None = None) -> dict[str, Any]:
        """Bakes a scene's geometry-driven wear volume (wear.py) to ``out`` (res:// prefix, default the scene's
        path + ``_wear``): a 3D texture of crevices, run-off, rust run-off and sky exposure for its shaders."""
        return wear.bake(self.godot, scene, out, voxel)

    def wetness(self, scene: str, out: str | None = None) -> dict[str, Any]:
        """Solves where rain water stands on each AaaWetnessMap floor of a scene (wetness.py) and writes one map per
        node to ``out`` + ``_<node name>`` (res:// prefix, default the scene's path + ``_wetness``)."""
        return wetness.bake(self.godot, scene, out)

    def ghost_trail(
        self, speed: float = 8.0, modes: list[str] | None = None, alpha: bool = False, out: str | None = None
    ) -> dict[str, Any]:
        """GHOST in pixels (P1): the anti-aliasing test scene (ghost_trail.gd), a thin bright bar sliding over a
        striped board at ``speed`` pixels a frame, once per AA mode. Each mode's last moving frame is compared with
        the same pose once its history has settled; the trail is how far behind the bar's trailing edge the
        difference reaches, its farthest column (columns averaged over the bar's height, smoothed over one stripe
        period, above 0.02), gaps included.
        ``alpha`` makes the bar transparent (Godot draws no motion vectors for it)."""
        modes = modes or ["off", "taa", "fxaa", "smaa"]
        if (
            not modes
            or any(mode not in ("off", "taa", "fxaa", "smaa") for mode in modes)
            or len(set(modes)) < len(modes)
        ):
            raise AaaError("bad_request", "modes are off, taa, fxaa and smaa, each once.")
        if not math.isfinite(speed) or not 0 < speed <= 16:
            raise AaaError("bad_request", "speed is 0 to 16 pixels a frame.")
        folder = self._path(out, write=True) if out else self.settings.artifacts / "ghost_trail"
        args = [str(folder), str(speed), ",".join(modes)] + (["alpha"] if alpha else [])
        lines = self.build("res://addons/aaa_render/ghost_trail.gd", args, rendered=True)["lines"]
        marker = "BUILD GHOSTTRAIL "
        found = next((line for line in lines if line.startswith(marker)), None)
        if found is None:
            raise AaaError("ghost_failed", "ghost_trail.gd printed no result.", tail=lines[-20:])
        report: dict[str, Any] = {"ok": True, "speed": speed, "alpha": alpha, "modes": {}, "folder": str(folder)}
        for mode, run in json.loads(found[len(marker) :])["modes"].items():
            moving = image_compare.luminance(image_compare.load(Path(run["moving"])))
            settled = image_compare.luminance(image_compare.load(Path(run["settled"])))
            rows = slice(int(run["bar_top"]) + 4, int(run["bar_bottom"]) - 4)
            floor_frame = image_compare.luminance(image_compare.load(Path(run["floor"])))
            columns = np.abs(moving - settled)[rows].mean(axis=0)
            smooth = np.convolve(columns, np.ones(GHOST_PERIOD) / GHOST_PERIOD, mode="same")
            # Noise floor: two settled frames 16 frames apart (the same jitter phase); a trail must clear it too.
            floor_columns = np.abs(settled - floor_frame)[rows].mean(axis=0)
            floor = float(np.max(np.convolve(floor_columns, np.ones(GHOST_PERIOD) / GHOST_PERIOD, mode="same")))
            edge = min(int(np.floor(run["bar_left"])) - 1, len(smooth))  # the first column behind the bar
            # Only the bar's own path can hold its trail: from where it started to its trailing edge.
            path_start = max(0, int(np.floor(run["start_px"])))
            # The farthest smeared column on that path: fast motion leaves a clean gap right behind the bar (the
            # history there was rejected) with the smear further back, so the trail is not only the run touching it.
            smeared = path_start + np.flatnonzero(smooth[path_start:edge] > GHOST_LEVEL + floor)
            start = int(smeared[0]) if len(smeared) else edge
            behind = columns[start:edge] if start < edge else np.zeros(1)
            report["modes"][mode] = {
                "trail_px": edge - start,
                "trail_frames": round((edge - start) / speed, 1),  # how many frames of motion the trail spans
                "trail_mean_difference": round(float(behind.mean()), 4),
                "noise_floor": round(floor, 4),
                "moving": run["moving"],
                "settled": run["settled"],
            }
        return report

    def motion_blur(
        self,
        cases: list[str] | None = None,
        modes: list[str] | None = None,
        speed: float = 32.0,
        shutter: float = 180.0,
        samples: int | None = None,
        out: str | None = None,
    ) -> dict[str, Any]:
        """AaaMotionBlur against the truth (P6): test scenes moving at ``speed`` pixels a frame (motion_blur_check.gd),
        drawn with and without the effect and as the mean of 32 poses over the open shutter (motion_blur.py). Per case
        and mode: how much closer to the truth the blur brings the frame, GHOST in pixels past the true smear's end,
        and, where nothing may change, the largest change."""
        cases = cases or list(MOTION_BLUR_CASES)
        modes = modes or list(MOTION_BLUR_MODES)
        for asked, known, what in ((cases, MOTION_BLUR_CASES, "cases"), (modes, MOTION_BLUR_MODES, "modes")):
            if any(name not in known for name in asked) or len(set(asked)) < len(asked):
                raise AaaError("bad_request", f"{what} are {', '.join(known)}, each once.")
        if not math.isfinite(speed) or not 0 < speed <= 64:
            raise AaaError("bad_request", "speed is 0 to 64 pixels a frame.")
        if not math.isfinite(shutter) or not 0 <= shutter <= 360:
            raise AaaError("bad_request", "shutter is 0 to 360 degrees.")
        if samples is not None and not 1 <= samples <= 64:
            raise AaaError("bad_request", "samples is 1 to 64.")
        folder = self._path(out, write=True) if out else self.settings.artifacts / "motion_blur"
        args = [str(folder), ",".join(cases), ",".join(modes), str(speed), str(shutter)]
        if samples is not None:
            args.append(str(samples))
        lines = self.build("res://addons/aaa_render/motion_blur_check.gd", args, rendered=True)["lines"]
        marker = "BUILD MOTIONBLUR "
        found = next((line for line in lines if line.startswith(marker)), None)
        if found is None:
            raise AaaError("motion_blur_failed", "motion_blur_check.gd printed no result.", tail=lines[-20:])
        measured = motion_blur.measure(json.loads(found[len(marker) :]), folder)
        return {"ok": True, "speed": speed, "shutter": shutter, "cases": measured, "folder": str(folder)}

    def dof(
        self,
        cases: list[str] | None = None,
        modes: list[str] | None = None,
        f_stop: float = 1.4,
        points: int = 256,
        out: str | None = None,
    ) -> dict[str, Any]:
        """AaaDepthOfField against the truth (P5): the scene in slices/dof drawn sharp, with the effect, with Godot's
        own depth of field and as the mean of ``points`` sharp pictures from all over the lens (dof_check.gd), then
        measured (depth_of_field.py): error, disc diameter and light, halo beside a sharp edge, what stays sharp."""
        cases = cases or list(DOF_CASES)
        # 2x is asked for by name: software Vulkan (llvmpipe) hands shaders an empty 2x depth buffer.
        modes = modes or [mode for mode in DOF_MODES if mode != "msaa2"]
        for asked, known, what in ((cases, DOF_CASES, "cases"), (modes, DOF_MODES, "modes")):
            if any(name not in known for name in asked) or len(set(asked)) < len(asked):
                raise AaaError("bad_request", f"{what} are {', '.join(known)}, each once.")
        if not math.isfinite(f_stop) or not 1.0 <= f_stop <= 32.0:
            raise AaaError("bad_request", "f_stop is 1 to 32.")
        if not 16 <= points <= 1024:
            raise AaaError("bad_request", "points is 16 to 1024.")
        folder = self._path(out, write=True) if out else self.settings.artifacts / "dof"
        args = [str(folder), ",".join(cases), ",".join(modes), str(f_stop), str(points)]
        lines = self.build("res://slices/dof/dof_check.gd", args, rendered=True)["lines"]
        marker = "BUILD DOF "
        found = next((line for line in lines if line.startswith(marker)), None)
        if found is None:
            raise AaaError("dof_failed", "dof_check.gd printed no result.", tail=lines[-20:])
        run = json.loads(found[len(marker) :])
        measured = depth_of_field.measure(run, folder)
        extras = depth_of_field.extras(run, folder)
        report = {"ok": True, "f_stop": f_stop, "points": points, "cases": measured, "extras": extras}
        (folder / "report.json").write_text(json.dumps(report, indent=1))
        return {**report, "folder": str(folder)}

    def impostor_swap(self, model: str, impostor: str, fade: str = "off", out: str | None = None) -> dict[str, Any]:
        """POP at the model-to-impostor swap (G2): the model drawn up to a swap distance and the impostor past it,
        the camera dollying through it (impostor_check.gd swap); POP is the worst frame pair's SSIM drop below the
        median pair, as in ``stability``; ``swap_window`` is the frames where Godot swaps or crossfades. ``fade``
        "off" swaps in one frame; "self" dither-fades the impostor over the margin while the model pops;
        "dependencies" crossfades both (Godot's VISIBILITY_RANGE_FADE_* modes)."""
        if fade not in ("off", "self", "dependencies"):
            raise AaaError("bad_request", "fade must be off, self or dependencies.")
        folder = (
            self._path(out, write=True)
            if out
            else self.settings.artifacts / "impostor_swap" / f"{Path(model).stem}_{fade}"
        )
        lines = self.build(
            "res://addons/aaa_render/impostor_check.gd", ["swap", model, impostor, str(folder), fade], rendered=True
        )["lines"]
        marker = "BUILD IMPOSTORSWAP "
        found = next((line for line in lines if line.startswith(marker)), None)
        if found is None:
            raise AaaError("swap_failed", "impostor_check.gd printed no result.", tail=lines[-20:])
        run = json.loads(found[len(marker) :])
        paths = [Path(p) for p in run["frames"]]
        pairs, _ = pair_ssim(paths)
        median = float(np.median(pairs))
        worst = int(np.argmin(pairs))
        # Godot swaps a hard (fade off) range at distance + margin moving out (the margin is hysteresis), and
        # crossfades over distance - margin .. distance + margin: the frames that window covers.
        reach = run["camera_distance"]
        window = [
            next((i for i, d in enumerate(reach) if d >= run["swap_distance"] + edge * run["margin"]), None)
            for edge in ((1,) if fade == "off" else (-1, 1))
        ]
        worst_compare = image_compare.compare(paths[worst], paths[worst + 1], folder / "worst_pair")
        report = {
            "ok": True,
            "fade": fade,
            "pop": round(max(0.0, median - pairs[worst]), 5),
            "median_pair_ssim": round(median, 5),
            "worst_pair": [worst, worst + 1],
            "worst_pair_ssim": round(pairs[worst], 5),
            "swap_window": window,
            "swap_distance": round(run["swap_distance"], 3),
            "margin": round(run["margin"], 3),
            "pair_ssim": [round(value, 5) for value in pairs],
            "worst_side_by_side": worst_compare["side_by_side"],
            "folder": str(folder),
        }
        (folder / "swap.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
        return report

    def body_bench(
        self,
        bodies: list[str],
        counts: list[int] | None = None,
        seconds: float = 4.0,
        size: tuple[int, int] = (1920, 1080),
        jumps: bool = True,
        out: str | None = None,
    ) -> dict[str, Any]:
        """People that build_body.py made (folders), walking in rows from 1.6 m on, in crowds of ``counts``: frame, GPU
        and CPU times, triangles, vertices and video memory with the full body for everybody, with the finest level,
        with each its own level, and with the joint helpers on for everybody. ``jumps`` measures how far the picture
        jumps at each change of level, as ``lod_pop`` does. It makes a project of its own in ``out``."""
        folder = self._path(out, write=True) if out else self.settings.artifacts / "body_bench"

        def run(settings: Settings, script: str, args: list[str]) -> list[str]:
            here = Platform(settings)
            here.import_assets()
            return list(here.build(script, args, rendered=True)["lines"])

        paths = [self._path(body) for body in bodies]
        return people_bench.bench(
            self.settings, run, pair_ssim, paths, folder, counts or [1, 10, 25, 50], seconds, size, jumps
        )

    def lod_pop(self, model: str, threshold: float = 1.0, out: str | None = None) -> dict[str, Any]:
        """POP at a mesh's automatic LOD switches (G1): the model alone, the camera dollying away from it (1.8 to
        24 radii, geometric steps), twice: at the viewport LOD threshold (pixels of error, Godot's default 1) and
        with LODs off (threshold 0). The triangles drawn each frame mark the switches exactly. ``pop`` is the worst
        frame pair's SSIM drop below the median, as in ``stability``; ``switches`` give each switch's pair SSIM
        against the same pair at full detail, so the drop the swap itself adds is ``switch_drop``."""
        if not math.isfinite(threshold) or threshold <= 0:
            raise AaaError("bad_request", "threshold must be above 0 pixels (0 turns LODs off; that is the baseline).")
        folder = self._path(out, write=True) if out else self.settings.artifacts / "lod_pop" / Path(model).stem
        lines = self.build("res://addons/aaa_render/lod_pop.gd", [model, str(folder), str(threshold)], rendered=True)[
            "lines"
        ]
        marker = "BUILD LODPOP "
        found = next((line for line in lines if line.startswith(marker)), None)
        if found is None:
            raise AaaError("lod_pop_failed", "lod_pop.gd printed no result.", tail=lines[-20:])
        lod, full = json.loads(found[len(marker) :])["runs"]  # the threshold's run, then LODs off
        if full["threshold"] != 0:
            raise AaaError("lod_pop_failed", "lod_pop.gd's second run is not the LODs-off one.", runs=len(lod))
        scored: dict[str, dict[str, Any]] = {}
        for name, run in (("lod", lod), ("full_detail", full)):
            pairs, _ = pair_ssim([Path(p) for p in run["frames"]])
            median = float(np.median(pairs))
            scored[name] = {"pairs": pairs, "median": median, "worst": int(np.argmin(pairs))}
        triangles = lod["triangles"]
        switches = [
            {
                "pair": [i, i + 1],
                "distance_radii": round(lod["distance_radii"][i + 1], 2),
                "triangles": [triangles[i], triangles[i + 1]],
                "pair_ssim": round(scored["lod"]["pairs"][i], 5),
                "full_detail_pair_ssim": round(scored["full_detail"]["pairs"][i], 5),
                "switch_drop": round(max(0.0, scored["full_detail"]["pairs"][i] - scored["lod"]["pairs"][i]), 5),
            }
            for i in range(len(triangles) - 1)
            if triangles[i] != triangles[i + 1]
        ]
        lod_scored, full_scored = scored["lod"], scored["full_detail"]
        worst = lod_scored["worst"]
        frames = [Path(p) for p in lod["frames"]]
        report = {
            "ok": True,
            "model": model,
            "threshold": threshold,
            "pop": round(max(0.0, lod_scored["median"] - lod_scored["pairs"][worst]), 5),
            "full_detail_pop": round(max(0.0, full_scored["median"] - min(full_scored["pairs"])), 5),
            "worst_pair": [worst, worst + 1],
            "switches": switches,
            "worst_switch_drop": max((s["switch_drop"] for s in switches), default=0.0),
            "triangles": {
                "first": triangles[0],
                "last": triangles[-1],
                "full_detail_first": full["triangles"][0],
                "full_detail_last": full["triangles"][-1],
            },
            "worst_side_by_side": image_compare.compare(frames[worst], frames[worst + 1], folder / "worst_pair")[
                "side_by_side"
            ],
            "folder": str(folder),
        }
        (folder / "lod_pop.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
        return report

    def lod_gate(self, paths: list[str], max_drop: float = 0.02, threshold: float = 1.0) -> dict[str, Any]:
        """The LOD gate (G1): ``lod_pop`` for every model under ``paths`` (res:// folders or models) imported with
        automatic LODs (``meshes/generate_lods=true`` in its .import), worst switch first. ``ok`` is false when any
        model's ``worst_switch_drop`` is over ``max_drop`` (G1's POP budget, 0.02) or its run failed."""
        if not paths:
            raise AaaError("bad_request", "Give at least one res:// folder or model.")
        if not math.isfinite(max_drop) or not 0 < max_drop <= 1:
            raise AaaError("bad_request", "max_drop is an SSIM drop above 0 and at most 1.")
        if not math.isfinite(threshold) or threshold <= 0:
            raise AaaError("bad_request", "threshold must be above 0 pixels (0 turns LODs off; that is the baseline).")
        project = self.settings.project.resolve()
        models: list[str] = []
        for path in paths:
            target = self.settings.inside_project(path)
            if not target.exists():
                raise AaaError("not_found", f"Nothing at {path}.")
            imports = (
                [target.with_name(target.name + ".import")] if target.is_file() else sorted(target.rglob("*.import"))
            )
            for found in imports:
                if not found.is_file() or not found.resolve().is_relative_to(project):
                    continue  # missing, or a link out of the project: not read
                if AssetValidator.has_lods(found.read_text(encoding="utf-8", errors="replace")):
                    model = "res://" + found.resolve().relative_to(project).as_posix().removesuffix(".import")
                    if model not in models:
                        models.append(model)
        if not models:
            raise AaaError("not_found", "No model imported with automatic LODs under the paths given.", paths=paths)
        results: list[dict[str, Any]] = []
        for model in models:
            # Flattening separators aliases kit/door.glb with kit__door.glb. Keep a fixed-length key per resource.
            out = self.settings.artifacts / "lod_gate" / hashlib.sha256(model.encode("utf-8")).hexdigest()
            try:
                run = self.lod_pop(model, threshold, str(out))
            except AaaError as error:  # one broken model fails the gate, the others are still measured
                results.append({"model": model, "ok": False, "code": error.code, "error": error.message})
                continue
            except Exception as error:  # a crash in one model's run (a missing frame, a process error) as well
                results.append({"model": model, "ok": False, "code": type(error).__name__, "error": str(error)})
                continue
            results.append(
                {
                    "model": model,
                    "ok": run["worst_switch_drop"] <= max_drop,
                    "switches": len(run["switches"]),
                    "worst_switch_drop": run["worst_switch_drop"],
                    "triangles": [run["triangles"]["first"], run["triangles"]["last"]],
                    "folder": run["folder"],
                }
            )
        results.sort(key=lambda result: (result["ok"], -result.get("worst_switch_drop", 0.0)))
        return {
            "ok": all(result["ok"] for result in results),
            "max_drop": max_drop,
            "threshold": threshold,
            "count": len(results),
            "failed": [result["model"] for result in results if not result["ok"]],
            "worst_switch_drop": max((result.get("worst_switch_drop", 0.0) for result in results), default=0.0),
            "models": results,
        }

    def world_stream(
        self,
        flight: world.Flight | None = None,
        manifest: str | None = None,
        *,
        cells: int = 40,
        cell_size: float = 128.0,
        rendered: bool = False,
        out: str | None = None,
    ) -> dict[str, Any]:
        """A camera flown through a streamed world (G6): AaaWorldStreamer on ``manifest``, or on a synthetic city of
        ``cells`` x ``cells`` tiles that slices/world/build_city.gd writes once into the artifacts. Reports frame times,
        the streamer's share, tiles, memory, the distance at which tiles appear and thrash (world.py), with every
        frame in ``run.json`` and a picture. Headless unless ``rendered``: a renderer adds what drawing costs."""
        flight = flight or world.Flight()
        flight.check()
        if not 2 <= cells <= 200 or not 8 <= cell_size <= 4096:
            raise AaaError("bad_request", "cells is 2 to 200 a side and cell_size 8 to 4096 metres.")
        folder = self._path(out, write=True) if out else self.settings.artifacts / "world_stream"
        folder.mkdir(parents=True, exist_ok=True)
        if manifest is not None:
            tiles = self._path(manifest)
            if not tiles.is_file():
                raise AaaError("not_found", f"No manifest at {manifest}.")
        else:
            script = self.settings.inside_project("res://slices/world/build_city.gd")
            recipe = hashlib.sha256(script.read_bytes()).hexdigest()[:8]
            city = self.settings.artifacts / "world_city" / f"{cells}x{cell_size:g}_{recipe}"
            tiles = city / "manifest.json"
            if not tiles.is_file():  # written last
                self.godot.run_script(
                    "res://slices/world/build_city.gd", [str(city), str(cells), str(cell_size), "1"], timeout=1800
                )
        try:
            contents = json.loads(tiles.read_text(encoding="utf-8"))
        except ValueError as error:
            raise AaaError("bad_manifest", f"{tiles} is not JSON: {error}") from None
        run_file = folder / "run.json"
        run_file.unlink(missing_ok=True)
        request = flight.request(contents, tiles, run_file)
        request_file = folder / "request.json"
        request_file.write_text(json.dumps(request), encoding="utf-8")
        limit = 600 + 4 * flight.laps * flight.distance / flight.speed
        log = self.godot.run_script(
            "res://addons/aaa_world/world_fly.gd", [str(request_file)], timeout=limit, rendered=rendered
        )["log"]
        run = json.loads(run_file.read_text(encoding="utf-8"))
        report = {
            "ok": True,
            "manifest": str(tiles),
            "flight": dataclasses.asdict(flight),
            **world.analyse(run, flight, request["streamer"]["load_radius"]),
        }
        kind = "whole tiles, no budget" if flight.naive else f"budget {flight.budget_ms:g} ms"
        title = f"{len(contents['tiles'])} tiles, {flight.speed:g} m/s, {kind}"
        report["plot"] = str(world.plot(run, flight, title, folder / "world_stream.png"))
        report |= {"folder": str(folder), "log": log}
        (folder / "world_stream.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
        return report

    def physics_bench(
        self,
        *,
        scenes: list[str] | None = None,
        counts: list[int] | None = None,
        seed: int = phys_bench.DEFAULT_SEED,
        warmup_steps: int = phys_bench.DEFAULT_WARMUP_STEPS,
        steps: int = phys_bench.DEFAULT_STEPS,
        limit_ms: float = phys_bench.DEFAULT_LIMIT_MS,
        limit_bodies: int = phys_bench.DEFAULT_LIMIT_BODIES,
        rendered: bool = False,
        record_fps: int | None = None,
        keep_frames: bool = False,
        out: str | None = None,
    ) -> dict[str, Any]:
        """60 Hz 3D physics benchmark (G13, ``addons/aaa_harness/physics_bench.gd``): measures falling boxes, stacked
        wall, ragdolls, moving characters and ray casts, reports engine, processor, thread count, active body counts,
        step timings, memory and an honest pass/fail check against the 5,000-body 4 ms/step bar. Headless unless
        ``rendered`` or ``record_fps`` is set; ``record_fps`` captures ``clip.mp4`` and ``sheet.png`` of the debug
        view."""
        config = phys_bench.BenchConfig(
            scenes=tuple(scenes) if scenes else phys_bench.SCENES,
            counts=tuple(counts) if counts is not None else None,
            seed=seed,
            warmup_steps=warmup_steps,
            steps=steps,
            limit_ms=limit_ms,
            limit_bodies=limit_bodies,
            rendered=rendered or record_fps is not None,
            record_fps=record_fps,
        )
        config.check()
        folder = self._path(out, write=True) if out else self.settings.artifacts / "physics_bench"
        folder.mkdir(parents=True, exist_ok=True)
        raw_file = folder / "raw.json"
        raw_file.unlink(missing_ok=True)
        request_file = folder / "request.json"
        request_file.write_text(json.dumps(config.request(raw_file), indent=2), encoding="utf-8")
        # The encoder may remove its complete input directory. Never reuse a prior run's frames.
        frames_dir = Path(tempfile.mkdtemp(prefix="frames-", dir=folder)) if record_fps is not None else None
        godot_args = (
            recording.movie_args(frames_dir, record_fps) if frames_dir is not None and record_fps is not None else None
        )
        timeout = 1800.0 if record_fps is not None else 600.0
        try:
            script_result = self.godot.run_script(
                "res://addons/aaa_harness/physics_bench.gd",
                [str(request_file)],
                timeout=timeout,
                rendered=config.rendered,
                godot_args=godot_args,
            )
        except AaaError as error:
            if frames_dir is not None and record_fps is not None:
                error.details["recording"] = recording.finish(
                    frames_dir, record_fps, keep_frames=keep_frames, complete=False
                )
            raise
        if not raw_file.is_file():
            raise AaaError(
                "physics_bench_failed",
                "physics_bench.gd wrote no report.",
                tail=script_result["lines"][-20:],
                log=script_result["log"],
            )
        raw = json.loads(raw_file.read_text(encoding="utf-8"))
        report = phys_bench.summarise(raw, limit_ms=limit_ms, limit_bodies=limit_bodies)
        if frames_dir is not None and record_fps is not None:
            report["recording"] = recording.finish(frames_dir, record_fps, keep_frames=keep_frames, complete=True)
        summary_path = folder / "SUMMARY.md"
        summary_path.write_text(phys_bench.summary_markdown(report), encoding="utf-8")
        report |= {"folder": str(folder), "summary": str(summary_path), "log": script_result["log"]}
        (folder / "physics_bench.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
        return report

    def anim_audit(
        self,
        target: str,
        config: motion_audit.AuditConfig | None = None,
        *,
        out: str | None = None,
        plot: bool = True,
    ) -> dict[str, Any]:
        """Audits animation clips in a scene or folder (G10): foot slide while planted, ground penetration, open
        loops, joints past limits, pops and non-finite keyframes. Headless; writes report JSON and foot-trace plots."""
        cfg = config or motion_audit.AuditConfig()
        cfg.check()
        project = self.settings.require_project().resolve()
        if target.startswith("res://"):
            resolved = self.settings.inside_project(target).resolve()
            res_target = target
        else:
            candidate = self.settings.readable(Path(target))
            if not candidate.is_relative_to(project):
                raise AaaError("bad_path", f"Animation audit target must be inside the project: {target!r}.")
            resolved = candidate
            rel = resolved.relative_to(project).as_posix()
            res_target = "res://" if rel == "." else f"res://{rel}"
        if not resolved.exists():
            raise AaaError("not_found", f"No scene or folder at {target!r}.")

        slug = resolved.stem if resolved.is_file() else (resolved.name or "project")
        folder = self._path(out, write=True) if out else self.settings.artifacts / "anim_audit" / slug
        folder.mkdir(parents=True, exist_ok=True)
        run_file = folder / "report.json"
        run_file.unlink(missing_ok=True)
        request_file = folder / "request.json"
        auditor_script = self.settings.root / "game" / "addons" / "aaa_motion" / "anim_audit.gd"
        request_file.write_text(
            json.dumps(
                {
                    "target": res_target,
                    "out": str(run_file),
                    "config": cfg.to_godot_dict(),
                    "auditor_script": str(auditor_script),
                }
            ),
            encoding="utf-8",
        )
        run = self.godot.run_tool("anim_audit_run", [str(request_file)], timeout=600)
        if not run_file.is_file():
            raise AaaError(
                "anim_audit_failed",
                "anim_audit_run.gd wrote no report.",
                errors=run["errors"][:20],
                tail=run["lines"][-20:],
                log=run["log"],
            )
        report: dict[str, Any] = json.loads(run_file.read_text(encoding="utf-8"))
        if run["errors"]:
            report["engine_errors"] = run["errors"][:20]
        plots: list[str] = []
        if plot:
            for idx, clip in enumerate(report.get("clips", [])):
                safe = "".join(ch if ch.isalnum() or ch in ("-", "_") else "_" for ch in str(clip.get("clip", idx)))
                plotted = motion_audit.plot_clip_feet(
                    clip,
                    folder / f"foot_{idx:02d}_{safe}.png",
                    ground_y=cfg.ground_y,
                    plant_height_m=cfg.plant_height_m,
                )
                if plotted is not None:
                    plots.append(str(plotted))
        report["plots"] = plots
        report["folder"] = str(folder)
        report["log"] = run["log"]
        run_file.write_text(json.dumps(report, indent=2), encoding="utf-8")
        return report

    def sky_day(
        self,
        date: str = SKY_DAY,
        day_seconds: float = 3600.0,
        frames: int = 160,
        cover: float = 0.35,
        out: str | None = None,
        look: tuple[float, float] = (12.0, 250.0),
    ) -> dict[str, Any]:
        """POP of the sky over a whole day (R9): AaaSky by the clock, a day lasting ``day_seconds``, filmed at 30 fps
        for ``frames`` consecutive frames round each moment where something begins or ends: sunrise, noon, sunset,
        moonrise, moonset and the switches of the lamp between sun and moon. ``look`` is the view's elevation and
        bearing. ``pop`` is the worst burst's; ``step`` its largest change of the picture's mean between two frames
        beyond the usual one, in levels of 255 (SSIM hardly sees a flash in a dark picture)."""
        if not 3 <= frames <= 2000:
            raise AaaError("bad_frames", "frames must be 3 to 2000.")
        if not 10 <= day_seconds <= 86400:
            raise AaaError("bad_request", "day_seconds is 10 to 86400 (a real day).")
        try:
            year, month, day = (int(part) for part in date.split("-"))
        except ValueError:
            raise AaaError("bad_request", f"date is YYYY-MM-DD, not {date!r}.") from None
        folder = self._path(out, write=True) if out else self.settings.artifacts / "sky_day" / date
        folder.mkdir(parents=True, exist_ok=True)
        shot = {
            "name": "day",
            "size": [320, 180],
            "fov": 75,
            "look": list(look),
            "ground": True,
            "set": {
                "sun_from": 1,
                "year": year,
                "month": month,
                "day": day,
                "cloud_cover": cover,
                "cloud_resolution": 1024,
                "cloud_steps": 48,
            },
            "film": {"day": day_seconds, "pictures": frames},
        }
        spec = folder / "spec.json"
        spec.write_text(json.dumps({"shots": [shot]}), encoding="utf-8")
        lines = self.godot.run_script(
            "res://addons/aaa_sky/sky_check.gd", [str(spec), str(folder)], timeout=1800, rendered=True
        )["lines"]
        marker = "BUILD SKY "
        found = next((line for line in lines if line.startswith(marker)), None)
        if found is None:
            raise AaaError("sky_day_failed", "sky_check.gd printed no result.", tail=lines[-20:])
        bursts = []
        for burst in json.loads(found[len(marker) :])["shots"]["day"]["bursts"]:
            paths = [Path(p) for p in burst["pictures"]]
            pairs, _ = pair_ssim(paths)
            means = np.array([255 * float(image_compare.luminance(image_compare.load(path)).mean()) for path in paths])
            steps = np.abs(np.diff(means))
            bursts.append(
                {
                    "name": burst["name"],
                    "hour": round(burst["hour"], 3),
                    **pair_pop(pairs),
                    "step": round(float(steps.max() - np.median(steps)), 3),
                    "step_pair": [int(np.argmax(steps)), int(np.argmax(steps)) + 1],
                    "levels": [round(float(means[0]), 1), round(float(means[-1]), 1)],
                    "worst_frames": [str(p) for p in paths[int(np.argmin(pairs)) :][:2]],
                }
            )
        report = {
            "ok": True,
            "date": date,
            "day_seconds": day_seconds,
            "frames": frames,
            "pop": max(burst["pop"] for burst in bursts),
            "step": max(burst["step"] for burst in bursts),
            "bursts": bursts,
            "folder": str(folder),
        }
        (folder / "sky_day.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
        return report

    def stained_glass(
        self, seed: int = 0, out: str | None = None, size: tuple[int, int] = (512, 1024)
    ) -> dict[str, Any]:
        """A leaded stained-glass window as an RGBA texture (see glass.stained_glass)."""
        name = f"stained_glass_{seed}.png"
        destination = self._path(out, write=True) if out else self.settings.artifacts / "decals" / name
        return glass.stained_glass(seed, destination, size)

    def ies(
        self,
        source: str,
        kind: str = "spot",
        out: str | None = None,
        spot_angle: float | None = None,
        size: int = ies_profiles.DEFAULT_SIZE,
    ) -> dict[str, Any]:
        """Converts an IESNA LM-63 profile (Type A, B or C) to a Godot SpotLight3D or OmniLight3D projector PNG and JSON
        sidecar (see ies.export)."""
        source_path = self._path(source)
        if kind not in ("spot", "omni"):
            raise AaaError("bad_request", f"kind must be 'spot' or 'omni', got {kind!r}.")
        destination = (
            self._path(out, write=True) if out else self.settings.artifacts / "ies" / f"{source_path.stem}_{kind}.png"
        )
        self.settings.writable(destination.with_suffix(".json"))
        return ies_profiles.export(source_path, destination, kind=kind, spot_angle_deg=spot_angle, size=size)

    def stain(
        self, seed: int = 0, out: str | None = None, size: tuple[int, int] = (512, 768), streaks: float = 0.5
    ) -> dict[str, Any]:
        """A water stain from a leak as an RGBA decal texture (see decals.stain)."""
        destination = self._path(out, write=True) if out else self.settings.artifacts / "decals" / f"stain_{seed}.png"
        return decals.stain(seed, destination, size=size, streaks=streaks)

    def poster(
        self,
        lines: list[str],
        style: str = "paper",
        seed: int = 0,
        out: str | None = None,
        size: tuple[int, int] = (512, 724),
        age: float = 0.5,
    ) -> dict[str, Any]:
        """An aged paper poster or enamel sign as an RGBA decal texture (see decals.poster)."""
        destination = self._path(out, write=True) if out else self.settings.artifacts / "decals" / f"poster_{seed}.png"
        return decals.poster(lines, seed, destination, style=style, size=size, age=age)

    def crack(self, seed: int = 0, out: str | None = None, size: int = 512, branches: int = 3) -> dict[str, Any]:
        """A plaster or concrete crack as an RGBA decal texture (see decals.crack)."""
        destination = self._path(out, write=True) if out else self.settings.artifacts / "decals" / f"crack_{seed}.png"
        return decals.crack(seed, destination, size=size, branches=branches)

    def decal_gate(
        self,
        scene: str = "",
        *,
        seed: int = 1,
        naive: bool = False,
        pictures: bool = False,
        cost: decal_checks.CostConfig | None = None,
        out: str | None = None,
    ) -> dict[str, Any]:
        """Holds decals to R11's bars: ``scene`` (or, without one, a level of named seams dressed by AaaDecalScatter)
        gives the same placements in three separate runs of Godot, and none of its decals is stretched or cut. ``cost``
        also times many decals after proving they are all drawn. ``naive`` scatters without looking at the seams, the
        control that must fail; ``pictures`` draws each seam."""
        if cost is not None:
            cost.check()
        if scene and (naive or pictures):
            raise AaaError("bad_request", "naive and pictures are for the built-in level of seams: leave scene out.")
        if scene:
            self.settings.inside_project(scene)
        folder = self._path(out, write=True) if out else self.settings.artifacts / "decal_gate"
        hashes = []
        for number in range(1, decal_checks.EXPORTS + 1):
            export = folder / f"export_{number}"
            request = {"scene": scene, "scatter_seed": seed, "avoid_seams": not naive}
            self._decal_script("decal_check", export, request, ("placements.json", "audit.json"))
            hashes.append(hashlib.sha256((export / "placements.json").read_bytes()).hexdigest())
        audit = json.loads((folder / "export_1" / "audit.json").read_text(encoding="utf-8"))
        report: dict[str, Any] = {
            "engine": audit["engine"],
            "scene": scene or "decal_seams",
            "seed": seed,
            "naive": naive,
            "exports": decal_checks.judge_exports(hashes),
            "placement": decal_checks.judge_placement(audit),
            "cost": {"status": decal_checks.NOT_CHECKED},
        }
        if pictures:
            request = {"mode": "seams", "scatter_seed": seed, "avoid_seams": not naive}
            self._decal_script("decal_render", folder / "pictures", request, (), rendered=True)
            report["pictures"] = str(folder / "pictures")
        if cost is not None:
            report["cost"] = decal_checks.judge_cost(self._decal_cost(folder / "cost", cost), cost)
        status = decal_checks.overall([report["exports"], report["placement"], report["cost"]])
        report = {"ok": True, "status": status, **report, "folder": str(folder)}
        (folder / "decal_gate.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
        return report

    def _decal_cost(self, folder: Path, cost: decal_checks.CostConfig) -> dict[str, Any]:
        textures = [folder / f"{kind}_{seed}.png" for kind in ("stain", "crack") for seed in (1, 2, 3)]
        folder.mkdir(parents=True, exist_ok=True)
        for seed in (1, 2, 3):
            decals.stain(seed, folder / f"stain_{seed}.png")
            decals.crack(seed, folder / f"crack_{seed}.png")
        request = {
            "count": cost.count,
            "width": cost.size[0],
            "height": cost.size[1],
            "rounds": cost.rounds,
            "seconds": cost.seconds,
            "textures": [str(texture) for texture in textures],
        }
        # The timestamps come from --gpu-profile; vsync would leave the GPU idling at a lower clock.
        self._decal_script(
            "decal_cost",
            folder,
            request,
            ("cost.json",),
            rendered=True,
            godot_args=["--gpu-profile", "--disable-vsync"],
        )
        return dict(json.loads((folder / "cost.json").read_text(encoding="utf-8")))

    def _decal_script(
        self,
        name: str,
        folder: Path,
        request: dict[str, Any],
        writes: tuple[str, ...],
        *,
        rendered: bool = False,
        godot_args: list[str] | None = None,
    ) -> None:
        folder.mkdir(parents=True, exist_ok=True)
        for file in writes:  # an earlier run's must not pass for this one's
            (folder / file).unlink(missing_ok=True)
        request_file = folder / "request.json"
        request_file.write_text(json.dumps(request | {"out": str(folder)}, indent=2), encoding="utf-8")
        result = self.godot.run_script(
            f"res://addons/aaa_dressing/{name}.gd",
            [str(request_file)],
            timeout=900,
            rendered=rendered,
            godot_args=godot_args,
        )
        missing = [file for file in writes if not (folder / file).is_file()]
        if missing:
            raise AaaError("decal_gate_failed", f"{name}.gd wrote no {', '.join(missing)}.", log=result["log"])

    def loudness(
        self,
        path: str,
        target: float = audio_loudness.DEFAULT_TARGET,
        tolerance: float = audio_loudness.DEFAULT_TOLERANCE,
        peak_ceiling: float = audio_loudness.DEFAULT_PEAK_CEILING,
    ) -> dict[str, Any]:
        """Integrated loudness, loudest moment and peak of a WAV or a recording's clip, against a target."""
        return audio_loudness.measure(self._path(path), target=target, tolerance=tolerance, peak_ceiling=peak_ceiling)

    def lipsync(
        self,
        audio: str,
        out: str | None = None,
        text: str = "",
        fps: int = audio_lipsync.DEFAULT_FPS,
    ) -> dict[str, Any]:
        """Audio-to-viseme lip sync (.visemes.json) from a WAV file, optionally forced-aligned to ``text``."""
        wav_path = self._path(audio)
        default_out = self.settings.artifacts / "lipsync" / f"{wav_path.stem}.visemes.json"
        destination = self._path(out, write=True) if out else default_out
        return audio_lipsync.write_visemes(wav_path, destination, text=text, fps=fps)

    def compare(
        self,
        reference: str,
        candidate: str,
        out: str | None = None,
        mode: str = "pixel",
        mask: str | None = None,
        align: bool = False,
        threshold: float | None = None,
    ) -> dict[str, Any]:
        reference_path = self._path(reference)
        candidate_path = self._path(candidate)
        destination = (
            self._path(out, write=True)
            if out
            else self.settings.artifacts / "compare" / f"{reference_path.stem}-vs-{candidate_path.stem}"
        )
        return image_compare.compare(
            reference_path,
            candidate_path,
            destination,
            mode=mode,
            mask=self._path(mask) if mask else None,
            align=align,
            threshold=threshold,
        )

    def reference(
        self,
        scene: str,
        view: str,
        size: tuple[int, int] = (640, 360),
        samples: int = 64,
        out: str | None = None,
        grid: tuple[int, int] = lighting_reference.DEFAULT_GRID,
        bake: str | None = "scene",
        keep_glass: bool = False,
    ) -> dict[str, Any]:
        """Path-traces a view of a scene in clay (Blender Cycles), renders the game's clay frame of the same view
        and measures where the game's lighting differs, region by region in stops (reference.py). ``keep_glass``
        keeps stained glass, and the coloured light through it, in both."""
        if bake == "none":
            bake = None
        if bake is not None and bake != "scene" and bake not in BAKE_QUALITIES:
            raise AaaError("bad_quality", f"bake must be none, scene or one of {', '.join(BAKE_QUALITIES)}.")
        self.settings.inside_project(scene)
        destination = (
            self._path(out, write=True)
            if out
            else self.settings.writable(
                self.settings.artifacts / "reference" / f"{Path(scene).stem}-{view}-{new_run_id('ref')}"
            )
        )
        runner = lighting_reference.LightingReference(self.godot, self.blender, self.settings.require_project())
        return runner.run(scene, view, destination, size, samples, grid, bake, keep_glass)

    # --- approved baselines ---------------------------------------------------------------------------------

    def baseline_check(
        self,
        run_id: str | None = None,
        *,
        threshold: float | None = None,
        metric: str = "ssim",
        quality: str = "medium",
        resolution: tuple[int, int] = DEFAULT_RESOLUTION,
        scene: str | None = None,
    ) -> dict[str, Any]:
        """Checks a finished run's shots (or a new shots-only run) against the approved baselines."""
        if run_id is None:
            report = self.playtest(shots=True, route=None, quality=quality, resolution=resolution, scene=scene)
            run_id = str(report["run"]["run_id"])
        return self.baselines.check(run_id, threshold, metric)

    def baseline_approve(self, run_id: str, views: list[str] | None = None, note: str = "") -> dict[str, Any]:
        return self.baselines.approve(run_id, views, note)

    def baseline_list(self) -> dict[str, Any]:
        return self.baselines.entries()

    # --- performance gate -----------------------------------------------------------------------------------

    def perf_gate(
        self,
        runs: list[str] | None = None,
        *,
        budget: str | None = None,
        against: list[str] | None = None,
        use_baseline: bool = True,
        out: str | None = None,
        repeats: int = DEFAULT_REPEATS,
        seconds: float = 10.0,
        route: str | None = None,
        quality: str = "medium",
        resolution: tuple[int, int] = DEFAULT_RESOLUTION,
        scene: str | None = None,
        headless: bool = False,
    ) -> dict[str, Any]:
        """Holds finished ``--perf`` runs of one setup (or, without ``runs``, new ones: ``repeats`` of ``seconds``
        each) to the scene's budget and approved baseline (perf_gate.py). ``status``: pass, fail or cannot_tell."""
        # The files first: a budget misspelt must not cost ten minutes of runs.
        budget_path = self._path(budget) if budget else None
        folder = self._path(out, write=True) if out else None
        if budget_path is not None or (scene and (budget_path := self.gate.find_budget(scene))):
            load_budget(budget_path)
        if not runs:
            runs = self._perf_runs(repeats, seconds, route, quality, resolution, scene, headless)
        return self.gate.check(
            runs, budget=budget_path, against=against, use_baseline=use_baseline and not against, out=folder
        )

    def perf_approve(
        self,
        runs: list[str] | None = None,
        note: str = "",
        *,
        repeats: int = DEFAULT_BASELINE_REPEATS,
        seconds: float = 10.0,
        route: str | None = None,
        quality: str = "medium",
        resolution: tuple[int, int] = DEFAULT_RESOLUTION,
        scene: str | None = None,
        headless: bool = False,
    ) -> dict[str, Any]:
        """Makes finished ``--perf`` runs (or new ones) the performance baseline of their scene and profile."""
        if not runs:
            runs = self._perf_runs(repeats, seconds, route, quality, resolution, scene, headless)
        return self.gate.approve(runs, note)

    def _perf_runs(
        self,
        repeats: int,
        seconds: float,
        route: str | None,
        quality: str,
        resolution: tuple[int, int],
        scene: str | None,
        headless: bool,
    ) -> list[str]:
        """Runs the game ``repeats`` times, one after another, and once before that uncounted: the first run after a
        change compiles shaders and reads files that later ones find cached."""
        if not 1 <= repeats <= 50:
            raise AaaError("bad_request", "repeats is 1 to 50.")
        if not math.isfinite(seconds) or not 0 < seconds <= 3600:
            raise AaaError("bad_request", "seconds is above 0, to 3600.")
        found = []
        for index in range(repeats + 1):
            report = self.playtest(
                shots=False,
                route=route if index else None,
                perf_seconds=seconds if index else 0.5,
                quality=quality,
                resolution=resolution,
                scene=scene,
                headless=headless,
            )
            if index:
                found.append(str(report["run"]["run_id"]))
        return found

    # --- reality survey -------------------------------------------------------------------------------------

    def survey(self, run_id: str, manifest: str, out: str | None = None) -> dict[str, Any]:
        """Renders each spot of a manifest in a live run, compares it with its reference photo in look mode, and
        ranks the gaps that repeat across spots (survey.py)."""
        manifest_path = self._path(manifest)
        # Every reference photo must be readable in scope: a manifest must not pull an outside image into an
        # artifact the image viewer can open.
        spots = [
            {**spot, "reference": str(self.settings.readable(manifest_path.parent / spot["reference"]))}
            for spot in reality.load_manifest(manifest_path)
        ]
        destination = (
            self._path(out, write=True) if out else self.settings.writable(self.settings.artifacts / "surveys" / run_id)
        )

        def capture(camera: dict[str, Any], name: str) -> Path:
            request = {
                "op": "capture_at",
                "position": camera["position"],
                "rotation_degrees": camera["rotation_degrees"],
                "fov": camera.get("fov", 0.0),
                "path": f"survey/{name}.png",
            }
            return Path(self.runs.request(run_id, request)["path"])

        return reality.survey(spots, manifest_path.parent, capture, destination)

    def fit_camera(
        self,
        run_id: str,
        reference: str,
        camera: dict[str, Any],
        *,
        budget: int = posefit.DEFAULT_BUDGET,
        move_position: bool = True,
        out: str | None = None,
    ) -> dict[str, Any]:
        """Searches around ``camera`` for the game view that matches a reference photo's structure (posefit.py),
        rendering in a live run. Give the result's camera to a survey manifest."""
        photo = self._path(reference)
        destination = (
            self._path(out, write=True)
            if out
            # A folder for each fit: one live run may match several photos, and each keeps its own report.
            else self.settings.writable(self.settings.artifacts / "fits" / run_id / new_run_id(photo.stem))
        )
        destination.mkdir(parents=True, exist_ok=True)

        def capture(pose: dict[str, Any], name: str) -> Path:
            # The game writes inside its run folder; each render is moved next to the report, so a fit's
            # renders, side-by-side and fit.json stay together whatever folder it was given.
            request = {"op": "capture_at", **pose, "path": f"fits/{name}.png"}
            rendered = Path(self.runs.request(run_id, request)["path"])
            return Path(shutil.move(rendered, destination / rendered.name))

        return posefit.fit(photo, camera, capture, destination, budget=budget, move_position=move_position)

    # --- seam test ------------------------------------------------------------------------------------------

    def seam_test(
        self,
        run_id: str,
        seam: str | None = None,
        *,
        epsilon: float = SEAM_EPSILON,
        threshold: float = SEAM_THRESHOLD,
    ) -> dict[str, Any]:
        """Crosses each threshold marked in the scene (group aaa_seam, or only ``seam``) in both directions:
        a frame ``epsilon`` meters before it and one ``epsilon`` after, which should look the same. A popped
        light, a culling or streaming switch, a portal or a gap in the geometry shows as a pair that differs.
        Needs a rendered live run. Fails a pair whose SSIM is below ``threshold``."""
        if not 0 < epsilon <= 0.01:
            raise AaaError("bad_epsilon", "epsilon is the half-gap in meters: above 0 and at most 0.01.")
        marked = self.runs.request(run_id, {"op": "seams"})["seams"]
        chosen = [m for m in marked if seam is None or m["name"] == seam]
        if not chosen:
            raise AaaError("no_seam", f"No seam named {seam!r}." if seam else "The scene marks no aaa_seam nodes.")
        results = []
        folders: set[str] = set()  # lower case: Windows takes Door and door for the same folder
        for marker in chosen:
            name = Path(marker["name"]).name
            number, folder = 1, f"seams/{name}"
            while folder.lower() in folders:  # nodes with different parents may share a name
                number += 1
                folder = f"seams/{name}_{number}"
            folders.add(folder.lower())
            point, way = marker["position"], marker["direction"]
            before = [p - epsilon * d for p, d in zip(point, way, strict=True)]
            after = [p + epsilon * d for p, d in zip(point, way, strict=True)]
            pitch, yaw, roll = marker["rotation_degrees"]
            crossings = {
                "forward": (before, after, [pitch, yaw, roll]),
                "backward": (after, before, [-pitch, yaw + 180.0, -roll]),
            }
            for direction, (start, end, angles) in crossings.items():
                frames = []
                for side, at in (("before", start), ("after", end)):
                    request = {"op": "capture_at", "position": at, "rotation_degrees": angles}
                    request["path"] = f"{folder}/{direction}_{side}.png"
                    frames.append(self.runs.request(run_id, request)["path"])
                report = image_compare.compare(
                    Path(frames[0]),
                    Path(frames[1]),
                    Path(frames[0]).parent / f"{direction}_compare",
                    threshold=threshold,
                )
                results.append(
                    {
                        "seam": marker["name"],
                        "node": marker["node"],
                        "direction": direction,
                        "passed": report["passed"] is True,
                        "ssim": report["ssim"],
                        "changed_fraction": report["changed_fraction"],
                        "worst_tiles": report["worst_tiles"][:3],
                        "frames": frames,
                        "side_by_side": report["side_by_side"],
                        "heatmap": report["heatmap"],
                    }
                )
        return {
            "ok": True,
            "status": "pass" if all(r["passed"] for r in results) else "fail",
            "epsilon": epsilon,
            "threshold": threshold,
            "crossings": results,
        }

    def stability(
        self,
        run_id: str,
        view: str = "",
        *,
        frames: int = STABILITY_FRAMES,
        dolly: float = 0.0,
        region: tuple[float, ...] | None = None,
    ) -> dict[str, Any]:
        """Temporal stability of a view in a rendered live run: ``frames`` consecutive frames, the camera still
        (``dolly`` 0) or moving ``dolly`` metres a frame along its view direction. TSTAB is the mean SSIM of each
        frame against the next (1 = nothing flickers; shimmer, TAA jitter, grain and noisy GI lower it). POP is the
        largest drop of one pair below the median pair (a slow dolly changes every pair a little; a pop, such as a
        LOD swap, a light or probe switch or a streaming hitch, changes one pair a lot). Frames, the per-pair
        SSIM and the worst pair's side by side are kept in the run's artifacts.

        SSIM divides by the local contrast, so shimmer in a busy picture costs it little, and a blur raises it.
        Two plain numbers go with it: ``mean_change`` (mean absolute luminance change from frame to frame, in 8-bit
        levels) and ``sharpness`` (mean luminance gradient of the first frame, 0 to 1 a pixel). Aliasing is sharp
        too: judge a loss of sharpness against a supersampled frame, not against the aliased one.

        ``region`` (left, top, right, bottom as shares of the frame) adds the same three numbers for that part of
        it. On a dolly the floor at the viewer's feet moves by a pixel a frame and sets the whole frame's TSTAB; a
        band over the far floor, which hardly moves, shows its moire."""
        from skimage.metrics import structural_similarity

        check_stability_args(frames, dolly, region)
        name = Path(view).name if view else "camera"
        folder = f"stability/{name}_{'dolly' if dolly else 'still'}"
        settle = GHOST_SETTLE_FRAMES if dolly else 0
        taken = self.runs.request(
            run_id, {"op": "frames", "view": view, "count": frames, "step": dolly, "path": folder, "settle": settle}
        )
        paths = [Path(p) for p in taken["frames"]]
        # Luminance in float32: a third of the work of RGB SSIM, and flicker shows in brightness.
        previous = image_compare.luminance(image_compare.load(paths[0])).astype(np.float32)
        sharpness = float(np.hypot(*np.gradient(previous)).mean())
        pairs: list[float] = []
        changes: list[float] = []
        height, width = previous.shape
        left, top, right, bottom = region or (0.0, 0.0, 1.0, 1.0)
        part = np.s_[
            int(top * height) : max(int(top * height) + 1, round(bottom * height)),
            int(left * width) : max(int(left * width) + 1, round(right * width)),
        ]
        in_region: list[tuple[float, float]] = []
        region_sharpness = float(np.hypot(*np.gradient(previous))[part].mean())
        for path in paths[1:]:
            current = image_compare.luminance(image_compare.load(path)).astype(np.float32)
            similarity, ssim_map = structural_similarity(previous, current, data_range=1.0, full=True)  # type: ignore[no-untyped-call]
            pairs.append(float(similarity))
            change = np.abs(current - previous)
            changes.append(float(change.mean()))
            in_region.append((float(ssim_map[part].mean()), float(change[part].mean())))
            previous = current
        median = float(np.median(pairs))
        worst = int(np.argmin(pairs))
        pop = max(0.0, median - pairs[worst])
        out = paths[0].parent
        ghost: dict[str, Any] = {"ghost": None}
        if taken.get("settled_error"):
            ghost["ghost_error"] = taken["settled_error"]
        if taken.get("settled"):
            # GHOST: the last moving frame against the same pose after the history settled. 0 = no lag; the floor
            # is two consecutive settled frames (grain and jitter alone).
            settled, settled_next = (
                image_compare.luminance(image_compare.load(Path(p))).astype(np.float32) for p in taken["settled"]
            )
            lag = float(structural_similarity(previous, settled, data_range=1.0))  # type: ignore[no-untyped-call]
            floor = float(structural_similarity(settled, settled_next, data_range=1.0))  # type: ignore[no-untyped-call]
            ghost_compare = image_compare.compare(paths[-1], Path(taken["settled"][0]), out / "ghost")
            ghost = {
                "ghost": round(1.0 - lag, 5),
                "ghost_floor": round(1.0 - floor, 5),
                "ghost_mean_abs_error": round(float(np.abs(previous - settled).mean()), 5),
                "ghost_settle_frames": settle,
                "ghost_side_by_side": ghost_compare["side_by_side"],
                "ghost_heatmap": ghost_compare["heatmap"],
            }
        worst_compare = image_compare.compare(paths[worst], paths[worst + 1], out / "worst_pair")
        report = {
            "ok": True,
            "view": view,
            "frames": frames,
            "dolly_m_per_frame": dolly,
            "tstab": round(float(np.mean(pairs)), 5),
            "pop": round(pop, 5),
            "median_pair_ssim": round(median, 5),
            "worst_pair": [worst, worst + 1],
            "worst_pair_ssim": round(pairs[worst], 5),
            # A hitch every other frame pulls the median down with it and hides from POP; the 5th percentile
            # pair does not.
            "pair_ssim_p05": round(float(np.percentile(pairs, 5)), 5),
            "pair_ssim": [round(value, 5) for value in pairs],
            "mean_change": round(255.0 * float(np.mean(changes)), 3),
            "sharpness": round(sharpness, 5),
            "region": region
            and {
                "box": list(region),
                "tstab": round(float(np.mean([pair[0] for pair in in_region])), 5),
                "mean_change": round(255.0 * float(np.mean([pair[1] for pair in in_region])), 3),
                "sharpness": round(region_sharpness, 5),
            },
            **ghost,
            "worst_side_by_side": worst_compare["side_by_side"],
            "worst_heatmap": worst_compare["heatmap"],
            "folder": str(out),
        }
        (out / "stability.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
        return report

    # --- delta patches and signed add-on packs (T18) -------------------------------------------------------

    def patch_keygen(self, private_out: str, public_out: str, *, bits: int = 2048) -> dict[str, Any]:
        """Generates an RSA signing keypair and writes private and public PEM files."""
        priv_path = self._path(private_out, write=True)
        pub_path = self._path(public_out, write=True)
        priv_pem, pub_pem = patch_tools.generate_keypair(bits=bits)
        priv_path.parent.mkdir(parents=True, exist_ok=True)
        pub_path.parent.mkdir(parents=True, exist_ok=True)
        priv_path.write_text(priv_pem, encoding="utf-8")
        pub_path.write_text(pub_pem, encoding="utf-8")
        key_id = patch_tools.public_key_id(patch_tools.load_public_key(pub_pem))
        return {"ok": True, "private_key": str(priv_path), "public_key": str(pub_path), "bits": bits, "key_id": key_id}

    def patch_make(
        self,
        old_dir: str,
        new_dir: str,
        out_patch: str,
        *,
        key_path: str,
        from_version: str = "1.0.0",
        to_version: str = "1.0.1",
    ) -> dict[str, Any]:
        """Builds a signed, checksummed binary delta patch from ``old_dir`` to ``new_dir``."""
        old_p = self._path(old_dir)
        new_p = self._path(new_dir)
        out_p = self._path(out_patch, write=True)
        key_p = self._path(key_path)
        if not key_p.is_file():
            raise AaaError("bad_key", f"Private key file not found: {key_p}")
        return patch_tools.make_patch(
            old_p,
            new_p,
            out_p,
            private_key_pem=key_p.read_text(encoding="utf-8"),
            from_version=from_version,
            to_version=to_version,
        )

    def patch_check(self, patch_path: str, *, key_path: str, build_dir: str | None = None) -> dict[str, Any]:
        """Verifies a patch's RSA signature, payload checksums and optional compatibility with ``build_dir``."""
        patch_p = self._path(patch_path)
        key_p = self._path(key_path)
        if not key_p.is_file():
            raise AaaError("bad_key", f"Public key file not found: {key_p}")
        build_p = self._path(build_dir) if build_dir is not None else None
        return patch_tools.check_patch(patch_p, public_key_pem=key_p.read_text(encoding="utf-8"), build_dir=build_p)

    def patch_apply(self, patch_path: str, build_dir: str, *, key_path: str, dry_run: bool = False) -> dict[str, Any]:
        """Verifies and crash-safely applies a signed patch to ``build_dir``."""
        patch_p = self._path(patch_path)
        build_p = self._path(build_dir, write=not dry_run)
        key_p = self._path(key_path)
        if not key_p.is_file():
            raise AaaError("bad_key", f"Public key file not found: {key_p}")
        return patch_tools.apply_patch(
            patch_p, build_p, public_key_pem=key_p.read_text(encoding="utf-8"), dry_run=dry_run
        )

    def patch_pack(
        self,
        source_dir: str,
        out_pck: str,
        *,
        pack_id: str,
        version: str,
        key_path: str,
        game_version: str = "1.0.0",
        allowed_folder: str | None = None,
    ) -> dict[str, Any]:
        """Builds a folder-scoped Godot ``.pck`` archive and signed ``.aaapack.json`` manifest."""
        src_p = self._path(source_dir)
        out_p = self._path(out_pck, write=True)
        key_p = self._path(key_path)
        if not key_p.is_file():
            raise AaaError("bad_key", f"Private key file not found: {key_p}")
        return patch_tools.make_pack(
            src_p,
            out_p,
            pack_id=pack_id,
            version=version,
            private_key_pem=key_p.read_text(encoding="utf-8"),
            game_version=game_version,
            allowed_folder=allowed_folder,
        )

    # --- crash reporting and telemetry (T11) ---------------------------------------------------------------

    def reports_serve(
        self,
        store: str | None = None,
        *,
        host: str = "127.0.0.1",
        port: int = 8765,
        max_bytes: int = reports.DEFAULT_MAX_BODY_BYTES,
        rate_limit: int = reports.DEFAULT_RATE_LIMIT_PER_MIN,
    ) -> dict[str, Any]:
        """Runs the stdlib HTTP crash/error report collector until interrupted."""
        store_dir = self._path(store, write=True) if store else self.settings.artifacts / "reports_store"
        return reports.serve(store_dir, host=host, port=port, max_body_bytes=max_bytes, rate_limit_per_min=rate_limit)

    def reports_list(
        self,
        store: str | None = None,
        *,
        version: str | None = None,
        kind: str | None = None,
    ) -> dict[str, Any]:
        """Lists grouped crash and error reports with counts per version."""
        store_dir = self._path(store) if store else self.settings.artifacts / "reports_store"
        return reports.ReportStore(store_dir).list_groups(version=version, kind=kind)

    def reports_show(
        self,
        identifier: str,
        *,
        store: str | None = None,
        symbols: str | None = None,
    ) -> dict[str, Any]:
        """Shows a stored report (by report_id or fingerprint), optionally symbolising its backtrace."""
        store_dir = self._path(store) if store else self.settings.artifacts / "reports_store"
        sym_path = self._path(symbols) if symbols else None
        return reports.ReportStore(store_dir).show(identifier, symbols=sym_path)

    # --- helpers --------------------------------------------------------------------------------------------

    def readable(self, value: str) -> Path:
        """A path an operation may read (see config.Settings scope)."""
        return self._path(value)

    def _path(self, value: str, *, write: bool = False) -> Path:
        """A file path for an operation: res:// inside the project; anything else must be in scope."""
        path = self.settings.inside_project(value) if value.startswith("res://") else Path(value)
        return self.settings.writable(path) if write else self.settings.readable(path)

    def _script(self, value: str) -> Path:
        path = self.settings.inside_project(value) if value.startswith("res://") else Path(value)
        return self.settings.runnable_script(path)
