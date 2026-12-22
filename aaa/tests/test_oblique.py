"""Oblique near plane (T8, R6): AaaPlanarReflection's mirror camera clips at the mirror's plane, so geometry between
the mirror camera and the mirror (a basin slab, a deck's underside) no longer hides the reflection. Measured on
oblique_check.gd's frames against stock Godot's layer method. Needs the fork's engine (aaa/4.7); on a stock Godot the
feature is absent and the test skips."""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform


@pytest.mark.godot
@pytest.mark.render
def test_mirror_clips_at_its_plane(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build("res://addons/aaa_render/oblique_check.gd", [str(tmp_path)], rendered=True)[
        "lines"
    ]
    report = json.loads(next(line for line in lines if line.startswith("BUILD OBLIQUE "))[len("BUILD OBLIQUE ") :])
    if not report["engine_has_oblique"]:
        pytest.skip("this engine has no Camera3D oblique near plane (build the fork's aaa/4.7)")
    # Mean absolute error per 8-bit channel inside the mirror, against the layer-method reference. Unclipped, the red
    # slab and the deck's underside fill the mirror (38.8 measured); clipped it matches to a rounding error (0.15).
    assert report["broken_error"] > 20.0, report
    assert report["oblique_error"] < 1.0, report
