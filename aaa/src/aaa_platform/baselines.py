"""Approved visual baselines: the frames a person or agent looked at and accepted, kept with the game so a
later run can be checked against them.

Layout: ``<project>/baselines/<scene>/<profile>/<view>.png`` plus ``<view>.json`` (who approved it, from which
run and revision, the camera). The profile is renderer + GPU model + quality + resolution: frames from different
hardware or settings are never compared with each other. Driver and library versions are left out of the
profile, so a driver update is compared against the same baselines (and reported), never silently reset.
The folder carries a ``.gdignore`` so Godot does not
import the pictures.
"""

from __future__ import annotations

import json
import re
import shutil
import time
from pathlib import Path
from typing import Any

from aaa_platform import compare as image_compare
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError

DEFAULT_THRESHOLD = 0.97
# The score a check's verdict is made on: whether higher is better, and its default threshold. DINOv2's 0.99 sits
# between a real pool view one stop darker (0.9966, a lighting change a reviewer may accept) and the same view with
# an object boxed out (0.9642): see test_compare's ranking test. FLIP and LPIPS are differences, lower is better.
# Their defaults were measured on the pool (1280x720, medium, RTX 3080, 12 repeat runs against a first, 84 pairs):
# run-to-run noise reaches FLIP 0.022 and LPIPS 0.0074; the Sun at half energy reads FLIP 0.120 to 0.160 and
# LPIPS 0.023 to 0.029 in the five views the sun reaches; a whole frame one stop darker reads FLIP 0.38 or more,
# LPIPS 0.11 or more. Each default is the geometric mean of the noise ceiling and the weakest sunlit view. The two
# views the sun does not reach (entrance, materials: FLIP 0.028 and 0.040) pass, as they do on SSIM (0.996, 0.992).
VERDICT_METRICS: dict[str, tuple[bool, float]] = {
    "ssim": (True, DEFAULT_THRESHOLD),
    "dinov2": (True, 0.99),
    "flip": (False, 0.05),
    "lpips": (False, 0.013),
}


def profile(run: dict[str, Any]) -> str:
    """The comparison profile of a run: renderer, GPU model, quality and resolution, as a folder name. Version
    numbers and parenthesised details (driver, LLVM build) are dropped."""
    # What the frames hold: "resolution" is the stretch base size in a stretching project, the same at every size.
    width, height = run.get("render_size") or run.get("resolution", [0, 0])
    renderer = re.sub(r"\([^)]*\)", " ", str(run.get("renderer", "")))
    renderer = re.sub(r"\b\d+(?:\.\d+)+\b", " ", renderer)
    parts = [renderer, str(run.get("quality", "")), f"{width}x{height}"]
    slug = re.sub(r"[^a-z0-9]+", "-", " ".join(parts).lower()).strip("-")
    return slug[:120]


def scene_key(run: dict[str, Any]) -> str:
    scene = str(run.get("scene", "")) or "main"
    return Path(scene.removeprefix("res://")).with_suffix("").as_posix().replace("/", "__")


