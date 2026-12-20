"""The path-traced lighting reference: the gap measure on synthetic frames, the pipeline with stand-ins for
Godot and Blender, and once for real on the pool."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.reference import LightingReference, lighting_gap, tagged
from aaa_platform.service import Platform


def _frame(path: Path, value: int, size: tuple[int, int] = (160, 90)) -> np.ndarray:
    pixels = np.full((size[1], size[0], 3), value, dtype=np.uint8)
    Image.fromarray(pixels).save(path)
    return pixels


def test_the_same_frame_has_no_gap(tmp_path: Path) -> None:
    _frame(tmp_path / "a.png", 120)
    report = lighting_gap(tmp_path / "a.png", tmp_path / "a.png")
    assert report["mean_abs_stops"] == 0.0
    assert report["exposure_ratio"] == 1.0


def test_an_overall_exposure_difference_is_not_a_gap(tmp_path: Path) -> None:
    _frame(tmp_path / "game.png", 200)
    _frame(tmp_path / "reference.png", 90)
    report = lighting_gap(tmp_path / "game.png", tmp_path / "reference.png")
    assert report["exposure_ratio"] > 2.0
    assert report["mean_abs_stops"] < 0.01


def test_a_region_lit_differently_shows_in_its_cells(tmp_path: Path) -> None:
    reference = _frame(tmp_path / "reference.png", 100)
    game = reference.copy()
    game[:45, :80] = 200  # top-left quarter about 2.3 stops brighter (linear)
    Image.fromarray(game).save(tmp_path / "game.png")
    report = lighting_gap(tmp_path / "game.png", tmp_path / "reference.png", tmp_path / "out", grid=(2, 2))
    cells = report["cells"]
    assert cells[0][0] > 2.0
    assert abs(cells[1][1]) < 0.01
    assert report["worst"][0] == {"row": 0, "col": 0, "stops": cells[0][0], "game": "brighter"}
    for name in ("side_by_side.png", "gap.png", "gap.json", "evidence.png"):
        assert (tmp_path / "out" / name).is_file()
    with Image.open(tmp_path / "out" / "side_by_side.png") as image:
        assert image.size == (320, 90)


def test_a_black_frame_is_refused(tmp_path: Path) -> None:
    _frame(tmp_path / "black.png", 0)
    _frame(tmp_path / "grey.png", 120)
    with pytest.raises(AaaError) as error:
        lighting_gap(tmp_path / "black.png", tmp_path / "grey.png")
    assert error.value.code == "black_frame"


def test_tagged_reads_the_first_matching_line() -> None:
    lines = ["BUILD OTHER {}", 'BUILD EXPORT {"ok": true}', 'BUILD EXPORT {"ok": false}']
    assert tagged(lines, "BUILD EXPORT") == {"ok": True}
    with pytest.raises(AaaError):
        tagged(lines, "REFERENCE")


class FakeGodot:
    """Stands in for the game: the export and clay scripts answer as the real ones print, and a playtest writes
    a clay shot of the view."""

    def __init__(self, project: Path, views: list[str]) -> None:
        self.project = project
        self.views = views
        self.clay_existed_during_playtest = False

    def run_tool(self, name: str, args: list[str]) -> dict[str, Any]:
        if name == "scene_export":
            payload = {"ok": True, "views": self.views}
            return {"lines": ["BUILD EXPORT " + json.dumps(payload)], "errors": []}
        assert name == "clay_scene"
        (self.project / "level_clay.tscn").write_text("[gd_scene]", encoding="utf-8")
        return {"lines": ['BUILD CLAY {"ok": true, "scene": "res://level_clay.tscn"}'], "errors": []}

    def playtest(self, **kwargs: Any) -> dict[str, Any]:
        assert kwargs["scene"] == "res://level_clay.tscn"
        self.clay_existed_during_playtest = (self.project / "level_clay.tscn").is_file()
        shots = self.project / "run" / "shots"
        shots.mkdir(parents=True)
        _frame(shots / "hero.png", 150, kwargs["resolution"])
        return {"run_id": "run-1", "artifacts": str(self.project / "run")}


class FakeBlender:
    def run_script(self, script: Path, args: list[str]) -> dict[str, Any]:
        assert script.name == "reference_render.py"
        out, width, height = Path(args[2]), int(args[3]), int(args[4])
        _frame(out, 100, (width, height))
        return {"lines": ['REFERENCE {"ok": true, "seconds": 1.0, "warnings": []}']}


def test_the_pipeline_compares_the_clay_shot_with_the_reference_and_removes_the_variant(tmp_path: Path) -> None:
    godot = FakeGodot(tmp_path, ["hero"])
    runner = LightingReference(godot, FakeBlender(), tmp_path)  # type: ignore[arg-type]
    report = runner.run("res://level.tscn", "hero", tmp_path / "out", size=(64, 36), samples=1)
    assert report["ok"] and report["view"] == "hero" and report["run_id"] == "run-1"
    assert report["size"] == [64, 36]
    assert godot.clay_existed_during_playtest
    assert not (tmp_path / "level_clay.tscn").exists()


def test_an_unknown_view_is_refused_before_rendering(tmp_path: Path) -> None:
    runner = LightingReference(FakeGodot(tmp_path, ["hero"]), FakeBlender(), tmp_path)  # type: ignore[arg-type]
    with pytest.raises(AaaError) as error:
        runner.run("res://level.tscn", "nope", tmp_path / "out")
    assert error.value.code == "unknown_view"
    assert not (tmp_path / "out" / "reference.png").exists()


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.blender
def test_the_pool_reference_renders_and_measures(settings: Settings) -> None:
    report = Platform(settings).reference("res://slices/pool/pool.tscn", "view_2_sunlight", (160, 90), samples=4)
    assert report["ok"]
    assert report["size"] == [160, 90]
    assert report["warnings"] == []
    assert 0.0 < report["mean_abs_stops"] < 4.0
    assert Path(report["heatmap"]).is_file()
    export = json.loads((Path(report["out"]) / "export" / "scene.json").read_text(encoding="utf-8"))
    assert "view_2_sunlight" in export["views"]
    assert "glass" in export["see_through"]
    assert not (settings.require_project() / "slices" / "pool" / "pool_clay.tscn").exists()
