"""Packaged exports: the template folder name, where the editor looks for templates, presets, and a real
export plus smoke when the templates are installed."""

from __future__ import annotations

import dataclasses
import sys
from pathlib import Path
from typing import Any

import pytest

from aaa_platform import export as exporting
from aaa_platform import process
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.export import (
    TARGETS,
    Exporter,
    left_out,
    names_file,
    preset_names,
    preset_text,
    template_version,
    templates_root,
)
from aaa_platform.godot import Godot
from aaa_platform.service import Platform


@pytest.mark.parametrize(
    ("line", "folder"),
    [
        ("4.7.2.stable.mono.custom_build.ed1daf0bf", "4.7.2.stable.mono"),
        ("4.7.2.stable.official.ed1daf0bf", "4.7.2.stable"),
        ("4.8.beta1.mono.official", "4.8.beta1.mono"),
        ("4.7.2.stable.mono", "4.7.2.stable.mono"),
    ],
)
def test_the_template_folder_is_the_editors_full_config_version(line: str, folder: str) -> None:
    assert template_version(line) == folder


def test_an_unreadable_version_is_refused() -> None:
    with pytest.raises(AaaError) as error:
        template_version("Godot Engine")
    assert error.value.code == "bad_version"


def test_a_self_contained_editor_reads_templates_beside_itself(tmp_path: Path) -> None:
    install = tmp_path / "godot-4.7.2"
    install.mkdir()
    editor = install / "godot.linuxbsd.editor.x86_64.mono"
    editor.touch()
    (install / "._sc_").touch()
    assert templates_root(editor) == install / "editor_data" / "export_templates"
    link = tmp_path / "godot"
    try:
        link.symlink_to(editor)  # install.sh points a stable name at the newest install
    except OSError:  # Windows makes symlinks only with Developer Mode or admin rights
        pytest.skip("this machine cannot make symlinks; the direct path passed")
    assert templates_root(link) == install / "editor_data" / "export_templates"


@pytest.mark.skipif(not sys.platform.startswith("linux"), reason="the per-user folder is Linux's here")
def test_a_normal_editor_reads_the_users_data_folder(tmp_path: Path) -> None:
    editor = tmp_path / "godot"
    editor.touch()
    assert templates_root(editor, {"XDG_DATA_HOME": str(tmp_path / "data")}) == (
        tmp_path / "data" / "godot" / "export_templates"
    )


@pytest.mark.skipif(sys.platform != "win32", reason="the per-user folder is Windows' here")
def test_a_normal_editor_on_windows_reads_appdata(tmp_path: Path) -> None:
    editor = tmp_path / "godot.exe"
    editor.touch()
    assert templates_root(editor, {"APPDATA": str(tmp_path / "roaming")}) == (
        tmp_path / "roaming" / "Godot" / "export_templates"
    )


def test_the_temporary_preset_names_its_platform_and_keeps_the_pck_beside_the_binary(tmp_path: Path) -> None:
    text = preset_text(TARGETS["linux"], tmp_path / "game.x86_64")
    assert preset_names(text) == ["Linux"]
    assert 'platform="Linux"' in text and "embed_pck=false" in text
    assert 'include_filter="*.hair, *.rig, *.json"' in text
    assert "bundle_identifier" in preset_text(TARGETS["macos"], tmp_path / "game.zip")
    assert preset_names(preset_text(TARGETS["windows"], tmp_path / "game.exe")) == ["Windows Desktop"]


class _FakeGodot:
    def __init__(self, version: str) -> None:
        self._version = version
        self.imported = False

    def version(self) -> str:
        return self._version

    def ensure_imported(self) -> bool:
        self.imported = True
        return False


def _fake_install(tmp_path: Path, settings: Settings, templates: list[str]) -> Settings:
    install = tmp_path / "engine"
    install.mkdir()
    editor = install / "godot"
    editor.touch()
    (install / "._sc_").touch()
    folder = install / "editor_data" / "export_templates" / "4.7.2.stable.mono"
    folder.mkdir(parents=True)
    for name in templates:
        (folder / name).touch()
    return dataclasses.replace(settings, godot=editor)


def test_missing_templates_fail_before_godot_runs(settings: Settings, tmp_path: Path) -> None:
    fake = _fake_install(tmp_path, settings, ["linux_release.x86_64"])
    exporter = Exporter(fake, _FakeGodot("4.7.2.stable.mono.custom_build.x"))  # type: ignore[arg-type]
    found = exporter.templates()
    assert found["targets"]["linux"] == {"release": True, "debug": False}
    assert found["targets"]["windows"] == {"release": False, "debug": False}
    with pytest.raises(AaaError) as error:
        exporter.export("linux", mode="debug")
    assert error.value.code == "no_templates"
    with pytest.raises(AaaError) as error:
        exporter.export("android")
    assert error.value.code == "bad_target"


