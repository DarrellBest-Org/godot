"""A reality survey: render the game at many places whose real-world look is known (a street photo, a set
photo), compare each pair in look mode, and rank what is wrong across the whole set, so the next work fixes what
repeats everywhere instead of one corner.

The game supplies the spots (its own mapping from real coordinates to game cameras) in a manifest::

    {"spots": [{"id": "s01", "reference": "photos/s01.jpg",
                "camera": {"position": [x, y, z], "rotation_degrees": [pitch, yaw, 0], "fov": 60}}]}

Reference paths are relative to the manifest. Each spot gets a render, a side-by-side and its look gaps; the
summary ranks metrics by how many spots miss them the same way.
"""

from __future__ import annotations

import json
from collections.abc import Callable
from pathlib import Path
from typing import Any

from aaa_platform import compare as image_compare
from aaa_platform.errors import AaaError

# A metric counts as missed at a spot when its weighted gap is at least this (1.0 is where compare gives advice).
MISS = 1.0
# A miss is map-wide when at least this share of spots misses it in the same direction.
WIDESPREAD = 0.5

Capture = Callable[[dict[str, Any], str], Path]


def load_manifest(path: Path) -> list[dict[str, Any]]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise AaaError("bad_manifest", f"Cannot read the spots manifest {path}: {error}") from error
    spots = data.get("spots") if isinstance(data, dict) else None
    if not isinstance(spots, list) or not spots:
        raise AaaError("bad_manifest", "The manifest needs a non-empty 'spots' list.")
    seen: set[str] = set()
    for index, spot in enumerate(spots):
        camera = spot.get("camera", {}) if isinstance(spot, dict) else {}
        ok = (
            isinstance(spot, dict)
            and isinstance(spot.get("id"), str)
            and spot["id"].replace("-", "").replace("_", "").isalnum()
            and isinstance(spot.get("reference"), str)
            and _vector(camera.get("position"))
            and _vector(camera.get("rotation_degrees"))
        )
        if not ok:
            raise AaaError(
                "bad_manifest",
                f"Spot {index} needs an id (letters, digits, - or _), a reference path and camera position and "
                "rotation_degrees as three numbers each.",
            )
        if spot["id"] in seen:
            raise AaaError("bad_manifest", f"Spot id {spot['id']} is used twice.")
        seen.add(spot["id"])
    return spots


def _vector(value: Any) -> bool:
    return isinstance(value, list) and len(value) == 3 and all(isinstance(v, int | float) for v in value)


def survey(spots: list[dict[str, Any]], references: Path, capture: Capture, out: Path) -> dict[str, Any]:
    """Renders and compares every spot, then ranks the gaps that repeat. ``capture(camera, name)`` renders one
    frame and returns its path; ``references`` is the folder reference paths are relative to."""
    out.mkdir(parents=True, exist_ok=True)
    results = []
    for spot in spots:
        reference = (references / spot["reference"]).resolve()
        if not reference.is_file():
            results.append({"id": spot["id"], "error": f"no reference photo at {reference}"})
            continue
        render = capture(spot["camera"], spot["id"])
        report = image_compare.compare(reference, render, out / spot["id"], mode="look")
        results.append(
            {
                "id": spot["id"],
                "reference": str(reference),
                "render": str(render),
                "side_by_side": report["side_by_side"],
                "worst_gap": report["worst_gap"],
                "gaps": report["gaps"],
            }
        )
    compared = [r for r in results if "gaps" in r]
    if not compared:
        raise AaaError("nothing_compared", "No spot had a reference photo.", spots=[r["id"] for r in results])
    ranking = rank(compared)
    summary = {
        "ok": True,
        "spots": len(spots),
        "compared": len(compared),
        "skipped": [r for r in results if "error" in r],
        "map_wide": [entry for entry in ranking if entry["widespread"]],
        "ranking": ranking,
        "results": results,
    }
    (out / "summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    (out / "SUMMARY.md").write_text(_page(summary), encoding="utf-8")
    summary["summary"] = str(out / "SUMMARY.md")
    return summary


def rank(compared: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Each metric with how many spots miss it too low and too high, ordered by the larger share, then the mean
    gap. A metric missed the same way at half the spots or more is map-wide: fix it in shared materials, lights
    or post, not per spot."""
    advice = {metric.name: metric for metric in image_compare.LOOK_METRICS}
    entries = []
    for name, metric in advice.items():
        gaps = [gap for result in compared for gap in result["gaps"] if gap["metric"] == name]
        low = sum(1 for gap in gaps if gap["weighted_gap"] >= MISS and gap["delta"] < 0)
        high = sum(1 for gap in gaps if gap["weighted_gap"] >= MISS and gap["delta"] > 0)
        direction = "low" if low >= high else "high"
        count = max(low, high)
        share = count / len(compared)
        entries.append(
            {
                "metric": name,
                "direction": direction if count else "",
                "spots_missing": count,
                "share": round(share, 3),
                "too_low": low,
                "too_high": high,
                "mean_gap": round(sum(float(gap["weighted_gap"]) for gap in gaps) / max(len(gaps), 1), 3),
                "widespread": count > 0 and share >= WIDESPREAD,
                "advice": (metric.when_low if direction == "low" else metric.when_high) if count else "",
            }
        )
    entries.sort(key=lambda entry: (entry["share"], entry["mean_gap"]), reverse=True)
    return entries


def _page(summary: dict[str, Any]) -> str:
    lines = [
        "# Reality survey",
        "",
        f"{summary['compared']} of {summary['spots']} spots compared in look mode.",
        "",
        "## Map-wide (half the spots or more miss it the same way)",
        "",
    ]
    lines += [
        f"- **{entry['metric']}** too {entry['direction']} at {entry['spots_missing']} spots: {entry['advice']}"
        for entry in summary["map_wide"]
    ] or ["- nothing: no gap repeats across half the spots"]
    lines += ["", "## All metrics", "", "| metric | too low | too high | mean gap |", "|---|---|---|---|"]
    lines += [f"| {e['metric']} | {e['too_low']} | {e['too_high']} | {e['mean_gap']} |" for e in summary["ranking"]]
    lines += ["", "## Spots", ""]
    for result in summary["results"]:
        if "error" in result:
            lines += [f"### {result['id']}: skipped ({result['error']})", ""]
        else:
            lines += [f"### {result['id']} (worst gap {result['worst_gap']})", "", f"![]({result['side_by_side']})", ""]
    return "\n".join(lines)
