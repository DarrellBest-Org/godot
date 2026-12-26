"""Runs that must not pass: a crash after the verdict, errors printed before the harness listens."""

from __future__ import annotations

import shutil
from pathlib import Path

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

GAME = Path(__file__).resolve().parents[1] / "game"
SCENE = '[gd_scene load_steps=2 format=3]\n[ext_resource type="Script" path="res://main.gd" id="1"]\n'
SCENE += '[node name="Main" type="Node3D"]\nscript = ExtResource("1")\n'


def small_game(folder: Path, autoload: str, main: str) -> Path:
    """A project with the harness, an autoload that starts before it, and a main scene with one script."""
    for addon in ("aaa_harness", "aaa_core", "aaa_render"):
        shutil.copytree(GAME / "addons" / addon, folder / "addons" / addon)
    (folder / "project.godot").write_text(
        'config_version=5\n[application]\nconfig/name="small"\nrun/main_scene="res://main.tscn"\n'
        '[autoload]\nFirst="*res://first.gd"\nHarness="*res://addons/aaa_harness/harness.gd"\n',
        encoding="utf-8",
    )
    (folder / "first.gd").write_text(autoload, encoding="utf-8")
    (folder / "main.gd").write_text(main, encoding="utf-8")
    (folder / "main.tscn").write_text(SCENE, encoding="utf-8")
    return folder


@pytest.mark.godot
@pytest.mark.parametrize(
    ("autoload", "main", "status", "reason"),
    [
        ("extends Node\n", "extends Node3D\n", "pass", ""),
        (
            "extends Node\n",
            # not OS.kill: on Windows that ends the game with exit code 0
            'extends Node3D\nfunc _exit_tree() -> void:\n\tOS.crash("gone")\n',
            "fail",
            "exit code",
        ),
        (
            'extends Node\nfunc _init() -> void:\n\tpush_error("no save folder")\n',
            "extends Node3D\n",
            "fail",
            "no save folder",
        ),
    ],
)
def test_a_run_passes_only_if_it_also_started_and_ended_cleanly(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, autoload: str, main: str, status: str, reason: str
) -> None:
    monkeypatch.setenv("AAA_PROJECT", str(small_game(tmp_path / "small", autoload, main)))
    report = Platform(Settings.load()).playtest(shots=False, route=None, smoke_seconds=0.2, headless=True)
    assert report["steps"][0]["ok"], "the harness itself saw nothing wrong"
    assert report["status"] == status, report["lines"]
    assert reason in report.get("reason", "")