class BaselineStore:
    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self.root = settings.project / "baselines"

    # --- runs ---------------------------------------------------------------------------------------------

    def load_run(self, run_id: str) -> dict[str, Any]:
        """The result.json of a finished scripted run under the artifacts directory."""
        if not re.fullmatch(r"[A-Za-z0-9._-]+", run_id):
            raise AaaError("bad_run", f"Not a run id: {run_id!r}.")
        result = self.settings.artifacts / "runs" / run_id / "result.json"
        if not result.is_file():
            raise AaaError("no_run", f"No finished run {run_id} (no {result}).")
        data: dict[str, Any] = json.loads(result.read_text(encoding="utf-8"))
        data["artifacts"] = str(result.parent)
        return data

    @staticmethod
    def shots(run: dict[str, Any]) -> dict[str, Path]:
        for step in run.get("steps", []):
            if step.get("step") == "shots":
                return {
                    str(shot["view"]): Path(shot["path"])
                    for shot in step.get("shots", [])
                    if "path" in shot and Path(shot["path"]).is_file()
                }
        return {}

    def folder(self, run: dict[str, Any]) -> Path:
        return self.root / scene_key(run["run"]) / profile(run["run"])

    # --- operations ---------------------------------------------------------------------------------------

    def approve(self, run_id: str, views: list[str] | None = None, note: str = "") -> dict[str, Any]:
        """Makes a run's shots the baselines for its scene and profile. Refuses a run that logged errors."""
        run = self.load_run(run_id)
        if run.get("log", {}).get("error_count", 0):
            raise AaaError("run_has_errors", "A run that logged errors cannot become a baseline.", run=run_id)
        shots = self.shots(run)
        chosen = views or sorted(shots)
        missing = [view for view in chosen if view not in shots]
        if not shots or missing:
            raise AaaError("no_shots", "The run has no shot for these views.", views=missing or chosen)
        folder = self.folder(run)
        folder.mkdir(parents=True, exist_ok=True)
        (self.root / ".gdignore").touch()
        approved = []
        for view in chosen:
            shutil.copyfile(shots[view], folder / f"{view}.png")
            camera_file = shots[view].with_suffix(".json")
            camera = (
                json.loads(camera_file.read_text(encoding="utf-8")).get("camera") if camera_file.is_file() else None
            )
            record = {
                "view": view,
                "run_id": run_id,
                "revision": run["run"].get("revision", ""),
                "engine": run["run"].get("engine", ""),
                "renderer": run["run"].get("renderer", ""),
                "gpu_api": run["run"].get("hardware", {}).get("gpu_api", ""),
                "approved_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "note": note,
                "camera": camera,
            }
            (folder / f"{view}.json").write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
            approved.append(view)
        return {"ok": True, "approved": approved, "folder": str(folder), "profile": profile(run["run"])}

    def check(self, run_id: str, threshold: float | None = None, metric: str = "ssim") -> dict[str, Any]:
        """Compares a run's shots with the approved baselines of its scene and profile. Each view is pass,
        fail, review (the frames may show different viewpoints) or new (nothing approved yet), judged on
        ``metric`` (ssim, dinov2, flip or lpips; see VERDICT_METRICS) against ``threshold``. The run passes
        only when every view passes and every approved view was shot (else review), and fails when the run itself
        failed (``run_failed``). A review page lists every view
        with its side-by-side and heat map."""
        if metric not in VERDICT_METRICS:
            raise AaaError("bad_request", f"metric must be one of {', '.join(VERDICT_METRICS)}, not {metric!r}.")
        higher_is_better, default = VERDICT_METRICS[metric]
        threshold = default if threshold is None else threshold
        run = self.load_run(run_id)
        shots = self.shots(run)
        if not shots:
            raise AaaError("no_shots", "The run took no shots: run it with shots and a renderer.", run=run_id)
        folder = self.folder(run)
        out = Path(run["artifacts"]) / "baseline"
        (out / "REVIEW.md").unlink(missing_ok=True)  # a check that stops part-way must not leave an old page as current
        views: list[dict[str, Any]] = []
        for view, shot in sorted(shots.items()):
            approved = folder / f"{view}.png"
            if not approved.is_file():
                views.append({"view": view, "status": "new", "shot": str(shot)})
                continue
            report = image_compare.compare(approved, shot, out / view, threshold=threshold)
            moved = _camera_moved(folder / f"{view}.json", shot.with_suffix(".json"))
            changed = _environment_changes(folder / f"{view}.json", run["run"])
            # The views are fixed cameras with recorded poses, so the pose, not the edge check, says whether the
            # two frames show the same viewpoint: same pose, the score stands even if the picture changed a lot.
            score = report[metric]
            if score is None and not moved:  # a moved camera goes to review whatever the score
                raise AaaError(
                    "missing_extra",
                    f"{metric} is not available on this machine (install the `perceptual` extra, or check that its "
                    "weights downloaded), so it cannot be the verdict.",
                )
            # No score here means a moved camera (the raise above): that view goes to review, not through a compare.
            passed = score is not None and (score >= threshold if higher_is_better else score <= threshold)
            verdict = "review" if moved else ("pass" if passed else "fail")
            views.append(
                {
                    "view": view,
                    "status": verdict,
                    "camera_moved": moved,
                    "environment_changed": changed,
                    "ssim": report["ssim"],
                    "flip": report["flip"],
                    "lpips": report["lpips"],
                    "dinov2": report["dinov2"],
                    "changed_fraction": report["changed_fraction"],
                    "worst_tiles": report["worst_tiles"][:3],
                    "baseline": str(approved),
                    "shot": str(shot),
                    "side_by_side": report["side_by_side"],
                    "heatmap": report["heatmap"],
                    "flip_heatmap": report["flip_heatmap"],
                }
            )
        changes = sorted({change for view in views for change in view.get("environment_changed", [])})
        stale = sorted(p.stem for p in folder.glob("*.png") if p.stem not in shots) if folder.is_dir() else []
        status = "pass" if all(v["status"] == "pass" for v in views) else "fail"
        if status == "fail" and not any(v["status"] == "fail" for v in views):
            status = "review"
        if status == "pass" and stale:  # a view that was never compared (camera deleted, renamed, not captured)
            status = "review"
        # A run that failed (errors logged, a crash) does not pass because the frames it took before that look right.
        run_failed = run.get("status", "pass") != "pass"
        if run_failed:
            status = "fail"
        page = out / "REVIEW.md"
        out.mkdir(parents=True, exist_ok=True)
        page.write_text(
            _review_page(run_id, profile(run["run"]), views, stale, threshold, metric, run_failed), encoding="utf-8"
        )
        return {
            "ok": True,
            "status": status,
            "run_failed": run_failed,
            "run_id": run_id,
            "profile": profile(run["run"]),
            "metric": metric,
            "threshold": threshold,
            "views": views,
            "baselines_without_shot": stale,
            # Approved on another engine, driver or graphics API version: the scores still count, but a failure
            # may come from the update rather than the game.
            "environment_changed": changes,
            "review": str(page),
            "approve_with": f"aaa baseline approve {run_id}",
        }

    def entries(self) -> dict[str, Any]:
        entries = []
        for record in sorted(self.root.glob("*/*/*.json")):
            data = json.loads(record.read_text(encoding="utf-8"))
            entries.append(
                {
                    "scene": record.parent.parent.name,
                    "profile": record.parent.name,
                    "view": record.stem,
                    "run_id": data.get("run_id"),
                    "revision": data.get("revision"),
                    "approved_utc": data.get("approved_utc"),
                    "note": data.get("note", ""),
                }
            )
        return {"ok": True, "root": str(self.root), "baselines": entries}


