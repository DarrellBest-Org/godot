"""`aaa lut-check`: .cube looks (addons/aaa_render/cube_lut.gd) hold their colours in Godot to delta-E 1 (P3)."""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pytest
from mcp import Client
from PIL import Image
from skimage.color import deltaE_ciede2000
from tests import grade_look

from aaa_platform import cli, colour_chart, mcp_server
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

DATA = Path(__file__).parent / "data" / "grade"
LOOK = DATA / "look_v1.cube"
GREEN_OFF = np.array([0.0, 0.01, 0.0])


@pytest.fixture
def anyio_backend() -> str:
    return "asyncio"


def _identity(size: int) -> np.ndarray:
    axis = np.linspace(0.0, 1.0, size)
    blue, green, red = np.meshgrid(axis, axis, axis, indexing="ij")
    return np.stack([red, green, blue], axis=-1)


def _rows(table: np.ndarray) -> str:
    return "\n".join(" ".join(f"{value:.6f}" for value in row) for row in table.reshape(-1, 3))


# --- the reference, without Godot -----------------------------------------------------------------------------------


def test_the_checked_in_files_are_what_the_closed_form_writes(tmp_path: Path) -> None:
    grade_look.write(tmp_path)
    assert (tmp_path / LOOK.name).read_bytes() == LOOK.read_bytes()
    with Image.open(tmp_path / "chart_v1.png") as made, Image.open(DATA / "chart_v1.png") as kept:
        assert np.array_equal(np.asarray(made), np.asarray(kept))


def test_delta_e_is_ciede2000() -> None:
    # Pairs 1, 7 and 17 of Sharma, Wu and Dalal's published test data for the formula.
    ours = np.array([[50.0, 2.6772, -79.7751], [50.0, 0.0, 0.0], [50.0, 2.5, 0.0]])
    theirs = np.array([[50.0, 0.0, -82.7485], [50.0, -1.0, 2.0], [73.0, 25.0, -18.0]])
    assert deltaE_ciede2000(ours, theirs) == pytest.approx([2.0425, 2.3669, 27.1492], abs=1e-4)
    greys = np.array([[0.5, 0.5, 0.5]])
    assert colour_chart.delta_e(greys, greys)[0] == 0.0


def test_the_file_applied_here_matches_the_closed_form() -> None:
    source = colour_chart.patches() / 255.0
    exact = grade_look.look(source)
    assert exact.min() >= 0.0 and exact.max() <= 1.0
    assert colour_chart.delta_e(colour_chart.apply_cube(colour_chart.read_cube(LOOK), source), exact).max() < 0.1


def test_a_curve_and_input_ranges_are_applied(tmp_path: Path) -> None:
    path = tmp_path / "shaper.cube"
    # The curve halves its input; the table spans 0 to 0.5, so the two undo each other. Then red and blue swap.
    path.write_text(
        "LUT_1D_SIZE 2\nLUT_1D_INPUT_RANGE 0.0 1.0\nLUT_3D_SIZE 2\nLUT_3D_INPUT_RANGE 0.0 0.5\n0 0 0\n0.5 0.5 0.5\n"
        + _rows(_identity(2)[..., ::-1])
    )
    colours = np.array([[0.1, 0.4, 0.9], [0.0, 1.0, 0.3]])
    assert np.allclose(colour_chart.apply_cube(colour_chart.read_cube(path), colours), colours[:, ::-1])


ROWS_OF_8 = "0 0 0\n" * 8
MALFORMED = {
    "empty": "",
    "not a look": "hello there",
    "too few rows": "LUT_3D_SIZE 2\n0 0 0\n",
    "nan row": "LUT_3D_SIZE 2\n" + "0 0 nan\n" * 8,
    "infinite row": "LUT_3D_SIZE 2\n" + "0 0 inf\n" * 8,
    "size not whole": "LUT_3D_SIZE 2.9\n" + ROWS_OF_8,
    "size not whole in 64 bits": "LUT_3D_SIZE 2.00000001\n" + ROWS_OF_8,
    "row too large for 32 bits": "LUT_3D_SIZE 2\n" + "0 0 1e39\n" * 8,
    "range too large for 32 bits": "LUT_3D_SIZE 2\nLUT_3D_INPUT_RANGE 0 1e39\n" + ROWS_OF_8,
    "range empty in 32 bits": "LUT_3D_SIZE 2\nLUT_3D_INPUT_RANGE 1 1.00000001\n" + ROWS_OF_8,
    "digits with underscores": "LUT_3D_SIZE 2\n" + "0 0 1_0\n" * 8,
    "almost a title": 'TITLED "x"\nLUT_3D_SIZE 2\n' + ROWS_OF_8,
    "size twice": "LUT_3D_SIZE 3\nLUT_3D_SIZE 2\n" + ROWS_OF_8,
    "range twice": "LUT_3D_SIZE 2\nLUT_3D_INPUT_RANGE 0 2\nLUT_3D_INPUT_RANGE 0 1\n" + ROWS_OF_8,
    "range backwards": "LUT_3D_SIZE 2\nLUT_3D_INPUT_RANGE 1 0\n" + ROWS_OF_8,
    "domain nan": "LUT_3D_SIZE 2\nDOMAIN_MAX 1 nan 1\n" + ROWS_OF_8,
    "header after rows": "LUT_3D_SIZE 2\n" + ROWS_OF_8 + "LUT_3D_INPUT_RANGE 0 1\n",
    "unknown header": "LUT_3D_SIZE 2\nLUT_4D_SIZE 2\n" + ROWS_OF_8,
}


