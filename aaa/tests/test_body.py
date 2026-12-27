"""build_body.py and AaaBody: whole bodies from measurements."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

import numpy as np
import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

CHARACTER = Path(__file__).resolve().parents[1] / "blender" / "character"
MARK = "BUILD BODY "


@pytest.fixture
def tools(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.syspath_prepend(str(CHARACTER))


@pytest.fixture(scope="module")
def body(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """A woman of 1.70 m and 62 kg, built twice."""
    out = tmp_path_factory.mktemp("bodies")
    command = [sys.executable, str(CHARACTER / "build_body.py")]
    options = ["--sex", "female", "--measure", "stature=1.70", "weight=62"]
    runs = [
        subprocess.Popen(
            [*command, str(out / name), *options], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
        )
        for name in ("woman", "again")
    ]
    errors = [run.communicate(timeout=300)[1] for run in runs]
    if any("urllib.error" in error for error in errors):
        pytest.skip("MakeHuman's files are not here and cannot be fetched")
    assert not any(run.returncode for run in runs), errors
    return out / "woman"


def test_the_survey_knows_what_goes_together(tools: None) -> None:
    import tape

    women = tape.Survey.load("female")
    usual, heavy = women.given(stature=1.63), women.given(stature=1.63, weight=95.0)
    assert usual["stature"] == pytest.approx(1.63) and 55.0 < usual["weight"] < 80.0
    assert heavy["waist"] > usual["waist"] + 0.1, "heavier people have wider waists"
    assert abs(heavy["crotch_height"] - usual["crotch_height"]) < 0.02, "and hardly other legs"
    assert women.left("waist", "stature", "weight") < 0.6 * women.deviation("waist")
    assert women.percentile("stature", women.given()["stature"]) == pytest.approx(50.0)


def test_a_cut_leaves_no_gap_and_no_overlap(tools: None) -> None:
    import build_body

    points = np.array([[0.0, 0.0], [1.0, 0.0], [1.0, 1.0], [0.0, 1.0]])
    triangles = np.array([[0, 1, 2], [0, 2, 3]])
    (cut,), below, above = build_body.cut([points], triangles, points[:, 1] + 0.3 * points[:, 0] - 0.55)

    def area(part: np.ndarray) -> float:
        a, b, c = (cut[part[:, i]] for i in range(3))
        cross = (b - a)[:, 0] * (c - a)[:, 1] - (b - a)[:, 1] * (c - a)[:, 0]
        assert (cross > 0.0).all(), "all keep facing the same way"
        return float(cross.sum() / 2.0)

    assert area(below) == pytest.approx(0.4) and area(above) == pytest.approx(0.6)
    assert len(cut) == 7, "both sides share the three points on the line"


def test_a_built_body_measures_what_was_asked(body: Path, tools: None) -> None:
    import tape

    info = json.loads((body / "body.json").read_text())
    usual = tape.Survey.load("female").given(stature=1.70, weight=62.0)
    assert info["measured"]["stature"] == pytest.approx(1.70, abs=0.003)
    assert info["measured"]["weight"] == pytest.approx(62.0, abs=1.0)
    for name in ("chest", "waist", "hips", "thigh", "neck", "crotch_height", "span", "hand", "foot"):
        assert info["measured"][name] == pytest.approx(usual[name], abs=0.012), name
    for name in ("body.glb", "suit.glb", "body.json", "neck.json"):
        assert (body / name).read_bytes() == (body.parent / "again" / name).read_bytes(), "same inputs, same files"


def test_its_neck_ends_where_a_head_begins(body: Path) -> None:
    neck = json.loads((body / "neck.json").read_text())
    ring, facing, up = (np.array(neck[name]) for name in ("ring", "normals", "neck_up"))
    assert np.abs((ring - ring.mean(0)) @ up).max() < 1e-5, "in one plane"
    length = np.linalg.norm(np.roll(ring, -1, 0) - ring, axis=1).sum()
    assert 0.28 < length < 0.40, "as long as a neck is round"
    assert (((ring - ring.mean(0)) * facing).sum(1) > 0.0).all(), "facing outwards"


@pytest.mark.godot
@pytest.mark.render
def test_a_built_body_works_in_godot(body: Path, settings: Settings, tmp_path: Path) -> None:
    script = "res://addons/aaa_character/body_check.gd"
    lines = Platform(settings).build(script, [str(tmp_path), str(body), "--only=*_front.png"], rendered=True)["lines"]
    report = json.loads(next(line for line in lines if line.startswith(MARK))[len(MARK) :])

    assert report["dressed"] and set(report["bones"]["lacks"]) == {"LeftEye", "RightEye", "Jaw"}
    assert report["ring"][0] > 20 and report["ring"][1] > 0.999, "a turned head opens no slit"
    assert report["collar"] < 0.03, "no scrap of the suit is left on the neck"
    assert max(report["level"]) < 0.5, "Godot's humanoid pose holds the arms level and the legs upright"
    for name, (height, low) in report["sizes"].items():
        assert abs(low) < 1e-3, f"{name}: it stands on the ground"
        if not name.startswith(("height", "legs")):
            assert height == pytest.approx(1.70, abs=0.02), name
    assert report["sizes"]["height +1"][0] > 1.72 and report["sizes"]["height -1"][0] < 1.54
