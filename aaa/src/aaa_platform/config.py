"""Where things are: the platform root, the Godot project, the tools. Resolved once, from the environment.

Environment variables (all optional):

- ``AAA_ROOT``: the platform directory (the one holding ``game/`` and ``blender/``). Default: found from
  this package's location, or the current directory.
- ``AAA_PROJECT``: the Godot project to work on. Default: ``<root>/game``. Point it at another game's
  project directory to use the same tools there.
- ``AAA_GODOT``: the Godot executable. Default: ``godot`` on PATH, then ``~/tools/godot/godot``.
- ``AAA_BLENDER``: a Blender executable, or a Python interpreter that has the ``bpy`` module.
- ``AAA_ARTIFACTS``: where runs write. Default: ``<root>/artifacts``.
- ``AAA_DISPLAY``: ``native`` to use the current display, ``xvfb`` to force a virtual one. Default: native
  when ``DISPLAY`` or ``WAYLAND_DISPLAY`` is set and always on Windows and macOS, otherwise xvfb.
"""

from __future__ import annotations

import os
import shutil
import sys
from dataclasses import dataclass
from pathlib import Path

from aaa_platform.errors import AaaError

PINNED_GODOT = "4.7.2"
PINNED_BLENDER = "5.2"


@dataclass(frozen=True)
class Settings:
    root: Path
    project: Path
    artifacts: Path
    godot: Path | None
    blender: Path | None
    display: str  # "native" or "xvfb"

    @classmethod
    def load(cls) -> Settings:
        env = os.environ
        root = Path(env["AAA_ROOT"]).resolve() if "AAA_ROOT" in env else _find_root()
        project = Path(env.get("AAA_PROJECT", root / "game")).resolve()
        artifacts = Path(env.get("AAA_ARTIFACTS", root / "artifacts")).resolve()
        display = env.get("AAA_DISPLAY") or (
            "native"
            if env.get("DISPLAY") or env.get("WAYLAND_DISPLAY") or os.name == "nt" or sys.platform == "darwin"
            else "xvfb"
        )
        return cls(
            root,
            project,
            artifacts,
            _find_tool("AAA_GODOT", "godot", "~/tools/godot/godot"),
            _find_tool("AAA_BLENDER", "blender", "~/tools/blender/blender"),
            display,
        )

    def require_godot(self) -> Path:
        if self.godot is None:
            raise AaaError(
                "godot_not_found",
                f"No Godot executable. Install Godot {PINNED_GODOT} and set AAA_GODOT to it (docs/SETUP.md).",
            )
        return self.godot

    def require_blender(self) -> Path:
        if self.blender is None:
            raise AaaError(
                "blender_not_found",
                f"No Blender. Install Blender {PINNED_BLENDER} LTS, or "
                "`pip install bpy`, and set AAA_BLENDER to the executable or to that Python.",
            )
        return self.blender

    def require_project(self) -> Path:
        if not (self.project / "project.godot").is_file():
            raise AaaError("project_not_found", f"No Godot project at {self.project}. Set AAA_PROJECT.")
        return self.project

    def inside_project(self, res_path: str) -> Path:
        """The file a ``res://`` path names, refusing anything that would leave the project."""
        rest = res_path[6:] if res_path.startswith("res://") else ""
        target = (self.project / rest).resolve()
        if (
            not res_path.startswith("res://")
            or ".." in Path(rest).parts
            or Path(rest).is_absolute()
            or Path(rest).drive
            or not target.is_relative_to(self.project.resolve())
        ):
            raise AaaError("bad_path", f"Expected a res:// path inside the project, got {res_path!r}.")
        return self.project / rest


def _find_root() -> Path:
    here = Path(__file__).resolve()
    for candidate in (*here.parents, Path.cwd()):
        if (candidate / "game" / "project.godot").is_file():
            return candidate
    return Path.cwd()


def _find_tool(variable: str, name: str, fallback: str) -> Path | None:
    if variable in os.environ:
        path = Path(os.environ[variable]).expanduser()
        return path if path.exists() else None
    found = shutil.which(name)
    if found:
        return Path(found)
    path = Path(fallback).expanduser()
    return path if path.exists() else None
