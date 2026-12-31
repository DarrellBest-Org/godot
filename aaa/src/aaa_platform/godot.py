"""Godot operations: import, scene build and edit, lightmap bake, and test runs. Every one returns a dict
that the CLI prints as JSON and the MCP server returns as-is, and raises AaaError on failure."""

from __future__ import annotations

import contextlib
import itertools
import json
import math
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
import uuid
from collections.abc import Iterator
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from aaa_platform import assets, process, recording
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError

DEFAULT_RESOLUTION = (1280, 720)
CONTROL_TOKEN_VARIABLE = "AAA_CONTROL_TOKEN"
IMPORT_STAMP = Path(".godot") / "aaa_import.stamp"
# Files Godot imports: a newer one than the stamp means the import is stale.
SOURCE_ASSETS = frozenset(
    {
        ".glb",
        ".gltf",
        ".blend",
        ".fbx",
        ".obj",
        ".png",
        ".jpg",
        ".jpeg",
        ".webp",
        ".exr",
        ".hdr",
        ".svg",
        ".tga",
        ".wav",
        ".ogg",
        ".mp3",
        ".ttf",
        ".otf",
        ".glsl",  # compute shaders (RDShaderFile)
    }
)
BAKE_QUALITIES = ("low", "medium", "high", "ultra")
TOOL_SCRIPTS = Path(__file__).resolve().parent / "gdscripts"
# How long a scripted run's steps may take: one picture of the pool took 3 minutes on a software renderer (2026-12-22).
RUN_SECONDS = 1800.0
# How long any game may take to start while it shows progress: the pool's 30 warm-up frames took over 7 minutes at 720p
# on a software renderer, after minutes of compiling shaders.
START_SECONDS = 1800.0
# The same for the steps of a recorded run, which draws every frame of the route however long each one takes: the
# pool's walkthrough at 30 fps was 679 frames in when 900 s ended it (llvmpipe, 2026-12-22).
RECORD_SECONDS = 3600.0
# The most pre-roll frames a camera path may ask for at each cut (20 s at 30 frames a second).
PREROLL_MAX = 600
LENS_POINTS_MIN = 8  # fewer points on the lens are lopsided: 4 lie a quarter of its radius off centre
WARMUP_FRAMES = 30  # the harness's default --aaa-warmup


HARNESS_LINES = ("HARNESS", "SHOTS", "ROUTE", "EXPLORE", "PERF", "SMOKE", "BAKE", "BUILD")
SCRIPT_ERROR = re.compile(r"^(SCRIPT ERROR|ERROR|Parse Error):", re.MULTILINE)
# Errors the 4.7.2 importer prints now and then from its own worker threads, about no file of the project: one
# fresh-clone import in about ten on 2026-12-20 ("/root: The caller thread can't call the function
# `propagate_notification()` on this node"); the same import passed on each retry. Reported, not failed.
IMPORT_ENGINE_BUGS = ("can't call the function `propagate_notification()`",)
# Godot 4.7.2 on Windows sometimes crashes with an access violation at the end of --import on a fresh project (1 run
# in 5, plain Godot, 2026-12-20); the import is run again, at most this many times. Each run gets the full timeout.
CRASH_ON_EXIT, CRASH_RETRIES = 0xC0000005, 2
# The editor also crashes as it quits, or only prints this error, when its help was still being generated after a quick
# import. That happens on every import after another Godot build of the same version (stock, then the fork's) rewrote
# the help cache they share. The import had finished by then; the next run finds the cache in order and is the one
# judged. Stock 4.7.2 and builds of aaa/4.7 before the fix in EditorHelp, 2026-12-22.
HELP_AT_QUIT = re.compile(r'^ERROR: Parameter "singleton" is null\.[^\n]*\n\s+at: is_cmdline_mode', re.MULTILINE)
# It also sometimes hangs mid-import, printing nothing more (silent from 316 of about 396 files for about 15 minutes,
# until the timeout, on a fresh project, 2026-12-20). Godot prints a line as it starts each file, and the longest
# silence in a normal import of the pool was 3.4 s, so 300 s of silence is a hang there. Windows only, where the hang
# was seen: elsewhere one slow file (a big model, 4k textures on llvmpipe) may legitimately stay silent that long.
IMPORT_QUIET_SECONDS = 300 if process.WINDOWS else None
# Lines Godot prints on every machine without sound or with leak checks: not the project's fault. "Plugin is not
# attached to debugger" is the 4.7.2 editor's game view polling debugger sessions in a headless import (stock binary
# too, seen 2026-12-21).
BENIGN = (
    "audio_driver_alsa",
    "All audio drivers failed",
    "ALSA lib",
    "RIDs of type",
    "resources still in use",
    "Plugin is not attached to debugger",
)


def new_run_id(kind: str) -> str:
    return f"{time.strftime('%Y%m%d-%H%M%S')}-{kind}-{uuid.uuid4().hex[:6]}"


