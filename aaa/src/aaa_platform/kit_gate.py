"""The kit gate: every maintained Blender kit exports the same files each time, and those files are sound.

A manifest (``blender/kits.json``) lists the kits with their seeds and how many models each makes. The gate runs each
script several times, compares the sha256 of everything it wrote (models and textures), looks inside the models for
what Godot imports without a word (no triangles, coordinates that are not numbers), then imports one copy into an empty
project and runs ``aaa validate`` on it. The game's own project is never touched.

``checks_passed`` speaks only for the kits and runs that were asked for. ``g7_acceptance`` is met only by every kit of
the platform's own manifest, at least three identical exports of each, and Godot having imported every model. The
manifest is not taken at its word: every kit script in the folder must be in it, and the folder must be as committed.
"""

from __future__ import annotations

import hashlib
import json
import re
import shutil
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict, dataclass, field, replace
from pathlib import Path
from typing import Any

from aaa_platform import glb
from aaa_platform.blender import Blender
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import Godot, git_revision, new_run_id
from aaa_platform.validate import AssetValidator

MANIFEST = "kits.json"
KIT_SCRIPTS = ("*_kit.py", "rubble_*.py")  # what a maintained kit in the platform's blender folder is called
DEFAULT_RUNS = 3
ACCEPTANCE_RUNS = 3  # G7's criterion: byte-identical across three runs
PROJECT = 'config_version=5\n\n[application]\n\nconfig/name="kit gate"\n'
IMPORTED_SCENE = re.compile(r'^path="res://([^"]+)"', re.MULTILINE)
NOT_IMPORTED = "\nvalid=false"  # in the .import file of a source Godot could not read
# Nothing in the gate's project uses the kits, so every model is reported unused there.
EXPECTED_WARNINGS = frozenset({"unused"})


@dataclass(frozen=True)
class Kit:
    name: str
    script: Path
    seed: int
    models: int


@dataclass(frozen=True)
class Issue:
    kind: str
    kit: str
    file: str
    detail: str


@dataclass
class Export:
    """What one run of a kit wrote: sha256 by file name, or why it failed."""

    folder: Path
    seconds: float = 0.0
    digests: dict[str, str] = field(default_factory=dict)
    error: AaaError | None = None


def kit_scripts(folder: Path) -> set[Path]:
    """The maintained kit scripts in a folder, whatever a manifest says."""
    return {path.resolve() for pattern in KIT_SCRIPTS for path in folder.glob(pattern)}


def load_manifest(path: Path) -> list[Kit]:
    """The kits of a manifest; scripts are named relative to it."""
    try:
        entries = json.loads(path.read_text(encoding="utf-8"))["kits"]
        kits = [Kit(e["name"], (path.parent / e["script"]).resolve(), e["seed"], e["models"]) for e in entries]
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise AaaError(
            "bad_manifest", f"{path} needs a list of kits, each with a name, script, seed and models: {error!r}"
        ) from None
    names = [kit.name for kit in kits]
    # The name becomes a folder of the exports and of the gate's project.
    if not kits or len(set(names)) != len(names) or not all(isinstance(n, str) and n.isidentifier() for n in names):
        raise AaaError("bad_manifest", f"{path}: kits need different names of letters, digits and _, not {names}.")
    if any(type(number) is not int for kit in kits for number in (kit.seed, kit.models)):
        raise AaaError("bad_manifest", f"{path}: seed and models are whole numbers.")
    if empty := [kit.name for kit in kits if kit.models < 1]:
        raise AaaError("bad_manifest", f"{path}: a kit writes at least one model; not so for {', '.join(empty)}.")
    return kits


