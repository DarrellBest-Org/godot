"""The outline of a displaced tile against Blender Cycles (R21, ``aaa silhouette``): the measuring and the verdicts on
drawn masks, then the real thing in Godot and Cycles. Set AAA_SILHOUETTE_OUT to keep the pictures."""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import cli, silhouette
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

LIMIT = silhouette.DEFAULT_LIMIT_PX


def _tile(notch: int = 0, shift: int = 0) -> np.ndarray:
    """A block with a notch (a joint between two stones) ``notch`` pixels deep in its upper edge."""
    covered = np.zeros((80, 120), bool)
    covered[30 + shift : 60 + shift, 20:100] = True
    covered[30 + shift : 30 + shift + notch, 50:70] = False
    return covered


def _save(path: Path, covered: np.ndarray) -> None:
    pixels = np.zeros((*covered.shape, 4), np.uint8)
    pixels[covered] = (200, 200, 200, 255)
    Image.fromarray(pixels).save(path)


def _distance(ours: np.ndarray, theirs: np.ndarray) -> float:
    return float(silhouette.outline_distance(ours, theirs, LIMIT)["worst_px"])


def test_the_distance_is_in_pixels_and_the_same_both_ways() -> None:
    assert _distance(_tile(8), _tile(8)) == 0.0
    assert _distance(_tile(shift=3), _tile()) == 3.0
    assert _distance(_tile(8), _tile()) == _distance(_tile(), _tile(8)) == 8.0


def test_the_report_says_where_and_how_much() -> None:
    measured = silhouette.outline_distance(_tile(), _tile(8), LIMIT)
    x, y = measured["worst_at"]
    assert 50 <= x < 70 and 30 <= y <= 38
    assert 0.0 < measured["over_limit_share"] < 0.5
    assert measured["mean_px"] < measured["p95_px"] <= measured["worst_px"]


def _distances(mesh: float, pom: float, flat: float) -> dict[str, dict[str, Any]]:
    return {"mesh": {"worst_px": mesh}, "pom": {"worst_px": pom}, "flat": {"worst_px": flat}}


@pytest.mark.parametrize(
    ("mesh", "pom", "flat", "status"),
    [
        (1.0, 1.4, 30.0, "pass"),
        (2.0, 2.0, 2.1, "pass"),  # exactly on the limit
        (1.0, 2.1, 30.0, "fail"),
        (2.1, 1.0, 30.0, "cannot_tell"),  # the reference does not show the same tile
        (1.0, 1.0, 2.0, "cannot_tell"),  # a flat tile would pass too
    ],
)
def test_no_verdict_unless_both_controls_do_their_job(mesh: float, pom: float, flat: float, status: str) -> None:
    judged = silhouette.judge_view(_distances(mesh, pom, flat), LIMIT)
    assert judged["status"] == judged["candidates"]["pom"] == status
    assert bool(judged["problems"]) == (status == "cannot_tell")


def test_a_run_is_measured_from_its_pictures(tmp_path: Path) -> None:
    pictures = {"cycles": _tile(8), "mesh": _tile(8), "pom": _tile(7), "flat": _tile()}
    for name, covered in pictures.items():
        _save(tmp_path / f"low_{name}.png", covered)
    info = {"views": {"low": {}}, "modes": ["mesh", "pom", "flat"]}
    assert silhouette.measure(tmp_path, info, LIMIT)["low"]["status"] == "pass"
    assert (tmp_path / "low_outlines.png").is_file()


def test_pictures_without_a_whole_outline_are_refused(tmp_path: Path) -> None:
    path = tmp_path / "a.png"
    for covered, code in (
        (np.zeros((80, 120), bool), "no_outline"),
        (np.ones((80, 120), bool), "no_outline"),
        (np.roll(_tile(), 30, axis=1), "cut_outline"),
    ):
        _save(path, covered)
        with pytest.raises(AaaError) as error:
            silhouette.coverage(path)
        assert error.value.code == code
    Image.new("RGB", (120, 80)).save(path)
    with pytest.raises(AaaError) as error:
        silhouette.coverage(path)
    assert error.value.code == "no_alpha"
    with pytest.raises(AaaError) as error:
        silhouette.outline_distance(_tile(), _tile()[:-1], LIMIT)
    assert error.value.code == "size_mismatch"