def git_revision(path: Path) -> str:
    try:
        out = subprocess.run(
            ["git", "-C", str(path), "rev-parse", "--short=12", "HEAD"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
            encoding="utf-8",
            errors="replace",
        )
        dirty = subprocess.run(
            ["git", "-C", str(path), "status", "--porcelain", "--", "."],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
            encoding="utf-8",
            errors="replace",
        )
    except (OSError, subprocess.TimeoutExpired):
        return "unknown"
    revision = out.stdout.strip() or "unknown"
    return revision + ("-dirty" if dirty.stdout.strip() else "")


class ReadyClock:
    """How long the game took to get ready on this machine, so the readiness watchdog (``process.ReadyWatch``: the
    longest silence it accepts while a game starts) can be short once that is known: 5x the slowest of the last runs
    plus 30 s, 60 to 240 s. Timed apart per project, scene, quality and headless or rendered (a quick slice must not
    shorten the window for a heavy city). The first run of each, and any run right after an import (shaders and
    caches rebuild), gets the full 240 s. Kept in the artifacts directory.

    ``frame_timeout`` is the silence accepted once the harness is up. Where the full 240 s apply it is FRAME: with a
    cold shader cache the pool's first frame alone took longer than that on a software renderer (2026-12-22)."""

    @staticmethod
    def key(project: Path, scene: str | None, quality: str, headless: bool) -> str:
        return "|".join((str(project), scene or "main", quality, "headless" if headless else "rendered"))

    FIRST = 240.0
    FRAME = 600.0
    FLOOR = 60.0
    KEEP = 5

    def __init__(self, path: Path) -> None:
        self.path = path
        self._lock = threading.Lock()

    def _load(self) -> dict[str, list[float]]:
        try:
            data = json.loads(self.path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return {}
        return data if isinstance(data, dict) else {}

    def timeout(self, kind: str, imported: bool) -> float:
        history = [] if imported else self._load().get(kind, [])
        if not history:
            return self.FIRST
        return min(self.FIRST, max(self.FLOOR, 5 * max(history) + 30))

    @classmethod
    def frame_timeout(cls, ready_timeout: float) -> float:
        return cls.FRAME if ready_timeout == cls.FIRST else ready_timeout

    def record(self, kind: str, seconds: float) -> None:
        with self._lock:
            data = self._load()
            data[kind] = [*data.get(kind, []), round(seconds, 2)][-self.KEEP :]
            self.path.parent.mkdir(parents=True, exist_ok=True)
            self.path.write_text(json.dumps(data), encoding="utf-8")


LFS_POINTER = b"version https://git-lfs.github.com/spec/"


# What a missing LFS file breaks: the files Godot imports (it fails on each pointer) and the pool's baked light.
LFS_NEEDED = SOURCE_ASSETS | {".lmbake"}


def lfs_pointers(project: Path, *, needed_only: bool = False) -> list[str]:
    """Files Git LFS never filled in: a clone without it has a few lines of text where the asset should be.
    ``needed_only`` lists only those of a type Godot imports (or ``.lmbake``): a pointer of another type, such as a
    document, breaks nothing."""
    found = []
    for path in project_files(project):
        if needed_only and path.suffix.lower() not in LFS_NEEDED:
            continue
        try:
            if path.stat().st_size > 1024:  # the LFS specification's limit for a pointer
                continue
            with path.open("rb") as file:
                if file.read(len(LFS_POINTER)) == LFS_POINTER:
                    found.append(path.relative_to(project).as_posix())
        except OSError:  # gone meanwhile, or a broken link
            continue
    return sorted(found)


def lfs_message(pointers: list[str]) -> str:
    more = f" and {len(pointers) - 5} more" if len(pointers) > 5 else ""
    return (
        f"{len(pointers)} file(s) are still Git LFS pointers, not the real content: {', '.join(pointers[:5])}{more}. "
        "Install Git LFS and run `git lfs pull`."
    )


ALLOW_LFS_POINTERS = "AAA_ALLOW_LFS_POINTERS"


def require_lfs_files(project: Path) -> None:
    """Stops before a long import (11 minutes for the pool) when Git LFS files that matter were never pulled: Godot
    would only fail on each of them, and the report would come after the whole import. Only pointers of the types
    Godot imports (and ``.lmbake``) count. Set AAA_ALLOW_LFS_POINTERS=1 to skip the check; Godot then fails on each
    imported pointer, which still ends in ``lfs_pointers`` (naming them), while the pool's lightmap, which is not
    imported, only gives a warning."""
    if os.environ.get(ALLOW_LFS_POINTERS) == "1":
        return
    pointers = lfs_pointers(project, needed_only=True)
    if pointers:
        raise AaaError(
            "lfs_pointers",
            f"{lfs_message(pointers)} Nothing was imported. To skip this check, set {ALLOW_LFS_POINTERS}=1.",
            files=pointers,
        )


def spot_arg(spot: str) -> str:
    """The --aaa-spot argument for a spot "x,y,z,yaw[,pitch]" (meters, degrees), checked before Godot starts."""
    parts = [part.strip() for part in spot.split(",")]
    try:
        values = [float(part) for part in parts]
    except ValueError:
        values = []
    if len(parts) not in (4, 5) or len(values) != len(parts) or not all(math.isfinite(v) for v in values):
        raise AaaError("bad_spot", f"A spot is x,y,z,yaw[,pitch] in meters and degrees, not {spot!r}.")
    return "--aaa-spot=" + ",".join(parts)


def engine_errors(output: str) -> list[str]:
    """Error lines from a Godot log that are about the project, not the machine."""
    lines = output.splitlines()
    found = []
    for index, line in enumerate(lines):
        if SCRIPT_ERROR.match(line):
            context = " ".join(lines[index : index + 2])
            if not any(benign in context for benign in BENIGN):
                found.append(line.strip())
    return found


def project_files(project: Path) -> Iterator[Path]:
    """Every file Godot sees in a project: hidden folders (.godot, .git), folders with a .gdignore and folders
    that are a project of their own (a project.godot) are skipped, as Godot skips them; in big projects (CONA's
    sim and tests) those hold most of the files."""
    for folder, subfolders, files in os.walk(project):
        here = Path(folder)
        subfolders[:] = sorted(
            n
            for n in subfolders
            if not n.startswith(".")
            and not (here / n / ".gdignore").exists()
            and not (here / n / "project.godot").exists()
        )
        for name in sorted(files):
            yield here / name


class Godot:
    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self.ready_clock = ReadyClock(settings.artifacts / "ready_times.json")

    # --- editor-side work (headless) ------------------------------------------------------------------

    def version(self) -> str:
        result = process.run([str(self.settings.require_godot()), "--version"], timeout=30)
        return result.output.strip().splitlines()[-1] if result.output.strip() else "unknown"

    def import_assets(self, timeout: float = 900) -> dict[str, Any]:
        """Imports new and changed assets. Fails if Godot reported errors while importing."""
        project = self.settings.require_project()
        require_lfs_files(project)
        crashed: list[str] = []  # logs of the runs that crashed, for the upstream report
        stalled: list[str] = []  # and of those that hung
        help_at_quit: list[str] = []  # and of those that met HELP_AT_QUIT
        while True:
            log = self.settings.artifacts / "logs" / f"{new_run_id('import')}.log"
            try:
                result = process.run(
                    [str(self.settings.require_godot()), "--headless", "--path", str(project), "--import"],
                    timeout=timeout,
                    log=log,
                    quiet_timeout=IMPORT_QUIET_SECONDS,
                )
            except AaaError as error:
                if error.code != "stalled" or len(crashed) + len(stalled) + len(help_at_quit) == CRASH_RETRIES:
                    if crashed or stalled or help_at_quit:
                        error.details["earlier_logs"] = [*crashed, *stalled, *help_at_quit]
                    raise
                stalled.append(str(log))
                continue
            if len(crashed) + len(stalled) + len(help_at_quit) == CRASH_RETRIES:
                break
            if result.returncode == CRASH_ON_EXIT:
                crashed.append(str(log))
            elif HELP_AT_QUIT.search(result.output) and not engine_errors(HELP_AT_QUIT.sub("", result.output)):
                help_at_quit.append(str(log))
            else:
                break
        errors = engine_errors(result.output)
        # A main scene that does not exist yet is fine at import time: build-scene makes it.
        errors = [e for e in errors if "Cannot open file" not in e and "Failed loading resource" not in e]
        engine_bugs = [e for e in errors if any(bug in e for bug in IMPORT_ENGINE_BUGS)]
        errors = [e for e in errors if e not in engine_bugs]
        if result.returncode == CRASH_ON_EXIT:
            raise AaaError(
                "import_failed",
                f"Godot crashed (0xC0000005) at the end of --import on its last run, after "
                f"{len(crashed) + len(stalled) + len(help_at_quit)} re-run(s).",
                logs=[*crashed, *stalled, *help_at_quit, str(log)],
            )
        pointers = lfs_pointers(project, needed_only=True)
        if result.returncode != 0 or errors:
            why = errors[0] if errors else f"it exited with code {result.returncode}"
            message = f"Godot reported errors while importing: {why}"
            if pointers:
                message = f"{lfs_message(pointers)} {message}"
                raise AaaError("lfs_pointers", message, files=pointers, errors=errors[:20], log=str(log))
            raise AaaError("import_failed", message, errors=errors[:20], log=str(log))
        (project / IMPORT_STAMP).write_text(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), encoding="utf-8")
        report: dict[str, Any] = {"ok": True, "seconds": round(result.seconds, 1), "log": str(log)}
        if stalled:
            engine_bugs.insert(
                0,
                f"Godot stalled during --import {len(stalled)} time(s), stopped and re-run; logs: {', '.join(stalled)}",
            )
        if crashed:
            engine_bugs.insert(
                0,
                f"Godot crashed (0xC0000005) at the end of --import {len(crashed)} time(s), re-run; "
                f"logs: {', '.join(crashed)}",
            )
        if help_at_quit:
            engine_bugs.insert(
                0,
                f"Godot failed as it quit, still generating the editor's help, {len(help_at_quit)} time(s), re-run; "
                f"logs: {', '.join(help_at_quit)}",
            )
        if engine_bugs:
            report["engine_warnings"] = engine_bugs[:20]
        if pointers:
            report["lfs_warning"] = lfs_message(pointers)
        return report

    def needs_import(self) -> bool:
        """True on a fresh clone, or when a source asset or its import settings (``.import``) changed since the last
        import through this tool. An import writes the settings files itself, before the stamp."""
        stamp = self.settings.require_project() / IMPORT_STAMP
        if not stamp.is_file():
            return True
        imported_at = stamp.stat().st_mtime
        return any(
            (path.suffix.lower() in SOURCE_ASSETS or path.suffix == ".import") and path.stat().st_mtime > imported_at
            for path in project_files(self.settings.require_project())
        )

    def ensure_imported(self) -> bool:
        """Fetches the project's third-party assets if any are missing (aaa_assets.json), then imports when
        needed, so a fresh clone runs instead of failing on missing files or imports. Returns whether it
        imported."""
        require_lfs_files(self.settings.require_project())
        if assets.missing(self.settings.require_project()):
            assets.AssetLibrary(self.settings).fetch()
        if not self.needs_import():
            return False
        self.import_assets()
        return True

    def run_script(
        self,
        script: str,
        args: list[str] | None = None,
        timeout: float = 300,
        *,
        rendered: bool = False,
        godot_args: list[str] | None = None,
    ) -> dict[str, Any]:
        """Runs a project SceneTree script (res:// path), e.g. a scene build script: headless, or with a renderer
        (``rendered``, a window kept hidden with ``AAA_OFFSCREEN=1``) for checks that draw."""
        self.settings.inside_project(script)
        self.ensure_imported()
        log = self.settings.artifacts / "logs" / f"{new_run_id('script')}.log"
        command = [
            *(process.display_prefix(self.settings.display) if rendered else []),
            str(self.settings.require_godot()),
            *(["--audio-driver", "Dummy"] if rendered else ["--headless"]),
            "--path",
            str(self.settings.require_project()),
            *(godot_args or []),
            "--script",
            script,
        ]
        if args:
            command += ["--", *args]
        result = process.run(command, timeout=timeout, log=log, offscreen=self.settings.offscreen and rendered)
        errors = engine_errors(result.output)
        if result.returncode != 0 or errors:
            raise AaaError(
                "script_failed",
                f"{script} failed (exit {result.returncode}).",
                errors=errors[:20],
                tail=process.tail(result.output),
                log=str(log),
            )
        return {"ok": True, "script": script, "lines": result.lines_with(*HARNESS_LINES), "log": str(log)}

    def run_tool(
        self, name: str, args: list[str] | None = None, timeout: float = 600, *, rendered: bool = False
    ) -> dict[str, Any]:
        """Runs one of the platform's own SceneTree scripts (``aaa_platform/gdscripts/<name>.gd``) on the project.
        They ship with the platform, not the game, so they work on any project. Engine errors are returned, not
        raised: a checker's job is to look at broken things. ``rendered`` runs it with a renderer (a window, kept
        hidden with ``AAA_OFFSCREEN=1``) for scripts that draw, such as the impostor baker."""
        script = TOOL_SCRIPTS / f"{name}.gd"
        if not script.is_file():
            raise AaaError("unknown_tool", f"No platform script named {name!r}.")
        self.ensure_imported()
        log = self.settings.artifacts / "logs" / f"{new_run_id(name)}.log"
        command = [
            *(process.display_prefix(self.settings.display) if rendered else []),
            str(self.settings.require_godot()),
            *(["--audio-driver", "Dummy"] if rendered else ["--headless"]),
            "--path",
            str(self.settings.require_project()),
            "--script",
            str(script),
        ]
        if args:
            command += ["--", *args]
        result = process.run(command, timeout=timeout, log=log, offscreen=self.settings.offscreen and rendered)
        if result.returncode != 0:
            raise AaaError(
                "script_failed",
                f"The platform's {name} script failed (exit {result.returncode}).",
                tail=process.tail(result.output),
                log=str(log),
            )
        return {"lines": result.lines_with(*HARNESS_LINES), "errors": engine_errors(result.output), "log": str(log)}

    def edit_scene(
        self,
        scene: str,
        ops: list[dict[str, Any]],
        save: bool,
        *,
        create: bool = False,
        root_type: str = "Node3D",
        save_as: str | None = None,
        timeout: float = 120,
    ) -> dict[str, Any]:
        """Applies scene ops through addons/aaa_bridge/scene_tool.gd: all succeed and save, or nothing saves."""
        self.settings.inside_project(scene)
        if save_as is not None:
            self.settings.inside_project(save_as)
        self.ensure_imported()
        request: dict[str, Any] = {"scene": scene, "ops": ops, "save": save, "create": create, "root_type": root_type}
        if save_as is not None:
            request["save_as"] = save_as
        with tempfile.TemporaryDirectory(prefix="aaa-scene-") as scratch:
            request_path = Path(scratch) / "request.json"
            response_path = Path(scratch) / "response.json"
            request_path.write_text(json.dumps(request), encoding="utf-8")
            result = process.run(
                [
                    str(self.settings.require_godot()),
                    "--headless",
                    "--path",
                    str(self.settings.require_project()),
                    "--script",
                    "res://addons/aaa_bridge/scene_tool.gd",
                    "--",
                    f"--request={request_path}",
                    f"--response={response_path}",
                ],
                timeout=timeout,
            )
            if not response_path.is_file():
                raise AaaError(
                    "scene_tool_failed", "The scene tool wrote no response.", tail=process.tail(result.output)
                )
            response: dict[str, Any] = json.loads(response_path.read_text(encoding="utf-8"))
        if not response.get("ok"):
            error = response.get("error", {})
            raise AaaError(
                error.get("code", "scene_edit_failed"),
                error.get("message", "scene edit failed"),
                op_index=error.get("op_index"),
            )
        return response

    def bake(
        self, scene: str, *, quality: str | None = None, texel_scale: float | None = None, timeout: float = 3600
    ) -> dict[str, Any]:
        """Bakes every LightmapGI of the scene through the editor (addons/aaa_bake). Needs a RenderingDevice.

        ``quality`` (low, medium, high, ultra) and ``texel_scale`` override the node's own settings for this
        bake only: a quick preview on a slow machine, the real bake on the target hardware.
        """
        self.settings.inside_project(scene)
        if quality is not None and quality not in BAKE_QUALITIES:
            raise AaaError("bad_quality", f"Bake quality must be one of {', '.join(BAKE_QUALITIES)}.")
        if texel_scale is not None and texel_scale <= 0:
            raise AaaError("bad_texel_scale", "texel_scale must be above 0.")
        log = self.settings.artifacts / "logs" / f"{new_run_id('bake')}.log"
        command = [
            *process.display_prefix(self.settings.display),
            str(self.settings.require_godot()),
            "--editor",
            # A maximized editor (its default) is shown at once, ignoring the hidden start; a windowed one is not.
            *(["--windowed"] if self.settings.offscreen else []),
            "--path",
            str(self.settings.require_project()),
            "--audio-driver",
            "Dummy",
            "--",
            f"--aaa-bake={scene}",
        ]
        if quality is not None:
            command.append(f"--aaa-bake-quality={quality}")
        if texel_scale is not None:
            command.append(f"--aaa-bake-texel-scale={texel_scale}")
        # The editor saves its window (mode, size) on exit, and the next editor opens that way: a hidden
        # --windowed bake must not leave the person's editor windowed, so its layout file is put back.
        layout = self.settings.require_project() / ".godot" / "editor" / "editor_layout.cfg"
        saved = layout.read_bytes() if layout.is_file() else None
        try:
            result = process.run(command, timeout=timeout, log=log, offscreen=self.settings.offscreen)
        finally:
            if saved is not None:
                layout.write_bytes(saved)
        verdict = result.lines_with("BAKE ")
        if result.returncode != 0 or not any(line.startswith("BAKE OK") for line in verdict):
            raise AaaError(
                "bake_failed",
                verdict[-1] if verdict else "The editor exited without a bake verdict.",
                log=str(log),
                tail=process.tail(result.output),
            )
        return {"ok": True, "scene": scene, "lines": verdict, "seconds": round(result.seconds, 1), "log": str(log)}

    # --- game runs ----------------------------------------------------------------------------------------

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
        scene: str | None = None,
        camera_path: str | None = None,
        camera_preroll: int | None = None,
        camera_samples: int = 1,
        camera_shutter: float = 180.0,
        camera_fstop: float | None = None,
        spot: str | None = None,
        run_id: str | None = None,
        timeout: float | None = None,
        ready_timeout: float | None = None,
        record_fps: int | None = None,
        keep_frames: bool = False,
    ) -> dict[str, Any]:
        """One scripted run of the main scene: the harness steps asked for, then the result as a dict.

        ``route`` None skips the route, "" walks the first route. ``overrides`` are --aaa-set /
        --aaa-set-shader values (see harness.gd). ``headless`` runs without rendering: logic only, and any
        visual step reports "blocked", never a pass. ``scene`` runs that res:// scene instead of the main one.
        ``spot`` ("x,y,z,yaw[,pitch]", as a bug report gives it) puts the player there before the steps run.
        ``record_fps`` records the whole run with Movie Maker at that fixed rate: ``recording`` in the result
        has the clip (mp4 with the game's audio) and a contact sheet; frames are kept with ``keep_frames``.
        A recording steps the game by exact frame times, so it cannot be combined with perf.
        ``camera_path`` plays that camera path or sequence of paths ("" the first) after the shots: every frame's
        shot, pose, fov and focus go to
        camera_path.json; with ``record_fps`` the clip is the fly-through.
        ``camera_preroll`` (with ``camera_path``; 0 to PREROLL_MAX) makes the run a trailer: each shot's first pose
        is drawn that many frames before the shot starts, so what settles over time (exposure, fog, reflections)
        has settled when it does, and a recording's clip and sheet hold the path's own frames only, without those
        frames and without the rest of the run. A recording is as large as ``resolution`` (the harness sets Movie
        Maker's size); ``recording.size_warning`` says when it is not.
        ``camera_samples`` (with ``camera_path`` and ``record_fps``; 1 to MAX_SAMPLES) draws that many frames per frame
        of the clip and averages those inside the shutter (``camera_shutter`` degrees of 360) in linear light: true
        motion blur (``recording.accumulate``). The clip is then cut to the path's own frames as with a pre-roll,
        whose frames stay frames of the clip's rate.
        ``camera_fstop`` (with ``camera_samples``) also gives each sample its own point on the lens: true depth of
        field at that f-stop, focused by the path's ``focus`` keys.
        ``timeout`` caps the whole run. Left out, the start and the steps after it get RUN_SECONDS each
        (RECORD_SECONDS for the steps of a recording).
        ``ready_timeout`` is the longest silence accepted while the game starts (default: ``ReadyClock``).
        ``timeout`` caps the whole run. Left out, the start gets START_SECONDS and the steps after it
        RUN_SECONDS (RECORD_SECONDS in a recording, times ``camera_samples``), and the perf and smoke seconds on top.
        ``ready_timeout`` is the longest silence accepted while the game starts (default: ``ReadyClock``, which also
        allows more for the first frames).
        """
        if record_fps is not None:
            recording.check_fps(record_fps)
            if headless:
                raise AaaError("bad_args", "A recording needs rendering: run without headless.")
            if perf_seconds is not None:
                raise AaaError("bad_args", "Perf and recording exclude each other: Movie Maker fixes frame times.")
        if camera_preroll is not None and (camera_path is None or not 0 <= camera_preroll <= PREROLL_MAX):
            raise AaaError("bad_args", f"camera_preroll is 0 to {PREROLL_MAX} frames and needs camera_path.")
        if camera_samples != 1:
            if camera_path is None or record_fps is None:
                raise AaaError("bad_args", "camera_samples needs camera_path and record_fps.")
            recording.check_samples(record_fps, camera_samples, camera_shutter)
        if camera_fstop is not None and (camera_samples == 1 or not 0.5 <= camera_fstop <= 64):
            raise AaaError("bad_args", "camera_fstop is 0.5 to 64 and needs camera_samples.")
        if camera_fstop is not None and round(camera_samples * camera_shutter / 360) < LENS_POINTS_MIN:
            raise AaaError(
                "bad_args",
                f"camera_fstop needs {LENS_POINTS_MIN} samples or more inside the shutter to cover the lens: "
                f"{camera_samples} at {camera_shutter:g} degrees are too few.",
            )
        imported = self.ensure_imported()
        kind = ReadyClock.key(self.settings.project, scene, quality, headless)
        if ready_timeout is None:
            ready_timeout = self.ready_clock.timeout(kind, imported)
        run_id = run_id or new_run_id("playtest")
        artifacts = self.settings.artifacts / "runs" / run_id
        artifacts.mkdir(parents=True, exist_ok=True)
        args = [
            f"--aaa-artifacts={artifacts}",
            f"--aaa-run-id={run_id}",
            f"--aaa-revision={git_revision(self.settings.project)}",
            f"--aaa-quality={quality}",
            *([] if headless else [f"--aaa-resolution={resolution[0]}x{resolution[1]}"]),
        ]
        if shots:
            args.append("--aaa-shots")
        if camera_path is not None:
            args.append(f"--aaa-camera-path={camera_path}" if camera_path else "--aaa-camera-path")
        if camera_preroll is not None:
            args.append(f"--aaa-camera-preroll={camera_preroll * camera_samples}")
        if camera_samples > 1:
            args.append(f"--aaa-camera-samples={camera_samples}")
            if camera_fstop is not None:
                args.append(f"--aaa-camera-fstop={camera_fstop}")
            args.append(f"--aaa-warmup={WARMUP_FRAMES * camera_samples}")  # the same time in shorter frames
        if route is not None:
            args.append(f"--aaa-route={route}" if route else "--aaa-route")
        if perf_seconds is not None:
            args.append(f"--aaa-perf={perf_seconds}")
        if smoke_seconds is not None:
            args.append(f"--aaa-smoke={smoke_seconds}")
        if spot is not None:
            args.append(spot_arg(spot))
        args += overrides or []
        movie_folder = artifacts / "movie"
        movie = recording.movie_args(movie_folder, record_fps, camera_samples) if record_fps is not None else []
        # Per-pass GPU timestamps (PASS-MS) for perf runs; they also print a "GPU PROFILE" block each second. No vsync:
        # it rounds every frame up to the screen's refresh, which hides a slowdown until a whole refresh is lost.
        timestamps = ["--gpu-profile", "--disable-vsync"] if perf_seconds is not None and not headless else []
        command = [*self._game_command(resolution, headless, scene), *movie, *timestamps, "--", *args]
        steps_limit = RUN_SECONDS if record_fps is None else RECORD_SECONDS * camera_samples
        steps_limit += (perf_seconds or 0.0) + (smoke_seconds or 0.0)  # a long soak is asked for, not a hang
        (artifacts / "camera_frames.txt").unlink(missing_ok=True)  # an earlier run's, when run_id is used again
        averager = recording.Averager(
            movie_folder,
            artifacts / "camera_frames.txt",
            camera_samples,
            camera_shutter,
            artifacts / "averaged",
            keep=keep_frames,
        )
        try:
            with averager if camera_samples > 1 else contextlib.nullcontext():
                result = process.run(
                    command,
                    timeout=steps_limit if timeout is None else timeout,
                    log=artifacts / "godot.log",
                    ready_marker="HARNESS READY",
                    ready_timeout=ready_timeout,
                    frame_timeout=ReadyClock.frame_timeout(ready_timeout),
                    start_limit=START_SECONDS if timeout is None else None,
                    offscreen=self.settings.offscreen and not headless,
                )
            if result.ready_seconds is not None:
                self.ready_clock.record(kind, result.ready_seconds)
            report = self._result(artifacts, result)
            # The pixels the 3D view really renders ("render_size"; older harnesses: the window's size). Not
            # "resolution", which is the stretch base size in a stretching project.
            run = report.get("run", {})
            rendered = run.get("render_size") or run.get("window_size")
            if not headless and rendered and list(rendered) != list(resolution):
                # A native window taller or wider than the screen is shrunk to fit (seen on Windows: 2560x1440
                # asked, 2560x1421 drawn). The harness renders at the size asked anyway (fit_resolution); this
                # still fires when it could not (a project with its own stretch mode).
                report["resolution_warning"] = (
                    f"rendered at {rendered[0]}x{rendered[1]}, not the {resolution[0]}x{resolution[1]} asked for: "
                    "the window did not fit this screen"
                )
        except AaaError as error:  # stopped, never ready or crashed: keep what was recorded with the error
            if record_fps is not None and averager.done:  # the clip frames made before it stopped
                error.details["recording"] = recording.finish(
                    averager.out, record_fps, keep_frames=True, complete=False
                ) | {"samples_folder": str(movie_folder)}
            elif record_fps is not None:
                error.details["recording"] = recording.finish(
                    movie_folder, record_fps * camera_samples, keep_frames=True, complete=False
                )
            raise
        if record_fps is not None:
            complete = report.get("status") == "pass" and report["exit_code"] == 0
            only: list[int] | None = None
            cut_problem = ""
            played = artifacts / "camera_path.json"
            cut = camera_preroll is not None or camera_samples > 1
            frames: list[dict[str, Any]] = []
            if cut and played.is_file():  # no file: the path did not play, the clip is the run
                try:
                    frames = json.loads(played.read_text(encoding="utf-8"))["frames"]
                    only = [int(frame["drawn"]) for frame in frames]
                except (KeyError, ValueError, TypeError, OSError):  # a project with an older harness, a cut-short file
                    cut_problem = (
                        "camera_path.json names no frame numbers (an older harness?): the clip is the whole run"
                    )
            if not only and averager.done:  # the run failed on the path: what the harness noted as it drew
                frames = averager.played()
                only = [int(frame["drawn"]) for frame in frames]
                cut_problem = ""
            drawn_fps = record_fps * camera_samples
            averaged: int | None = None
            source = movie_folder
            if camera_samples > 1 and only:
                try:
                    groups = recording.sample_groups(frames, camera_samples)
                    source = artifacts / "averaged"
                    averaged = recording.accumulate(
                        movie_folder, groups, camera_shutter, camera_samples, source, averager.done
                    )
                    drawn_fps, only = record_fps, None
                except (
                    OSError,
                    ValueError,
                    IndexError,
                    MemoryError,
                ) as error:  # a broken or missing frame, a full disk
                    if averager.done:  # their samples are gone: the clip is what was averaged during the run
                        for late in recording.frames_in(source)[averager.done :]:
                            late.unlink()
                        (source / "frame.wav").unlink(missing_ok=True)
                        averaged = recording.open_samples(camera_samples, camera_shutter)
                        with contextlib.suppress(OSError, ValueError, MemoryError):  # their sound; silent without
                            made = groups[: averager.done]
                            recording.accumulate(
                                movie_folder, made, camera_shutter, camera_samples, source, averager.done
                            )
                        drawn_fps, only, complete = record_fps, None, False
                        cut_problem = f"the last samples could not be averaged ({error}): the clip ends before them"
                    else:
                        shutil.rmtree(source, ignore_errors=True)
                        source = movie_folder
                        cut_problem = f"the samples could not be averaged ({error}): the clip is the frames as drawn"
            # Samples that were not averaged are kept: they took N times a recording's time, and can be tried again.
            keep = keep_frames or (camera_samples > 1 and (averaged is None or not complete))
            finished = recording.finish(source, drawn_fps, keep_frames=keep, complete=complete, only=only)
            if averaged is not None:
                finished |= {"samples": camera_samples, "samples_open": averaged}
                if camera_fstop is not None:
                    finished["f_stop"] = camera_fstop
                finished["shutter"] = round(360 * averaged / camera_samples, 1)  # what it came to in whole samples
                finished["frames_recorded"] = recording.frames_drawn(movie_folder)
                if keep:
                    finished["samples_folder"] = str(movie_folder)
                else:
                    shutil.rmtree(movie_folder)
            if cut_problem:
                finished["cut_warning"] = cut_problem
            if finished.get("size") and list(finished["size"]) != list(resolution):
                # The harness sets Movie Maker's size from the run's resolution; Godot ignores that for a project
                # whose stretch mode is "viewport" (its movie is the base viewport size), and an older harness
                # does not set it.
                finished["size_warning"] = (
                    f"recorded at {finished['size'][0]}x{finished['size'][1]}, not the {resolution[0]}x{resolution[1]} "
                    "asked for: the project's stretch mode is viewport, or its harness is older"
                )
            report["recording"] = finished
        return report

    def explore(
        self,
        *,
        scene: str | None = None,
        minutes: float = 10.0,
        seed: int = 0,
        cell_size: float = 1.5,
        fall_depth: float = 6.0,
        stop_when_explored: bool = False,
        quality: str = "medium",
        resolution: tuple[int, int] = DEFAULT_RESOLUTION,
        headless: bool = False,
        timeout: float | None = None,
    ) -> dict[str, Any]:
        """Runs the exploratory QA bot (`addons/aaa_harness/explorer.gd`) on a scene for up to `minutes` of game time.
        In headless mode passes `--fixed-fps 60` so game time advances as fast as the CPU can step physics."""
        imported = self.ensure_imported()
        kind = ReadyClock.key(self.settings.project, scene, quality, headless)
        ready_timeout = self.ready_clock.timeout(kind, imported)
        run_id = new_run_id("explore")
        artifacts = self.settings.artifacts / "runs" / run_id
        artifacts.mkdir(parents=True, exist_ok=True)
        args = [
            f"--aaa-artifacts={artifacts}",
            f"--aaa-run-id={run_id}",
            f"--aaa-revision={git_revision(self.settings.project)}",
            f"--aaa-quality={quality}",
            *([] if headless else [f"--aaa-resolution={resolution[0]}x{resolution[1]}"]),
            f"--aaa-explore={minutes}",
            f"--aaa-explore-seed={seed}",
            f"--aaa-explore-cell={cell_size}",
            f"--aaa-explore-fall-depth={fall_depth}",
            *(["--aaa-explore-stop-covered"] if stop_when_explored else []),
        ]
        fixed = ["--fixed-fps", "60"] if headless else []
        command = [*self._game_command(resolution, headless, scene), *fixed, "--", *args]
        steps_limit = RUN_SECONDS + minutes * 60.0 * (1.5 if headless else 3.0)
        result = process.run(
            command,
            timeout=steps_limit if timeout is None else timeout,
            log=artifacts / "godot.log",
            ready_marker="HARNESS READY",
            ready_timeout=ready_timeout,
            frame_timeout=ReadyClock.frame_timeout(ready_timeout),
            start_limit=START_SECONDS if timeout is None else None,
            offscreen=self.settings.offscreen and not headless,
        )
        if result.ready_seconds is not None:
            self.ready_clock.record(kind, result.ready_seconds)
        return self._result(artifacts, result)

    def _game_command(self, resolution: tuple[int, int], headless: bool, scene: str | None = None) -> list[str]:
        godot = str(self.settings.require_godot())
        project = str(self.settings.require_project())
        if scene is not None and not self.settings.inside_project(scene).is_file():
            raise AaaError("no_scene", f"No scene at {scene}.")
        tail = [scene] if scene else []
        if headless:
            return [godot, "--headless", "--path", project, "--audio-driver", "Dummy", *tail]
        width, height = resolution
        return [
            *process.display_prefix(self.settings.display, (width, height)),
            godot,
            "--path",
            project,
            "--resolution",
            f"{width}x{height}",
            "--audio-driver",
            "Dummy",
            *tail,
        ]

    def _result(self, artifacts: Path, result: process.Completed) -> dict[str, Any]:
        result_file = artifacts / "result.json"
        if not result_file.is_file():
            raise AaaError(
                "launch_failed",
                "The game exited without a harness result (crash, or the harness autoload is missing).",
                exit_code=result.returncode,
                log=str(artifacts / "godot.log"),
                tail=process.tail(result.output),
            )
        report: dict[str, Any] = json.loads(result_file.read_text(encoding="utf-8"))
        # The harness writes its verdict before the game quits and hears errors only once it is loaded: a crash on
        # the way out, or an error from an autoload before it, is not in that verdict.
        early = engine_errors(result.output.split("HARNESS READY", 1)[0])
        if report.get("status") == "pass" and (result.returncode != 0 or early):
            report["status"] = "fail"
            report["reason"] = (
                f"errors before the harness started: {'; '.join(early[:5])}"
                if early
                else f"the game ended with exit code {result.returncode} after its harness passed (a crash on quit)"
            )
            if early:  # counted like the ones the harness heard: such a run cannot become a baseline
                report.setdefault("log", {})["error_count"] = len(early)
            result_file.write_text(json.dumps(report, indent=2), encoding="utf-8")
        report["exit_code"] = result.returncode
        lines = result.lines_with(*HARNESS_LINES)
        report["lines"] = [line for line in lines if process.ReadyWatch.PROGRESS not in line]
        report["artifacts"] = str(artifacts)
        return report


