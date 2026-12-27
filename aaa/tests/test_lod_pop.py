"""POP at a mesh's automatic LOD switches (G1, `aaa lod-pop`): the switches are found and scored against the same
frames at full detail."""

from __future__ import annotations

from dataclasses import replace
from pathlib import Path

import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

BARREL = "res://assets/polyhaven/Barrel_02/Barrel_02_1k.gltf"  # imported with meshes/generate_lods=true


@pytest.mark.godot
@pytest.mark.render
def test_a_barrel_switches_lod_on_the_dolly_and_each_switch_is_scored(settings: Settings, tmp_path) -> None:
    report = Platform(settings).lod_pop(BARREL, out=str(tmp_path / "barrel"))
    print("LODPOP", {key: report[key] for key in ("pop", "full_detail_pop", "worst_switch_drop", "triangles")})
    print("LODPOP switches", report["switches"])
    assert report["switches"], "Godot's default 1 px threshold swaps the barrel's LOD within 24 radii"
    triangles = report["triangles"]
    assert triangles["last"] < triangles["first"] == triangles["full_detail_first"] == triangles["full_detail_last"]
    for switch in report["switches"]:
        assert switch["triangles"][1] < triangles["first"] and switch["switch_drop"] >= 0
    # Measured (RTX 3080, 2026-12-21): one switch, 2688 -> 1344 triangles at 6.2 radii, switch_drop 0.00033. The
    # run's POP (0.049) is the same with LODs off (0.049): the worst pair is not a LOD swap, which is why each
    # switch is scored against the same pair at full detail.
    assert report["worst_switch_drop"] <= 0.02, "G1's budget: POP 0.02 or less at a switch"
    assert 0 <= report["pop"] < 0.2 and 0 <= report["full_detail_pop"] < 0.2


def test_lod_pop_refuses_a_threshold_that_turns_lods_off(settings: Settings) -> None:
    for threshold in (0, float("nan"), float("inf")):
        with pytest.raises(AaaError):
            Platform(settings).lod_pop(BARREL, threshold=threshold)


GATE = ["res://assets/polyhaven/old_tyre", "res://kit/pool/pool_gable.glb"]  # a folder and a model, both with LODs


@pytest.mark.godot
@pytest.mark.render
def test_the_lod_gate_measures_every_lod_model_given_and_fails_one_over_budget(settings: Settings) -> None:
    platform = Platform(settings)
    report = platform.lod_gate(GATE)
    print("LODGATE", [(m["model"], m["switches"], m["worst_switch_drop"]) for m in report["models"]])
    assert report["ok"] and report["count"] == 2 and not report["failed"]
    models = {model["model"]: model for model in report["models"]}
    assert set(models) == {"res://assets/polyhaven/old_tyre/old_tyre_1k.gltf", "res://kit/pool/pool_gable.glb"}
    assert all(model["switches"] > 0 and 0 < model["worst_switch_drop"] <= 0.02 for model in models.values())
    drops = [model["worst_switch_drop"] for model in report["models"]]
    assert drops == sorted(drops, reverse=True) and report["worst_switch_drop"] == drops[0]
    strict = platform.lod_gate(GATE, max_drop=min(drops) / 2)  # half the smaller measured drop: both over it
    assert not strict["ok"] and set(strict["failed"]) == set(models)


def test_lod_gate_preserves_all_frames(settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    project = tmp_path / "project"
    paths = ["kit/door.glb", "kit__door.glb"]
    for path in paths:
        model = project / path
        model.parent.mkdir(parents=True, exist_ok=True)
        model.touch()
        model.with_suffix(".glb.import").write_text('importer="scene"\nmeshes/generate_lods=true\n')
    platform = Platform(replace(settings, project=project))

    def capture(model: str, threshold: float, out: str) -> dict:
        folder = Path(out)
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "frame.txt").write_text(model)
        return {"folder": out, "switches": [], "worst_switch_drop": 0, "triangles": {"first": 1, "last": 1}}

    monkeypatch.setattr(platform, "lod_pop", capture)
    report = platform.lod_gate(["res://", "res://kit"])
    assert report["ok"] and report["count"] == 2
    for result in report["models"]:
        assert (Path(result["folder"]) / "frame.txt").read_text() == result["model"]


def test_the_lod_gate_refuses_what_it_cannot_measure(settings: Settings) -> None:
    platform = Platform(settings)
    for paths, kwargs, code in (
        ([], {}, "bad_request"),
        (GATE, {"max_drop": 0.0}, "bad_request"),
        (GATE, {"max_drop": float("nan")}, "bad_request"),
        (GATE, {"threshold": 0.0}, "bad_request"),
        (GATE, {"threshold": float("nan")}, "bad_request"),
        (["res://no/such/folder"], {}, "not_found"),
        (["res://audio"], {}, "not_found"),  # sounds only: no model with LODs
        (["res://../outside"], {}, "bad_path"),
    ):
        with pytest.raises(AaaError) as raised:
            platform.lod_gate(paths, **kwargs)
        assert raised.value.code == code, (paths, kwargs)
        if paths == ["res://audio"]:
            assert "No model imported with automatic LODs" in raised.value.message  # it exists, but holds no model
