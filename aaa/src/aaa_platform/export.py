"""Packaged builds: export the project with the installed export templates, then smoke the build itself.

An export is the only test of what players actually run: compiled scripts, the .pck and the template binary,
none of which an editor run exercises. Templates are looked up where the editor looks for them, so a missing
or misnamed template folder fails here with a clear message instead of as a vague export error.
"""

from __future__ import annotations

import os
import platform as host_platform
import re
import sys
from dataclasses import dataclass
from fnmatch import fnmatchcase
from pathlib import Path
from typing import Any

from aaa_platform import process
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import Godot, engine_errors, new_run_id, project_files

PRESETS_FILE = "export_presets.cfg"
# First line of a temporary preset. A file that starts with it was left by an export that was killed before
# it could clean up, so the next export replaces it instead of treating it as the project's own.
TEMPORARY_MARK = "; aaa export: temporary preset, safe to delete"
# The editor's GODOT_VERSION_FULL_CONFIG: major.minor[.patch].status[.mono], the export template folder name.
TEMPLATE_VERSION = re.compile(r"^(\d+\.\d+(?:\.\d+)?\.[a-z0-9_]+(?:\.mono)?)(?:\.|$)")


@dataclass(frozen=True)
class Target:
    name: str  # the platform name this tool takes
    godot_platform: str  # the preset's platform= value
    binary: str  # the exported file name
    templates: tuple[str, ...]  # files the release export needs in the template folder
    debug_templates: tuple[str, ...]
    host: str  # sys.platform prefix of the machine that can run the build


TARGETS = {
    "linux": Target("linux", "Linux", "game.x86_64", ("linux_release.x86_64",), ("linux_debug.x86_64",), "linux"),
    "windows": Target(
        "windows",
        "Windows Desktop",
        "game.exe",
        ("windows_release_x86_64.exe",),
        ("windows_debug_x86_64.exe",),
        "win32",
    ),
    "macos": Target("macos", "macOS", "game.zip", ("macos.zip",), ("macos.zip",), "darwin"),
}
MODES = ("release", "debug")
# How the export log names each file it packs; a colour code may follow.
STORED = re.compile(r"Storing File: res://([^\x1b\r\n]+)")
# Strings and comments of the files that can name another one; group 1 is a string's text.
GDSCRIPT_TEXT = re.compile(r'"""(.*?)"""|"((?:\\.|[^"\\\n])*)"|\'((?:\\.|[^\'\\\n])*)\'|#[^\n]*', re.DOTALL)
CSHARP_TEXT = re.compile(r'"((?:\\.|[^"\\\n])*)"|//[^\n]*|/\*.*?\*/', re.DOTALL)
SCENE_TEXT = re.compile(r'"((?:\\.|[^"\\])*)"')
SOURCES = {".gd": GDSCRIPT_TEXT, ".cs": CSHARP_TEXT, ".tscn": SCENE_TEXT, ".tres": SCENE_TEXT}
# Scripts an exported game never runs: editor plugins, and tools started with --script (templates refuse it).
TOOL_SCRIPT = re.compile(r"^extends\s+(?:Editor\w+|SceneTree|MainLoop)\b", re.MULTILINE)
# What a script fills in later: %s, %03d, {name}, and the * of a file filter.
FILLED_IN = re.compile(r"%[-+0-9.]*[a-zA-Z]|\{[^{}]*\}|\*")
# Files the editor lists as text (its textfile_extensions). A script that writes any .txt does not read the project's
# readme, so these count only when named in full.
TEXT_FILES = {".txt", ".md", ".cfg", ".ini", ".log", ".json", ".yml", ".yaml", ".toml", ".xml"}


def template_version(version_line: str) -> str:
    """The template folder name for an editor's ``--version`` line, e.g.
    ``4.7.2.stable.mono.custom_build.ed1daf0bf`` -> ``4.7.2.stable.mono``."""
    match = TEMPLATE_VERSION.match(version_line.strip())
    if not match:
        raise AaaError("bad_version", f"Cannot read a Godot version from {version_line!r}.")
    return match.group(1)


