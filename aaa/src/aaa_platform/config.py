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
- ``AAA_OFFSCREEN``: ``1`` keeps the windows of rendered runs and bakes hidden, on Windows, so tests neither
  cover the screen nor show on the taskbar of someone using the machine (``process.keep_hidden``). Default: off.

Where tools may read, write and run (docs/SETUP.md, "Scope"):

- Writes only inside the project, the artifacts directory, the editable asset sources (``<root>/sources``) and
  the directories in ``AAA_WRITE_PATHS``; never inside a script directory (a tool that could write a script
  could then run it) nor the platform's own code and docs.
- Reads also inside the directories in ``AAA_ALLOW_PATHS`` (``os.pathsep``-separated), e.g. a library of
  reference photos.
- Blender scripts only from ``<root>/blender`` and the directories in ``AAA_SCRIPT_DIRS``. ``AAA_ALLOW_ANY_SCRIPT=1``
  lifts that (off by default: a script runs with the full rights of the user running the tools).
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
    read_paths: tuple[Path, ...] = ()
    script_dirs: tuple[Path, ...] = ()
    allow_any_script: bool = False
    source_dirs: tuple[Path, ...] = ()
    offscreen: bool = False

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
            read_paths=_path_list(env.get("AAA_ALLOW_PATHS", "")),
            script_dirs=(root / "blender", *_path_list(env.get("AAA_SCRIPT_DIRS", ""))),
            allow_any_script=env.get("AAA_ALLOW_ANY_SCRIPT", "") == "1",
            source_dirs=(root / "sources", *_path_list(env.get("AAA_WRITE_PATHS", ""))),
            offscreen=env.get("AAA_OFFSCREEN", "") == "1",
        )

    # --- scope ---------------------------------------------------------------------------------------------

    def writable(self, path: Path) -> Path:
        """``path`` resolved, if tools may write there (project, artifacts, asset sources) and it is not inside a
        script directory; else a bad_path error."""
        resolved = self._within(path, (self.project, self.artifacts, *self.source_dirs), "write to")
        for scripts in self.script_dirs:
            if resolved.is_relative_to(scripts.resolve()):
                raise AaaError("bad_path", f"Not allowed to write to {resolved}: it is in a script directory.")
        return resolved

    def readable(self, path: Path) -> Path:
        """``path`` resolved, if tools may read it (the root, the writable places and AAA_ALLOW_PATHS)."""
        roots = (self.root, self.project, self.artifacts, *self.source_dirs, *self.read_paths)
        return self._within(path, roots, "read")

    def runnable_script(self, path: Path) -> Path:
        """``path`` resolved, if it is a script tools may run: in a script directory, or anywhere readable when
        AAA_ALLOW_ANY_SCRIPT=1."""
        if self.allow_any_script:
            return self.readable(path)
        try:
            return self._within(path, self.script_dirs, "run scripts from")
        except AaaError as error:
            raise AaaError(
                "script_not_allowed",
                f"{error.message} Put the script in {self.root / 'blender'} or a directory in AAA_SCRIPT_DIRS, "
                "or set AAA_ALLOW_ANY_SCRIPT=1 to run scripts from anywhere.",
            ) from None

    @staticmethod
    def _within(path: Path, roots: tuple[Path, ...], verb: str) -> Path:
        resolved = path.expanduser().resolve()
        for root in roots:
            if resolved.is_relative_to(root.resolve()):
                return resolved
        allowed = ", ".join(str(root) for root in roots)
        raise AaaError("bad_path", f"Not allowed to {verb} {resolved}: only inside {allowed}.")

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


def _path_list(text: str) -> tuple[Path, ...]:
    return tuple(Path(part).expanduser().resolve() for part in text.split(os.pathsep) if part.strip())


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
