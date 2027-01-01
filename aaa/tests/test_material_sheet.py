"""Ten materials under fixed lights (R10, ``aaa material-sheet``): the scores and verdicts on made-up pictures and
timings, then the real sheet in Godot and Cycles. Set AAA_MATERIAL_SHEET_OUT to keep the pictures."""

from __future__ import annotations

import json
import os
import shutil
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import cli, material_sheet
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

LIMIT = material_sheet.DEFAULT_LIMIT
CONFIG = material_sheet.CostConfig(rounds=2)


def _picture(seed: int, side: int = 64) -> np.ndarray:
    return np.random.default_rng(seed).uniform(0.2, 0.7, (side, side, 3))


def _save(path: Path, picture: np.ndarray) -> None:
    Image.fromarray(np.round(picture * 255).astype(np.uint8)).save(path)


@pytest.mark.parametrize(
    ("score", "control", "status"),
    [
        (0.95, 0.2, "pass"),
        (0.90, 0.2, "pass"),  # exactly on the limit
        (0.8999, 0.2, "fail"),
        (0.95, 0.90, "cannot_tell"),  # a wrong picture would pass too
        (0.5, 0.95, "cannot_tell"),
        (float("nan"), 0.2, "cannot_tell"),
        (0.95, float("nan"), "cannot_tell"),
        (1.01, 0.2, "cannot_tell"),
        (float("inf"), 0.2, "cannot_tell"),
    ],
)
def test_a_score_counts_only_beside_a_control_that_fails(score: float, control: float, status: str) -> None:
    assert material_sheet.judge(score, control, LIMIT)["status"] == status


def _results(count: int, status: str = "pass") -> dict[str, Any]:
    return {f"m{i}": {"photo": {"status": status}} for i in range(count)}


def test_ten_materials_must_pass_and_one_failure_fails_the_sheet() -> None:
    assert material_sheet.verdict(_results(10), "photo")["status"] == "pass"
    assert material_sheet.verdict(_results(9), "photo")["status"] == "cannot_tell", "a shortened sheet is no pass"
    assert material_sheet.verdict({}, "photo")["status"] == "cannot_tell"
    one = _results(10)
    one["m3"]["photo"]["status"] = "cannot_tell"
    assert material_sheet.verdict(one, "photo")["status"] == "cannot_tell"
    one["m4"]["photo"]["status"] = "fail"
    assert material_sheet.verdict(one, "photo") == {"status": "fail", "pass": 8, "fail": 1, "cannot_tell": 1}


def _project(root: Path, names: list[str]) -> Path:
    for name in names:
        folder = root / "assets" / "polyhaven" / name
        folder.mkdir(parents=True)
        files = {f"{name}_{kind}.jpg": kind for kind in ("Diffuse", "nor_gl", "arm")}
        for file in files:
            _save(folder / file, _picture(0))
        info = {"files": files, "source": f"https://polyhaven.com/a/{name}", "license": "CC0 1.0"}
        (folder / "info.json").write_text(json.dumps(info), encoding="utf-8")
    return root


def _sheet(root: Path, entries: list[dict[str, Any]]) -> Path:
    path = root / "sheet.json"
    path.write_text(json.dumps({"materials": entries}), encoding="utf-8")
    return path


def _photo(**changed: str) -> dict[str, Any]:
    photo = {"file": "a.png", "light": "raking", "license": "CC0 1.0", "author": "A", "source": "https://example.org/a"}
    return {"id": "a", "photo": photo | changed}


@pytest.mark.parametrize(
    ("entries", "code"),
    [
        ([], "bad_sheet"),
        ([{"id": "a"}, {"id": "a"}], "bad_sheet"),
        ([{"id": "../a"}], "bad_sheet"),
        ([{"name": "a"}], "bad_sheet"),
        ([{"id": "b"}], "not_fetched"),
        ([_photo(license="All rights reserved")], "bad_sheet"),
        ([_photo(author=" ")], "bad_sheet"),
        ([_photo(light="noon")], "bad_sheet"),
        ([_photo(file="gone.png")], "bad_sheet"),
        ([_photo(file="../outside.png")], "bad_sheet"),
        ([{"id": "a", "region": [0.8, 0.0]}], "bad_sheet"),  # runs off the maps
        ([{"id": "a", "region": [-0.1, 0.0]}], "bad_sheet"),
        ([{"id": "a", "region": [float("nan"), 0.0]}], "bad_sheet"),
        ([{"id": "a", "region": [0.5]}], "bad_sheet"),
        ([{"id": "a", "region": [0.3, 0.4]}], "bad_sheet"),  # shares texels with the control
    ],
)
def test_a_wrong_sheet_is_refused(tmp_path: Path, entries: list[dict[str, Any]], code: str) -> None:
    project = _project(tmp_path / "game", ["a"])
    _save(project / "a.png", _picture(0))
    _save(tmp_path / "outside.png", _picture(0))
    with pytest.raises(AaaError) as error:
        material_sheet.read_sheet(_sheet(project, entries), project)
    assert error.value.code == code


