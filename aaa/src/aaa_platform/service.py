"""The platform's operations, in one place. The CLI and the MCP server are thin layers over this class, so an
operation behaves the same whichever way an agent or a person calls it. Every method returns a JSON-ready dict
and raises AaaError on failure.
"""

from __future__ import annotations

import shutil
from pathlib import Path
from typing import Any

from aaa_platform import compare as image_compare
from aaa_platform.blender import Blender
from aaa_platform.config import PINNED_BLENDER, PINNED_GODOT, Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import DEFAULT_RESOLUTION, Godot, RunManager


class Platform:
    def __init__(self, settings: Settings | None = None) -> None:
        self.settings = settings or Settings.load()
        self.godot = Godot(self.settings)
        self.blender = Blender(self.settings)
        self.runs = RunManager(self.settings)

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

    def import_assets(self) -> dict[str, Any]:
        return self.godot.import_assets()

    def build(self, script: str, args: list[str] | None = None) -> dict[str, Any]:
        return self.godot.run_script(script, args)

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

    def bake(self, scene: str, quality: str | None = None, texel_scale: float | None = None) -> dict[str, Any]:
        return self.godot.bake(scene, quality=quality, texel_scale=texel_scale)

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
        timeout: float = 900,
        scene: str | None = None,
    ) -> dict[str, Any]:
        return self.godot.playtest(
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
