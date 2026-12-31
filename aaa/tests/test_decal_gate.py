"""R11's decal bars (`aaa decal-gate`): placements repeat, no decal is stretched or cut at a named seam, and 1,000
decals are proven drawn before they are timed."""

from __future__ import annotations

import json
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest

from aaa_platform import cli, decal_gate
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

SEAMS = (
    "inner_corner",
    "outer_corner",
    "chamfer",
    "pillar",
    "pilaster",
    "doorway",
    "wall_foot",
    "wall_top",
    "floor_step",
    "flush_joint",
)
SMEARING = {"seam_chamfer", "seam_pillar"}  # the faces there are turned by less than 90 degrees, so they are painted


@pytest.mark.godot
def test_decals_keep_off_named_seams_and_repeat_in_three_exports(settings: Settings, tmp_path: Path) -> None:
    report = Platform(settings).decal_gate(out=str(tmp_path / "gate"))
    assert report["exports"]["runs"] == 3 and len(set(report["exports"]["sha256"])) == 1, report["exports"]
    placement = report["placement"]
    assert set(placement["seams"]) == {f"seam_{name}" for name in SEAMS}
    assert all(row == {"decals": 14, "stretched": 0, "cut": 0} for row in placement["seams"].values()), placement
    assert report["status"] == "pass" and report["cost"]["status"] == "not_checked"
    # A joint between two flush panels is no fault: decals still cross it.
    placed = json.loads((tmp_path / "gate" / "export_1" / "placements.json").read_text())
    joint = 8.0 * 4  # the bay's x
    crossing = [
        decal
        for decal in placed
        if decal["node"].startswith("flush_joint/")
        and abs(decal["transform"][9] - joint) < 0.4 * decal["size"][0]
        and decal["transform"][5] > 0.99
    ]
    assert crossing, "the scatter must not avoid a flat joint"


