"""The kit gate: the maintained Blender kits pass it, and each way an export can go wrong fails it.

The broken kits are plain Python scripts run by this Python with a stand-in ``bpy``, so they need no Blender."""

from __future__ import annotations

import json
import subprocess
import sys
from dataclasses import replace
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import cli, glb, kit_gate
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
QUICK = ["pool", "hall_shell", "hall_gallery", "hall_props"]  # seconds each; a rubble set takes up to three minutes

# Writes one triangle as ok.glb, then does what the test asks.
KIT = """
import argparse, pathlib
import numpy as np
from PIL import Image
from aaa_platform import glb

parser = argparse.ArgumentParser()
parser.add_argument("--out", type=pathlib.Path)
parser.add_argument("--seed", type=int)
options = parser.parse_args()
points = np.array([[0, 0, 0], [1, 0, 0], [0, 1, options.seed / 10]], float)
part = glb.Part(points, np.tile([0.0, 0.0, 1.0], (3, 1)), points[:, :2], np.array([[0, 1, 2]]))
picture = Image.new("RGB", (4, 4))
model = options.out / "ok.glb"
glb.write(model, "ok", [glb.Surface("plain", part, picture, picture)])
run = int(options.out.parent.name.removeprefix("run_"))
"""
NO_MODELS = '{"kits": [{"name": "none", "script": "a.py", "seed": 1, "models": 0}]}'
BROKEN = {
    "truncated": "model.write_bytes(model.read_bytes()[:-200])",
    "changing": "(options.out / 'note.txt').write_text(str(run))",
    "missing": "if run == 3: model.rename(options.out / 'other.glb')",
    "crashing": "raise RuntimeError('broken on purpose')",
    "extra": "(options.out / 'extra.glb').write_bytes(model.read_bytes())",
}


def _triangle(path: Path, points: Any = ((0, 0, 0), (1, 0, 0), (0, 1, 0)), triangles: Any = ((0, 1, 2),)) -> Path:
    corners = np.array(points, float)
    normals = np.tile([0.0, 0.0, 1.0], (len(corners), 1))
    part = glb.Part(corners, normals, corners[:, :2], np.array(triangles, int).reshape(-1, 3))
    picture = Image.new("RGB", (4, 4))
    glb.write(path, "ok", [glb.Surface("plain", part, picture, picture)])
    return path


