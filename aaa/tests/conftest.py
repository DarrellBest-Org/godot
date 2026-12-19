"""Shared fixtures. Tests marked godot/render/blender skip themselves when that tool is not installed."""

from __future__ import annotations

import os
import shutil
from pathlib import Path

import pytest

from aaa_platform.config import Settings

ROOT = Path(__file__).resolve().parents[1]


@pytest.fixture
def settings(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Settings:
    """Settings for the reference project, writing artifacts into a temporary directory."""
    monkeypatch.setenv("AAA_ROOT", str(ROOT))
    monkeypatch.setenv("AAA_ARTIFACTS", str(tmp_path / "artifacts"))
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
