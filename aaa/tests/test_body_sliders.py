"""AaaBodySliders: a body, what it wears and its bones change shape together."""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

MARK = "BUILD SLIDERS "


@pytest.mark.godot
@pytest.mark.render
def test_a_dressed_body_grows_as_if_made_that_size(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build(
        "res://addons/aaa_character/body_sliders_check.gd", [str(tmp_path)], rendered=True
    )["lines"]
    report = json.loads(next(line for line in lines if line.startswith(MARK))[len(MARK) :])

    assert report["moved"] > 0.3, "the sliders do something"
    for case in ("grown", "shrunk", "worn_later"):  # body and coat, bent, against ones made in that size
        assert max(report[case]) < 5e-5, (case, report[case])
    assert report["pixels"][1] > 5000 and report["pixels"][0] < 50, "and it is drawn so"
    assert report["by_property"] == pytest.approx([-0.5, 0.4])
    assert report["head_rest"] == pytest.approx(1.6), "a bone without a move goes with the one above it"
    assert report["coat_back"], "a part comes off as it came"
    assert report["implicit_skin_restored"], "a detached part keeps its implicit binding"
    assert report["relative_trim"], "trimming does not change how relative shape deltas are measured"
    assert report["without_shapes"] < 5e-5 and report["with_one_shape"] < 5e-5, "shapes a part lacks leave its form"
    assert report["hat_off_by"] < 1e-5, "what is fixed to a bone goes with it"
    assert report["fixed_mesh_shapes"] == [1.0, True], "and shows its shapes"
    assert report["back"] < 1e-6 and report["skin_back"], "at zero it is as built, however often it changed"
    # The skin of a straight tube held by two bones has its middle elsewhere than the joints: right in size, not exact.
    assert report["measured"][0] == pytest.approx(0.25 * 0.35, abs=0.03)
    assert report["measured"][1] == pytest.approx(0.25 * 1.3, abs=0.03)
