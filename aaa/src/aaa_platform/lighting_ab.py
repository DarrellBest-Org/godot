"""Lighting A/B sheet: what each lighting feature of a scene adds to one view, and what it costs (T4).

One live run looks through one view, paused and at one held exposure. For every lighting feature that the scene uses
and the harness can switch (``lighting_toggles.gd`` holds the list), it captures the view with the feature on and with
it off, and records the GPU time of every render pass on both sides (PASS-MS). Everything is then put back, and the
stored state of the scene's lights, probes, lightmaps, cameras and environments must be what it was before.

A recording counts only if it is a valid native receipt (``perf_gate.validate_receipt``). Otherwise the sheet says
"unavailable" and why, and shows no number: a software renderer's times say nothing about a graphics card's.

Two frames or two recordings are compared only if they match: the same run, engine, scene, camera, held exposure,
quality and size, with exactly the feature in question switched off on one side and nothing on the other. The harness
writes these down with every capture and recording; any difference, or a missing record, ends the run with
``ab_mismatch`` and no sheet.

The output folder gets ``sheet.png``, ``report.json``, the captures and the raw receipts.
"""

from __future__ import annotations

import json
import math
import shutil
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image, ImageDraw, ImageFont

from aaa_platform import compare
from aaa_platform.errors import AaaError
from aaa_platform.godot import RunManager
from aaa_platform.perf_gate import validate_receipt

DIFFERENCE_GAIN = 4  # the sheet's third column: how many times the difference is brightened
COLUMN_WIDTH = 480
MARGIN = 8
HEADER = 58
PASSES_ON_SHEET = 3
EXPOSURE_TOLERANCE = 0.001  # stops: a held exposure is read back from the GPU, so not compared to the last bit
# What the run says of itself, in a capture and in a receipt.
SHOT_KEYS = ("run_id", "revision", "width", "height", "quality", "view")
RECEIPT_KEYS = (
    "run_id",
    "revision",
    "engine",
    "engine_hash",
    "engine_sha256",
    "debug_build",
    "scene",
    "quality",
    "renderer",
    "rendering_driver",
    "display_server",
    "render_size",
    "hardware",
)
BACKGROUND, INK, FAINT = (20, 20, 20), (235, 235, 235), (165, 165, 165)