@pytest.mark.parametrize("text", MALFORMED.values(), ids=MALFORMED.keys())
def test_a_broken_file_is_refused(text: str, tmp_path: Path, settings: Settings) -> None:
    path = tmp_path / "broken.cube"
    path.write_text(text)
    with pytest.raises(AaaError) as caught:
        Platform(settings).lut_check(str(path))
    assert caught.value.code == "bad_request"


def _pictures(folder: Path, look: np.ndarray, seeded: np.ndarray) -> dict[str, object]:
    """What lut_check.gd leaves behind, had Godot drawn these patch colours."""
    source = colour_chart.patches() / 255.0
    for name, colours in (("plain", source), ("look", look), ("seeded_error", seeded)):
        grid = colours.reshape(colour_chart.ROWS, colour_chart.COLUMNS, 3)
        frame = grid.repeat(colour_chart.PATCH[1], axis=0).repeat(colour_chart.PATCH[0], axis=1)
        Image.fromarray(np.round(frame * 255).astype(np.uint8)).save(folder / f"{name}.png")
        light = np.where(frame <= 0.04045, frame / 12.92, ((frame + 0.055) / 1.055) ** 2.4)
        light.astype(np.float32).tofile(folder / f"{name}.f32")
    (folder / "look.cube").write_bytes(LOOK.read_bytes())
    facts = dict.fromkeys(("gpu", "driver", "method", "engine", "load_ms", "timed_size"))
    return {**facts, "drawn": ["plain", "look", "seeded_error"], "timed_ms": {}}


def test_the_verdict_needs_the_look_right_and_the_seeded_error_caught(tmp_path: Path) -> None:
    right = grade_look.look(colour_chart.patches() / 255.0)
    wrong = right + GREEN_OFF
    good = colour_chart.measure(_pictures(tmp_path, right, wrong), tmp_path)
    assert good["ok"], good["failures"]
    off = colour_chart.measure(_pictures(tmp_path, wrong, wrong), tmp_path)
    assert not off["ok"] and off["delta_e"]["screen"]["max"] > 1.0 and off["delta_e"]["hdr_2d"]["max"] > 1.0
    blind = colour_chart.measure(_pictures(tmp_path, right, right), tmp_path)
    assert not blind["ok"] and "seeded error passed" in blind["failures"][0]


def test_a_graded_still_replaces_the_calculated_reference(tmp_path: Path) -> None:
    right = grade_look.look(colour_chart.patches() / 255.0)
    run = _pictures(tmp_path, right, right + GREEN_OFF)
    still = tmp_path / "look.png"
    assert colour_chart.measure(run, tmp_path, still)["ok"]
    other = colour_chart.measure(run, tmp_path, tmp_path / "plain.png")
    assert not other["ok"] and other["file_against_still"]["max"] > 5.0
    small = tmp_path / "small.png"
    Image.new("RGB", (640, 360)).save(small)
    with pytest.raises(AaaError) as caught:
        colour_chart.measure(run, tmp_path, small)
    assert caught.value.code == "size_mismatch"


def test_a_picture_that_is_not_finite_or_cut_short_is_refused(tmp_path: Path) -> None:
    right = grade_look.look(colour_chart.patches() / 255.0)
    run = _pictures(tmp_path, right, right + GREEN_OFF)
    whole = np.fromfile(tmp_path / "look.f32", np.float32)
    broken = whole.copy()
    broken[0] = np.nan  # one pixel, at a patch's edge, outside what is averaged
    for bad in (broken, np.full_like(whole, np.nan), np.full_like(whole, np.inf), whole[:-3]):
        bad.tofile(tmp_path / "look.f32")
        with pytest.raises(AaaError) as caught:
            colour_chart.measure(run, tmp_path)
        assert caught.value.code == "lut_check_failed"
    with pytest.raises(AaaError):
        colour_chart.difference(np.full((240, 3), np.nan), right)