def request_timeout(payload: dict[str, Any]) -> float:
    """How long a control request may take: its own duration plus a margin for slow renderers."""
    op = payload.get("op")
    seconds = payload.get("seconds", 0)
    duration = float(seconds) if isinstance(seconds, int | float) else 0.0
    if op == "route":
        return 1800.0  # the runner gives each checkpoint up to 25 s of game time; slow machines run slower
    if op == "explore":
        minutes = payload.get("minutes", 1.0)
        mins = float(minutes) if isinstance(minutes, int | float) and math.isfinite(minutes) else 1.0
        mins = max(0.01, min(mins, 240.0))
        return max(300.0, mins * 180.0 + 180.0)
    if op in ("perf", "input", "device"):
        return duration + 120.0
    if op in ("reset", "capture", "capture_at", "report"):
        return 300.0
    if op == "lighting":  # ten frames with every reflection probe drawn again: over 120 s for the pool on llvmpipe
        return 600.0
    if op == "frames":  # a few seconds a frame on a software renderer
        frames = [payload.get("count", 30), payload.get("settle", 0)]
        return 300.0 + 5.0 * sum(float(n) if isinstance(n, int | float) else 30.0 for n in frames)
    return 120.0


@dataclass
class LiveRun:
    """A game left running with its control port open, driven one request at a time."""

    run_id: str
    port: int
    artifacts: Path
    popen: subprocess.Popen[str]
    token: str = ""
    started: float = field(default_factory=time.monotonic)
    _ids: Iterator[int] = field(default_factory=lambda: itertools.count(1))

    @property
    def alive(self) -> bool:
        return self.popen.poll() is None