class KitGate:
    def __init__(self, settings: Settings, blender: Blender) -> None:
        self.settings = settings
        self.blender = blender

    def run(
        self,
        manifest: Path,
        out: Path | None = None,
        *,
        only: list[str] | None = None,
        runs: int = DEFAULT_RUNS,
        jobs: int = 1,
    ) -> dict[str, Any]:
        """Exports each kit ``runs`` times and checks the results; ``checks_passed`` is whether there are no issues.

        The first round runs one kit at a time, because the kits download shared scans into one cache. Later rounds
        run ``jobs`` at a time."""
        kits = load_manifest(manifest)
        for kit in kits:
            self.settings.runnable_script(kit.script)
        if runs < 2 or jobs < 1:
            raise AaaError("bad_argument", "The gate needs at least 2 runs to compare, and at least 1 job.")
        if unknown := set(only or []) - {kit.name for kit in kits}:
            raise AaaError("bad_argument", f"No kit named {', '.join(sorted(unknown))} in the manifest.")
        chosen = [kit for kit in kits if not only or kit.name in only]
        folder = out or self.settings.artifacts / "kit_gate" / new_run_id("kits")
        if folder.exists() and any(folder.iterdir()):
            raise AaaError("bad_argument", f"{folder} is not empty; old files would count as exported ones.")
        blender_version = self.blender.version()
        revision = git_revision(self.settings.root)  # before the long exports, so it names the scripts that ran
        sources = git_revision(self.settings.root / "blender")
        committed = sources != "unknown" and not sources.endswith("-dirty")

        exports = {kit.name: [self._export(kit, folder / "run_1" / kit.name)] for kit in chosen}
        again = [
            (kit, folder / f"run_{number}" / kit.name)
            for number in range(2, runs + 1)
            for kit in chosen
            if exports[kit.name][0].error is None  # a script that fails once is a failure already
        ]
        with ThreadPoolExecutor(jobs) as pool:
            for (kit, _), export in zip(again, pool.map(lambda job: self._export(*job), again), strict=True):
                exports[kit.name].append(export)

        issues = [issue for kit in chosen for issue in _export_issues(kit, exports[kit.name])]
        first = {kit.name: exports[kit.name][0] for kit in chosen}
        issues += [
            Issue("bad_model", name, file, problem)
            for name, export in first.items()
            for file in export.digests
            if file.endswith(".glb")
            for problem in glb.problems(export.folder / file)
        ]
        validation, found = self._validate(folder / "project", first)
        issues += found

        report = {
            "ok": not issues,  # the command's exit code
            "checks_passed": not issues,
            "g7_acceptance": self._acceptance(manifest, kits, exports, issues, validation, committed),
            "issues": [asdict(issue) for issue in issues],
            "manifest": str(manifest),
            "blender": blender_version,
            "revision": revision,
            "runs": runs,
            "kits": [_kit_report(kit, exports[kit.name]) for kit in chosen],
            "validation": validation,
            "report": str(folder / "report.json"),
        }
        (folder / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        for kit in chosen:
            for export in exports[kit.name][1:]:
                if export.digests == first[kit.name].digests:  # a copy of the first; a different one is evidence
                    shutil.rmtree(export.folder)
        return report

    def _acceptance(
        self,
        manifest: Path,
        kits: list[Kit],
        exports: dict[str, list[Export]],
        issues: list[Issue],
        validation: dict[str, Any],
        committed: bool,
    ) -> dict[str, Any]:
        """Whether this run proves G7's criteria, and if not, everything it lacks."""
        lacks = []
        if manifest.resolve() != (self.settings.root / "blender" / MANIFEST).resolve():
            lacks.append("not the platform's own manifest")
        if not committed:
            lacks.append("the blender folder is not as committed, or not in Git")
        if unlisted := kit_scripts(self.settings.root / "blender") - {kit.script for kit in kits}:
            lacks.append(f"scripts not in the manifest: {', '.join(sorted(path.name for path in unlisted))}")
        if left_out := [kit.name for kit in kits if kit.name not in exports]:
            lacks.append(f"kits not run: {', '.join(left_out)}")
        for name, done in exports.items():
            identical = sum(export.error is None and export.digests == done[0].digests for export in done)
            if identical < ACCEPTANCE_RUNS:
                lacks.append(f"{name}: {identical} identical exports, not {ACCEPTANCE_RUNS}")
        exported = sum(_models(done[0]) for done in exports.values())
        imported = validation.get("models_imported", 0)
        if not validation["ran"] or not exported or imported != exported:
            lacks.append(f"Godot imported and validated {imported} of {exported} models")
        if issues:
            lacks.append(f"{len(issues)} issues")
        return {"met": not lacks, "lacks": lacks}

    def _export(self, kit: Kit, folder: Path) -> Export:
        folder.mkdir(parents=True)
        try:
            result = self.blender.export_kit(kit.script, folder, seed=kit.seed)
        except AaaError as error:
            return Export(folder, error=error)
        digests = {
            path.relative_to(folder).as_posix(): hashlib.sha256(path.read_bytes()).hexdigest()
            for path in sorted(folder.rglob("*"))
            if path.is_file()
        }
        return Export(folder, result["seconds"], digests)

    def _validate(self, project: Path, exports: dict[str, Export]) -> tuple[dict[str, Any], list[Issue]]:
        """Imports the kits into a new, empty project and validates them there."""
        good = {name: export for name, export in exports.items() if export.error is None}
        if not good:
            return {"ran": False, "why": "no kit exported"}, []
        project.mkdir(parents=True)
        (project / "project.godot").write_text(PROJECT, encoding="utf-8")
        for name, export in good.items():
            shutil.copytree(export.folder, project / "kits" / name)
        settings = replace(self.settings, project=project)
        godot = Godot(settings)
        try:
            godot.import_assets()
        except AaaError as error:
            if error.code != "import_failed":
                raise
            unread = sorted(p for p in project.rglob("*.import") if NOT_IMPORTED in p.read_text(encoding="utf-8"))
            files = [path.with_suffix("").relative_to(project / "kits") for path in unread]
            issues = [
                Issue("import_failed", file.parts[0], Path(*file.parts[1:]).as_posix(), "Godot could not import it")
                for file in files
            ]
            why = {"ran": False, "why": error.message, "log": error.details.get("log")}
            return why, issues or [Issue("import_failed", "", "", error.message)]
        result = AssetValidator(settings, godot).validate()
        warnings = []
        models = sorted((project / "kits").rglob("*.glb"))
        unimported = [model for model in models if not _imported(project, model)]
        issues = [
            Issue(
                "import_failed",
                model.relative_to(project / "kits").parts[0],
                Path(*model.relative_to(project / "kits").parts[1:]).as_posix(),
                "Godot reported no error but wrote no scene",
            )
            for model in unimported
        ]
        for found in result["issues"]:
            kit, _, file = found["path"].removeprefix("res://kits/").partition("/")
            if found["severity"] == "error":
                issues.append(Issue(found["kind"], kit, file, found["detail"]))
            elif found["kind"] not in EXPECTED_WARNINGS:
                warnings.append(found)
        return {
            "ran": True,
            "godot": godot.version(),
            "models_imported": len(models) - len(unimported),
            "errors": result["errors"],
            "warnings": warnings,
            "files": result["scanned"]["files"],
            "log": result["log"],
        }, issues


def _models(export: Export) -> int:
    return sum(file.endswith(".glb") for file in export.digests)


def _imported(project: Path, model: Path) -> bool:
    """Whether Godot wrote the scene that the model's .import file names."""
    settings = model.with_name(model.name + ".import")
    scene = IMPORTED_SCENE.search(settings.read_text(encoding="utf-8")) if settings.is_file() else None
    return scene is not None and (project / scene.group(1)).is_file()


def _export_issues(kit: Kit, exports: list[Export]) -> list[Issue]:
    issues = []
    for number, export in enumerate(exports, 1):
        if export.error is not None:
            log = export.error.details.get("log", "no log")
            issues.append(Issue("export_failed", kit.name, "", f"run {number}: {export.error.message} ({log})"))
    good = [(number, export) for number, export in enumerate(exports, 1) if export.error is None]
    if not good:
        return issues
    base_number, base = good[0]
    models = _models(base)
    if models != kit.models:
        issues.append(Issue("model_count", kit.name, "", f"wrote {models} models, the manifest says {kit.models}"))
    for number, export in good[1:]:
        for file in sorted(base.digests.keys() | export.digests.keys()):
            before, after = base.digests.get(file), export.digests.get(file)
            if before != after:
                detail = f"sha256 {before or 'missing'} in run {base_number}, {after or 'missing'} in run {number}"
                issues.append(Issue("not_repeatable", kit.name, file, detail))
    return issues


def _kit_report(kit: Kit, exports: list[Export]) -> dict[str, Any]:
    return {
        "name": kit.name,
        "script": kit.script.name,
        "seed": kit.seed,
        "seconds": [export.seconds for export in exports],
        "repeatable": len(exports) > 1
        and all(export.error is None and export.digests == exports[0].digests for export in exports),
        "sha256": exports[0].digests,
    }
