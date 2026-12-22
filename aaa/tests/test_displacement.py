"""Parallax occlusion mapping (addons/aaa_render/shaders/pom.gdshaderinc) against the truth: a grid of about 2 million
triangles displaced by the same height function, from the same cameras under the same sun. pom_check.gd draws the frames
and says what is in them. Set AAA_DISPLACEMENT_OUT to keep the frames and the side by sides."""

from __future__ import annotations

import itertools
import json
import os
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image
from skimage.metrics import structural_similarity

from aaa_platform.config import Settings
from aaa_platform.service import Platform

VIEWS = ("head_on", "slant", "grazing", "tilted")
STEPS = (2, 4, 8, 16, 32, 64, 128)
DRIFT_FRAMES = 10


@pytest.fixture(scope="module")
def drawn(tmp_path_factory: pytest.TempPathFactory) -> tuple[dict[str, np.ndarray], dict[str, Any]]:
    """Every frame of pom_check.gd (one Godot run for the whole module), by name."""
    out = Path(os.environ.get("AAA_DISPLACEMENT_OUT") or tmp_path_factory.mktemp("displacement"))
    lines = Platform(Settings.load()).build("res://addons/aaa_render/pom_check.gd", [str(out)], rendered=True)["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD POM "))[len("BUILD POM ") :])
    frames = {
        Path(name).stem: np.asarray(Image.open(out / name).convert("RGB"), np.float64) for name in report["files"]
    }
    for view in VIEWS:
        row = [frames[f"{view}_{mode}"] for mode in ("truth", "normal", "pom")]
        Image.fromarray(np.concatenate(row, axis=1).astype(np.uint8)).save(out / f"side_by_side_{view}.png")
    return frames, report


def _error(a: np.ndarray, b: np.ndarray) -> float:
    """Mean absolute difference, 8-bit steps."""
    return float(np.abs(a - b).mean())


def _ssim(a: np.ndarray, b: np.ndarray) -> float:
    return float(structural_similarity(a.mean(axis=2), b.mean(axis=2), data_range=255.0))


def _red(frame: np.ndarray) -> np.ndarray:
    return (frame[..., 0] > 40.0) & (frame[..., 0] > 4.0 * frame[..., 1])


@pytest.mark.godot
@pytest.mark.render
def test_nearer_the_displaced_mesh_than_normal_mapping(drawn: tuple[dict[str, np.ndarray], dict[str, Any]]) -> None:
    frames, _ = drawn
    table: dict[str, dict[str, float]] = {}
    for view in VIEWS:
        truth = frames[f"{view}_truth"]
        assert truth.std() > 10.0, "the truth is an empty frame"
        table[view] = {
            f"{score}_{mode}": round(measure(frames[f"{view}_{mode}"], truth), 3)
            for mode in ("normal", "pom")
            for score, measure in (("error", _error), ("ssim", _ssim))
        }
    table["grazing"]["error_nofade"] = round(_error(frames["grazing_nofade"], frames["grazing_truth"]), 3)
    print(json.dumps(table))
    for view, scores in table.items():
        assert scores["error_pom"] <= 0.5 * scores["error_normal"], (view, scores)
        assert scores["ssim_pom"] > scores["ssim_normal"], (view, scores)


@pytest.mark.godot
@pytest.mark.render
def test_the_lighting_is_godots_own(drawn: tuple[dict[str, np.ndarray], dict[str, Any]]) -> None:
    """light() had to be written out to add the self-shadow; with the relief off it must equal the built-in one."""
    frames, _ = drawn
    assert _error(frames["slant_plain"], frames["slant_builtin"]) <= 0.5


@pytest.mark.godot
@pytest.mark.render
def test_props_meet_the_relief(drawn: tuple[dict[str, np.ndarray], dict[str, Any]]) -> None:
    """The box is sunk 30 mm: the written DEPTH decides how much of its foot shows in the joints."""
    frames, _ = drawn
    wrong: dict[str, dict[str, int]] = {}
    for view in ("slant", "grazing"):
        truth = _red(frames[f"{view}_truth"])
        wrong[view] = {
            mode: int(np.count_nonzero(truth != _red(frames[f"{view}_{mode}"]))) for mode in ("normal", "pom")
        }
        wrong[view]["box"] = int(np.count_nonzero(truth))
    print(json.dumps(wrong))
    for view, count in wrong.items():
        assert count["box"] > 1000
        assert count["pom"] <= 0.35 * count["normal"], (view, count)


