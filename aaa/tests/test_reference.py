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


def _pattern(path: Path, shift: int = 0, size: tuple[int, int] = (640, 360)) -> None:
    """A frame with edges at irregular places (seeded), moved right by ``shift`` pixels."""
    rng = np.random.default_rng(7)
    pixels = np.full((size[1], size[0], 3), 60, np.uint8)
    for _ in range(40):
        x, y = int(rng.integers(20, size[0] - 80)), int(rng.integers(20, size[1] - 60))
        w, h = int(rng.integers(10, 60)), int(rng.integers(10, 40))
        pixels[y : y + h, x + shift : x + shift + w] = int(rng.integers(90, 250))
    Image.fromarray(pixels).save(path)


def test_matching_framing_is_reported_aligned(tmp_path: Path) -> None:
    _pattern(tmp_path / "game.png")
    _pattern(tmp_path / "reference.png")
    framing = lighting_gap(tmp_path / "game.png", tmp_path / "reference.png")["framing"]
    assert framing["aligned"] and framing["dx_px"] == 0 and framing["dy_px"] == 0 and framing["scale"] == 1.0


def test_a_shifted_camera_is_reported_with_its_offset(tmp_path: Path) -> None:
    _pattern(tmp_path / "game.png")
    _pattern(tmp_path / "reference.png", shift=8)
    framing = lighting_gap(tmp_path / "game.png", tmp_path / "reference.png")["framing"]
    assert not framing["aligned"]
    assert framing["dx_px"] == pytest.approx(8, abs=2) and framing["dy_px"] == pytest.approx(0, abs=2)


def test_exposures_turn_the_overall_ratio_into_stops_at_equal_exposure(tmp_path: Path) -> None:
    _frame(tmp_path / "game.png", 120)  # sRGB 120 vs 80: 2.35x the light, 1.23 stops brighter as rendered
    _frame(tmp_path / "reference.png", 80)
    report = lighting_gap(tmp_path / "game.png", tmp_path / "reference.png", exposures=(4.0, 1.0))
    # The game frame is brighter as rendered, but it was exposed 2 stops more: its lighting is darker.
    assert report["exposures"] == {"game": 4.0, "reference": 1.0}
    assert report["equal_exposure_stops"] == pytest.approx(1.23 - 2.0, abs=0.03)
    assert "equal_exposure_stops" not in lighting_gap(tmp_path / "game.png", tmp_path / "reference.png")


LIGHT = (0.08, 0.3)  # linear light of the lit scene's darkest and brightest patches


