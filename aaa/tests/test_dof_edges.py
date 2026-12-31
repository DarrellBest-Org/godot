"""AaaDepthOfField at the edges between sharp and blurred things against Blender Cycles (P5, ``aaa dof-edges``): the
bands, the seeded halo and the verdicts on pictures made here, then the real thing in Godot and Cycles. Set
AAA_DOF_EDGES_OUT to a folder inside the game project to keep the pictures."""

from __future__ import annotations

import copy
import json
import math
import os
from pathlib import Path
from typing import Any

import numpy as np
import pytest

from aaa_platform import cli, dof_edges
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

LIMIT = dof_edges.DEFAULT_LIMIT_FLIP
SIZE = (320, 180)
NAN = float("nan")


def _quad(name: str, box: tuple[float, float, float, float], distance: float, light: float = 1.0) -> dict[str, Any]:
    """A quad that covers ``box`` (pixels) of the picture from ``distance`` metres, with a 90 degree lens."""
    left, top, right, bottom = ((edge - half) / (SIZE[1] / 2) * distance for edge, half in zip(box, HALF, strict=True))
    corners = [
        [left, -top, -distance],
        [right, -top, -distance],
        [right, -bottom, -distance],
        [left, -bottom, -distance],
    ]
    return {"name": name, "corners": corners, "light": light}


HALF = (SIZE[0] / 2, SIZE[1] / 2, SIZE[0] / 2, SIZE[1] / 2)
WHOLE = (-40.0, -40.0, 360.0, 220.0)
BAR, CARD = (60.0, 50.0, 80.0, 130.0), (200.0, 60.0, 260.0, 120.0)


def _info() -> dict[str, Any]:
    """The lens's blur in this picture: 10.6 px far behind the focus, 7.6 px at 1.2 m."""
    return {
        "size": list(SIZE),
        "points": 1,
        "f_stop": 1.4,
        "focus_m": 2.0,
        "focal_mm": 85.0,
        "sensor_mm": 24.0,
        "fov_degrees": 90.0,
        "cases": {
            "bar": [_quad("wall", WHOLE, 30.0, 4.0), _quad("bar", BAR, 2.0), _quad("card", CARD, 2.0)],
            "near": [_quad("wall", WHOLE, 2.0), _quad("bar", BAR, 1.2), _quad("card", CARD, 1.2)],
        },
    }


def test_the_named_quads_are_found_where_the_camera_sees_them() -> None:
    found = dof_edges.edges(_info(), "bar")
    assert found["bar"].box == pytest.approx(BAR) and found["card"].box == pytest.approx(CARD)
    assert found["bar"].own_blur == 0.0 and found["bar"].blur_behind > 9.0
    near = dof_edges.edges(_info(), "near")["bar"]
    assert near.own_blur > 6.0 and near.blur_behind == 0.0
    unnamed = _info()
    unnamed["cases"]["bar"].pop()
    with pytest.raises(AaaError):
        dof_edges.edges(unnamed, "bar")


def test_a_band_is_where_the_lens_mixes_the_two_sides() -> None:
    focused, near = dof_edges.Edge(BAR, 0.0, 10.0), dof_edges.Edge(BAR, 6.0, 0.0)
    for edge, outwards, inwards in ((focused, 10, 1), (near, 6, 6)):
        row = dof_edges.band(edge, SIZE)[90]
        assert row[60 - outwards : 60].all() and not row[: 60 - outwards].any()
        assert row[60 : 60 + inwards].all() and row[60 + inwards : 70].sum() == 0


def _painted(case: str) -> np.ndarray:
    """A case without blur: a dark bar and card before a wall four times brighter than white, or white before black."""
    wall, front = (3.2, 0.1) if case == "bar" else (0.05, 0.9)
    picture = np.full((SIZE[1], SIZE[0], 3), wall)
    for edge in dof_edges.edges(_info(), case).values():
        picture[dof_edges.inside(edge, SIZE)] = front
    return picture