def test_the_limit_is_held_before_rounding(tmp_path: Path) -> None:
    right = grade_look.look(colour_chart.patches() / 255.0)
    run = _pictures(tmp_path, right, right + GREEN_OFF)
    worst = max(result["max"] for result in colour_chart.measure(run, tmp_path)["delta_e"].values())
    assert not any("screen" in failure for failure in colour_chart.measure(run, tmp_path, limit=worst)["failures"])
    assert any("screen" in failure for failure in colour_chart.measure(run, tmp_path, limit=worst - 1e-6)["failures"])


def test_cost_is_reported_only_from_a_gpu() -> None:
    assert colour_chart.cost({})["available"] is False
    assert colour_chart.cost({"plain": 0.0, "look": 0.0, "grade": 0.0, "both": 0.0})["available"] is False
    for bad in (float("nan"), float("inf"), -1.0):
        assert colour_chart.cost({"plain": 0.5, "look": 0.52, "grade": bad, "both": 0.75})["available"] is False
    real = colour_chart.cost({"plain": 0.5, "look": 0.52, "grade": 0.65, "both": 0.75})
    assert (
        real["added_ms"] == pytest.approx({"look": 0.02, "grade": 0.15, "both": 0.25})
        and real["within_budget"] is False
    )


@pytest.mark.anyio
async def test_mcp_check_lut_answers_with_the_platform_error(tmp_path: Path) -> None:
    (tmp_path / "broken.cube").write_text("hello there")
    async with Client(mcp_server.server) as client:
        result = await client.call_tool("check_lut", {"look": str(tmp_path / "broken.cube")})
    assert result.is_error and "bad_request" in result.content[0].text


# --- in Godot -------------------------------------------------------------------------------------------------------


@pytest.mark.godot
@pytest.mark.render
def test_the_look_keeps_its_colours_in_godot(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    assert cli.main(["lut-check", str(LOOK), "--out", str(tmp_path / "check")]) == 0
    report = json.loads(capsys.readouterr().out)
    print(json.dumps({key: report[key] for key in ("delta_e", "seeded_error", "without_resampling", "load_ms")}))
    # Against the closed form too: the table's own coarseness is part of the trip.
    exact = grade_look.look(colour_chart.patches() / 255.0)
    drawn = colour_chart.read_picture(tmp_path / "check" / "look.png")
    assert colour_chart.delta_e(drawn, exact).max() <= colour_chart.LIMIT
    assert report["seeded_error"] > colour_chart.LIMIT
    # What AaaCubeLut's resampling is for. Should this start to pass, Godot has changed how it reads a look.
    assert report["without_resampling"] > colour_chart.LIMIT


@pytest.mark.godot
@pytest.mark.render
def test_a_shaper_and_ranges_are_read_in_godot_as_here(settings: Settings, tmp_path: Path) -> None:
    shaper = np.linspace(0.0, 1.0, 256)[:, None] ** [0.8, 1.0, 1.2] * 0.5
    look = tmp_path / "shaper.cube"
    look.write_text(
        "# a comment\nLUT_1D_SIZE 256\nLUT_1D_INPUT_RANGE 0.0 1.0\nLUT_3D_SIZE 9\nLUT_3D_INPUT_RANGE 0.0 0.5\n\n"
        + _rows(shaper)
        + "\n"
        + _rows(_identity(9) @ np.array([[0.8, 0.1, 0.0], [0.1, 0.9, 0.1], [0.1, 0.0, 0.9]]))
        + "\n"
    )
    report = Platform(settings).lut_check(str(look), out=str(tmp_path / "check"))
    assert report["ok"], report["failures"]


@pytest.mark.godot
def test_the_loader_refuses_what_the_reference_refuses(settings: Settings, tmp_path: Path) -> None:
    for name, text in MALFORMED.items():
        (tmp_path / f"{name}.cube").write_text(text)
    (tmp_path / "sound.cube").write_text('TITLE "a_look"\nLUT_3D_SIZE 2\n' + ROWS_OF_8)
    lines = Platform(settings).build("res://addons/aaa_render/lut_parse_check.gd", [str(tmp_path)])["lines"]
    found = next(line for line in lines if line.startswith("BUILD LUTPARSE "))
    errors = json.loads(found.removeprefix("BUILD LUTPARSE "))
    assert errors.pop("sound") == ""
    assert set(errors) == set(MALFORMED) and all(errors.values()), errors
