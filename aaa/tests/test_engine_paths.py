"""aaa/engine/check_windows_paths.py: a Windows engine build too deep for MSVC fails before it starts."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / "engine" / "check_windows_paths.py"
SUFFIX = ".windows.template_release.x86_64.obj"
EDITOR_SUFFIX = ".windows.editor.x86_64.obj"


def _engine_with_object_path_of(tmp_path: Path, length: int, suffix: str = SUFFIX) -> Path:
    """An engine tree whose one source file gives an object path of exactly `length` characters."""
    engine = tmp_path / "engine"
    base = len(str(engine.resolve() / "bin" / "obj" / "core")) + 1 + len(suffix)
    stem = "a" * (length - base)
    (engine / "core").mkdir(parents=True)
    (engine / "core" / f"{stem}.cpp").write_text("int f() { return 0; }\n")
    (engine / "core" / "short.h").write_text("")  # headers make no objects
    return engine


def _check(engine: Path, limit: int) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPT), str(engine), "--limit", str(limit)], capture_output=True, text=True
    )


def test_a_checkout_whose_deepest_object_fits_passes(tmp_path: Path) -> None:
    engine = _engine_with_object_path_of(tmp_path, len(str(tmp_path)) + 120)
    result = _check(engine, len(str(tmp_path)) + 120)
    assert result.returncode == 0, result.stderr
    assert f"deepest object path is {len(str(tmp_path)) + 120} of" in result.stdout


def test_one_character_over_the_limit_fails_with_the_path_and_how_much_shallower(tmp_path: Path) -> None:
    limit = len(str(tmp_path)) + 120
    engine = _engine_with_object_path_of(tmp_path, limit + 1)
    result = _check(engine, limit)
    assert result.returncode == 1
    assert f"({limit + 1} characters, the limit is {limit})" in result.stderr
    assert "at least 1 characters shallower" in result.stderr
    assert SUFFIX in result.stderr
    assert "C1083" in result.stderr


def test_the_default_limit_is_msvcs_259(tmp_path: Path) -> None:
    """Measured on MSVC 14.5: an object path of 260 characters fails with C1083, 255 compiles."""
    if len(str(tmp_path.resolve())) + 80 > 259:
        pytest.skip("the temporary directory is too deep to hold a 259-character case")
    engine = _engine_with_object_path_of(tmp_path, 259)
    assert _check(engine, 259).returncode == 0
    deeper = _engine_with_object_path_of(tmp_path / "x", 260)
    result = subprocess.run([sys.executable, str(SCRIPT), str(deeper)], capture_output=True, text=True)
    assert result.returncode == 1
    assert "(260 characters, the limit is 259)" in result.stderr


def test_build_and_git_folders_are_not_scanned(tmp_path: Path) -> None:
    engine = tmp_path / "engine"
    for skipped in ("bin", ".git"):
        (engine / skipped / ("d" * 150)).mkdir(parents=True)
        (engine / skipped / ("d" * 150) / "deep.cpp").write_text("")
    (engine / "main.cpp").write_text("")
    result = _check(engine, len(str(engine.resolve())) + 100)
    assert result.returncode == 0, result.stderr


def test_editor_only_checks_the_shorter_editor_suffix(tmp_path: Path) -> None:
    engine = _engine_with_object_path_of(tmp_path, 259, EDITOR_SUFFIX)
    result = subprocess.run([sys.executable, str(SCRIPT), str(engine), "--editor-only"], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    assert "259 of 259" in result.stdout
    full = _check(engine, 259)
    assert full.returncode == 1 and SUFFIX in full.stderr
    longer = _engine_with_object_path_of(tmp_path / "x", 260, EDITOR_SUFFIX)
    result = subprocess.run([sys.executable, str(SCRIPT), str(longer), "--editor-only"], capture_output=True, text=True)
    assert result.returncode == 1 and EDITOR_SUFFIX in result.stderr
    assert "(260 characters, the limit is 259)" in result.stderr


@pytest.mark.parametrize("linked", [True, False], ids=["linked-worktree", "nested-clone"])
def test_only_the_selected_checkout_counts(tmp_path: Path, linked: bool) -> None:
    engine = tmp_path / "engine"
    nested = engine / ".claude" / "worktrees" / "other"
    nested.mkdir(parents=True)
    (engine / ".git").mkdir()
    if linked:
        (nested / ".git").write_text("gitdir: ../../../.git/worktrees/other\n")
    else:
        (nested / ".git").mkdir()
    (engine / "main.cpp").touch()
    (nested / "a_much_longer_source_name.cpp").touch()
    limit = len(str(engine.resolve() / "bin" / "obj" / "main")) + len(SUFFIX)
    result = _check(engine, limit)
    assert result.returncode == 0, result.stderr
    assert f"deepest object path is {limit} of" in result.stdout
    # The same worktree must still be scanned when it is itself the build root.
    assert _check(nested, limit).returncode == 1