def test_the_seeded_halo_smears_what_is_in_focus_and_cuts_off_what_is_near() -> None:
    sharp = _painted("bar")
    halo = dof_edges.seed_halo(sharp, list(dof_edges.edges(_info(), "bar").values()))
    assert np.all(halo[90, 60:80] == sharp[90, 60:80]), "the bar itself stays sharp"
    assert halo[90, 58, 0] < 0.8 * sharp[90, 58, 0] and halo[90, 45, 0] == pytest.approx(3.2)
    sharp = _painted("near")
    halo = dof_edges.seed_halo(sharp, list(dof_edges.edges(_info(), "near").values()))
    assert np.all(halo[90, :60] == sharp[90, :60]) and halo[90, 60, 0] < 0.7


def _write_run(folder: Path, ours: str) -> dict[str, Any]:
    """A run where the truth of the far case is its sharp picture (an even wall), and that of the near case a proper
    blur. ``ours`` is the truth too, or the seeded halo."""
    info = _info()
    for case in dof_edges.CASES:
        sharp, named = _painted(case), list(dof_edges.edges(info, case).values())
        truth = sharp if case == "bar" else dof_edges._spread(sharp, named[0].own_blur)
        shown = truth if ours == "truth" else dof_edges.seed_halo(sharp, named)
        for name, picture in {"sharp": sharp, "ours": shown, "poses": truth}.items():
            picture.astype(np.float16).tofile(folder / f"{case}_{name}.rgbh")
        truth.astype(np.float32).tofile(folder / f"{case}_cycles.rgbf")
    return info


def test_a_halo_fails_every_edge_and_the_truth_passes(tmp_path: Path) -> None:
    """The wall is brighter than white, so without exposing for it the halo would be clipped away."""
    for ours, status in (("truth", "pass"), ("halo", "fail")):
        regions = dof_edges.measure(tmp_path, _write_run(tmp_path, ours), LIMIT)
        assert {name: region["status"] for name, region in regions.items()} == dict.fromkeys(dof_edges.REGIONS, status)
        assert dof_edges.judge_regions(regions) == status
    assert (tmp_path / "bar_edges.png").is_file() and not (tmp_path / "bar_poses.rgbh").exists()


def test_a_picture_with_broken_pixels_is_refused(tmp_path: Path) -> None:
    info = _write_run(tmp_path, "truth")
    broken = np.fromfile(tmp_path / "near_ours.rgbh", np.float16)
    broken[1000] = np.nan
    broken.tofile(tmp_path / "near_ours.rgbh")
    with pytest.raises(AaaError) as error:
        dof_edges.measure(tmp_path, info, LIMIT)
    assert error.value.code == "bad_picture"


@pytest.mark.parametrize(
    ("ours", "accumulation", "halo", "status"),
    [
        (0.05, 0.02, 0.3, "pass"),
        (0.1, 0.1, 0.11, "pass"),  # exactly on the limit
        (0.11, 0.02, 0.3, "fail"),
        (0.05, 0.11, 0.3, "cannot_tell"),  # Godot and Cycles show different things
        (0.05, 0.02, 0.1, "cannot_tell"),  # a halo would pass too
        (0.0, 0.0, 1.0, "pass"),
        (-0.01, 0.02, 0.3, "cannot_tell"),
        (0.05, -0.01, 0.3, "cannot_tell"),
        (0.05, 0.02, 1.01, "cannot_tell"),
        (NAN, 0.02, 0.3, "cannot_tell"),
        (0.05, NAN, 0.3, "cannot_tell"),
        (0.05, 0.02, NAN, "cannot_tell"),
    ],
)
def test_no_verdict_unless_both_controls_do_their_job(
    ours: float, accumulation: float, halo: float, status: str
) -> None:
    judged = dof_edges.judge_region({"ours": ours, "accumulation": accumulation, "seeded_halo": halo}, LIMIT)
    assert judged["status"] == status
    assert bool(judged["problems"]) == (status == "cannot_tell")


