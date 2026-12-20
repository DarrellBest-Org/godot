"""The reality survey on stub renders: per-spot look gaps, map-wide ranking, manifest checks."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import survey
from aaa_platform.errors import AaaError


def photo(path: Path, brightness: float, seed: int) -> Path:
    rng = np.random.default_rng(seed)
    pixels = np.clip(rng.random((90, 160, 3)) * 255 * brightness, 0, 255).astype(np.uint8)
    path.parent.mkdir(parents=True, exist_ok=True)
    Image.fromarray(pixels).save(path)
    return path


def spots(count: int) -> list[dict[str, Any]]:
    camera = {"position": [0, 1.6, 0], "rotation_degrees": [0, 0, 0]}
    return [{"id": f"s{i}", "reference": f"photos/s{i}.png", "camera": camera} for i in range(count)]


def test_a_gap_that_repeats_is_map_wide(tmp_path: Path) -> None:
    for i in range(4):
        photo(tmp_path / f"photos/s{i}.png", 0.9, i)

    def capture(camera: dict[str, Any], name: str) -> Path:  # every render far too dark
        return photo(tmp_path / f"renders/{name}.png", 0.25, int(name[1:]))

    summary = survey.survey(spots(4), tmp_path, capture, tmp_path / "out")
    assert summary["compared"] == 4
    brightness = next(e for e in summary["map_wide"] if e["metric"] == "brightness")
    assert brightness["direction"] == "low" and brightness["spots_missing"] == 4 and brightness["advice"]
    assert (tmp_path / "out" / "SUMMARY.md").read_text(encoding="utf-8").count("![](") == 4


def test_a_gap_at_one_spot_is_not_map_wide(tmp_path: Path) -> None:
    for i in range(4):
        photo(tmp_path / f"photos/s{i}.png", 0.9, i)

    def capture(camera: dict[str, Any], name: str) -> Path:
        return photo(tmp_path / f"renders/{name}.png", 0.25 if name == "s0" else 0.9, int(name[1:]))

    summary = survey.survey(spots(4), tmp_path, capture, tmp_path / "out")
    assert not [e for e in summary["map_wide"] if e["metric"] == "brightness"]
    brightness = next(e for e in summary["ranking"] if e["metric"] == "brightness")
    assert brightness["too_low"] == 1


def test_missing_photos_are_skipped_and_bad_manifests_refused(tmp_path: Path) -> None:
    photo(tmp_path / "photos/s0.png", 0.5, 0)
    summary = survey.survey(spots(2), tmp_path, lambda c, n: photo(tmp_path / f"r/{n}.png", 0.5, 0), tmp_path / "o")
    assert summary["compared"] == 1 and summary["skipped"][0]["id"] == "s1"
    bad_id = {"spots": [{"id": "../x", "reference": "a", "camera": {}}]}
    for bad in ({}, {"spots": []}, bad_id, {"spots": spots(1) * 2}):
        manifest = tmp_path / "m.json"
        manifest.write_text(json.dumps(bad), encoding="utf-8")
        with pytest.raises(AaaError) as error:
            survey.load_manifest(manifest)
        assert error.value.code == "bad_manifest"


def test_platform_survey_refuses_photos_outside_the_scope(tmp_path: Path) -> None:
    from aaa_platform.config import Settings
    from aaa_platform.service import Platform

    outside = tmp_path.parent / f"{tmp_path.name}-private"
    photo(outside / "private.png", 0.5, 0)
    manifest = tmp_path / "spots.json"
    for reference in (str(outside / "private.png"), f"../{outside.name}/private.png"):
        spot = {"id": "s0", "reference": reference, "camera": {"position": [0, 0, 0], "rotation_degrees": [0, 0, 0]}}
        manifest.write_text(json.dumps({"spots": [spot]}), encoding="utf-8")
        with pytest.raises(AaaError) as error:
            Platform(Settings.load()).survey("never-started", str(manifest))
        assert error.value.code == "bad_path"
