"""AaaSkinLook, and two people from one scene: what changes one never changes the other."""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

CHECK = "res://addons/aaa_character/skin_look_check.gd"
MARK = "BUILD LOOK "


@pytest.mark.godot
@pytest.mark.render
def test_changing_one_person_leaves_the_other(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build(CHECK, [str(tmp_path)], rendered=True)["lines"]
    report = json.loads(next(line for line in lines if line.startswith(MARK))[len(MARK) :])

    assert report["shared"], "both use the same mesh, bone binding and material"
    assert report["one_changed"] > 5000, "tone, shape and pose of one do change"
    for case in ("other", "other_after_undressing"):  # vertices, triangles left of the body, pixels
        assert report[case] == [0.0, True, 0], (case, report[case])
    assert report["source_untouched"], "nor does the scene's own material change"
    assert report["given_back"] and report["glove_too"], "skin that comes with a coat has the tone only while worn"
    assert report["back"][0] < 1e-6 and report["back"][1:] == [True, 0], "changes do not add up"
    assert report["against_painted"][0] < 50 < 5000 < report["against_painted"][1], "as if painted in that tone"
    assert report["own_shader"][:3] == [True, 1, pytest.approx(0.4)] and report["own_shader"][3] < 1e-5
    assert report["made_head"] == [True] * 4, "an AaaHead keeps the materials that its face rig drives"
    assert report["head_isolated"], "an ordinary child of a head can still share its material"
    assert report["override_toned"] and report["override_back"], "the active material is restored on removal"


@pytest.mark.godot
@pytest.mark.render
def test_a_setting_no_skin_has_is_an_error(settings: Settings) -> None:
    with pytest.raises(AaaError) as error:
        Platform(settings).build(CHECK, ["refuse"], rendered=True)
    assert "has the setting 'shoe_size'" in json.dumps(error.value.to_dict())
