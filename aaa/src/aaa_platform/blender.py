"""The Blender bridge: runs asset scripts in Blender (a desktop install or the ``bpy`` Python module), headless.

Asset scripts are plain Python files that take their own arguments after ``--`` and print ``KIT ...`` or
``ASSET ...`` lines. The bridge knows nothing about any one kit, so another game's scripts run the same way.
"""

from __future__ import annotations

from pathlib import Path
from typing import Any

from aaa_platform import process
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import new_run_id

RESULT_LINES = ("KIT ", "ASSET ", "REFERENCE ")
# Messages the bpy wheel prints on every run: optional exporter codecs it does not ship. Not our errors.
BENIGN = ("Draco is not available", "MeshOptimizer is not available")


class Blender:
    def __init__(self, settings: Settings) -> None:
        self.settings = settings

    def command(self, script: Path, args: list[str]) -> list[str]:
        """``blender -b --factory-startup -P script -- args`` or ``python script args`` for a bpy Python."""
        tool = self.settings.require_blender()
        if _is_python(tool):
            return [str(tool), str(script), *args]
        return [
            str(tool),
            "--background",
            "--factory-startup",
            "--python-exit-code",
            "1",
            "--python",
            str(script),
            "--",
            *args,
        ]

    def version(self) -> str:
        tool = self.settings.require_blender()
        if _is_python(tool):
            result = process.run([str(tool), "-c", "import bpy; print(bpy.app.version_string)"], timeout=120)
        else:
            result = process.run([str(tool), "--background", "--factory-startup", "--version"], timeout=120)
        lines = [line for line in result.output.splitlines() if line.strip() and not _benign(line)]
        if result.returncode != 0 or not lines:
            raise AaaError("blender_failed", "Blender did not report a version.", tail=process.tail(result.output))
        return lines[-1].strip() if _is_python(tool) else lines[0].strip()

    def run_script(self, script: Path, args: list[str] | None = None, timeout: float = 1800) -> dict[str, Any]:
        """Runs an asset script. Fails on a non-zero exit or on Python tracebacks and ``Error:`` lines."""
        script = script.resolve()
        if not script.is_file():
            raise AaaError("no_script", f"No Blender script at {script}.")
        log = self.settings.artifacts / "logs" / f"{new_run_id('blender')}.log"
        result = process.run(self.command(script, args or []), timeout=timeout, log=log)
        errors = [
            line.strip()
            for line in result.output.splitlines()
            if (line.startswith(("Traceback", "Error:", "ERROR")) and not _benign(line))
        ]
        if result.returncode != 0 or errors:
            raise AaaError(
                "blender_script_failed",
                f"{script.name} failed (exit {result.returncode}).",
                errors=errors[:20],
                tail=process.tail(result.output),
                log=str(log),
            )
        return {
            "ok": True,
            "script": str(script),
            "lines": result.lines_with(*RESULT_LINES),
            "seconds": round(result.seconds, 1),
            "log": str(log),
        }

    def export_kit(
        self, script: Path, out: Path, *, seed: int | None = None, blend: Path | None = None, timeout: float = 1800
    ) -> dict[str, Any]:
        """Runs a kit script with the platform's kit arguments (``--out``, ``--seed``, ``--blend``) and lists
        the .glb files it wrote."""
        args = ["--out", str(out.resolve())]
        if seed is not None:
            args += ["--seed", str(seed)]
        if blend is not None:
            args += ["--blend", str(blend.resolve())]
        report = self.run_script(script, args, timeout)
        report["files"] = sorted(path.name for path in out.glob("*.glb"))
        if not report["files"]:
            raise AaaError("kit_empty", f"{script.name} wrote no .glb files to {out}.", log=report["log"])
        return report


def _is_python(tool: Path) -> bool:
    return tool.name.lower().startswith("python")


def _benign(line: str) -> bool:
    return any(text in line for text in BENIGN)