def test_a_material_can_name_its_own_region(tmp_path: Path) -> None:
    project = _project(tmp_path, ["a", "b"])
    materials = material_sheet.read_sheet(_sheet(project, [{"id": "a", "region": [0.5, 0.0]}, {"id": "b"}]), project)
    drawn = material_sheet.request(materials, project, 256)["materials"]
    assert drawn["a"]["regions"] == {"sheet": [0.5, 0.0, 0.25], "control": [0.5, 0.5, 0.25]}
    assert drawn["b"]["regions"] == {"sheet": [0.25, 0.25, 0.25], "control": [0.5, 0.5, 0.25]}


def _draw(folder: Path, name: str, noise: float = 0.0) -> None:
    for light in material_sheet.LIGHTS:
        truth = _picture(1)
        _save(folder / f"{name}_{light}_cycles.png", truth)
        _save(folder / f"{name}_{light}_sheet.png", truth + noise * (_picture(2) - 0.45))
        _save(folder / f"{name}_{light}_control.png", _picture(3))
        _save(folder / f"{name}_{light}_source.png", truth)


def test_a_photo_is_scored_apart_from_cycles_and_at_the_same_exposure(tmp_path: Path) -> None:
    project = _project(tmp_path, ["a", "b"])
    darker = np.where(_picture(1) <= 0.04045, _picture(1) / 12.92, ((_picture(1) + 0.055) / 1.055) ** 2.4) * 0.5
    _save(tmp_path / "a.png", 1.055 * darker ** (1 / 2.4) - 0.055)  # the same surface, one stop darker
    sheet = _sheet(project, [_photo(), {"id": "b"}])
    materials = material_sheet.read_sheet(sheet, project)
    _draw(tmp_path, "a")
    _draw(tmp_path, "b", noise=1.0)
    results = material_sheet.measure(tmp_path, materials, LIMIT)
    assert results["a"]["photo"]["status"] == "pass", results["a"]["photo"]
    assert results["a"]["photo"]["exposure_gain"] == pytest.approx(2.0, rel=0.02)
    assert results["a"]["shading"]["status"] == "pass"
    assert results["b"]["shading"]["status"] == "fail"
    assert results["b"]["shading"]["lights"]["raking"]["uncompressed_ssim"] == 1.0, "the import is to blame here"
    assert results["b"]["photo"]["status"] == "cannot_tell", "Cycles is never counted as a photo"
    assert (tmp_path / "sheet.png").is_file()

    _save(tmp_path / "a.png", _picture(9))  # another surface of the same brightness
    assert material_sheet.measure(tmp_path, materials, LIMIT)["a"]["photo"]["status"] == "fail"


def _cost() -> dict[str, Any]:
    sample = {"gpu_total_ms": 1.0, "gpu_frames": 100}
    return {
        "engine": "4.7.2.stable",
        "gpu": "NVIDIA GeForce RTX 3080",
        "vendor": "NVIDIA",
        "device_type": "discrete",
        "api_version": "1.4.312",
        "driver_info": ["nvidia", "580.95"],
        "size": [2560, 1440],
        "layers": list(material_sheet.LAYERS),
        "rounds": [{"base": dict(sample), "layered": sample | {"gpu_total_ms": 1.4}} for _ in range(2)],
    }


CHANGES = dict.fromkeys(material_sheet.LAYERS, 0.02)


def test_a_complete_run_on_the_named_card_gets_a_verdict() -> None:
    judged = material_sheet.judge_cost(_cost(), CHANGES, CONFIG)
    assert judged["status"] == "pass" and judged["layers_gpu_ms"] == pytest.approx(0.4)
    for times, status in (((1.6, 1.7), "fail"), ((1.4, 1.6), "cannot_tell"), ((0.9, 1.4), "cannot_tell")):
        raw = _cost()
        for sides, value in zip(raw["rounds"], times, strict=True):
            sides["layered"]["gpu_total_ms"] = value
        assert material_sheet.judge_cost(raw, CHANGES, CONFIG)["status"] == status, times