@pytest.fixture
def manifest(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """A good kit and the broken ones, run by this Python instead of Blender."""
    folder = tmp_path / "kits"
    folder.mkdir()
    for name, line in {"good": "", **BROKEN}.items():
        (folder / f"{name}.py").write_text(KIT + line + "\n", encoding="utf-8")
    kits = [{"name": name, "script": f"{name}.py", "seed": 3, "models": 1} for name in ("good", *BROKEN)]
    (folder / "kits.json").write_text(json.dumps({"kits": kits}), encoding="utf-8")
    stand_in = tmp_path / "stand_in"
    stand_in.mkdir()
    (stand_in / "bpy.py").write_text("class app:\n    version_string = 'stand-in'\n", encoding="utf-8")
    monkeypatch.setenv("PYTHONPATH", str(stand_in))
    monkeypatch.setenv("AAA_BLENDER", sys.executable)
    monkeypatch.setenv("AAA_SCRIPT_DIRS", str(folder))
    return folder / "kits.json"


def test_the_manifest_lists_every_kit_script() -> None:
    kits = kit_gate.load_manifest(ROOT / "blender" / "kits.json")
    assert {kit.script for kit in kits} == kit_gate.kit_scripts(ROOT / "blender")
    assert len(kits) == 11


@pytest.mark.blender
@pytest.mark.godot
def test_the_quick_kits_pass_the_gate(settings: Settings) -> None:
    result = Platform(settings).kit_gate(only=QUICK, jobs=2)
    assert result["checks_passed"], result["issues"]
    assert result["validation"]["models_imported"] == 74
    # Seven kits short of G7's criteria, and it says so.
    acceptance = result["g7_acceptance"]
    assert not acceptance["met"] and len(acceptance["lacks"]) == 1
    assert acceptance["lacks"][0].startswith("kits not run: rubble_brick")
    assert [kit["name"] for kit in result["kits"]] == QUICK
    assert all(kit["repeatable"] and len(kit["seconds"]) == 3 for kit in result["kits"])
    assert result["validation"]["ran"] and result["validation"]["errors"] == 0
    assert json.loads(Path(result["report"]).read_text(encoding="utf-8")) == result


@pytest.mark.godot
@pytest.mark.parametrize(
    ("kit", "kinds"),
    [
        ("good", set()),
        ("truncated", {("bad_model", "ok.glb"), ("import_failed", "ok.glb")}),
        ("changing", {("not_repeatable", "note.txt")}),
        ("missing", {("not_repeatable", "ok.glb"), ("not_repeatable", "other.glb")}),
        ("crashing", {("export_failed", "")}),
        ("extra", {("model_count", "")}),
    ],
)
def test_the_gate_names_what_is_wrong(manifest: Path, kit: str, kinds: set[tuple[str, str]]) -> None:
    result = Platform(Settings.load()).kit_gate(str(manifest), only=[kit])
    assert {(issue["kind"], issue["file"]) for issue in result["issues"]} == kinds, result["issues"]
    assert result["checks_passed"] is not bool(kinds)
    assert {issue["kit"] for issue in result["issues"]} <= {kit}


@pytest.mark.godot
def test_one_broken_kit_fails_the_command_and_the_others_are_still_checked(
    manifest: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    code = cli.main(["kit", "gate", "--manifest", str(manifest), "--only", "good", "truncated", "--jobs", "2"])
    result = json.loads(capsys.readouterr().out)
    assert code == 1 and not result["checks_passed"]
    assert {issue["kit"] for issue in result["issues"]} == {"truncated"}
    assert result["kits"][0]["repeatable"]


def test_bad_requests_are_refused(manifest: Path, tmp_path: Path) -> None:
    platform = Platform(Settings.load())
    for call in ({"runs": 1}, {"jobs": 0}, {"only": ["nope"]}, {"out": str(manifest.parent.parent / "stand_in")}):
        with pytest.raises(AaaError) as error:
            platform.kit_gate(str(manifest), **call)
        assert error.value.code == "bad_argument", call
    for text in (
        "[]",
        '{"kits": []}',
        '{"kits": [{"name": "../up", "script": "a.py", "seed": 1, "models": 1}]}',
        NO_MODELS,
    ):
        bad = tmp_path / "bad.json"
        bad.write_text(text, encoding="utf-8")
        with pytest.raises(AaaError) as error:
            platform.kit_gate(str(bad))
        assert error.value.code == "bad_manifest", text


def test_a_model_godot_would_import_silently_is_found(tmp_path: Path) -> None:
    assert glb.problems(_triangle(tmp_path / "ok.glb")) == []
    nan = _triangle(tmp_path / "nan.glb", ((0, 0, 0), (1, 0, 0), (0, float("nan"), 0)))
    assert any("POSITION" in problem for problem in glb.problems(nan))
    empty = _triangle(tmp_path / "empty.glb", triangles=())
    assert any("without triangles" in problem for problem in glb.problems(empty))
    (tmp_path / "text.glb").write_bytes(b"not a model")
    assert glb.problems(tmp_path / "text.glb")


@pytest.mark.godot
def test_only_a_complete_run_meets_the_acceptance(manifest: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """A platform whose own manifest has two good kits: both, three times, is acceptance; anything less is not."""
    root = manifest.parents[1] / "platform"
    (root / "blender").mkdir(parents=True)
    script = (manifest.parent / "good.py").read_text(encoding="utf-8")
    for name in ("one", "two"):
        (root / "blender" / f"{name}_kit.py").write_text(script, encoding="utf-8")
    own = root / "blender" / "kits.json"
    kits = [{"name": name, "script": f"{name}_kit.py", "seed": 3, "models": 1} for name in ("one", "two")]
    own.write_text(json.dumps({"kits": kits}), encoding="utf-8")

    def commit() -> None:
        author = ["-c", "user.name=test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"]
        for command in (["init", "-q"], ["add", "blender"], [*author, "commit", "-q", "-m", "kits"]):
            subprocess.run(["git", "-C", str(root), *command], check=True)

    unsaved = "the blender folder is not as committed, or not in Git"
    platform = Platform(replace(Settings.load(), root=root, script_dirs=(root / "blender", manifest.parent)))

    def lacks(path: str | None = None, **options: Any) -> list[str]:
        result = platform.kit_gate(path, **options)
        assert result["checks_passed"], result["issues"]
        assert result["g7_acceptance"]["met"] is not bool(result["g7_acceptance"]["lacks"])
        return result["g7_acceptance"]["lacks"]

    assert lacks() == [unsaved]
    commit()
    assert lacks() == []
    assert lacks(runs=2) == ["one: 2 identical exports, not 3", "two: 2 identical exports, not 3"]
    assert lacks(only=["one"]) == ["kits not run: two"]
    assert lacks(str(manifest), only=["good"])[0] == "not the platform's own manifest"

    # The platform's manifest cut down to one kit, first as an edit and then committed.
    own.write_text(json.dumps({"kits": kits[:1]}), encoding="utf-8")
    assert lacks() == [unsaved, "scripts not in the manifest: two_kit.py"]
    commit()
    assert lacks() == ["scripts not in the manifest: two_kit.py"]

    own.write_text(json.dumps({"kits": kits}), encoding="utf-8")
    monkeypatch.setattr(kit_gate, "_imported", lambda project, model: False)
    result = platform.kit_gate()
    assert not result["checks_passed"] and {issue["kind"] for issue in result["issues"]} == {"import_failed"}
    assert "Godot imported and validated 0 of 2 models" in result["g7_acceptance"]["lacks"]
