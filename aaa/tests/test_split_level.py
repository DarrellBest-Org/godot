"""Two people edit one level at the same time and git merges it (T15).

The convention: every object is its own scene and holds its own transform, and the level only lists the objects. An edit
to an object then touches that object's file alone.
"""

from __future__ import annotations

import dataclasses
import json
import os
import shutil
import subprocess
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

import pytest

from aaa_platform import scene_diff
from aaa_platform.config import Settings
from aaa_platform.service import Platform

TESTS = Path(__file__).resolve().parent
FIXTURE = TESTS / "data" / "split_level"
ADDONS = TESTS.parent / "game" / "addons"
SCENE_TOOL_ADDONS = ("aaa_bridge", "aaa_core")  # what `aaa scene edit` runs inside the project

LEVEL = "level.tscn"
CRATE = "objects/crate.tscn"
LAMP = "objects/lamp.tscn"

Edit = tuple[str, dict[str, str]]  # a scene and one operation of `aaa scene edit` on it


def _git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    """Runs git without the machine's own settings, so a merge driver or hook there cannot change the result."""
    environment = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    environment |= {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1", "LC_ALL": "C"}
    identity = ["-c", "user.name=Test", "-c", "user.email=test@example.invalid"]
    result = subprocess.run(
        ["git", *identity, *args], cwd=repo, env=environment, capture_output=True, text=True, timeout=60
    )
    assert not check or result.returncode == 0, (args, result.stdout, result.stderr)
    return result


def _platform(project: Path) -> Platform:
    artifacts = project.parent / f"{project.name}_artifacts"
    return Platform(dataclasses.replace(Settings.load(), project=project, artifacts=artifacts))


def _set(node_property: str, value_text: str) -> dict[str, str]:
    return {"op": "set", "node": ".", "property": node_property, "value_text": value_text}


def _new_object(name: str, position: str) -> list[Edit]:
    """Adds an object the way the convention asks: its own scene with its own place, then one instance in the level."""
    scene = f"objects/{name.lower()}.tscn"
    instance = {"op": "instance_scene", "parent": ".", "scene": f"res://{scene}", "name": name}
    return [(scene, _set("position", position)), (LEVEL, instance)]


def _load_level(project: Path) -> dict[str, Any]:
    prefix = "BUILD SPLIT_LEVEL "
    lines = _platform(project).build("res://check_level.gd")["lines"]
    level: dict[str, Any] = json.loads(next(line for line in lines if line.startswith(prefix)).removeprefix(prefix))
    return level


@pytest.fixture
def shared(tmp_path: Path) -> Path:
    """The repository both people clone, with the level committed on main."""
    seed = tmp_path / "seed"
    shutil.copytree(FIXTURE, seed)
    for addon in SCENE_TOOL_ADDONS:
        shutil.copytree(ADDONS / addon, seed / "addons" / addon)
    _platform(seed).godot.ensure_imported()  # Godot writes its .uid files now, not as part of someone's edit
    _git(seed, "init", "-q", "-b", "main")
    _git(seed, "add", "-A")
    _git(seed, "commit", "-q", "-m", "Level")
    _git(tmp_path, "clone", "-q", "--bare", str(seed), "shared.git")
    return tmp_path / "shared.git"


def _edit_in_parallel(shared: Path, edits: dict[str, list[Edit]]) -> dict[str, list[str]]:
    """Each person clones main, edits scenes with the scene tool and pushes a branch, both at the same time.
    Returns the files each of them changed."""

    def work(person: str) -> list[str]:
        clone = shared.parent / person
        _git(shared.parent, "clone", "-q", str(shared), person)
        _git(clone, "switch", "-q", "-c", person)
        for scene, op in edits[person]:
            _platform(clone).edit_scene(f"res://{scene}", [op], create=True)
        _git(clone, "add", "-A")
        _git(clone, "commit", "-q", "-m", f"Edit by {person}")
        _git(clone, "push", "-q", "origin", person)
        return _git(clone, "diff", "--name-only", "main", person).stdout.split()

    with ThreadPoolExecutor(len(edits)) as pool:
        return dict(zip(edits, pool.map(work, edits), strict=True))


@pytest.mark.godot
def test_parallel_edits_to_two_objects_merge_without_conflicts(shared: Path) -> None:
    changed = _edit_in_parallel(
        shared,
        {
            "ana": [(CRATE, _set("position", "Vector3(5, 0.5, 4)"))],
            "ben": [(LAMP, _set("light_energy", "6.5"))],
        },
    )
    assert changed == {"ana": [CRATE], "ben": [LAMP]}, "an edit must stay inside its object's file"

    merged = shared.parent / "merged"
    _git(shared.parent, "clone", "-q", str(shared), "merged")
    before = _load_level(merged)
    for person in changed:
        _git(merged, "merge", "--no-ff", "-m", f"Merge {person}", f"origin/{person}")
    assert _git(merged, "ls-files", "--unmerged").stdout == ""
    assert _git(merged, "diff", "--name-only", "origin/main", "HEAD").stdout.split() == [CRATE, LAMP]

    after = _load_level(merged)
    assert before == {"objects": ["Floor", "Crate", "Lamp"], "crate_position": [2.0, 0.5, -3.0], "lamp_energy": 2.0}
    assert after == {**before, "crate_position": [5.0, 0.5, 4.0], "lamp_energy": 6.5}


@pytest.mark.godot
def test_parallel_edits_to_the_same_object_conflict_in_its_file_only(shared: Path, tmp_path: Path) -> None:
    _edit_in_parallel(
        shared,
        {
            "ana": [(LAMP, _set("light_energy", "6.5"))],
            "ben": [(LAMP, _set("light_energy", "0.5"))],
        },
    )
    merged = tmp_path / "merged"
    _git(tmp_path, "clone", "-q", str(shared), "merged")
    _git(merged, "merge", "--no-ff", "-m", "Merge ana", "origin/ana")
    second = _git(merged, "merge", "--no-ff", "-m", "Merge ben", "origin/ben", check=False)
    assert second.returncode == 1, second.stdout
    assert _git(merged, "diff", "--name-only", "--diff-filter=U").stdout.split() == [LAMP]

    # The three versions git kept, given to the scene merge, name what the two people disagree about.
    base, ours, theirs = (_git(merged, "show", f":{stage}:{LAMP}").stdout for stage in (1, 2, 3))
    report = scene_diff.merge_scenes(base, ours, theirs)
    assert report["ok"] is False and report["conflict_count"] == 1, report
    conflict = report["conflicts"][0]
    assert conflict["kind"] == "property_conflict" and conflict["property"] == "light_energy"
    assert (conflict["base"], conflict["ours"], conflict["theirs"]) == ("2.0", "6.5", "0.5")


@pytest.mark.godot
def test_objects_added_in_parallel_combine_with_the_scene_merge(shared: Path, tmp_path: Path) -> None:
    changed = _edit_in_parallel(
        shared,
        {"ana": _new_object("Chair", "Vector3(1, 0, 1)"), "ben": _new_object("Table", "Vector3(-1, 0, 1)")},
    )
    assert changed == {"ana": [LEVEL, "objects/chair.tscn"], "ben": [LEVEL, "objects/table.tscn"]}

    # Both add a line at the same place in the level, which git alone cannot order.
    merged = tmp_path / "merged"
    _git(tmp_path, "clone", "-q", str(shared), "merged")
    _git(merged, "merge", "--no-ff", "-m", "Merge ana", "origin/ana")
    second = _git(merged, "merge", "--no-ff", "-m", "Merge ben", "origin/ben", check=False)
    assert second.returncode == 1, second.stdout
    assert _git(merged, "diff", "--name-only", "--diff-filter=U").stdout.split() == [LEVEL]

    versions = [tmp_path / f"{name}.tscn" for name in ("base", "ours", "theirs")]
    for stage, version in enumerate(versions, start=1):
        version.write_text(_git(merged, "show", f":{stage}:{LEVEL}").stdout, encoding="utf-8")
    base, ours, theirs = map(str, versions)
    report = Platform().scene_merge(base, ours, theirs, out=str(merged / LEVEL))
    assert report["ok"] is True and report["conflict_count"] == 0, report
    _git(merged, "add", LEVEL)
    _git(merged, "commit", "-q", "--no-edit")

    level = _load_level(merged)
    assert level["objects"] == ["Floor", "Crate", "Lamp", "Chair", "Table"]
    assert level["crate_position"] == [2.0, 0.5, -3.0] and level["lamp_energy"] == 2.0
