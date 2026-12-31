"""A fresh clone has no `.godot/` import cache. The tools must import first instead of hanging, and a game
whose harness cannot load must fail fast instead of idling to the run timeout."""

from __future__ import annotations

import shutil
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

GAME = Path(__file__).resolve().parents[1] / "game"


@dataclass(frozen=True)
class FirstRun:
    project: Path
    needed_import: bool
    report: dict[str, Any]


@pytest.fixture(scope="module")
def first_run(tmp_path_factory: pytest.TempPathFactory) -> FirstRun:
    """The game without its import cache, played once. One for the module: a first import takes about 13 minutes on
    4 cores."""
    folder = tmp_path_factory.mktemp("first")
    project = folder / "fresh"
    shutil.copytree(GAME, project, ignore=shutil.ignore_patterns(".godot"))
    with pytest.MonkeyPatch.context() as patch:
        patch.setenv("AAA_ROOT", str(GAME.parent))
        patch.setenv("AAA_PROJECT", str(project))
        patch.setenv("AAA_ARTIFACTS", str(folder))
        patch.setenv("AAA_ALLOW_LFS_POINTERS", "1")  # conftest.py's settings come after this fixture
        platform = Platform(Settings.load())
        needed = platform.godot.needs_import()
        report = platform.playtest(shots=False, route="", smoke_seconds=1, headless=True, timeout=600)
    return FirstRun(project, needed, report)


@pytest.fixture
def imported(first_run: FirstRun, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """A copy of the imported clone, for a test that changes it."""
    project = tmp_path / "fresh"
    shutil.copytree(first_run.project, project)
    monkeypatch.setenv("AAA_PROJECT", str(project))
    assert not Platform(Settings.load()).godot.needs_import()
    return project


@pytest.mark.godot
def test_a_fresh_clone_imports_then_runs(first_run: FirstRun, monkeypatch: pytest.MonkeyPatch) -> None:
    assert first_run.needed_import
    assert first_run.report["status"] == "pass", first_run.report["lines"]
    assert (first_run.project / ".godot" / "aaa_import.stamp").is_file()
    monkeypatch.setenv("AAA_PROJECT", str(first_run.project))
    assert not Platform(Settings.load()).godot.needs_import()


@pytest.mark.godot
def test_a_harness_that_cannot_load_fails_fast(imported: Path) -> None:
    platform = Platform(Settings.load())
    harness = imported / "addons" / "aaa_harness" / "harness.gd"
    harness.write_text(
        harness.read_text(encoding="utf-8") + "\nfunc broken(:\n", encoding="utf-8"
    )  # broken after the import: the game starts
    started = time.monotonic()
    with pytest.raises(AaaError) as error:
        platform.godot.playtest(route=None, smoke_seconds=1, headless=True, ready_timeout=30)
    assert error.value.code == "not_ready"
    assert time.monotonic() - started < 90  # the 30 s ready window, never the 900 s run timeout


def test_the_ready_window_shrinks_once_the_load_time_is_known(tmp_path: Path) -> None:
    from aaa_platform.godot import ReadyClock

    clock = ReadyClock(tmp_path / "ready_times.json")
    assert clock.timeout("headless", imported=False) == 240  # nothing known yet
    clock.record("headless", 2.0)
    assert clock.timeout("headless", imported=False) == 60  # 5 x 2 + 30 is below the floor
    clock.record("headless", 30.0)
    assert clock.timeout("headless", imported=False) == 180
    assert clock.timeout("headless", imported=True) == 240  # caches rebuild after an import
    assert clock.timeout("rendered", imported=False) == 240  # rendered runs are timed apart
    pool = ReadyClock.key(Path("/game"), None, "medium", headless=True)
    city = ReadyClock.key(Path("/cona"), "res://city.tscn", "medium", headless=True)
    clock.record(pool, 1.0)
    assert clock.timeout(pool, imported=False) == 60 and clock.timeout(city, imported=False) == 240
    for _ in range(5):
        clock.record("headless", 1.0)
    assert clock.timeout("headless", imported=False) == 60  # only the last five runs count
    # A frame may take longer than that only where little is known about the machine, or it is slow.
    assert clock.frame_timeout(240) == 600 and clock.frame_timeout(60) == 60


@pytest.mark.godot
def test_needs_import_sees_changed_sources_but_not_gdignored_ones(imported: Path) -> None:
    project = imported
    platform = Platform(Settings.load())
    ignored = project / "tools_data"
    ignored.mkdir()
    (ignored / ".gdignore").touch()
    time.sleep(0.05)
    (ignored / "notes.png").write_bytes(b"not imported by Godot")
    assert not platform.godot.needs_import()
    (project / "materials" / "new.png").write_bytes(b"imported by Godot")
    assert platform.godot.needs_import()
    # Compute shaders are imported too (RDShaderFile): an edited one ran stale until a manual import (2026-12-20).
    (project / "materials" / "new.png").unlink()  # not a real image: Godot's import would fail on it
    shader = project / "materials" / "edited.glsl"
    shader.write_text("#[compute]\n#version 450\nlayout(local_size_x = 1) in;\nvoid main() {}\n", encoding="utf-8")
    platform.import_assets()
    assert not platform.godot.needs_import()
    time.sleep(0.05)
    shader.write_text("#[compute]\n#version 450\nlayout(local_size_x = 2) in;\nvoid main() {}\n", encoding="utf-8")
    assert platform.godot.needs_import(), "an imported compute shader that changed is imported again"


@pytest.mark.godot
def test_changed_import_settings_are_imported_again(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """A pull that only changes an asset's .import (mipmaps, compression, LODs) left everyone on the old import."""
    project = tmp_path / "small"
    project.mkdir()
    (project / "project.godot").write_text("config_version=5\n", encoding="utf-8")
    Image.new("RGB", (16, 16), "red").save(project / "wall.png")
    monkeypatch.setenv("AAA_PROJECT", str(project))
    godot = Platform(Settings.load()).godot
    assert godot.ensure_imported()
    assert not godot.ensure_imported(), "the settings the import itself writes are not a change"
    imported = next((project / ".godot" / "imported").glob("wall.png-*.ctex"))
    without_mipmaps = imported.stat().st_size
    time.sleep(1.1)  # Godot compares whole seconds
    settings = project / "wall.png.import"
    text = settings.read_text(encoding="utf-8")
    assert "mipmaps/generate=false" in text
    settings.write_text(text.replace("mipmaps/generate=false", "mipmaps/generate=true"), encoding="utf-8")
    assert godot.ensure_imported()
    assert imported.stat().st_size > without_mipmaps
    assert not godot.ensure_imported()