def templates_root(editor: Path, env: dict[str, str] | None = None) -> Path:
    """Where this editor reads export templates: beside a self-contained editor (``._sc_`` or ``_sc_``,
    as aaa/engine/install.sh makes), else the per-user data folder of the platform."""
    env = dict(os.environ) if env is None else env
    folder = editor.resolve().parent
    if (folder / "._sc_").exists() or (folder / "_sc_").exists():
        return folder / "editor_data" / "export_templates"
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "Godot" / "export_templates"
    if sys.platform == "win32":
        return Path(env.get("APPDATA", Path.home() / "AppData" / "Roaming")) / "Godot" / "export_templates"
    data = Path(env["XDG_DATA_HOME"]) if env.get("XDG_DATA_HOME") else Path.home() / ".local" / "share"
    return data / "godot" / "export_templates"


# Files add-ons read themselves, which Godot does not count as resources: grooms and face rigs, and their measures.
RAW_FILES = "*.hair, *.rig, *.json"
# Editor-only add-ons that must never ship in a packaged game export.
EDITOR_ONLY_EXCLUDES = "addons/aaa_blockout/*"


def preset_text(target: Target, export_path: Path) -> str:
    """A minimal preset: every resource, the .pck beside the binary (so the binary stays the stock
    template, which the check below relies on)."""
    lines = [
        TEMPORARY_MARK,
        "",
        "[preset.0]",
        f'name="{target.godot_platform}"',
        f'platform="{target.godot_platform}"',
        "runnable=true",
        'export_filter="all_resources"',
        f'include_filter="{RAW_FILES}"',
        f'exclude_filter="{EDITOR_ONLY_EXCLUDES}"',
        f'export_path="{export_path.as_posix()}"',
        "",
        "[preset.0.options]",
    ]
    if target.name == "macos":
        # The macOS exporter refuses a build without a bundle identifier.
        lines += ['binary_format/architecture="universal"', 'application/bundle_identifier="org.aaa.game"']
    else:
        lines += ["binary_format/embed_pck=false", 'binary_format/architecture="x86_64"']
    return "\n".join(lines) + "\n"


def preset_names(text: str) -> list[str]:
    return re.findall(r'^name="([^"]*)"', text, re.MULTILINE)


def preset_value(text: str, name: str, key: str) -> str | None:
    """A text setting of the preset called ``name``, or None when its block has none."""
    for block in re.split(r"^\[preset\.\d+\]", text, flags=re.MULTILINE)[1:]:
        if name in preset_names(block):
            value = re.search(rf'^{key}="([^"]*)"', block, re.MULTILINE)
            return value.group(1) if value else None
    return None


def preset_platform(text: str, name: str) -> str | None:
    """The Godot platform of the preset called ``name``, or None when its block has none."""
    return preset_value(text, name, "platform")


def names_file(text: str, file: str) -> bool:
    """Whether a string in a script or scene names the project file ``file`` (its path without res://): in full
    ("res://data/level.bin", "level.bin"), or with a part filled in later ("res://data/%s.bin", ".bin")."""
    absolute = text.startswith("res://")
    name = text.removeprefix("res://").strip("/")
    kind = Path(file).suffix
    if "://" in name or not kind or not name.endswith(kind):
        return False
    if name == kind:
        name = "*" + name
    parts = FILLED_IN.split(name)
    if len(parts) > 1 and not absolute and kind.lower() in TEXT_FILES:
        return False
    pattern = ".*".join(re.escape(part) for part in parts)
    return re.fullmatch(pattern if absolute else f"(?:.*/)?{pattern}", file) is not None


def left_out(project: Path, log: str, excluded: str = "") -> list[dict[str, str]]:
    """Project files that an exported script or scene names but the export did not pack: Godot packs resources, and a
    file it has no loader for (.bin, .hair) only when the preset's include filter lists it. The game then finds
    nothing at run time. ``excluded`` is the preset's exclude filter: those files are left out on purpose."""
    stored = {name.strip().removesuffix(".import").removesuffix(".remap") for name in STORED.findall(log)}
    filters = [f.strip().removeprefix("res://") for f in excluded.split(",") if f.strip()]
    files = [path.relative_to(project).as_posix() for path in project_files(project)]
    missing = [
        file
        for file in files
        if file not in stored
        and not file.endswith((".import", ".uid"))
        and not any(fnmatchcase(file, f) or fnmatchcase(Path(file).name, f) for f in filters)
    ]
    found: dict[str, str] = {}
    for source in files if missing else []:
        strings = SOURCES.get(Path(source).suffix)
        if strings is None or source not in stored:
            continue
        text = (project / source).read_text(encoding="utf-8", errors="replace")
        if source.endswith(".gd") and TOOL_SCRIPT.search(text):
            continue
        named = {next((g for g in match.groups() if g), "") for match in strings.finditer(text)}
        for file in missing:
            if file not in found and any(names_file(string, file) for string in named):
                found[file] = source
    return [{"file": file, "named_in": found[file]} for file in sorted(found)]