@pytest.mark.parametrize(
    ("key", "value"),
    [
        ("gpu", "NVIDIA GeForce RTX 3080 Ti"),
        ("gpu", "NVIDIA GeForce RTX 3080 Laptop GPU"),
        ("gpu", "not RTX 3080"),
        ("gpu", "NVIDIA GeForce RTX 3080 bogus"),
        ("gpu", "RTX 3080"),
        ("gpu", "llvmpipe (LLVM 20.1.2, 256 bits)"),
        ("vendor", "AMD"),
        ("vendor", "Unknown"),
        ("vendor", None),
        ("device_type", "cpu"),
        ("device_type", "integrated"),
        ("api_version", " "),
        ("engine", ""),
        ("engine", None),
        ("driver_info", []),
        ("driver_info", None),
        ("driver_info", ["nvidia"]),
        ("driver_info", ["nvidia", " "]),
        ("driver_info", ["Unknown", "580.95"]),
        ("driver_info", "nvidia 580"),
        ("size", [1920, 1080]),
        ("size", None),
        ("layers", ["detail"]),
        ("layers", None),
        ("rounds", []),
        ("rounds", None),
        ("rounds", {"0": {}, "1": {}}),
        ("rounds", [None, None]),
        ("rounds", [[], "base"]),
        ("rounds", [{"base": 1.0, "layered": 1.4}] * 2),
        ("rounds", [{"base": [1.0], "layered": "1.4"}] * 2),
        ("layers", 5),
        ("size", 2560),
        ("gpu", ["NVIDIA GeForce RTX 3080"]),
        ("device_type", {}),
        ("driver_info", {"name": "nvidia", "version": "580.95"}),
    ],
)
def test_another_card_or_an_incomplete_run_is_never_a_verdict(key: str, value: Any) -> None:
    judged = material_sheet.judge_cost(_cost() | {key: value}, CHANGES, CONFIG)
    assert judged["status"] == "cannot_tell" and judged["reason"]


@pytest.mark.parametrize("side", material_sheet.SIDES)
@pytest.mark.parametrize(
    ("key", "value"),
    [
        *(("gpu_total_ms", value) for value in (float("nan"), float("inf"), 0.0, -1.0, None, True, "1.0")),
        *(("gpu_frames", value) for value in (20.5, 19, None, True, float("nan"))),
    ],
)
def test_a_broken_sample_in_any_round_is_never_a_verdict(side: str, key: str, value: Any) -> None:
    raw = _cost()
    raw["rounds"][1][side][key] = value
    assert material_sheet.judge_cost(raw, CHANGES, CONFIG)["status"] == "cannot_tell"
    del raw["rounds"][1][side]
    assert material_sheet.judge_cost(raw, CHANGES, CONFIG)["status"] == "cannot_tell"


@pytest.mark.parametrize("layer", material_sheet.LAYERS)
@pytest.mark.parametrize("change", [0.0, 0.0001, float("nan"), None])
def test_a_layer_that_draws_nothing_is_not_a_cheap_layer(layer: str, change: Any) -> None:
    judged = material_sheet.judge_cost(_cost(), CHANGES | {layer: change}, CONFIG)
    assert judged["status"] == "cannot_tell" and layer in judged["reason"]


def test_bad_requests_are_refused_before_anything_is_drawn() -> None:
    for wrong in ((32, 64, 0.9), (512, 0, 0.9), (512, 64, 0.0), (512, 64, float("nan")), (512, 64, 1.1)):
        with pytest.raises(AaaError):
            material_sheet.check_request(*wrong)
    for changed in ({"rounds": 0}, {"seconds": float("nan")}, {"limit_ms": 0.0}, {"gpu": " "}):
        with pytest.raises(AaaError):
            material_sheet.CostConfig(**changed).check()  # type: ignore[arg-type]


