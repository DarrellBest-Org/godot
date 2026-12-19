"""Shared fixtures. Tests marked godot/render/blender skip themselves when that tool is not installed."""

from __future__ import annotations

import os
import shutil
from pathlib import Path

import pytest

from aaa_platform.config import Settings

ROOT = Path(__file__).resolve().parents[1]


@pytest.fixture(autouse=True)
def _scoped_to_tmp(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Every test works on the reference project with its artifacts in its own temporary directory, which is
    therefore inside the tools' scope. Scope variables from the caller's shell are cleared."""
    monkeypatch.setenv("AAA_ROOT", str(ROOT))
    monkeypatch.setenv("AAA_ARTIFACTS", str(tmp_path))
    for variable in ("AAA_PROJECT", "AAA_ALLOW_PATHS", "AAA_WRITE_PATHS", "AAA_SCRIPT_DIRS", "AAA_ALLOW_ANY_SCRIPT"):
        monkeypatch.delenv(variable, raising=False)
    from aaa_platform import mcp_server

    monkeypatch.setattr(mcp_server, "_platform", None)


@pytest.fixture
def settings() -> Settings:
    """Settings for the reference project (artifacts in the test's temporary directory)."""
    return Settings.load()


def pytest_collection_modifyitems(config: pytest.Config, items: list[pytest.Item]) -> None:
    probe = Settings.load()
    missing = {
        "godot": probe.godot is None,
        "blender": probe.blender is None,
        "render": probe.godot is None
        or (probe.display == "xvfb" and shutil.which("xvfb-run") is None)
        or os.environ.get("AAA_SKIP_RENDER") == "1",
    }
    for item in items:
        for marker, absent in missing.items():
            if absent and marker in item.keywords:
                item.add_marker(pytest.mark.skip(reason=f"needs {marker} (see docs/SETUP.md)"))
