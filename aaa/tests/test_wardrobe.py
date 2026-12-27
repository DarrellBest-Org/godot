"""AaaWardrobe: parts put on a body by the names of their bones, and the skin under them left out."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

CHECK = "res://addons/aaa_character/wardrobe_check.gd"
MARK = "BUILD WARDROBE "


def _report(lines: list[str]) -> dict[str, Any]:
    report: dict[str, Any] = json.loads(next(line for line in lines if line.startswith(MARK))[len(MARK) :])
    return report


@pytest.mark.godot
@pytest.mark.render
def test_parts_follow_the_body(settings: Settings, tmp_path: Path) -> None:
    report = _report(Platform(settings).build(CHECK, [str(tmp_path)], rendered=True)["lines"])

    # The coat's own rig has other bones first, and is moved and turned inside its scene.
    assert report["wore"] and report["wore_hat"] and report["wore_boots"]
    assert report["coat_moved"] > 0.2, "the pose does bend it"
    assert report["coat_off_by"] < 1e-5, "it bends as on its own rig"
    assert report["pin_off_by"] < 1e-5, "and so does what hangs on one of its bones"
    assert report["bones"] == ["hips", "chest", "head", "root", "tail"], "bones that only the coat has are added"
    assert report["hat_moved"] > 0.2 and report["hat_off_by"] < 1e-5, "a part without bones follows one of the body's"

    # Per level of detail. One empty triangle is left where nothing is.
    assert report["triangles"][1] == report["triangles_wanted"]
    assert report["triangles"][1][0] < report["triangles"][0][0]
    assert report["both"][0] == [max(count, 1) for count in report["both"][1]], "two parts hide the skin of both"
    assert report["boots_only"][0] == report["boots_only"][1], "and one shows its skin again when it goes"
    assert report["bare"], "with nothing hidden, the body has its own mesh"
    assert report["kept_shape_and_material"]

    assert report["coat_back"], "a part comes back as it was"
    assert report["swapped"] and report["slots"] == ["hat", "boots"], "a slot holds one part"
    assert report["again"] and report["again_off_by"] < 1e-5
    assert report["moved_slot"] and report["moved_slot_off_by"] < 1e-5, "a part is in one slot at a time"
    assert report["freed"], "a part that the game freed leaves its slot and shows its skin"
    assert report["unhidden_part_leaves_skin"], "a part that hides nothing does not make the body's mesh anew"


@pytest.mark.godot
def test_what_does_not_fit_is_refused(settings: Settings) -> None:
    with pytest.raises(AaaError) as refused:
        Platform(settings).build(CHECK, ["refuse"])
    error = refused.value.to_dict()["error"]
    for complaint in (
        "a byte for each vertex",
        "the body has no bone wing",
        "has bones of its own",
        "follows the bone 'wing'",
        "invalid bone for bind 0",
        "attachment bone 'absent'",
    ):
        assert complaint in json.dumps(error)
    report = _report(Path(error["log"]).read_text(errors="replace").splitlines())
    assert report["refused"] == [False] * 6 and report["unchanged"]
    assert report["attachment_refused"] and report["unsupported_refused"] and report["occupied_kept"]