def _lit(path: Path, stops: np.ndarray | float = 0.0, size: tuple[int, int] = (640, 360)) -> None:
    """A frame of grey patches at irregular places (seeded, so its framing can be checked) whose light is moved by
    ``stops``: one number for the whole frame, or one per region. Written as the nearest 8-bit sRGB."""
    rng = np.random.default_rng(7)
    light = np.full((size[1], size[0]), 0.15)
    for _ in range(60):
        x, y = int(rng.integers(0, size[0] - 60)), int(rng.integers(0, size[1] - 40))
        light[y : y + int(rng.integers(10, 40)), x : x + int(rng.integers(10, 60))] = rng.uniform(*LIGHT)
    change = np.atleast_2d(np.asarray(stops, dtype=np.float64))
    rows, cols = change.shape
    light *= 2.0 ** np.kron(change, np.ones((size[1] // rows, size[0] // cols)))
    srgb = np.where(light <= 0.0031308, light * 12.92, 1.055 * np.clip(light, 0, None) ** (1 / 2.4) - 0.055)
    grey = np.clip(np.round(srgb * 255), 0, 255).astype(np.uint8)
    Image.fromarray(np.repeat(grey[..., None], 3, axis=-1)).save(path)


def _gap(tmp_path: Path, exposures: Any = (1.0, 1.0), **kwargs: Any) -> dict[str, Any]:
    return lighting_gap(tmp_path / "game.png", tmp_path / "reference.png", grid=(2, 2), exposures=exposures, **kwargs)


@pytest.mark.parametrize("game_exposure", [0.5, 2.0, 3.0])
def test_the_same_light_at_another_camera_exposure_passes(tmp_path: Path, game_exposure: float) -> None:
    _lit(tmp_path / "game.png", np.log2(game_exposure))
    _lit(tmp_path / "reference.png")
    report = _gap(tmp_path, (game_exposure, 1.0))
    assert np.abs(report["equal_exposure_cells"]).max() < 0.02  # 8-bit rounding
    assert report["acceptance"] == {
        "metric": "equal_exposure_cells",
        "limit_stops": 0.5,
        "status": "pass",
        "reasons": [],
    }


@pytest.mark.parametrize("change", [1.0, -1.0])
def test_one_region_lit_differently_fails_and_is_named(tmp_path: Path, change: float) -> None:
    _lit(tmp_path / "game.png", np.array([[0.0, 0.0], [change, 0.0]]))
    _lit(tmp_path / "reference.png")
    report = _gap(tmp_path)
    assert report["equal_exposure_cells"][1][0] == pytest.approx(change, abs=0.02)
    assert np.abs(np.delete(np.ravel(report["equal_exposure_cells"]), 2)).max() == 0.0
    worst = report["equal_exposure_worst"]
    assert (worst["row"], worst["col"]) == (1, 0)
    assert worst["game"] == ("brighter" if change > 0 else "darker")
    assert report["acceptance"]["status"] == "fail"
    assert report["acceptance"]["reasons"] == ["1 of 4 regions are over the limit."]


def test_a_global_shift_fails_though_the_matched_grid_is_clean(tmp_path: Path) -> None:
    _lit(tmp_path / "game.png", -1.0)
    _lit(tmp_path / "reference.png")
    report = _gap(tmp_path)
    assert np.abs(report["cells"]).max() <= 0.02, "matching the medians hides the shift"
    assert np.ravel(report["equal_exposure_cells"]) == pytest.approx([-1.0] * 4, abs=0.02)
    assert report["acceptance"]["status"] == "fail"


@pytest.mark.parametrize(
    ("stops", "status"),
    [(0.5, "pass"), (-0.5, "pass"), (0.5004, "fail"), (-0.5004, "fail"), (0.49, "pass"), (-0.51, "fail")],
)
def test_the_limit_is_half_a_stop_either_way_and_is_not_rounded(tmp_path: Path, stops: float, status: str) -> None:
    # The same picture, said to be exposed differently: the light differs by exactly that much.
    _lit(tmp_path / "game.png")
    _lit(tmp_path / "reference.png")
    report = _gap(tmp_path, (1.0, 2.0**stops))
    assert np.ravel(report["equal_exposure_cells"]) == pytest.approx([stops] * 4, abs=0.001)
    assert report["acceptance"]["status"] == status


@pytest.mark.parametrize(
    "exposures",
    [
        None,
        (None, 1.0),
        (1.0, None),
        (0.0, 1.0),
        (1.0, -1.0),
        (float("nan"), 1.0),
        (1.0, float("inf")),
        (True, 1.0),
        ("1.0", 1.0),
    ],
)
def test_without_usable_exposures_acceptance_is_unavailable(tmp_path: Path, exposures: Any) -> None:
    _lit(tmp_path / "game.png")
    _lit(tmp_path / "reference.png")
    report = _gap(tmp_path, exposures, out=tmp_path / "out")
    assert report["acceptance"]["status"] == "unavailable"
    assert "exposure" in report["acceptance"]["reasons"][0]
    assert not {"exposures", "equal_exposure_stops", "equal_exposure_cells", "equal_exposure_worst"} & set(report)
    assert report["cells"] == [[0.0, 0.0], [0.0, 0.0]], "the matched grid needs no exposures"
    assert not (tmp_path / "out" / "equal_exposure_gap.png").exists()


@pytest.mark.parametrize("change", [0.0, 2.0])
def test_frames_of_different_views_are_unavailable_not_judged(tmp_path: Path, change: float) -> None:
    _lit(tmp_path / "reference.png")
    _lit(tmp_path / "game.png", change)
    with Image.open(tmp_path / "game.png") as image:
        Image.fromarray(np.roll(np.asarray(image), 8, axis=1)).save(tmp_path / "game.png")
    report = _gap(tmp_path)
    assert not report["framing"]["aligned"]
    assert report["acceptance"]["status"] == "unavailable"
    assert "same view" in report["acceptance"]["reasons"][0]


@pytest.mark.parametrize("value", [0, 255])
def test_a_region_black_or_clipped_in_both_frames_does_not_pass(tmp_path: Path, value: int) -> None:
    for name in ("game.png", "reference.png"):
        _lit(tmp_path / name)
        with Image.open(tmp_path / name) as image:
            pixels = np.array(image)
        pixels[:180, 320:] = value  # the top right region: equal, but it says nothing about the light there
        Image.fromarray(pixels).save(tmp_path / name)
    report = _gap(tmp_path)
    assert report["equal_exposure_cells"] == [[0.0, 0.0], [0.0, 0.0]]
    assert report["acceptance"]["status"] == "unavailable"
    assert "(0, 1)" in report["acceptance"]["reasons"][0]


def test_errors_that_cancel_inside_a_region_show_in_the_absolute_grid(tmp_path: Path) -> None:
    # The top left region is half a stop and more too bright on its left and as much too dark on its right.
    _lit(tmp_path / "game.png", np.array([[0.8, -0.8, 0.0, 0.0], [0.0, 0.0, 0.0, 0.0]]))
    _lit(tmp_path / "reference.png")
    report = _gap(tmp_path)
    assert report["equal_exposure_cells"][0][0] == pytest.approx(0.0, abs=0.02)
    assert report["equal_exposure_abs_cells"][0][0] == pytest.approx(0.8, abs=0.02)
    assert report["equal_exposure_abs_cells"][1] == [0.0, 0.0]
    assert report["acceptance"]["status"] == "pass", "the limit is on the signed mean"


def test_the_receipt_and_the_sheet_carry_the_equal_exposure_grid(tmp_path: Path) -> None:
    _lit(tmp_path / "game.png", np.array([[0.0, 1.0], [0.0, 0.0]]))
    _lit(tmp_path / "reference.png")
    report = _gap(tmp_path, out=tmp_path / "out")
    saved = json.loads((tmp_path / "out" / "gap.json").read_text(encoding="utf-8"))
    for key in ("equal_exposure_cells", "equal_exposure_worst", "acceptance"):
        assert saved[key] == report[key]
    assert Path(report["equal_exposure_heatmap"]).name == "equal_exposure_gap.png"
    assert Path(report["equal_exposure_heatmap"]).is_file()


def test_a_grid_finer_than_the_frame_is_refused(tmp_path: Path) -> None:
    _frame(tmp_path / "a.png", 120, (4, 4))
    with pytest.raises(AaaError) as error:
        lighting_gap(tmp_path / "a.png", tmp_path / "a.png", grid=(5, 2))
    assert error.value.code == "bad_grid"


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
        self.clay_args: list[str] = []
        self.calls: list[str] = []
        self.lightmaps = 1
        self.exposure: Any = 2.0
        self.bake_error: AaaError | None = None

    def run_tool(self, name: str, args: list[str]) -> dict[str, Any]:
        if name == "scene_export":
            payload = {"ok": True, "views": self.views}
            payload |= {} if self.exposure is None else {"exposure": self.exposure}
            return {"lines": ["BUILD EXPORT " + json.dumps(payload)], "errors": []}
        assert name == "clay_scene"
        self.clay_args = args
        (self.project / "level_clay.tscn").write_text("[gd_scene]", encoding="utf-8")
        line = {"ok": True, "scene": "res://level_clay.tscn", "lightmaps": self.lightmaps}
        return {"lines": ["BUILD CLAY " + json.dumps(line)], "errors": []}

    def bake(self, scene: str, *, quality: str | None = None) -> dict[str, Any]:
        # The editor bake writes the variant's lightmap beside it.
        self.calls.append(f"bake {scene} {quality}")
        for name in ("level_clay.exr", "level_clay.exr.import", "level_clay.lmbake"):
            (self.project / name).write_bytes(b"baked")
        if self.bake_error:
            raise self.bake_error
        return {"ok": True, "scene": scene, "seconds": 12.5}

    def playtest(self, **kwargs: Any) -> dict[str, Any]:
        self.calls.append("playtest")
        assert kwargs["scene"] == "res://level_clay.tscn"
        self.clay_existed_during_playtest = (self.project / "level_clay.tscn").is_file()
        shots = self.project / "run" / "shots"
        shots.mkdir(parents=True, exist_ok=True)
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
    assert report["exposures"] == {"game": 2.0, "reference": 2.0}
    assert godot.clay_existed_during_playtest
    assert not (tmp_path / "level_clay.tscn").exists()


@pytest.mark.parametrize("exposure", [None, 0, "high"])
def test_an_export_without_a_usable_exposure_is_never_accepted(tmp_path: Path, exposure: Any) -> None:
    godot = FakeGodot(tmp_path, ["hero"])
    godot.exposure = exposure
    runner = LightingReference(godot, FakeBlender(), tmp_path)  # type: ignore[arg-type]
    report = runner.run("res://level.tscn", "hero", tmp_path / "out", size=(64, 36), samples=1)
    assert report["acceptance"]["status"] == "unavailable"
    assert "exposure" in report["acceptance"]["reasons"][0]


def test_the_clay_variant_is_baked_before_its_frame_and_the_bake_is_removed(tmp_path: Path) -> None:
    # The variant starts with an empty LightmapGI (clay_scene.gd): rendered unbaked it had no baked light at all,
    # and the gap read 2-3 stops too dark in shade (2026-12-21).
    godot = FakeGodot(tmp_path, ["hero"])
    runner = LightingReference(godot, FakeBlender(), tmp_path)  # type: ignore[arg-type]
    report = runner.run("res://level.tscn", "hero", tmp_path / "out", size=(64, 36), samples=1, bake="medium")
    assert godot.calls == ["bake res://level_clay.tscn medium", "playtest"]
    assert godot.clay_args == ["res://level.tscn"]
    assert report["bake"] == "medium" and report["bake_seconds"] == 12.5
    assert sorted(path.name for path in tmp_path.glob("level_clay*")) == []
    report = runner.run("res://level.tscn", "hero", tmp_path / "out2", size=(64, 36), samples=1)
    assert godot.calls[-2] == "bake res://level_clay.tscn None", "the default bakes at the scene's own settings"


def test_a_failed_bake_still_removes_the_variant_and_nothing_else(tmp_path: Path) -> None:
    godot = FakeGodot(tmp_path, ["hero"])
    godot.bake_error = AaaError("bake_failed", "no GPU")
    (tmp_path / "level_clay.png").write_bytes(b"someone's own file")  # shares the variant's stem
    runner = LightingReference(godot, FakeBlender(), tmp_path)  # type: ignore[arg-type]
    with pytest.raises(AaaError, match="no GPU"):
        runner.run("res://level.tscn", "hero", tmp_path / "out", size=(64, 36), samples=1)
    assert godot.calls == ["bake res://level_clay.tscn None"]
    assert sorted(path.name for path in tmp_path.glob("level_clay*")) == ["level_clay.png"]


def test_a_scene_without_a_lightmap_is_not_baked(tmp_path: Path) -> None:
    godot = FakeGodot(tmp_path, ["hero"])
    godot.lightmaps = 0
    runner = LightingReference(godot, FakeBlender(), tmp_path)  # type: ignore[arg-type]
    report = runner.run("res://level.tscn", "hero", tmp_path / "out", size=(64, 36), samples=1)
    assert godot.calls == ["playtest"] and report["bake"] is None


def test_the_service_takes_none_as_no_bake_and_refuses_other_words(settings: Settings) -> None:
    with pytest.raises(AaaError, match="bake must be"):
        Platform(settings).reference("res://level.tscn", "hero", bake="lots")


def test_without_a_bake_the_variant_keeps_the_scene_lightmap(tmp_path: Path) -> None:
    godot = FakeGodot(tmp_path, ["hero"])
    runner = LightingReference(godot, FakeBlender(), tmp_path)  # type: ignore[arg-type]
    report = runner.run("res://level.tscn", "hero", tmp_path / "out", size=(64, 36), samples=1, bake=None)
    assert godot.calls == ["playtest"]
    assert godot.clay_args == ["res://level.tscn", "keep-lightmap"]
    assert report["bake"] is None


@pytest.mark.godot
def test_the_clay_variant_drops_its_lightmap_unless_asked_to_keep_it(settings: Settings) -> None:
    platform = Platform(settings)
    variant = settings.require_project() / "slices" / "pool" / "pool_clay.tscn"
    found = {}
    try:
        for keep in (False, True):
            platform.godot.run_tool("clay_scene", ["res://slices/pool/pool.tscn", *(["keep-lightmap"] if keep else [])])
            text = variant.read_text(encoding="utf-8")
            node = text[text.index('type="LightmapGI"') :].split("\n[", 1)[0]
            found[keep] = "light_data = " in node
    finally:
        variant.unlink(missing_ok=True)
    assert found == {False: False, True: True}


@pytest.mark.godot
def test_the_saved_clay_variant_is_clay_inside_instanced_scenes_too(settings: Settings) -> None:
    # The editor bake reads the saved file, where the override's script does not run. pack() dropped the clay set
    # on nodes inside instanced scenes: 362 of the pool's 478 surfaces kept stone, plaster and tile, so the "clay"
    # bake bounced light off the real albedos (2026-12-21). Flattening must also not lose nodes in the save nor
    # build any twice when the variant runs.
    from aaa_platform import process

    platform = Platform(settings)
    project = settings.require_project()
    variant = project / "slices" / "pool" / "pool_clay.tscn"
    audit = Path(__file__).parent / "gdscripts" / "clay_audit.gd"
    try:
        platform.godot.run_tool("clay_scene", ["res://slices/pool/pool.tscn"])
        run = process.run(
            [
                str(settings.require_godot()),
                "--headless",
                "--path",
                str(project),
                "--audio-driver",
                "Dummy",
                "--script",
                str(audit),
                "--",
                "res://slices/pool/pool_clay.tscn",
                "res://slices/pool/pool.tscn",
            ],
            timeout=300,
        )
    finally:
        variant.unlink(missing_ok=True)
    lines = run.lines_with("AUDIT ")
    assert lines, run.output[-2000:]
    result = tagged(lines, "AUDIT")
    print("clay audit:", result)
    assert result["other"] == {}
    # Cycles draws see-through materials fully clear (reference_render.py), so the clay frame and its bake must too:
    # the pool's grimy glass read +1.1 stops over the windows and partly shaded the bake (2026-12-21).
    assert result["see_through"] == 0 and result["clear"] > 0
    assert result["total"] == result["source_total"], "surfaces lost in the save"
    assert result["clay"] + result["clear"] == result["total"]
    assert result["clay"] >= 0.9 * result["total"], "nearly everything must be clay (see-through is the exception)"
    assert result["runtime_meshes"] == result["source_runtime_meshes"], "meshes built twice or lost when run"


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
    # bake=None keeps this quick (the clay bake is covered by the tests above and by hand: COMMANDS.md).
    report = Platform(settings).reference(
        "res://slices/pool/pool.tscn", "view_2_sunlight", (160, 90), samples=4, bake=None
    )
    assert report["ok"]
    assert report["size"] == [160, 90]
    assert report["warnings"] == []
    assert 0.0 < report["mean_abs_stops"] < 4.0
    assert Path(report["heatmap"]).is_file()
    export = json.loads((Path(report["out"]) / "export" / "scene.json").read_text(encoding="utf-8"))
    assert "view_2_sunlight" in export["views"]
    assert "glass" in export["see_through"]
    assert not (settings.require_project() / "slices" / "pool" / "pool_clay.tscn").exists()
