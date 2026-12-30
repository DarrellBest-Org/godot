"""Motion matching (G10): MotionDatabase and MotionMatcher of the fork's engine (aaa/4.7), on recorded walks, runs and
turns. A character walks courses headless; its feet, its path and the time of 50 characters are held against G10's
limits. The scripts and the data are copies of the engine's tests/checks/motion_matching and tests/data/motion_matching.
A stock Godot lacks the classes: the tests skip.
"""

from __future__ import annotations

import importlib.util
import re
import shutil
import subprocess
from pathlib import Path
from types import ModuleType

import pytest

from aaa_platform.config import Settings

pytestmark = pytest.mark.godot

TESTS = Path(__file__).parent
SCRIPTS = TESTS / "motion_matching"
DATA = TESTS / "data" / "motion_matching"
# G10's limits (aaa/docs/features/G10-animation.md), for a machine that does nothing else.
FRAME_LIMIT_MS, SEARCH_LIMIT_US = 10.0, 200
# Test machines are shared, so the test fails at twice the limits. It catches a regression; it doesn't show G10 is met.
SHARED_MACHINE = 2
PROBE = 'extends SceneTree\nfunc _init():\n\tprint("MOTION ", ClassDB.class_exists("MotionMatcher"))\n\tquit()\n'


def _measure() -> ModuleType:
    spec = importlib.util.spec_from_file_location("motion_measure", SCRIPTS / "measure.py")
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _godot(settings: Settings, project: Path, script: str, *arguments: str) -> str:
    command = [str(settings.godot), "--headless", "--fixed-fps", "60", "--path", str(project), "--script", script]
    run = subprocess.run([*command, "--", *arguments], capture_output=True, text=True, timeout=300, check=False)
    assert run.returncode == 0, f"{script} exited with {run.returncode}\n{run.stdout}\n{run.stderr}"
    assert "SCRIPT ERROR" not in run.stderr, run.stderr
    return run.stdout


@pytest.fixture
def project(settings: Settings, tmp_path: Path) -> Path:
    """The scripts and the data, laid out as in the engine's tests folder."""
    folder = tmp_path / "checks" / "motion_matching"
    shutil.copytree(SCRIPTS, folder)
    shutil.copytree(DATA, tmp_path / "data" / "motion_matching")
    (folder / "project.godot").write_text('config_version=5\n[application]\nconfig/name="motion matching"\n')
    (folder / "probe.gd").write_text(PROBE)
    probe = _godot(settings, folder, "probe.gd")
    if "MOTION false" in probe:
        pytest.skip("this engine has no MotionMatcher (build the fork's aaa/4.7)")
    assert "MOTION true" in probe, f"the probe gave no answer: {probe}"
    return folder


@pytest.mark.parametrize("course", ["fixed", "seed=1", "seed=2", "seed=3"])
def test_planted_feet_stay_and_the_path_is_foreseen(settings: Settings, project: Path, course: str) -> None:
    out = project / "run.json"
    _godot(settings, project, "course.gd", str(out), *([] if course == "fixed" else [course]))
    run = _measure().Run(out)
    slides, errors = run.slides(), run.path_errors()
    assert len(slides) > 30 and len(errors) > 100
    assert slides.max() <= 0.02, f"a planted foot slid {slides.max():.3f} m"
    assert errors.max() <= 0.10, f"the character was {errors.max():.3f} m from where it said it would be in 1 s"


def test_without_the_lock_feet_slide(settings: Settings, project: Path) -> None:
    """The measure sees slides: the same course without the lock misses the limit by far (45 cm measured)."""
    out = project / "run.json"
    _godot(settings, project, "course.gd", str(out), "foot_lock=0")
    assert _measure().Run(out).slides().max() > 0.10


def test_fifty_characters_fit_in_a_frame(settings: Settings, project: Path) -> None:
    """Only 94 s of motion; the engine's own C++ test times the search over 10 minutes of it."""
    output = _godot(settings, project, "bench.gd", "50")
    found = re.search(r"50 characters: ([\d.]+) ms a frame.* Search (\d+) us", output)
    assert found, output
    frame_ms, search_us = float(found[1]), int(found[2])
    print(f"50 characters {frame_ms} ms (G10: {FRAME_LIMIT_MS}), search {search_us} us (G10: {SEARCH_LIMIT_US})")
    assert frame_ms <= FRAME_LIMIT_MS * SHARED_MACHINE, output
    assert search_us <= SEARCH_LIMIT_US * SHARED_MACHINE, output