def test_the_temporary_preset_is_removed_even_when_the_export_fails(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    fake = _fake_install(tmp_path, settings, ["linux_release.x86_64"])
    presets = fake.project / exporting.PRESETS_FILE
    assert not presets.exists(), "the reference project keeps no presets file in git"
    seen: dict[str, Any] = {}

    def failing_run(command: list[str], **_: Any) -> Any:
        seen["preset"] = presets.read_text(encoding="utf-8")
        seen["command"] = command
        raise AaaError("timeout", "stopped")

    monkeypatch.setattr(process, "run", failing_run)
    exporter = Exporter(fake, _FakeGodot("4.7.2.stable.mono"))  # type: ignore[arg-type]
    with pytest.raises(AaaError):
        exporter.export("linux")
    assert not presets.exists()
    assert preset_names(seen["preset"]) == ["Linux"]
    assert "--export-release" in seen["command"] and "Linux" in seen["command"]


def test_a_projects_own_presets_file_is_never_edited(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    fake = _fake_install(tmp_path, settings, ["linux_release.x86_64"])
    presets = fake.project / exporting.PRESETS_FILE
    original = '[preset.0]\nname="Steam Linux"\nplatform="Linux"\n'
    presets.write_text(original, encoding="utf-8")
    try:
        exporter = Exporter(fake, _FakeGodot("4.7.2.stable.mono"))  # type: ignore[arg-type]
        with pytest.raises(AaaError) as error:
            exporter.export("linux")
        assert error.value.code == "no_preset"
        assert error.value.details["presets"] == ["Steam Linux"]
        assert presets.read_text(encoding="utf-8") == original
    finally:
        presets.unlink()


@pytest.mark.godot
@pytest.mark.templates
@pytest.mark.parametrize(("mode", "kind"), [("release", "plain"), ("debug", "harness")])
def test_a_linux_export_runs(mode: str, kind: str) -> None:
    report = Platform().export("linux", mode)
    assert report["ok"], report
    assert {"game.x86_64", "game.pck"} <= set(report["files"])
    assert report["temporary_preset"] is True
    assert report["smoke"]["status"] == "pass" and report["smoke"]["kind"] == kind
    if kind == "harness":
        assert any(line.startswith("SMOKE OK") for line in report["smoke"]["lines"])


def _small_project(folder: Path, settings: Settings, script: str) -> Settings:
    """A project of its own, one scene with one script, exported with the installed editor and templates."""
    project = folder / "small"
    project.mkdir()
    (project / "project.godot").write_text(
        'config_version=5\n\n[application]\n\nconfig/name="small"\nrun/main_scene="res://main.tscn"\n', encoding="utf-8"
    )
    (project / "main.gd").write_text(script, encoding="utf-8")
    (project / "main.tscn").write_text(
        '[gd_scene format=3]\n\n[ext_resource type="Script" path="res://main.gd" id="1"]\n\n'
        '[node name="Main" type="Node"]\nscript = ExtResource("1")\n',
        encoding="utf-8",
    )
    return dataclasses.replace(settings, project=project)


@pytest.mark.godot
@pytest.mark.templates
def test_a_scene_that_lost_a_file_fails_every_export(settings: Settings, tmp_path: Path) -> None:
    # Godot reuses the scenes converted for the last export, so the second export of a broken scene came back good.
    small = _small_project(tmp_path, settings, "extends Node\n")
    (small.project / "level.tscn").write_text(
        '[gd_scene format=3]\n\n[ext_resource type="Script" path="res://gone.gd" id="1"]\n\n'
        '[node name="Level" type="Node"]\n',
        encoding="utf-8",
    )
    for _ in range(2):
        with pytest.raises(AaaError) as error:
            Exporter(small, Godot(small)).export("linux", smoke_seconds=None)
        assert error.value.code == "export_failed"
        assert any("gone.gd" in line for line in error.value.details["errors"])


@pytest.mark.parametrize(
    ("text", "file", "named"),
    [
        ("res://data/level.bin", "data/level.bin", True),
        ("res://data/level.bin", "old/data/level.bin", False),
        ("level.bin", "data/level.bin", True),
        ("my_level.bin", "data/level.bin", False),
        ("res://data/%s.bin", "data/level.bin", True),
        ("*.hair", "head/beard.hair", True),
        (".hair", "head/beard.hair", True),
        ("user://level.bin", "data/level.bin", False),
        ("AaaHead: %s has no head.glb and head.rig", "head/head.rig", False),
        ("res://notes/%s.txt", "notes/intro.txt", True),
        ("%s.txt", "readme.txt", False),  # a report the game writes, not the readme
        ("%s", "data/level.bin", False),
    ],
)
def test_a_string_names_a_project_file(text: str, file: str, named: bool) -> None:
    assert names_file(text, file) is named


def test_only_exported_game_scripts_count_and_the_exclude_filter_is_deliberate(tmp_path: Path) -> None:
    for name, text in {
        "game.gd": '# reads "comment.bin"\nvar a := "res://used.bin"  # and "comment.bin"\n',
        "tool.gd": 'extends SceneTree\nvar a := "tool.bin"\n',
        "unpacked.gd": 'var a := "unpacked.bin"\n',
        **dict.fromkeys(("used.bin", "comment.bin", "tool.bin", "unpacked.bin"), "x"),
    }.items():
        (tmp_path / name).write_text(text, encoding="utf-8")
    log = "\x1b[1msavepack\x1b[22m | Storing File: res://game.gd.remap\x1b[39m\nStoring File: res://tool.gd\n"
    assert left_out(tmp_path, log) == [{"file": "used.bin", "named_in": "game.gd"}]
    assert left_out(tmp_path, log + "Storing File: res://used.bin\n") == []
    assert left_out(tmp_path, log, "docs/*, *.bin") == []


@pytest.mark.godot
@pytest.mark.templates
def test_an_export_without_a_file_the_game_reads_is_not_ok(settings: Settings, tmp_path: Path) -> None:
    # Godot packs only what it has a loader for. The game found 0 bytes, and the export and its smoke were ok.
    script = (
        "extends Node\n\n\nfunc _ready() -> void:\n"
        '\tprint("READ ", FileAccess.get_file_as_bytes("res://level.{}").size())\n'
    )
    small = _small_project(tmp_path, settings, script.format("bin"))
    (small.project / "level.bin").write_bytes(b"level")
    report = Exporter(small, Godot(small)).export("linux", smoke_seconds=0.1)
    assert "READ 0" in Path(report["smoke"]["log"]).read_text(encoding="utf-8")
    assert report["ok"] is False
    assert report["left_out"] == [{"file": "level.bin", "named_in": "main.gd"}]

    (small.project / "level.bin").rename(small.project / "level.json")  # a kind Godot packs
    (small.project / "main.gd").write_text(script.format("json"), encoding="utf-8")
    (small.project / "level.json").write_text("[1]", encoding="utf-8")
    report = Exporter(small, Godot(small)).export("linux", smoke_seconds=0.1)
    assert "READ 3" in Path(report["smoke"]["log"]).read_text(encoding="utf-8")
    assert report["ok"] is True and "left_out" not in report


def test_a_preset_for_another_platform_is_refused(settings: Settings, tmp_path: Path) -> None:
    # Godot exports for the preset's platform: a Linux binary came back as a good "windows" export.
    fake = _fake_install(tmp_path, settings, ["windows_release_x86_64.exe"])
    presets = fake.project / exporting.PRESETS_FILE
    own = '[preset.0]\n\nname="{}"\nplatform="{}"\n\n[preset.0.options]\n\nx=1\n'
    presets.write_text(
        own.format("Steam Deck", "Linux") + own.replace("preset.0", "preset.1").format("Steam", "Windows Desktop"),
        encoding="utf-8",
    )
    try:
        with pytest.raises(AaaError) as error:
            Exporter(fake, _FakeGodot("4.7.2.stable.mono")).export("windows", preset="Steam Deck")  # type: ignore[arg-type]
        assert error.value.code == "wrong_preset" and error.value.details["platform"] == "Linux"
        assert exporting.preset_platform(presets.read_text(encoding="utf-8"), "Steam") == "Windows Desktop"
    finally:
        presets.unlink()


def test_a_stale_temporary_preset_from_a_killed_export_is_replaced(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    fake = _fake_install(tmp_path, settings, ["linux_release.x86_64"])
    presets = fake.project / exporting.PRESETS_FILE
    presets.write_text(
        preset_text(TARGETS["windows"], tmp_path / "old.exe"), encoding="utf-8"
    )  # as a killed export leaves it
    seen: dict[str, Any] = {}

    def failing_run(command: list[str], **_: Any) -> Any:
        seen["preset"] = presets.read_text(encoding="utf-8")
        raise AaaError("timeout", "stopped")

    monkeypatch.setattr(process, "run", failing_run)
    try:
        with pytest.raises(AaaError) as error:
            Exporter(fake, _FakeGodot("4.7.2.stable.mono")).export("linux")  # type: ignore[arg-type]
        assert error.value.code == "timeout", "the stale file must not be taken for the project's own presets"
        assert preset_names(seen["preset"]) == ["Linux"]
        assert not presets.exists()
    finally:
        presets.unlink(missing_ok=True)
