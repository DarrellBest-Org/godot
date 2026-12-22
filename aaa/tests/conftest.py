"""Shared fixtures. Tests marked godot/render/blender skip themselves when that tool is not installed."""

from __future__ import annotations

import os
import shutil
from pathlib import Path

import pytest

from aaa_platform.config import Settings

ROOT = Path(__file__).resolve().parents[1]
RUBBLE_SCALE_IN_TESTS = "0.1"


@pytest.fixture(autouse=True)
def _scoped_to_tmp(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Every test works on the reference project with its artifacts in its own temporary directory, which is
    therefore inside the tools' scope. Scope variables from the caller's shell are cleared."""
    monkeypatch.setenv("AAA_ROOT", str(ROOT))
    monkeypatch.setenv("AAA_ARTIFACTS", str(tmp_path))
    # Most tests run on the real aaa/game, whose LFS files may be pointers in a clone without them: the early check
    # has its own test, which clears this.
    monkeypatch.setenv("AAA_ALLOW_LFS_POINTERS", "1")
    for variable in ("AAA_PROJECT", "AAA_ALLOW_PATHS", "AAA_WRITE_PATHS", "AAA_SCRIPT_DIRS", "AAA_ALLOW_ANY_SCRIPT"):
        monkeypatch.delenv(variable, raising=False)
    # Drawing the pool's full rubble piles on a software renderer cost about 100 s across the render-heavy tests
    # (measured 2026-12-20). A tenth of the fragments keeps the piles in every picture; the rubble test itself
    # asks for its own counts at full scale.
    monkeypatch.setenv("AAA_RUBBLE_SCALE", RUBBLE_SCALE_IN_TESTS)
    from aaa_platform import mcp_server

    monkeypatch.setattr(mcp_server, "_platform", None)


@pytest.fixture
def settings() -> Settings:
    """Settings for the reference project (artifacts in the test's temporary directory)."""
    return Settings.load()


def _linux_templates(probe: Settings) -> bool:
    if probe.godot is None:
        return False
    from aaa_platform.export import Exporter
    from aaa_platform.godot import Godot

    try:
        found = Exporter(probe, Godot(probe)).templates()
    except Exception:  # a broken install only means the export test cannot run
        return False
    return bool(found["targets"]["linux"]["release"] and found["targets"]["linux"]["debug"])


def pytest_collection_modifyitems(config: pytest.Config, items: list[pytest.Item]) -> None:
    probe = Settings.load()
    missing = {
        "godot": probe.godot is None,
        "blender": probe.blender is None,
        "render": probe.godot is None
        or (probe.display == "xvfb" and shutil.which("xvfb-run") is None)
        or os.environ.get("AAA_SKIP_RENDER") == "1",
        "templates": not _linux_templates(probe),
    }
    for item in items:
        for marker, absent in missing.items():
            if absent and marker in item.keywords:
                item.add_marker(pytest.mark.skip(reason=f"needs {marker} (see docs/SETUP.md)"))