def _environment_changes(approved_record: Path, run: dict[str, Any]) -> list[str]:
    """What differs from the run a baseline was approved in: engine, renderer (driver) or graphics API version."""
    try:
        approved = json.loads(approved_record.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    now = {
        "engine": run.get("engine", ""),
        "renderer": run.get("renderer", ""),
        "gpu_api": run.get("hardware", {}).get("gpu_api", ""),
    }
    return [key for key, value in now.items() if key in approved and approved[key] != value]


def _camera_moved(approved_record: Path, shot_record: Path, tolerance: float = 1e-3) -> bool:
    """True when the view's camera pose differs from the one approved (or either pose is unknown)."""
    try:
        before = json.loads(approved_record.read_text(encoding="utf-8")).get("camera") or {}
        after = json.loads(shot_record.read_text(encoding="utf-8")).get("camera") or {}
    except (OSError, ValueError):
        return True
    for key in ("position", "rotation_degrees", "fov"):
        a, b = before.get(key), after.get(key)
        if a is None or b is None:
            return True
        pairs = zip(a, b, strict=True) if isinstance(a, list) else [(a, b)]
        if any(abs(float(x) - float(y)) > tolerance for x, y in pairs):
            return True
    return False


def _review_page(
    run_id: str,
    profile_name: str,
    views: list[dict[str, Any]],
    stale: list[str],
    threshold: float,
    metric: str,
    run_failed: bool,
) -> str:
    lines = [
        f"# Baseline review: {run_id}",
        "",
        f"Profile `{profile_name}`, verdict on {metric.upper()}, threshold {threshold}. "
        "Look at each frame before approving it:",
        f"`aaa baseline approve {run_id} [--view NAME]`.",
        "",
    ]
    if run_failed:
        lines += ["**The run itself failed** (see its result.json), whatever its frames look like.", ""]
    for view in views:
        lines.append(f"## {view['view']}: {view['status']}")
        if view["status"] == "new":
            lines += ["", f"Nothing approved yet. Shot: `{view['shot']}`", ""]
            continue
        lines += [
            "",
            f"SSIM {view['ssim']}, FLIP {view['flip']}, "
            + (f"LPIPS {view['lpips']}, " if view["lpips"] is not None else "")
            + (f"DINOv2 {view['dinov2']}, " if view["dinov2"] is not None else "")
            + f"changed {view['changed_fraction']:.2%} of pixels."
            + (" The camera moved since approval: compare by eye." if view["camera_moved"] else ""),
            "",
            f"![side by side]({view['side_by_side']})",
            "",
            f"![heat map]({view['heatmap']})",
            "",
        ]
    if stale:
        lines += ["## Approved views this run did not shoot", "", *[f"- {name}" for name in stale], ""]
    return "\n".join(lines)