def test_a_missing_control_or_edge_is_no_pass() -> None:
    assert dof_edges.judge_region({"ours": 0.01}, LIMIT)["status"] == "cannot_tell"
    regions = {name: {"status": "pass"} for name in dof_edges.REGIONS}
    assert dof_edges.judge_regions(regions) == "pass"
    assert dof_edges.judge_regions(dict(list(regions.items())[1:])) == "cannot_tell"
    assert dof_edges.judge_regions({}) == "cannot_tell"
    assert dof_edges.judge_regions(regions | {"near_card": {"status": "fail"}}) == "fail"


def _timed(costs: list[float]) -> dict[str, Any]:
    rounds = [
        {"effect": {"gpu_total_ms": 2.0 + cost, "gpu_frames": 100}, "none": {"gpu_total_ms": 2.0, "gpu_frames": 100}}
        for cost in costs
    ]
    return {
        "engine": "4.7.2-stable (official)",
        "driver_info": ["nvidia", "580.95.05"],
        "gpu": "NVIDIA GeForce RTX 3080",
        "vendor": "NVIDIA",
        "device_type": "discrete",
        "api_version": "1.4.312",
        "software": False,
        "size": [2560, 1440],
        "cases": {"bar": rounds, "near": copy.deepcopy(rounds)},
    }


@pytest.mark.parametrize(
    ("costs", "status"),
    [
        ([0.5, 0.6, 0.7], "pass"),
        ([1.5, 1.6, 1.7], "fail"),
        ([0.8, 1.2, 0.9], "cannot_tell"),
        ([-0.1, 0.2, 0.1], "cannot_tell"),
    ],
)
def test_the_cost_is_judged_over_all_rounds(costs: list[float], status: str) -> None:
    judged = dof_edges.judge_cost(_timed(costs), dof_edges.CostConfig(rounds=3))
    assert judged["status"] == status
    assert judged["cases"]["bar"]["effect_gpu_ms"] == pytest.approx(sorted(costs)[1])


def _set(path: list[Any], value: Any) -> Any:
    def change(raw: dict[str, Any]) -> None:
        at: Any = raw
        for key in path[:-1]:
            at = at[key]
        at[path[-1]] = value

    return change


@pytest.mark.parametrize(
    "spoil",
    [
        _set(["gpu"], "AMD Radeon RX 6800"),
        _set(["gpu"], "NVIDIA GeForce RTX 3080 Ti"),
        _set(["gpu"], "NVIDIA GeForce RTX 3080 Laptop GPU"),
        _set(["gpu"], "not NVIDIA GeForce RTX 3080"),
        _set(["gpu"], "RTX 3080"),
        _set(["vendor"], "AMD"),
        _set(["vendor"], ""),
        _set(["device_type"], "virtual"),
        _set(["device_type"], None),
        _set(["api_version"], None),
        _set(["engine"], None),
        _set(["engine"], " "),
        lambda raw: raw.pop("engine"),
        lambda raw: raw.pop("driver_info"),
        _set(["driver_info"], None),
        _set(["driver_info"], []),
        _set(["driver_info"], ["nvidia"]),
        _set(["driver_info"], ["nvidia", " "]),
        _set(["driver_info"], ["", "580.95.05"]),
        _set(["driver_info"], ["Unknown", "Unknown"]),
        _set(["driver_info"], ["nvidia", 580]),
        _set(["driver_info"], "nvidia 580.95.05"),
        _set(["gpu"], None),
        _set(["software"], True),
        _set(["software"], None),
        _set(["size"], [1280, 720]),
        _set(["cases", "near"], []),
        _set(["cases", "sky"], []),
        _set(["cases", "near", 2], {}),
        _set(["cases", "near", 2, "effect", "gpu_total_ms"], NAN),
        _set(["cases", "near", 2, "none", "gpu_total_ms"], None),
        _set(["cases", "near", 2, "none", "gpu_total_ms"], 0.0),
        _set(["cases", "near", 2, "effect", "gpu_frames"], 5),
        _set(["cases", "near", 2, "effect", "gpu_frames"], NAN),
        _set(["cases", "near", 2, "effect", "gpu_frames"], 20.5),
        _set(["cases", "near", 2, "effect", "gpu_frames"], -100),
        lambda raw: raw["cases"].pop("near"),
        lambda raw: raw["cases"]["near"].pop(),
        lambda raw: raw.pop("cases"),
    ],
)
def test_an_incomplete_or_foreign_recording_is_no_verdict(spoil: Any) -> None:
    raw = _timed([0.5, 0.6, 0.7])
    spoil(raw)
    judged = dof_edges.judge_cost(raw, dof_edges.CostConfig(rounds=3))
    assert judged["status"] == "cannot_tell" and judged["reason"]