@pytest.mark.godot
@pytest.mark.render
def test_parallax_of_a_known_depth(drawn: tuple[dict[str, np.ndarray], dict[str, Any]]) -> None:
    """A glowing dot 40 mm below the mesh: where it appears, and how far it moves against the mesh between two camera
    places 0.3 m apart, is plain projection."""
    frames, report = drawn

    def dot(frame: np.ndarray) -> np.ndarray:
        rows, columns = np.nonzero(frame[..., 1] > frame[..., 0] + 60.0)
        assert rows.size > 100
        return np.array([columns.mean() + 0.5, rows.mean() + 0.5])

    found: dict[str, list[float]] = {}
    for mode in ("truth", "normal", "pom"):
        places = {place: dot(frames[f"pit_{mode}_{place}"]) for place in "ab"}
        shift = [places[place] - np.array(report["pit"][place]["top"]) for place in "ab"]
        found[mode] = [round(float(v), 2) for v in shift[1] - shift[0]]
        if mode == "pom":
            for place in "ab":
                assert np.abs(places[place] - np.array(report["pit"][place]["bottom"])).max() <= 1.0
    expected = [
        report["pit"]["b"]["bottom"][i]
        - report["pit"]["b"]["top"][i]
        - report["pit"]["a"]["bottom"][i]
        + report["pit"]["a"]["top"][i]
        for i in range(2)
    ]
    print(json.dumps({"parallax_px": found, "expected_px": expected}))
    assert abs(expected[0]) > 10.0
    assert abs(found["pom"][0] - expected[0]) <= 1.0
    assert abs(found["normal"][0]) <= 1.0


@pytest.mark.godot
@pytest.mark.render
def test_a_groove_shades_itself(drawn: tuple[dict[str, np.ndarray], dict[str, Any]]) -> None:
    """The sun stands at 45 degrees on the picture's lower side, so the 40 mm wall there shades 40 mm of the floor."""
    frames, report = drawn
    trench = report["trench"]
    wall = report["size"][1] / 2 + trench["half_width_m"] * trench["pixels_per_m"]  # the row of the sunward wall
    expected = trench["shadow_m"] * trench["pixels_per_m"]

    def shadow(mode: str) -> tuple[float, float]:
        """Width of the shaded strip in pixels and its brightness over the lit floor's."""
        rows = frames[f"trench_{mode}"][:, 200:312].mean(axis=(1, 2))
        lit = rows[int(wall - 1.8 * expected) : int(wall - 1.3 * expected)].mean()
        dark = rows[int(wall - 0.6 * expected) : int(wall - 0.2 * expected)].mean()
        strip = rows[int(wall - 1.8 * expected) : int(wall - 0.1 * expected)]
        width = float(np.count_nonzero(strip < 0.5 * (lit + dark)) + 0.1 * expected) if dark < 0.9 * lit else 0.0
        return width, float(dark / lit)

    found = {mode: [round(v, 3) for v in shadow(mode)] for mode in ("truth", "normal", "unshadowed", "pom")}
    print(json.dumps({"groove_shadow_px_and_ratio": found, "expected_px": expected}))
    assert found["normal"][1] > 0.95 and found["unshadowed"][1] > 0.95
    assert found["pom"][1] < 0.75
    assert abs(found["pom"][1] - found["truth"][1]) <= 0.05
    assert abs(found["pom"][0] - expected) <= 0.1 * expected


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.parametrize("height", ["", "low_", "fading_"])
def test_no_swimming_in_a_slow_drift(height: str, drawn: tuple[dict[str, np.ndarray], dict[str, Any]]) -> None:
    """Frame to frame, the marched relief may change no more than the real one does under the same camera, and its
    difference from the real one must stay the same (relief that swims drifts against it). At 25, 7 and 3 degrees above
    the floor; the grazing fade works between 1 and 4."""
    frames, _ = drawn
    moves: dict[str, dict[str, float]] = {}
    for mode in ("truth", "normal", "pom", "nofade"):
        run = [frames[f"drift_{height}{mode}_{i}"] for i in range(DRIFT_FRAMES)]
        real = [frames[f"drift_{height}truth_{i}"] for i in range(DRIFT_FRAMES)]
        pairs = list(itertools.pairwise(run))
        errors = [_error(a, b) for a, b in zip(run, real, strict=True)]
        moves[mode] = {
            "tstab": round(float(np.mean([_ssim(a, b) for a, b in pairs])), 4),
            "change": round(float(np.mean([_error(a, b) for a, b in pairs])), 3),
            "worst_change": round(float(np.max([_error(a, b) for a, b in pairs])), 3),
            "error": round(float(np.mean(errors)), 3),
            "error_spread": round(float(np.ptp(errors)), 3),
        }
    print(json.dumps({f"drift_{height}": moves}))
    assert moves["pom"]["change"] <= 1.1 * moves["truth"]["change"]
    assert moves["pom"]["tstab"] >= moves["truth"]["tstab"] - 0.02
    if height != "fading_":  # there the relief itself comes and goes with the angle
        assert moves["pom"]["error_spread"] <= 0.15 * moves["pom"]["error"] + 0.1


@pytest.mark.godot
@pytest.mark.render
def test_more_steps_less_error(drawn: tuple[dict[str, np.ndarray], dict[str, Any]]) -> None:
    frames, _ = drawn
    truth = frames["grazing_truth"]
    curve = {n: round(_error(frames[f"grazing_steps_{n}"], truth), 3) for n in STEPS}
    print(json.dumps({"steps_error": curve, "normal": round(_error(frames["grazing_normal"], truth), 3)}))
    for fewer, more in itertools.pairwise(STEPS):
        assert curve[more] <= curve[fewer] + 0.1, curve
    assert curve[32] <= 0.6 * curve[2]