def _timed(
    relief: list[float], gpu: str = "NVIDIA GeForce RTX 3080", software: bool = False, frames: int = 100
) -> dict[str, Any]:
    rounds = [
        {
            "relief": {"gpu_total_ms": 2.0 + cost, "gpu_frames": frames},
            "no_march": {"gpu_total_ms": 2.1, "gpu_frames": frames},
            "stock": {"gpu_total_ms": 2.0, "gpu_frames": frames},
        }
        for cost in relief
    ]
    return {"gpu": gpu, "software": software, "views": {"grazing": rounds, "low": rounds}}


@pytest.mark.parametrize(
    ("raw", "status"),
    [
        (_timed([0.5, 0.6, 0.7]), "pass"),
        (_timed([1.5, 1.6, 1.7]), "fail"),
        (_timed([0.8, 1.2, 0.9]), "cannot_tell"),
        (_timed([-0.1, 0.2, 0.1]), "cannot_tell"),
        (_timed([0.5], frames=5), "cannot_tell"),
        (_timed([0.5], gpu="AMD Radeon RX 6800"), "cannot_tell"),
        (_timed([0.5], gpu="llvmpipe", software=True), "cannot_tell"),
        (_timed([]), "cannot_tell"),
    ],
)
def test_only_a_clear_result_on_the_named_gpu_is_a_verdict(raw: dict[str, Any], status: str) -> None:
    assert silhouette.judge_cost(raw, silhouette.CostConfig())["status"] == status


def test_the_cost_is_the_relief_less_a_stock_material() -> None:
    view = silhouette.judge_cost(_timed([0.5, 0.6, 0.7]), silhouette.CostConfig())["views"]["low"]
    assert view["relief_gpu_ms"] == pytest.approx(0.6)
    assert view["march_gpu_ms"] == pytest.approx(0.5)


def test_one_slow_view_fails_the_cost() -> None:
    raw = _timed([0.5])
    raw["views"]["low"] = _timed([1.5])["views"]["low"]
    assert silhouette.judge_cost(raw, silhouette.CostConfig())["status"] == "fail"


@pytest.mark.parametrize(
    "options",
    [
        {"size": (32, 1440)},
        {"samples": 0},
        {"limit_px": float("nan")},
        {"limit_px": 0.0},
        {"cost": silhouette.CostConfig(rounds=0)},
        {"cost": silhouette.CostConfig(seconds=0.0)},
        {"cost": silhouette.CostConfig(limit_ms=-1.0)},
        {"cost": silhouette.CostConfig(gpu=" ")},
    ],
)
def test_bad_requests_are_refused_before_anything_is_drawn(settings: Settings, options: dict[str, Any]) -> None:
    with pytest.raises(AaaError) as error:
        Platform(settings).silhouette(**options)
    assert error.value.code == "bad_request"


@pytest.mark.parametrize(("status", "code"), [("pass", 0), ("fail", 1), ("cannot_tell", 3)])
def test_the_command_exits_by_the_verdict(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], status: str, code: int
) -> None:
    asked: dict[str, Any] = {}

    def fake(_: Platform, **options: Any) -> dict[str, Any]:
        asked.update(options)
        return {"ok": True, "status": status}

    monkeypatch.setattr(Platform, "silhouette", fake)
    assert cli.main(["silhouette", "--resolution", "640x360", "--cost", "--rounds", "2"]) == code
    assert json.loads(capsys.readouterr().out)["status"] == status
    assert asked["size"] == (640, 360)
    assert asked["cost"] == silhouette.CostConfig(rounds=2)


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.blender
def test_parallax_mapping_keeps_the_flat_outline(settings: Settings, tmp_path: Path) -> None:
    """The fixture works (the true mesh is on Cycles' outline, the flat tile is not) and shows today's shortfall:
    parallax mapping has the flat tile's outline. A geometry implementation will change the last three lines."""
    out = Path(os.environ.get("AAA_SILHOUETTE_OUT") or tmp_path / "silhouette")
    cost = silhouette.CostConfig(rounds=1, seconds=0.1)
    report = Platform(settings).silhouette(size=(960, 540), samples=8, cost=cost, out=str(out))
    assert set(report["outline"]["views"]) == {"grazing", "low"}
    for name, view in report["outline"]["views"].items():
        assert view["problems"] == [], name
        assert (out / f"{name}_outlines.png").is_file()
        assert view["distances"]["mesh"]["worst_px"] <= LIMIT
        assert view["distances"]["flat"]["worst_px"] > 3.0 * LIMIT
    if report["cost"]["software"]:
        assert report["cost"]["status"] == "cannot_tell"
    for view in report["outline"]["views"].values():
        assert view["distances"]["pom"] == view["distances"]["flat"]
        assert view["status"] == "fail"