def leaked_editor_files(log: str) -> list[str]:
    """Editor-only files (such as `addons/aaa_blockout/*`) that were unexpectedly packed into an export."""
    stored = {name.strip().removesuffix(".import").removesuffix(".remap") for name in STORED.findall(log)}
    patterns = [f.strip().removeprefix("res://") for f in EDITOR_ONLY_EXCLUDES.split(",") if f.strip()]
    return sorted(file for file in stored if any(fnmatchcase(file, pat) for pat in patterns))


def host_can_run(target: Target) -> bool:
    return sys.platform.startswith(target.host) and (
        target.name != "linux" or host_platform.machine() in ("x86_64", "AMD64")
    )


class Exporter:
    def __init__(self, settings: Settings, godot: Godot) -> None:
        self.settings = settings
        self.godot = godot

    def templates(self) -> dict[str, Any]:
        """The template folder this editor reads and which targets it can export."""
        editor = self.settings.require_godot()
        version = template_version(self.godot.version())
        folder = templates_root(editor) / version
        present = {
            name: {
                mode: all((folder / f).is_file() for f in (t.templates if mode == "release" else t.debug_templates))
                for mode in MODES
            }
            for name, t in TARGETS.items()
        }
        return {"folder": str(folder), "version": version, "exists": folder.is_dir(), "targets": present}

    def export(
        self,
        target: str = "linux",
        *,
        mode: str = "release",
        preset: str | None = None,
        smoke_seconds: float | None = 3.0,
        timeout: float = 1800,
    ) -> dict[str, Any]:
        """Exports the project for ``target`` and, when this machine can run the build, smokes it
        (``smoke_seconds`` None skips that; see ``_smoke``).

        ``preset`` names a preset in the project's export_presets.cfg. Without one, a project with no presets
        file gets a minimal temporary preset (removed afterwards); a project with its own file must name one.
        """
        if target not in TARGETS:
            raise AaaError("bad_target", f"Export target must be one of {', '.join(TARGETS)}.")
        if mode not in MODES:
            raise AaaError("bad_mode", "Export mode must be release or debug.")
        spec = TARGETS[target]
        found = self.templates()
        if not found["targets"][target][mode]:
            raise AaaError(
                "no_templates",
                f"No {target} {mode} export templates in {found['folder']}. Install the engine package with "
                "aaa/engine/install.sh, or the editor's matching templates (docs/ENGINE.md).",
                folder=found["folder"],
            )
        project = self.settings.require_project()
        self.godot.ensure_imported()
        run_id = new_run_id("export")
        out_dir = self.settings.writable(self.settings.artifacts / "exports" / run_id / target)
        out_dir.mkdir(parents=True, exist_ok=True)
        binary = out_dir / spec.binary

        presets = self.settings.writable(project / PRESETS_FILE)
        temporary = False
        excluded = ""
        stale = presets.is_file() and presets.read_text(encoding="utf-8").startswith(TEMPORARY_MARK)
        if stale:
            presets.unlink()
        if presets.is_file():
            text = presets.read_text(encoding="utf-8")
            names = preset_names(text)
            if preset is None or preset not in names:
                raise AaaError(
                    "no_preset",
                    f"{PRESETS_FILE} has no preset {preset!r}; name one of: {', '.join(names) or 'none'}.",
                    presets=names,
                )
            # Godot exports for the preset's platform whatever the output file is called.
            platform = preset_platform(text, preset)
            if platform != spec.godot_platform:
                raise AaaError("wrong_preset", f"Preset {preset!r} is for {platform}, not {target}.", platform=platform)
            preset_name = preset
            excluded = preset_value(text, preset, "exclude_filter") or ""
        else:
            if preset is not None:
                raise AaaError("no_preset", f"The project has no {PRESETS_FILE}, so there is no preset {preset!r}.")
            presets.write_text(preset_text(spec, binary), encoding="utf-8")
            temporary = True
            preset_name = spec.godot_platform
            excluded = EDITOR_ONLY_EXCLUDES

        # Godot keeps the scenes it converted for the last export and does not open one again while its own file is
        # unchanged, so a scene that lost a texture or script since then exported without an error.
        for cache in (project / ".godot" / "exported").glob("*/file_cache"):
            self.settings.writable(cache).unlink()

        log = out_dir.parent / f"export-{target}.log"
        try:
            result = process.run(
                [
                    str(self.settings.require_godot()),
                    "--headless",
                    "--path",
                    str(project),
                    f"--export-{mode}",
                    preset_name,
                    str(binary),
                ],
                timeout=timeout,
                log=log,
            )
        finally:
            if temporary:
                presets.unlink(missing_ok=True)
        # The editor complains about keys a hand-written preset leaves out; only the export's own errors count.
        errors = [e for e in engine_errors(result.output) if "Couldn't find the given section" not in e]
        if result.returncode != 0 or not binary.is_file() or errors:
            raise AaaError(
                "export_failed",
                f"The {target} {mode} export failed (exit {result.returncode}).",
                errors=errors[:20],
                log=str(log),
                tail=process.tail(result.output),
            )
        files = sorted(p.name for p in out_dir.iterdir())
        lost = left_out(project, result.output, excluded)
        leaked = leaked_editor_files(result.output)
        report: dict[str, Any] = {
            "ok": not lost and not leaked,
            "run_id": run_id,
            "target": target,
            "mode": mode,
            "preset": preset_name,
            "temporary_preset": temporary,
            "removed_stale_preset": stale,
            "out": str(out_dir),
            "files": files,
            "bytes": sum(p.stat().st_size for p in out_dir.iterdir() if p.is_file()),
            "seconds": round(result.seconds, 1),
            "log": str(log),
        }
        if lost:
            report["left_out"] = lost
        if leaked:
            report["editor_only_leaked"] = leaked
        if smoke_seconds is None:
            report["smoke"] = {"status": "skipped"}
        elif not host_can_run(spec):
            report["smoke"] = {"status": "blocked", "reason": f"a {target} build does not run on this machine"}
        else:
            report["smoke"] = self._smoke(binary, mode, out_dir.parent / f"smoke-{target}", smoke_seconds)
            report["ok"] = not lost and not leaked and report["smoke"]["status"] == "pass"
        return report

    def _smoke(self, binary: Path, mode: str, artifacts: Path, seconds: float) -> dict[str, Any]:
        """Runs the exported game headless. A debug build runs the harness smoke step (it writes result.json);
        a release build carries no test interface (harness.gd), so it runs for the same time and must quit
        cleanly with no engine errors."""
        artifacts.mkdir(parents=True, exist_ok=True)
        command = [str(binary), "--headless", "--audio-driver", "Dummy"]
        if mode == "debug":
            kind = "harness"
            command += [
                "--",
                f"--aaa-artifacts={artifacts}",
                f"--aaa-run-id={artifacts.parent.name}",
                f"--aaa-smoke={seconds}",
            ]
            ready: dict[str, Any] = {"ready_marker": "HARNESS READY", "ready_timeout": 120.0}
        else:
            kind = "plain"
            command += ["--quit-after", str(max(1, round(seconds * 60)))]
            ready = {}
        result = process.run(command, timeout=max(120.0, seconds * 10), log=artifacts / "game.log", **ready)
        smoke_lines = result.lines_with("SMOKE ")
        errors = engine_errors(result.output)
        passed = result.returncode == 0 and not errors
        if kind == "harness":
            passed = passed and any(line.startswith("SMOKE OK") for line in smoke_lines)
        return {
            "status": "pass" if passed else "fail",
            "kind": kind,
            "exit_code": result.returncode,
            "lines": smoke_lines,
            "errors": errors[:20],
            "log": str(artifacts / "game.log"),
        }