@pytest.mark.parametrize(
    "options",
    [
        {"size": (640, 480)},
        {"size": (320, 180)},
        {"samples": 0},
        {"points": 8},
        {"limit_flip": NAN},
        {"limit_flip": 0.0},
        {"cost": dof_edges.CostConfig(rounds=0)},
        {"cost": dof_edges.CostConfig(seconds=math.inf)},
        {"cost": dof_edges.CostConfig(limit_ms=NAN)},
        {"cost": dof_edges.CostConfig(gpu=" ")},
    ],
)
def test_bad_requests_are_refused_before_anything_is_drawn(settings: Settings, options: dict[str, Any]) -> None:
    with pytest.raises(AaaError) as error:
        Platform(settings).dof_edges(**options)
    assert error.value.code == "bad_request"


@pytest.mark.parametrize(("status", "code"), [("pass", 0), ("fail", 1), ("cannot_tell", 3)])
def test_the_command_exits_by_the_verdict(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], status: str, code: int
) -> None:
    asked: dict[str, Any] = {}

    def fake(_: Platform, **options: Any) -> dict[str, Any]:
        asked.update(options)
        return {"ok": True, "status": status}

    monkeypatch.setattr(Platform, "dof_edges", fake)
    assert cli.main(["dof-edges", "--resolution", "640x360", "--cost", "--rounds", "2"]) == code
    assert json.loads(capsys.readouterr().out)["status"] == status
    assert asked["size"] == (640, 360)
    assert asked["cost"] == dof_edges.CostConfig(rounds=2)


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.blender
def test_edges_in_focus_match_cycles_and_near_ones_do_not_yet(settings: Settings, tmp_path: Path) -> None:
    """The fixture works at every edge, and shows today's shortfall: what a near object hides was never drawn, and the
    smear that stands in for it inside the object's outline is not what a lens shows. A better fill will change the
    last two lines."""
    out = Path(os.environ.get("AAA_DOF_EDGES_OUT") or tmp_path / "dof_edges")
    cost = dof_edges.CostConfig(rounds=1, seconds=0.1)
    report = Platform(settings).dof_edges(size=(640, 360), samples=64, points=64, cost=cost, out=str(out))
    regions = report["edges"]["regions"]
    assert set(regions) == set(dof_edges.REGIONS)
    for name, region in regions.items():
        assert region["problems"] == [], name
        assert region["flip"]["accumulation"] <= 0.06, name
    if report["cost"]["software"]:
        assert report["cost"]["status"] == "cannot_tell"
    for name in ("bar_bar", "bar_card"):
        assert regions[name]["status"] == "pass", name
    for name in ("near_bar", "near_card"):
        assert (
            regions[name]["status"] == "fail" and regions[name]["ours_outside"] <= LIMIT < regions[name]["ours_inside"]
        )