@pytest.mark.parametrize("part", ["sheet", "cost"])
def test_a_run_clears_its_own_old_pictures_and_no_others(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, part: str
) -> None:
    project = _project(tmp_path / "game", ["a"])
    sheet = _sheet(project, [{"id": "a"}])
    (project / "project.godot").write_text("config_version=5\n", encoding="utf-8")
    monkeypatch.setenv("AAA_PROJECT", str(project))
    platform = Platform(Settings.load())
    out = tmp_path / "out"
    (out / "cost").mkdir(parents=True)
    others = [out / "holiday.png", out / "a_noon_sheet.png", out / "cost" / "holiday.png"]
    old = [out / "cost" / name for name in material_sheet.COST_FILES]
    for path in [*others, *old]:
        _save(path, _picture(5))
    _draw(out, "a")  # an earlier run's panels, all of them good enough to pass

    def script(name: str, args: list[str], **_: Any) -> dict[str, Any]:  # writes its JSON but not its pictures
        wanted = "scene.json" if name.endswith("material_sheet.gd") else "cost.json"
        (Path(args[0]).parent / wanted).write_text(json.dumps(_cost()), encoding="utf-8")
        return {"log": ""}

    def cycles(*_: Any, **__: Any) -> dict[str, Any]:
        if part == "cost":
            _draw(out, "a")
        return {"lines": ["REFERENCE {}"]}

    monkeypatch.setattr(type(platform.settings), "require_blender", lambda _: Path("blender"))
    monkeypatch.setattr(platform.godot, "run_script", script)
    monkeypatch.setattr(platform.blender, "run_script", cycles)
    with pytest.raises(AaaError) as error:
        platform.material_sheet(str(sheet), out=str(out), cost=CONFIG if part == "cost" else None)
    assert error.value.code == "no_image", "stale pictures must not be scored"
    assert all(path.is_file() for path in others)


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.parametrize("name", ["material_sheet", "material_layers_cost"])
def test_a_picture_that_cannot_be_written_fails_the_script(settings: Settings, tmp_path: Path, name: str) -> None:
    project = settings.require_project().resolve()
    sheet = settings.inside_project(material_sheet.DEFAULT_SHEET)
    request = material_sheet.request(material_sheet.read_sheet(sheet, project)[:1], project, 64)
    (maps,) = request["materials"].values()
    request |= {"out": str(tmp_path), "maps": maps, "detail": maps, "width": 64, "height": 64, "rounds": 0}
    first = "brown_mud_dry_oblique_sheet.png" if name == "material_sheet" else "base.png"
    (tmp_path / first).mkdir()  # a folder in the way
    (tmp_path / "request.json").write_text(json.dumps(request), encoding="utf-8")
    script = f"res://addons/aaa_render/{name}.gd"
    with pytest.raises(AaaError) as error:
        Platform(settings).godot.run_script(script, [str(tmp_path / "request.json")], rendered=True)
    assert error.value.code == "script_failed" and "cannot write" in str(error.value.details)
    assert not (tmp_path / "scene.json").exists() and not (tmp_path / "cost.json").exists()


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.blender
def test_the_sheet_in_godot_and_cycles(settings: Settings, tmp_path: Path) -> None:
    out = tmp_path / "sheet"
    report = Platform(settings).material_sheet(out=str(out))
    if keep := os.environ.get("AAA_MATERIAL_SHEET_OUT"):
        shutil.copytree(out, keep, dirs_exist_ok=True)
    assert len(report["materials"]) == 10
    panels = [panel for each in report["materials"].values() for panel in each["shading"]["lights"].values()]
    assert len(panels) == 30
    assert all(panel["uncompressed_ssim"] >= LIMIT for panel in panels), "the engine shades the maps as Cycles does"
    assert all(panel["control_ssim"] < LIMIT for panel in panels)
    # Needs compress/high_quality on the colour and arm maps: Godot's default compression fails seven of the ten.
    assert report["shading"] == {"status": "pass", "pass": 10, "fail": 0, "cannot_tell": 0}
    # No licensed photo of any of these surfaces is known. When one is added, this line must change.
    assert report["photo"] == {"status": "cannot_tell", "pass": 0, "fail": 0, "cannot_tell": 10}
    assert report["status"] == "cannot_tell"


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.blender
def test_the_cost_run_draws_every_layer(settings: Settings, tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    out = tmp_path / "small"
    args = ["material-sheet", "--panel", "64", "--samples", "1", "--out", str(out)]
    code = cli.main([*args, "--cost", "--rounds", "1", "--seconds", "0.1"])
    report = json.loads(capsys.readouterr().out)
    changes = report["cost"]["layer_changes"]
    assert all(changes[layer] >= material_sheet.MIN_LAYER_CHANGE for layer in material_sheet.LAYERS), changes
    if report["cost"]["device_type"] == "cpu":
        assert report["cost"]["status"] == "cannot_tell", "a software renderer says nothing about the GPU"
        assert code in (1, 3)