class LightingAB:
    def __init__(self, runs: RunManager) -> None:
        self.runs = runs
        self._reference: dict[str, Any] | None = None  # the first capture of a run: what all others must match

    def run(
        self,
        out: Path,
        *,
        scene: str | None,
        view: str,
        toggles: list[str] | None,
        seconds: float,
        quality: str,
        resolution: tuple[int, int],
    ) -> dict[str, Any]:
        """Makes the sheet. ``toggles``: only these features (default: all that the scene uses)."""
        started = self.runs.start(quality=quality, resolution=resolution, scene=scene, gpu_profile=True)
        run_id = started["run_id"]
        try:
            before = self._ask(run_id)
            manifest = before["toggles"]
            chosen = choose(manifest, toggles)
            out.mkdir(parents=True, exist_ok=True)
            began = self._ask(run_id, begin=view)
            rows: list[dict[str, Any]] = []
            self._reference = None
            # Why no timing can be had. Once one recording is no native receipt, no other of this run can be.
            software = started["status"]["hardware"].get("gpu_is_software")
            unavailable = "native GPU timings are unavailable on a software renderer." if software else ""
            for entry in chosen:
                row, unavailable = self._measure(run_id, entry, out, seconds, unavailable)
                rows.append(row)
            self._capture(run_id, out / "restored.png", [])
            self._ask(run_id, restore=True)
            after = self._ask(run_id)
        finally:
            stopped = self.runs.stop(run_id)
        changed = changed_state(before["state"], after["state"])
        status = started["status"]
        report = {
            "ok": not changed,
            "scene": status["scene"],
            "view": view,
            "run": {key: status[key] for key in ("run_id", "revision", "engine", "engine_hash", "renderer")}
            | {"quality": quality, "render_size": status["render_size"], "hardware": status["hardware"]},
            "exposure": began,
            "coverage": coverage(manifest, rows),
            "toggles": rows,
            "manifest": manifest,
            "restored": {
                "state": not changed,
                "changed": changed,
                "frame_difference": mean_difference(Path(rows[0]["on"]), out / "restored.png"),
            },
            "on_spread_ms": on_spread(rows),
            "sheet": str(out / "sheet.png"),
            "log": stopped["log"],
        }
        draw_sheet(report, out / "sheet.png")
        (out / "report.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
        return report

    def _measure(
        self, run_id: str, entry: dict[str, Any], out: Path, seconds: float, unavailable: str
    ) -> tuple[dict[str, Any], str]:
        """One feature on, then off, then on again. Also returns why no timing can be had, once that is known."""
        name = entry["id"]
        shots: dict[str, Path] = {}
        receipts: dict[str, Path] = {}
        for side in ("on", "off"):
            self._ask(run_id, toggle=name, on=side == "on", settle_frames=entry["settle_frames"])
            shots[side] = self._capture(run_id, out / f"{name}_{side}.png", [] if side == "on" else [name])
            if not unavailable:
                receipts[side] = self._record(run_id, out / f"{name}_{side}_perf.json", seconds)
                try:
                    validate_receipt(receipts[side], [])
                except AaaError as error:
                    unavailable = error.message
        self._ask(run_id, toggle=name, on=True, settle_frames=entry["settle_frames"])
        timing = {"status": "unavailable", "reason": unavailable} if unavailable else pass_costs(receipts, name)
        if not unavailable:  # the times must be of the picture they stand beside
            recorded = json.loads(receipts["on"].read_text(encoding="utf-8"))["perf"]["conditions"]["lighting"]
            require_match(lit_by(recorded, []), (self._reference or {})["lighting"], f"{name}: timing and picture")
        row = {key: entry[key] for key in ("id", "feature", "label", "switch", "count")}
        row |= {"on": str(shots["on"]), "off": str(shots["off"])}
        return row | {"difference": mean_difference(shots["on"], shots["off"]), "timing": timing}, unavailable

    def _ask(self, run_id: str, **fields: Any) -> dict[str, Any]:
        return self.runs.request(run_id, {"op": "lighting", **fields})

    def _capture(self, run_id: str, to: Path, off: list[str]) -> Path:
        """A frame, refused unless it matches the first one of this run with exactly ``off`` switched off."""
        shot = self.runs.request(run_id, {"op": "capture", "path": f"lighting_ab/{to.name}"})
        taken = {key: shot.get(key) for key in SHOT_KEYS} | {"lighting": lit_by(shot.get("lighting"), off)}
        if self._reference is None:
            self._reference = taken
        require_match(self._reference, taken, to.name)
        to.with_suffix(".json").write_text(json.dumps(shot, indent=2), encoding="utf-8")
        return Path(shutil.copyfile(shot["path"], to))

    def _record(self, run_id: str, to: Path, seconds: float) -> Path:
        request = {"op": "perf", "seconds": seconds, "receipt": f"lighting_ab/{to.name}"}
        return Path(shutil.copyfile(self.runs.request(run_id, request)["path"], to))


def choose(manifest: list[dict[str, Any]], wanted: list[str] | None) -> list[dict[str, Any]]:
    """The manifest entries to measure: those named, or all the scene uses."""
    by_id = {entry["id"]: entry for entry in manifest}
    for name in dict.fromkeys(wanted or []):
        entry = by_id.get(name)
        if entry is None:
            raise AaaError("bad_toggle", f"No lighting feature named {name!r}; there are {', '.join(by_id)}.")
        if entry["status"] == "missing":
            raise AaaError("bad_toggle", f"{name} cannot be switched yet: {entry['missing']}.")
        if entry["status"] == "unused":
            raise AaaError("bad_toggle", f"The scene has no {entry['label'].lower()} switched on ({entry['switch']}).")
    chosen = [e for e in manifest if e["status"] == "available" and (not wanted or e["id"] in wanted)]
    if not chosen:
        raise AaaError("nothing_to_compare", "The scene uses no lighting feature that can be switched.")
    return chosen


def coverage(manifest: list[dict[str, Any]], rows: list[dict[str, Any]]) -> dict[str, Any]:
    """How much of the manifest has a switch, and how much of it this sheet shows, with and without costs.
    T4 asks for every lighting feature on the sheet with its PASS-MS: ``target_met`` is that and nothing less."""
    timed = [row["id"] for row in rows if row["timing"]["status"] == "measured"]
    switchable = [entry["id"] for entry in manifest if entry["status"] != "missing"]
    return {
        "features": len(manifest),
        "switchable": len(switchable),
        "switchable_percent": round(100 * len(switchable) / len(manifest), 1),
        "on_sheet": [row["id"] for row in rows],
        "timed": timed,
        "unused_in_scene": [entry["id"] for entry in manifest if entry["status"] == "unused"],
        "missing": {entry["id"]: entry["missing"] for entry in manifest if entry["status"] == "missing"},
        "target_percent": 100,
        "target_met": len(timed) == len(manifest),
    }


def lit_by(lighting: Any, off: list[str]) -> dict[str, Any]:
    """The recorded lighting conditions without ``off``, which must be exactly the features expected to be off."""
    if not isinstance(lighting, dict) or "off" not in lighting:
        raise AaaError("ab_mismatch", "A frame or recording has no record of the lighting it was taken in.")
    if lighting["off"] != off:
        raise AaaError("ab_mismatch", f"Switched off: {lighting['off']}, not {off} as this side needs.")
    return {key: value for key, value in lighting.items() if key != "off"}


def differences(a: Any, b: Any, path: str = "") -> list[str]:
    """The fields in which two records differ, by their dotted path."""
    if isinstance(a, dict) and isinstance(b, dict):
        return [
            found
            for key in sorted(a.keys() | b.keys())
            for found in differences(a.get(key), b.get(key), f"{path}.{key}".lstrip("."))
        ]
    if isinstance(a, list) and isinstance(b, list) and len(a) == len(b):
        return [found for i, pair in enumerate(zip(a, b, strict=True)) for found in differences(*pair, f"{path}[{i}]")]
    if path.endswith(".stops") and all(type(value) in (int, float) for value in (a, b)):
        return [] if math.isclose(a, b, abs_tol=EXPOSURE_TOLERANCE, rel_tol=0.0) else [path]
    return [] if a == b else [path]


def require_match(a: dict[str, Any], b: dict[str, Any], what: str) -> None:
    if found := differences(a, b):
        raise AaaError("ab_mismatch", f"{what}: the two sides differ in {', '.join(found)}.", differences=found)


def recorded_under(data: dict[str, Any], off: list[str]) -> dict[str, Any]:
    """What a receipt says about its run and settings, all of which the other side must share. ``validate_receipt``
    has already required the run's fields to be there."""
    conditions = dict(data["perf"]["conditions"])
    conditions["lighting"] = lit_by(conditions.get("lighting"), off)
    return {"run": {key: data["run"][key] for key in RECEIPT_KEYS}, "conditions": conditions}


def pass_costs(receipts: dict[str, Path], toggle: str) -> dict[str, Any]:
    """What the feature ``toggle`` costs, from two valid receipts that match but for its switch: the whole GPU frame's
    median with it minus without it, and the same for every pass, largest change first. A pass that ran on one side
    only has None on the other."""
    data = {side: json.loads(path.read_text(encoding="utf-8")) for side, path in receipts.items()}
    require_match(recorded_under(data["on"], []), recorded_under(data["off"], [toggle]), f"{toggle}: recordings")
    totals: dict[str, float] = {}
    passes: dict[str, dict[str, Any]] = {}
    for side in receipts:
        perf = data[side]["perf"]
        totals[side] = float(np.median(perf["samples"]["gpu_total_ms"]))
        for row in perf["passes_gpu_ms"]:
            entry = passes.setdefault(row["pass"], {"pass": row["pass"], "on_ms": None, "off_ms": None})
            entry[f"{side}_ms"] = row["median"]
    for entry in passes.values():
        entry["cost_ms"] = (entry["on_ms"] or 0.0) - (entry["off_ms"] or 0.0)
    return {
        "status": "measured",
        "on_ms": totals["on"],
        "off_ms": totals["off"],
        "cost_ms": totals["on"] - totals["off"],
        "passes": sorted(passes.values(), key=lambda entry: -abs(entry["cost_ms"])),
        "receipts": {side: str(path) for side, path in receipts.items()},
    }


def on_spread(rows: list[dict[str, Any]]) -> float | None:
    """How far apart the GPU frames of the "on" sides are: all show the same picture, so a cost under this is noise."""
    totals = [row["timing"]["on_ms"] for row in rows if row["timing"]["status"] == "measured"]
    return max(totals) - min(totals) if len(totals) > 1 else None


def changed_state(before: dict[str, Any], after: dict[str, Any]) -> list[str]:
    return sorted(key for key in before.keys() | after.keys() if before.get(key) != after.get(key))


def mean_difference(a: Path, b: Path) -> float:
    """Mean absolute difference of two frames, 0 to 1."""
    return float(np.abs(compare.load(a) - compare.load(b)).mean())


def describe_timing(timing: dict[str, Any]) -> str:
    if timing["status"] != "measured":
        return f"PASS-MS unavailable: {timing['reason']}"
    parts = [f"{entry['pass']} {entry['cost_ms']:+.3f}" for entry in timing["passes"][:PASSES_ON_SHEET]]
    return f"GPU {timing['cost_ms']:+.3f} ms ({timing['off_ms']:.3f} to {timing['on_ms']:.3f}); " + ", ".join(parts)


def draw_sheet(report: dict[str, Any], path: Path) -> None:
    """One row a feature: on, off and their difference brightened, with the cost above. The rest is listed below."""
    font, small = ImageFont.load_default(18), ImageFont.load_default(13)
    width, height = report["run"]["render_size"]
    size = (COLUMN_WIDTH, max(1, round(COLUMN_WIDTH * height / width)))
    total = report["coverage"]
    footer = [
        f"{len(total['on_sheet'])} of {total['features']} lighting features shown, {len(total['timed'])} with a cost; "
        f"{total['switchable']} have a switch. Target: all, each with its cost.",
        f"Not used by this scene: {', '.join(total['unused_in_scene']) or 'none'}",
        f"No switch yet: {', '.join(total['missing']) or 'none'}",
    ]
    row_height = HEADER + size[1] + MARGIN
    canvas = Image.new(
        "RGB",
        (3 * size[0] + 4 * MARGIN, HEADER + row_height * len(report["toggles"]) + 22 * len(footer) + MARGIN),
        BACKGROUND,
    )
    draw = ImageDraw.Draw(canvas)
    limit = canvas.width - 2 * MARGIN

    def write(y: int, text: str, face: Any, ink: tuple[int, int, int]) -> None:
        while draw.textlength(text, face) > limit:
            text = text[:-4].rstrip(". ") + "..."
        draw.text((MARGIN, y), text, ink, face)

    write(8, f"{report['scene']}  {report['view']}", font, INK)
    write(34, f"one held exposure, {report['run']['renderer']}, {report['run']['quality']}", small, FAINT)
    for index, row in enumerate(report["toggles"]):
        top = HEADER + index * row_height
        title = f"{row['label']} ({row['feature']}): on, off, difference x{DIFFERENCE_GAIN}"
        write(top + 6, f"{title}; mean difference {100 * row['difference']:.2f} %", font, INK)
        write(top + 32, describe_timing(row["timing"]), small, FAINT)
        on, off = (compare.load(Path(row[side]), size) for side in ("on", "off"))
        for column, pixels in enumerate((on, off, np.clip(np.abs(on - off) * DIFFERENCE_GAIN, 0, 1))):
            picture = Image.fromarray((pixels * 255).round().astype(np.uint8))
            canvas.paste(picture, (MARGIN + column * (size[0] + MARGIN), top + HEADER))
    for index, line in enumerate(footer):
        write(HEADER + row_height * len(report["toggles"]) + 22 * index, line, small, FAINT)
    canvas.save(path)
