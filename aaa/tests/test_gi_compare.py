"""aaa/engine/gi_compare: bounce light against Blender Cycles, region by region, with nothing scaled to match."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import math
import shutil
import subprocess
import sys
from pathlib import Path
from types import ModuleType
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import process
from aaa_platform.blender import Blender
from aaa_platform.config import Settings

FOLDER = Path(__file__).resolve().parents[1] / "engine" / "gi_compare"
SIZE = (160, 90)  # width, height
REGIONS = {
    "left": {"box": [0.05, 0.1, 0.3, 0.9], "shows": "one shade"},
    "right": {"box": [0.7, 0.1, 0.95, 0.9], "shows": "another"},
}
ROOM: dict[str, Any] = {"shapes": [], "sky": [0.5, 0.5, 0.5], "sun": None}


@pytest.fixture
def report(monkeypatch: pytest.MonkeyPatch) -> ModuleType:
    monkeypatch.syspath_prepend(str(FOLDER))  # it imports measure.py beside it, as `python3 report.py` does
    spec = importlib.util.spec_from_file_location("gi_report", FOLDER / "report.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _light() -> np.ndarray:
    light = np.full((SIZE[1], SIZE[0], 3), 0.2)
    light[:, SIZE[0] // 2 :] = 0.1
    return light


def _reference(
    tmp_path: Path, light: np.ndarray, noise: np.ndarray | None = None, direct: np.ndarray | None = None
) -> Path:
    folder = tmp_path / "cycles"
    folder.mkdir()
    empty = np.zeros_like(light)
    for name, values in (("reference", light), ("noise", noise), ("direct", direct)):
        np.save(folder / f"{name}.npy", (empty if values is None else values).astype(np.float32))
    digest = hashlib.sha256((folder / "reference.npy").read_bytes()).hexdigest()
    (folder / "reference.json").write_text(json.dumps({"room": ROOM, "size": list(SIZE), "sha256": digest}))
    return folder


def _picture(tmp_path: Path, light: np.ndarray, name: str = "probes", **changes: Any) -> Path:
    path = tmp_path / f"{name}.png"
    srgb = np.where(light <= 0.0031308, light * 12.92, 1.055 * np.maximum(light, 0.0031308) ** (1 / 2.4) - 0.055)
    Image.fromarray((srgb.clip(0, 1) * 255 + 0.5).astype(np.uint8)).save(path)
    run = {
        "room": ROOM,
        "size": list(SIZE),
        "method": name,
        "engine": {"hash": "abc", "string": "4.7.2"},
        "adapter": {"name": "llvmpipe", "type": 4},
        "settings": {},
        "perf": None,
    }
    path.with_suffix(".json").write_text(json.dumps({**run, **changes}))
    return path


def _measure(report: ModuleType, reference: Path, picture: Path) -> dict[str, Any]:
    result, _ = report.build(report.Reference(reference), [picture], REGIONS)
    method: dict[str, Any] = result["methods"][picture.stem]
    return method


def _verdicts(method: dict[str, Any]) -> tuple[str, str]:
    return method["stops"]["medium"]["verdict"], method["stops"]["high"]["verdict"]


def test_the_same_light_passes(report: ModuleType, tmp_path: Path) -> None:
    method = _measure(report, _reference(tmp_path, _light()), _picture(tmp_path, _light()))
    assert _verdicts(method) == ("pass", "pass")
    assert all(abs(region["stops"]) < 0.03 for region in method["regions"].values())


def test_a_picture_too_dark_everywhere_fails(report: ModuleType, tmp_path: Path) -> None:
    """Matching the brightness of the two first, as `aaa reference` does for its grid, would hide this."""
    method = _measure(report, _reference(tmp_path, _light()), _picture(tmp_path, _light() * 0.4))
    assert _verdicts(method) == ("fail", "fail")
    assert method["regions"]["left"]["stops"] == pytest.approx(math.log2(0.4), abs=0.03)


def test_one_wrong_region_is_named_and_judged_by_each_limit(report: ModuleType, tmp_path: Path) -> None:
    light = _light()
    light[:, SIZE[0] // 2 :] *= 2**0.7
    method = _measure(report, _reference(tmp_path, _light()), _picture(tmp_path, light))
    assert _verdicts(method) == ("pass", "fail")
    assert method["regions"]["right"]["stops"] == pytest.approx(0.7, abs=0.03)
    assert abs(method["regions"]["left"]["stops"]) < 0.03


def test_the_limit_is_applied_before_rounding(report: ModuleType) -> None:
    assert report.verdict({"a": {"stops": 0.5}}, 0.5) == "pass"
    assert report.verdict({"a": {"stops": -0.5004}}, 0.5) == "fail"


def test_a_sunlit_patch_does_not_count(report: ModuleType, tmp_path: Path) -> None:
    light, direct, wrong = _light(), np.zeros_like(_light()), _light()
    patch = (slice(30, 50), slice(15, 30))
    light[patch], direct[patch], wrong[patch] = 0.8, 0.6, 0.3
    method = _measure(report, _reference(tmp_path, light, direct=direct), _picture(tmp_path, wrong))
    assert _verdicts(method) == ("pass", "pass")
    assert method["regions"]["left"]["used"] < 0.9


def test_a_picture_that_clips_where_the_reference_does_not_still_counts(report: ModuleType, tmp_path: Path) -> None:
    method = _measure(report, _reference(tmp_path, _light()), _picture(tmp_path, np.ones_like(_light())))
    assert method["regions"]["left"]["used"] == 1.0
    assert _verdicts(method) == ("fail", "fail")


@pytest.mark.parametrize("fault", ["sunlit", "noisy"])
def test_a_region_nothing_can_be_said_about_never_passes(report: ModuleType, tmp_path: Path, fault: str) -> None:
    left = np.zeros_like(_light())
    left[:, : SIZE[0] // 2] = 0.1
    reference = _reference(tmp_path, _light(), **{"direct" if fault == "sunlit" else "noise": left})
    method = _measure(report, reference, _picture(tmp_path, _light()))
    assert _verdicts(method) == ("unavailable", "unavailable")
    assert method["regions"]["left"]["stops"] is None
    assert method["regions"]["left"]["reason"]


def test_noise_that_averages_out_still_shifts_stops(report: ModuleType, tmp_path: Path) -> None:
    """The mean of a logarithm is not the logarithm of a mean: speckle darkens a region in stops."""
    speckle = np.random.default_rng(1).choice([-0.15, 0.15], size=(SIZE[1], SIZE[0], 1)).repeat(3, axis=2)
    method = _measure(report, _reference(tmp_path, _light(), noise=speckle / 2), _picture(tmp_path, _light()))
    assert method["regions"]["left"]["reference_noise"] > 0.05


def test_another_room_or_a_changed_reference_is_refused(report: ModuleType, tmp_path: Path) -> None:
    reference = _reference(tmp_path, _light())
    with pytest.raises(SystemExit, match="differ in room"):
        _measure(report, reference, _picture(tmp_path, _light(), room={**ROOM, "sky": [1, 1, 1]}))
    np.save(reference / "reference.npy", (_light() * 2).astype(np.float32))
    with pytest.raises(SystemExit, match="not the one its receipt describes"):
        report.Reference(reference)


def _timed(ms: float, card: str, size: list[int], kind: int = 2, engine: str = "abc") -> dict[str, Any]:
    passes = [{"pass": f"viewport 0/{name}", "median": 1.0} for name in ("Render GI", "Final Gather", "Tonemap")]
    return {
        "adapter": {"name": card, "type": kind},
        "size": size,
        "engine": {"hash": engine},
        "perf": {"render_gpu_ms": {"median": ms}, "passes_gpu_ms": passes},
    }


CARD, FULL = "NVIDIA GeForce RTX 3080", [2560, 1440]


@pytest.mark.parametrize(
    ("card", "size", "kind", "verdict", "timed"),
    [
        (CARD, FULL, 2, "pass", True),
        (CARD, [960, 540], 2, "unavailable", True),
        ("NVIDIA GeForce RTX 3080 Ti", FULL, 2, "unavailable", True),
        ("llvmpipe (LLVM 20.1.2, 256 bits)", FULL, 4, "unavailable", False),
    ],
)
def test_only_the_reference_card_is_held_to_the_budget(
    report: ModuleType, card: str, size: list[int], kind: int, verdict: str, timed: bool
) -> None:
    result = report.gi_time(_timed(6.0, card, size, kind), _timed(3.5, card, size, kind))
    assert result["verdict"] == verdict
    assert ("gi_ms" in result) == timed  # another card's time is kept, a software renderer's is not
    if timed:
        assert result["gi_ms"] == 2.5
        assert [row["pass"] for row in result["passes"]] == ["viewport 0/Render GI", "viewport 0/Final Gather"]


def test_time_over_budget_fails_and_unmatched_time_is_unavailable(report: ModuleType) -> None:
    run = _timed(6.1, CARD, FULL)
    assert report.gi_time(run, _timed(3.5, CARD, FULL))["verdict"] == "fail"
    assert report.gi_time(run, _timed(3.5, CARD, FULL, engine="stock"))["verdict"] == "unavailable"
    assert report.gi_time(run, None)["verdict"] == "unavailable"


def test_the_command_writes_its_evidence_and_reports_a_miss_as_a_result(tmp_path: Path) -> None:
    dark = _picture(tmp_path, _light() * 0.4)
    command = [sys.executable, str(FOLDER / "report.py"), str(_reference(tmp_path, _light())), str(tmp_path / "out")]
    done = subprocess.run([*command, str(dark)], capture_output=True, text=True)
    assert done.returncode == 0, done.stderr
    assert "| medium, within 1 | fail |" in done.stdout
    assert {path.name for path in (tmp_path / "out").iterdir()} == {"report.json", "sheet.png", "crops.png"}


def _cycles(settings: Settings, tmp_path: Path, name: str, **room: Any) -> np.ndarray:
    """A grey floor seen from above, without gloss: its light can be worked out by hand."""
    floor = {"size": [20.0, 0.2, 20.0], "at": [0.0, -0.1, 0.0], "color": [0.5, 0.5, 0.5]}
    camera = {"position": [0.0, 2.0, 0.0], "fov": 60.0, "x": [1, 0, 0], "y": [0, 0, -1], "z": [0, 1, 0]}
    described = {"size": [32, 18], "room": {"shapes": [floor], "sun": None, "camera": camera, **room}}
    (tmp_path / f"{name}.json").write_text(json.dumps(described))
    script = FOLDER / "cycles_room.py"
    Blender(settings).run_script(script, [str(tmp_path / f"{name}.json"), str(tmp_path / name), "16", "--matte"])
    light: np.ndarray = np.load(tmp_path / name / "reference.npy")
    return light


@pytest.mark.blender
def test_cycles_gets_godots_units(settings: Settings, tmp_path: Path) -> None:
    """Godot lights a surface to albedo x energy x cosine, and sRGB colours are not linear light."""
    grey = ((0.5 + 0.055) / 1.055) ** 2.4
    toward = [0.0, math.cos(math.radians(30)), math.sin(math.radians(30))]
    sun = _cycles(settings, tmp_path, "sun", sky=[0.0, 0.0, 0.0], sun={"energy": 3.0, "toward": toward})
    assert sun.mean() == pytest.approx(grey * 3.0 * toward[1], rel=0.01)
    assert np.load(tmp_path / "sun" / "direct.npy").mean() == pytest.approx(sun.mean(), rel=0.01)
    sky = _cycles(settings, tmp_path, "sky", sky=[0.5, 0.5, 0.5])
    assert sky.mean() == pytest.approx(grey * grey, rel=0.01)
    assert not np.load(tmp_path / "sky" / "direct.npy").any()


@pytest.mark.godot
@pytest.mark.render
def test_stock_godot_draws_and_describes_the_room(settings: Settings, tmp_path: Path) -> None:
    """The room loads without our engine's classes, and asking stock Godot for them is an error, not a black picture."""
    project = tmp_path / "project"
    shutil.copytree(FOLDER, project)

    def draw(method: str) -> process.Completed:
        command = process.display_prefix(settings.display, (320, 180))
        command += [str(settings.godot), "--path", str(project), "--resolution", "320x180", "--audio-driver", "Dummy"]
        environment = {"GI_OUT": str(tmp_path / method), "GI_METHOD": method, "GI_FRAMES": "3"}
        return process.run([*command, "--rendering-driver", "vulkan"], timeout=300, env=environment)

    drawn = draw("none")
    assert drawn.returncode == 0, drawn.output
    run = json.loads((tmp_path / "none.json").read_text())
    assert len(run["room"]["shapes"]) == 44
    assert run["room"]["sun"]["energy"] == 3.0
    assert Image.open(tmp_path / "none.png").size == (320, 180)
    refused = draw("probes")
    assert refused.returncode == 1
    assert not (tmp_path / "probes.png").exists()