class RunManager:
    """Owns live runs: start, request, stop. Every run it starts it also stops (on stop, or at exit)."""

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self.godot = Godot(settings)
        self.runs: dict[str, LiveRun] = {}
        self._guard = threading.Lock()  # the MCP server calls in from worker threads

    def start(
        self,
        *,
        quality: str = "medium",
        resolution: tuple[int, int] = DEFAULT_RESOLUTION,
        headless: bool = False,
        port: int | None = None,
        ready_timeout: float | None = None,
        overrides: list[str] | None = None,
        scene: str | None = None,
        spot: str | None = None,
    ) -> dict[str, Any]:
        """Starts the game with its control port open. The port listens on 127.0.0.1 and every request must
        carry this run's token (passed to the game in the environment, never on the command line)."""
        import secrets
        import socket

        imported = self.godot.ensure_imported()
        kind = ReadyClock.key(self.settings.project, scene, quality, headless)
        if ready_timeout is None:
            ready_timeout = self.godot.ready_clock.timeout(kind, imported)
        token = secrets.token_hex(16)

        if port is None:
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                port = int(probe.getsockname()[1])
        run_id = new_run_id("live")
        artifacts = self.settings.artifacts / "runs" / run_id
        artifacts.mkdir(parents=True, exist_ok=True)
        args = [
            f"--aaa-artifacts={artifacts}",
            f"--aaa-run-id={run_id}",
            f"--aaa-revision={git_revision(self.settings.project)}",
            f"--aaa-quality={quality}",
            *([] if headless else [f"--aaa-resolution={resolution[0]}x{resolution[1]}"]),
            f"--aaa-control-port={port}",
            *([spot_arg(spot)] if spot is not None else []),
            *(overrides or []),
        ]
        command = [*self.godot._game_command(resolution, headless, scene), "--", *args]
        offscreen = self.settings.offscreen and not headless
        with (artifacts / "godot.log").open("w", encoding="utf-8") as log:  # the child keeps its own handle
            try:
                popen = subprocess.Popen(
                    command,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                    text=True,
                    env={**os.environ, CONTROL_TOKEN_VARIABLE: token},
                    **process.own_group(),
                    **(process.start_hidden() if offscreen else {}),
                )
            except OSError as error:
                raise process.cannot_start(command, error) from None
        if offscreen:
            process.keep_hidden(popen)
        run = LiveRun(run_id, port, artifacts, popen, token)
        with self._guard:
            self.runs[run_id] = run
        frames = ReadyClock.frame_timeout(ready_timeout)
        watch = process.ReadyWatch(f"HARNESS CONTROL port={port}", ready_timeout, START_SECONDS, frame_window=frames)
        seen = 0
        while (problem := watch.problem()) is None:
            lines = self._log_text(run).splitlines(keepends=True)
            if lines and not lines[-1].endswith("\n"):
                lines.pop()  # still being written
            for line in lines[seen:]:
                watch.see(line)
            seen = len(lines)
            if not run.alive:
                with self._guard:
                    self.runs.pop(run_id, None)
                process.kill_group(popen)  # a display wrapper can outlive the game
                raise AaaError(
                    "launch_failed",
                    "The game exited before it was ready.",
                    exit_code=popen.returncode,
                    log=str(artifacts / "godot.log"),
                    tail=process.tail(self._log_text(run)),
                )
            if watch.ready_seconds is not None:
                self.godot.ready_clock.record(kind, watch.ready_seconds)
                try:
                    status = self.request(run_id, {"op": "status"})
                except AaaError:
                    self.stop(run_id)  # never leave a run the caller has no id for
                    raise
                return {"ok": True, "run_id": run_id, "port": port, "artifacts": str(artifacts), "status": status}
            time.sleep(0.5)
        self.stop(run_id)
        raise AaaError(
            "not_ready",
            f"The game {problem}, so it was stopped.",
            log=str(artifacts / "godot.log"),
        )

    def request(self, run_id: str, payload: dict[str, Any], timeout: float | None = None) -> dict[str, Any]:
        """Sends one control request and waits for its reply. ``timeout`` defaults to what the op can take."""
        import socket

        run = self._get(run_id)
        if timeout is None:
            timeout = request_timeout(payload)
        payload = {**payload, "id": next(run._ids), "token": run.token}
        try:
            with socket.create_connection(("127.0.0.1", run.port), timeout=10) as connection:
                connection.settimeout(timeout)
                connection.sendall((json.dumps(payload) + "\n").encode())
                buffer = b""
                while b"\n" not in buffer:
                    chunk = connection.recv(65536)
                    if not chunk:
                        break
                    buffer += chunk
        except TimeoutError:
            raise AaaError("timeout", f"{payload['op']} got no answer within {timeout:.0f} s.", run_id=run_id) from None
        except OSError as error:
            raise AaaError(
                "disconnected",
                f"Cannot reach run {run_id} on port {run.port}: {error}. It may have crashed; see its log.",
                run_id=run_id,
                alive=run.alive,
                log=str(run.artifacts / "godot.log"),
            ) from None
        if b"\n" not in buffer:  # nothing, or a reply cut short
            raise AaaError(
                "disconnected",
                f"Run {run_id} closed the connection without {'finishing its' if buffer else 'an'} answer.",
                run_id=run_id,
                alive=run.alive,
                log=str(run.artifacts / "godot.log"),
            )
        reply: dict[str, Any] = json.loads(buffer.decode().split("\n", 1)[0])
        if reply.get("id") not in (payload["id"], None):
            raise AaaError(
                "stale_reply", f"Run {run_id} answered request {reply.get('id')}, not {payload['id']}.", run_id=run_id
            )
        if not reply.get("ok"):
            failure = {"code": "request_failed", "message": "request failed", **reply.get("error", {})}
            more = {key: value for key, value in failure.items() if key not in ("code", "message", "run_id")}
            raise AaaError(failure["code"], failure["message"], run_id=run_id, **more)
        result: dict[str, Any] = reply.get("result", {})
        return result

    def stop(self, run_id: str, timeout: float = 15) -> dict[str, Any]:
        """Asks the game to quit (it writes result.json), then makes sure the whole process group is gone.
        A game busy with another request cannot answer, so the ask is short and the group is killed after
        ``timeout`` seconds at most."""
        run = self._get(run_id)
        result: dict[str, Any] | None = None
        if run.alive:
            with contextlib.suppress(AaaError):
                self.request(run_id, {"op": "quit"}, timeout=5)
            with contextlib.suppress(subprocess.TimeoutExpired):
                run.popen.wait(timeout=timeout)
        process.kill_group(run.popen)
        with self._guard:
            self.runs.pop(run_id, None)
        result_file = run.artifacts / "result.json"
        if result_file.is_file():
            result = json.loads(result_file.read_text(encoding="utf-8"))
        return {
            "ok": True,
            "run_id": run_id,
            "exit_code": run.popen.returncode,
            "processes_left": process.group_alive(run.popen),
            "result": result,
            "log": str(run.artifacts / "godot.log"),
        }

    def stop_all(self) -> None:
        with self._guard:
            run_ids = list(self.runs)
        for run_id in run_ids:
            with contextlib.suppress(AaaError):
                self.stop(run_id)

    def kill(self, run_id: str) -> bool:
        """Ends a run without asking it first. Returns whether any of its processes are left."""
        run = self._get(run_id)
        process.kill_group(run.popen)
        with self._guard:
            self.runs.pop(run_id, None)
        return process.group_alive(run.popen)

    def kill_all(self) -> None:
        """Ends every live run without asking the game first: for a server that is being terminated itself."""
        for run in self._snapshot():
            process.kill_group(run.popen)

    def list(self) -> list[dict[str, Any]]:
        return [
            {
                "run_id": r.run_id,
                "port": r.port,
                "alive": r.alive,
                "artifacts": str(r.artifacts),
                "seconds": round(time.monotonic() - r.started, 1),
            }
            for r in self._snapshot()
        ]

    def _get(self, run_id: str) -> LiveRun:
        with self._guard:
            run = self.runs.get(run_id)
            live = ", ".join(self.runs) or "none"
        if run is None:
            raise AaaError("no_run", f"No live run {run_id}. Live runs: {live}.")
        return run

    def _snapshot(self) -> tuple[LiveRun, ...]:
        with self._guard:
            return tuple(self.runs.values())

    @staticmethod
    def _log_text(run: LiveRun) -> str:
        path = run.artifacts / "godot.log"
        return path.read_text(errors="replace", encoding="utf-8") if path.is_file() else ""