@pytest.mark.godot
def test_the_gate_fails_a_scatter_that_ignores_seams(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    report = platform.decal_gate(naive=True, out=str(tmp_path / "naive"))
    seams = report["placement"]["seams"]
    assert report["status"] == "fail" and report["exports"]["status"] == "pass"
    assert {name for name, row in seams.items() if row["stretched"]} == SMEARING, seams
    assert all(row["cut"] for row in seams.values()), seams
    other = platform.decal_gate(seed=50, out=str(tmp_path / "other"))
    assert other["status"] == "pass"
    assert other["exports"]["sha256"][0] != report["exports"]["sha256"][0]


@pytest.mark.render
def test_the_engine_stretches_and_fades_a_decal_as_the_check_says(settings: Settings, tmp_path: Path) -> None:
    request = tmp_path / "request.json"
    angles = [0, 20, 36, 45, 60, 90]
    request.write_text(json.dumps({"mode": "stretch", "out": str(tmp_path), "angles": angles}))
    Platform(settings).build("res://addons/aaa_dressing/decal_render.gd", [str(request)], rendered=True)
    rows = json.loads((tmp_path / "stretch.json").read_text())
    assert [row["degrees"] for row in rows] == angles
    for row in rows:
        assert row["strength"] == pytest.approx(row["expected_strength"], abs=0.02), row
        if row["degrees"] < 90:
            assert row["stretch"] == pytest.approx(row["fit"]["stretch"], rel=0.05), row
    assert [row["stretched"] for row in rows] == [False, False, False, True, True, False]


@pytest.mark.render
def test_every_decal_is_proven_drawn_and_a_software_renderer_gives_no_verdict(
    settings: Settings, tmp_path: Path
) -> None:
    config = decal_gate.CostConfig(count=600, size=(1280, 720), rounds=1, seconds=0.1)  # past Godot's default of 512
    cost = Platform(settings).decal_gate(cost=config, out=str(tmp_path / "gate"))["cost"]
    assert cost["limit"] == 1024 and cost["drawn"] == 600, cost
    assert cost["placed"] == 600 and cost["vendor"] and cost["device_type"] and cost["api_version"], cost
    if cost["software"]:
        assert cost["device_type"] == "cpu"
        assert cost["status"] == "cannot_tell" and "software" in cost["reason"]
    assert (tmp_path / "gate" / "cost" / "view.png").is_file()


CLUSTER = {"viewport 0/Pack 3D Cluster Elements": 0.01, "viewport 0/Render 3D Cluster Elements": 0.1}


def _side(ms: float, **changes: Any) -> dict[str, Any]:
    passes = {"viewport 0/Render Opaque Pass": 1.0 + ms} | (CLUSTER if ms else {})
    return {"gpu_total_ms": 2.0 + ms, "gpu_frames": 100, "passes": passes} | changes


def _raw(costs: list[float], **changes: Any) -> dict[str, Any]:
    raw = {
        "gpu": "NVIDIA GeForce RTX 3080",
        "vendor": "NVIDIA",
        "device_type": "discrete",
        "api_version": "1.4.303",
        "driver_info": ["nvidia", "580.95.05"],
        "engine": "4.7.2-stable (official)",
        "software": False,
        "asked": 1000,
        "placed": 1000,
        "drawn": 1000,
        "limit": 1024,
        "size": [2560, 1440],
    }
    return raw | {"rounds": [{"shown": _side(cost), "hidden": _side(0.0)} for cost in costs]} | changes


def _judge(raw: dict[str, Any], rounds: int = 3) -> dict[str, Any]:
    return decal_gate.judge_cost(raw, decal_gate.CostConfig(rounds=rounds))


@pytest.mark.parametrize(
    ("raw", "status", "reason"),
    [
        (_raw([0.6, 0.7, 0.65]), "pass", ""),
        (_raw([1.2, 1.3, 1.4]), "fail", "over 1.0 ms"),
        (_raw([0.9, 1.1, 0.9]), "cannot_tell", "both sides"),
        (_raw([0.5, -0.1, 0.5]), "cannot_tell", "noise"),
        (_raw([0.5] * 3, drawn=512, limit=512), "fail", "max_clustered_elements"),
        (_raw([0.5] * 3, drawn=999), "fail", "999 of 1000"),
        (_raw([0.5] * 3, software=True, device_type="cpu"), "cannot_tell", "software renderer"),
        (_raw([0.5] * 3, gpu="NVIDIA GeForce RTX 5090"), "cannot_tell", "RTX 5090"),
    ],
)
def test_only_a_full_run_on_the_reference_gpu_is_judged(raw: dict[str, Any], status: str, reason: str) -> None:
    verdict = _judge(raw)
    assert verdict["status"] == status and reason in verdict.get("reason", ""), verdict
    if status == "pass":
        assert verdict["decals_gpu_ms"] == pytest.approx(0.65)
        assert verdict["passes_ms"]["Render Opaque Pass"] == pytest.approx(0.65)


@pytest.mark.parametrize(
    ("changes", "reason"),
    [
        ({"drawn": 1001}, "1001 drawn"),
        ({"drawn": 1001, "placed": 1001}, "1001 placed"),
        ({"drawn": 1000, "placed": 900}, "900 placed"),
        ({"drawn": float("nan")}, "drawn is nan"),
        ({"drawn": True}, "drawn is True"),
        ({"limit": None}, "limit is None"),
        ({"asked": 500}, "asked for 500"),
        ({"size": [1280, 720]}, "1280"),
        ({"rounds": []}, "0 rounds"),
        ({"rounds": _raw([0.5] * 2)["rounds"]}, "2 rounds"),
        ({"rounds": _raw([0.5] * 4)["rounds"]}, "4 rounds"),
        ({"gpu": ""}, "no gpu"),
        ({"vendor": None}, "no vendor"),
        ({"api_version": None}, "no api_version"),
        ({"device_type": "cpu"}, "software is False on a cpu"),
        ({"software": True}, "software is True on a discrete"),
        ({"software": None}, "software is None"),
        ({"gpu": "NVIDIA GeForce RTX 3080 Ti"}, "3080 Ti"),
        ({"gpu": "NVIDIA GeForce RTX 3080 Laptop GPU"}, "Laptop"),
        ({"gpu": "NVIDIA GeForce GTX 3080"}, "GTX 3080"),
        ({"device_type": "virtual"}, "virtual"),
        ({"gpu": "not RTX 3080"}, "not RTX 3080"),
        ({"gpu": "RTX 3080"}, "Timed on RTX 3080"),
        ({"gpu": "NVIDIA GeForce not RTX 3080"}, "not RTX 3080"),
        ({"vendor": "AMD"}, "AMD, discrete"),
        ({"vendor": "Acme", "gpu": "Acme RTX 3080"}, "Acme"),
        ({"vendor": "Unknown"}, "Unknown, discrete"),
        ({"limit": 999}, "allows 999"),
        ({"limit": 0}, "allows 0"),
        ({"drawn": 600, "limit": 512}, "allows 512"),
        ({"driver_info": None}, "driver"),
        ({"driver_info": []}, "driver"),
        ({"driver_info": ["nvidia"]}, "driver"),
        ({"driver_info": ["nvidia", " "]}, "driver"),
        ({"driver_info": ["", "580.95.05"]}, "driver"),
        ({"driver_info": ["nvidia", 580]}, "driver"),
        ({"driver_info": "nvidia 580.95.05"}, "driver"),
    ],
)
def test_a_report_that_does_not_fit_the_request_gets_no_verdict(changes: dict[str, Any], reason: str) -> None:
    verdict = _judge(_raw([0.5] * 3, **changes))
    assert verdict["status"] == "cannot_tell" and reason in verdict["reason"], verdict


NAN, INF = float("nan"), float("inf")


@pytest.mark.parametrize("place", [0, 1, 2])
@pytest.mark.parametrize("side", ["shown", "hidden"])
@pytest.mark.parametrize(
    "changes",
    [
        *({"gpu_total_ms": bad} for bad in (NAN, INF, -INF, None, 0.0, -1.0, "0.5", True)),
        *({"gpu_frames": bad} for bad in (NAN, INF, None, 0, -5, 19, 100.5, True)),
        *({"passes": {**CLUSTER, "viewport 0/Render Opaque Pass": bad}} for bad in (NAN, INF, None, 0.0, -1.0)),
        {"passes": {**CLUSTER, "viewport 0/Render Opaque Pass": 1.0, "viewport 0/Tonemap": NAN}},
        {"passes": CLUSTER},
        {"passes": {}},
        {"passes": None},
    ],
)
def test_one_bad_number_in_any_round_gets_no_verdict(place: int, side: str, changes: dict[str, Any]) -> None:
    raw = _raw([0.5, 0.5, 0.6])  # min() and max() skip a NaN that comes after a number
    raw["rounds"][place][side] |= changes
    assert _judge(raw)["status"] == "cannot_tell"


@pytest.mark.parametrize("gpu", ["RTX 3080", "rtx 3080", "NVIDIA GeForce RTX 3080"])
def test_the_model_may_be_named_with_its_brand_or_without(gpu: str) -> None:
    config = decal_gate.CostConfig(rounds=3, gpu=gpu)
    assert decal_gate.judge_cost(_raw([0.5] * 3, limit=1000), config)["status"] == "pass"


def test_rounds_without_a_side_or_the_cluster_passes_get_no_verdict() -> None:
    raw = _raw([0.5] * 3)
    del raw["rounds"][1]["hidden"]
    assert "two sides" in _judge(raw)["reason"]
    raw = _raw([0.5] * 3)
    passes = raw["rounds"][2]["shown"]["passes"]
    passes["viewport 0/Pack 3D Cluster Elements"] = 0.0
    assert _judge(raw)["status"] == "pass", "packing may take the GPU no time"
    passes["viewport 0/Render 3D Cluster Elements"] = 0.0
    assert "Render 3D Cluster Elements" in _judge(raw)["reason"]
    del passes["viewport 0/Pack 3D Cluster Elements"]
    assert "Pack 3D Cluster Elements" in _judge(raw)["reason"]


def test_differing_exports_and_empty_seams_fail() -> None:
    assert decal_gate.judge_exports(["a", "a", "a"])["status"] == "pass"
    assert decal_gate.judge_exports(["a", "a", "b"])["status"] == "fail"
    assert decal_gate.judge_exports(["a"])["status"] == "fail"
    clean = {"stretched": False, "cut": False, "seam": "door", "seam_distance": 0.5}
    far = {"stretched": True, "cut": True, "seam": "door", "seam_distance": 9.0}

    def judge(scene: str, *decals: dict[str, Any]) -> dict[str, Any]:
        seams = [{"name": "door"}, {"name": "step"}]
        return decal_gate.judge_placement({"scene": scene, "seams": seams, "decals": list(decals)})

    verdict = judge("res://a.tscn", clean, far)
    assert verdict["status"] == "pass" and verdict["elsewhere"] == {"decals": 1, "stretched": 1, "cut": 1}
    assert judge("res://a.tscn", clean, clean | {"cut": True})["status"] == "fail"
    assert judge("res://a.tscn", far)["status"] == "cannot_tell" and judge("res://a.tscn")["status"] == "cannot_tell"
    verdict = judge("", clean)
    assert verdict["status"] == "fail" and "step" in verdict["reason"]


@pytest.mark.parametrize(
    "change", [{"count": 0}, {"count": 5000}, {"size": (10, 10)}, {"rounds": 0}, {"seconds": 0.0}, {"limit_ms": 0.0}]
)
def test_bad_cost_requests_are_refused_before_godot_starts(settings: Settings, change: dict[str, Any]) -> None:
    with pytest.raises(AaaError) as error:
        Platform(settings).decal_gate(cost=replace(decal_gate.CostConfig(), **change))
    assert error.value.code == "bad_request"


def test_the_control_belongs_to_the_built_in_level(settings: Settings) -> None:
    with pytest.raises(AaaError, match="built-in level"):
        Platform(settings).decal_gate("res://slices/pool/pool.tscn", naive=True)


@pytest.mark.parametrize(("status", "code"), [("pass", 0), ("fail", 1), ("cannot_tell", 3)])
def test_the_cli_passes_its_flags_on_and_exits_with_the_verdict(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], status: str, code: int
) -> None:
    seen: dict[str, Any] = {}

    def gate(_self: Platform, scene: str = "", **options: Any) -> dict[str, Any]:
        seen.update(options, scene=scene)
        return {"ok": True, "status": status}

    monkeypatch.setattr(Platform, "decal_gate", gate)
    assert cli.main(["decal-gate", "--seed", "4", "--cost", "--count", "800", "--resolution", "640x360"]) == code
    assert seen["seed"] == 4 and seen["cost"].count == 800 and seen["cost"].size == (640, 360) and not seen["naive"]
    assert cli.main(["decal-gate", "--scene", "res://a.tscn"]) == code
    assert seen["scene"] == "res://a.tscn" and seen["cost"] is None
    capsys.readouterr()
