"""The Poly Haven fetcher, offline: urlopen is replaced by a fake that serves a small API and files."""

from __future__ import annotations

import dataclasses
import hashlib
import io
import json
import os
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

import pytest

from aaa_platform import assets
from aaa_platform.assets import AssetLibrary, missing, read_manifest
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError

DL = "https://dl.polyhaven.org/file/ph-assets"
TEXTURE = b"fake jpg bytes"
GLTF = b'{"asset": {"version": "2.0"}}'
BUFFER = b"\x00\x01\x02"


def _md5(data: bytes) -> str:
    return hashlib.md5(data, usedforsecurity=False).hexdigest()


class FakeHaven:
    """Serves /info and /files for the ids it knows, and the bytes behind each download URL."""

    def __init__(self) -> None:
        self.blobs: dict[str, bytes] = {
            f"{DL}/brick_diff_1k.jpg": TEXTURE,
            f"{DL}/crate_1k.gltf": GLTF,
            f"{DL}/crate.bin": BUFFER,
        }
        self.files: dict[str, Any] = {
            "brick": {"Diffuse": {"1k": {"jpg": {"url": f"{DL}/brick_diff_1k.jpg", "md5": _md5(TEXTURE)}}}},
            "crate": {
                "gltf": {
                    "1k": {
                        "gltf": {
                            "url": f"{DL}/crate_1k.gltf",
                            "md5": _md5(GLTF),
                            "include": {"crate.bin": {"url": f"{DL}/crate.bin", "md5": _md5(BUFFER)}},
                        }
                    }
                }
            },
        }
        self.downloads: list[str] = []
        self.fail_download = False

    def urlopen(self, request: Any, timeout: float = 0) -> io.BytesIO:
        url = request.full_url
        if url.startswith(f"{assets.API}/info/"):
            name = url.rsplit("/", 1)[-1]
            return io.BytesIO(json.dumps({"name": name.title(), "authors": {"Someone": "All"}}).encode())
        if url.startswith(f"{assets.API}/files/"):
            return io.BytesIO(json.dumps(self.files[url.rsplit("/", 1)[-1]]).encode())
        if self.fail_download:
            raise urllib.error.URLError("connection reset")
        self.downloads.append(url)
        return io.BytesIO(self.blobs[url])


@pytest.fixture
def haven(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> FakeHaven:
    fake = FakeHaven()
    monkeypatch.setattr(urllib.request, "urlopen", fake.urlopen)
    monkeypatch.setenv("AAA_ASSET_CACHE", str(tmp_path / "cache"))
    return fake


def _project(tmp_path: Path, settings: Settings, entries: list[dict[str, Any]]) -> Settings:
    project = tmp_path / "project"
    project.mkdir()
    (project / "project.godot").write_text("config_version=5\n", encoding="utf-8")
    (project / assets.MANIFEST).write_text(json.dumps({"polyhaven": entries}), encoding="utf-8")
    return dataclasses.replace(settings, project=project)


BRICK = {"id": "brick", "maps": ["Diffuse"], "resolution": "1k"}
CRATE = {"id": "crate", "maps": ["gltf"], "resolution": "1k"}


def test_fetch_places_files_info_and_credits_then_uses_the_cache(
    haven: FakeHaven, tmp_path: Path, settings: Settings
) -> None:
    project_settings = _project(tmp_path, settings, [BRICK, CRATE])
    project = project_settings.project
    assert missing(project) == ["brick", "crate"]

    result = AssetLibrary(project_settings).fetch()
    assert result["downloaded"] == 3
    folder = project / assets.TARGET
    assert (folder / "brick" / "brick_diff_1k.jpg").read_bytes() == TEXTURE
    assert (folder / "crate" / "crate.bin").read_bytes() == BUFFER
    info = json.loads((folder / "crate" / "info.json").read_text(encoding="utf-8"))
    assert info["license"] == "CC0 1.0" and set(info["files"]) == {"crate_1k.gltf", "crate.bin"}
    assert "Someone (All)" in (folder / "CREDITS.md").read_text(encoding="utf-8")
    assert missing(project) == []

    # A second clone of the project fetches from the cache, not the network.
    (folder / "brick" / "brick_diff_1k.jpg").unlink()
    assert missing(project) == ["brick"]
    assert AssetLibrary(project_settings).fetch()["downloaded"] == 0
    assert len(haven.downloads) == 3


def test_a_manifest_that_asks_for_something_else_is_fetched_again(
    haven: FakeHaven, tmp_path: Path, settings: Settings
) -> None:
    project_settings = _project(tmp_path, settings, [BRICK])
    project = project_settings.project
    AssetLibrary(project_settings).fetch()
    for change in ({"maps": ["Diffuse", "nor_gl"]}, {"resolution": "2k"}, {"format": "png"}):
        (project / assets.MANIFEST).write_text(json.dumps({"polyhaven": [{**BRICK, **change}]}), encoding="utf-8")
        assert missing(project) == ["brick"], change
    # A folder fetched before resolution and format were recorded is not fetched again for lacking them.
    (project / assets.MANIFEST).write_text(json.dumps({"polyhaven": [BRICK]}), encoding="utf-8")
    record = project / assets.TARGET / "brick" / "info.json"
    info = json.loads(record.read_text(encoding="utf-8"))
    del info["resolution"], info["format"]
    record.write_text(json.dumps(info), encoding="utf-8")
    assert missing(project) == []


@pytest.mark.parametrize(
    "entry",
    [
        {"id": "../escape", "maps": ["Diffuse"]},
        {"id": "brick", "maps": []},
        {"id": "brick", "maps": ["Diffuse"], "resolution": "3k"},
        {"id": "brick", "maps": ["Diffuse"], "format": "gif"},
        {"maps": ["Diffuse"]},
    ],
)
def test_a_bad_manifest_entry_is_refused(tmp_path: Path, settings: Settings, entry: dict[str, Any]) -> None:
    project = _project(tmp_path, settings, [entry]).project
    with pytest.raises(AaaError) as error:
        read_manifest(project)
    assert error.value.code == "bad_manifest"


def test_an_unknown_resolution_on_the_server_is_not_found(haven: FakeHaven, tmp_path: Path, settings: Settings) -> None:
    project_settings = _project(tmp_path, settings, [{**BRICK, "resolution": "4k"}])
    with pytest.raises(AaaError) as error:
        AssetLibrary(project_settings).fetch()
    assert error.value.code == "not_found"


ON_WINDOWS = pytest.mark.skipif(os.name != "nt", reason="a drive name is a plain file name elsewhere")


# "/etc/passwd" is not absolute on Windows (no drive) and once landed on the drive root (2026-12-20).
@pytest.mark.parametrize(
    "include",
    [
        "../../outside.bin",
        "/etc/passwd",
        pytest.param("C:outside.bin", marks=ON_WINDOWS),
        pytest.param("C:/outside.bin", marks=ON_WINDOWS),
        pytest.param("..\\..\\outside.bin", marks=ON_WINDOWS),
        "texture.png:hidden",
    ],
)
def test_an_include_that_leaves_the_folder_is_refused(
    haven: FakeHaven, tmp_path: Path, settings: Settings, include: str
) -> None:
    spec = haven.files["crate"]["gltf"]["1k"]["gltf"]
    spec["include"] = {include: {"url": f"{DL}/crate.bin", "md5": _md5(BUFFER)}}
    with pytest.raises(AaaError) as error:
        AssetLibrary(_project(tmp_path, settings, [CRATE])).fetch()
    assert error.value.code == "bad_source"
    assert not (tmp_path / "outside.bin").exists()


def test_a_download_from_another_host_is_refused(haven: FakeHaven, tmp_path: Path, settings: Settings) -> None:
    haven.files["brick"]["Diffuse"]["1k"]["jpg"]["url"] = "https://evil.example/brick_diff_1k.jpg"
    with pytest.raises(AaaError) as error:
        AssetLibrary(_project(tmp_path, settings, [BRICK])).fetch()
    assert error.value.code == "bad_source" and haven.downloads == []


def test_an_md5_mismatch_deletes_the_cached_file(haven: FakeHaven, tmp_path: Path, settings: Settings) -> None:
    haven.files["brick"]["Diffuse"]["1k"]["jpg"]["md5"] = "0" * 32
    with pytest.raises(AaaError) as error:
        AssetLibrary(_project(tmp_path, settings, [BRICK])).fetch()
    assert error.value.code == "checksum_mismatch"
    assert not any((tmp_path / "cache").rglob("*.jpg"))


def test_a_failed_download_leaves_no_partial_file(haven: FakeHaven, tmp_path: Path, settings: Settings) -> None:
    haven.fail_download = True
    with pytest.raises(AaaError) as error:
        AssetLibrary(_project(tmp_path, settings, [BRICK])).fetch()
    assert error.value.code == "network"
    assert not any(path.is_file() for path in (tmp_path / "cache").rglob("*"))


# BC5 with plain mipmaps. Godot's own normal map mode renormalises every mipmap, which makes the slopes that averaging
# had flattened steep again. Without that mode a map becomes BC5 only if its blue is empty (docs/DECISIONS.md, #532).
NORMAL_MAP_SETTINGS = (
    "compress/mode=2",  # with the next two, 3D at once and not when an editor first draws the map
    "mipmaps/generate=true",
    "detect_3d/compress_to=0",
    "compress/high_quality=false",
    "compress/normal_map=2",  # Disabled
    "compress/channel_pack=1",  # Optimized: two channels become BC5
    "process/channel_remap/blue=9",  # Zero: StandardMaterial3D works out z from x and y
)


def test_the_downloads_import_settings_are_in_git() -> None:
    """A fresh clone fetches the Poly Haven files but used to import their textures as 2D (no mipmaps, no VRAM
    compression) until an editor opened a scene, so games run from a clone looked different from the author's.
    The .import files the editor wrote are kept in git; this checks they are and hold the 3D settings."""
    import subprocess

    game = Path(__file__).resolve().parents[1] / "game"
    try:
        listed = subprocess.run(
            ["git", "ls-files", "assets/polyhaven"],
            cwd=game,
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=True,
        ).stdout.split()
    except (OSError, subprocess.CalledProcessError):
        pytest.skip("not a git checkout")
    tracked = [name for name in listed if name.endswith(".import")]
    assert tracked == listed, "only the .import files of the downloads belong in git"
    for entry in read_manifest(game):
        assert any(name.startswith(f"assets/polyhaven/{entry.id}/") for name in tracked), entry.id
    textures = {name: (game / name).read_text(encoding="utf-8") for name in tracked if ".jpg." in name}
    in_3d = [name for name, text in textures.items() if "compress/mode=2" in text]
    assert len(in_3d) > len(textures) // 2, "most downloaded textures are used in 3D"
    for name in in_3d:
        assert "mipmaps/generate=true" in textures[name], name
    # Godot's default (BC1) costs the other maps their match to Cycles (#530). Maps not used in 3D yet have these
    # settings too, so they keep them when the editor turns them to 3D.
    for name, text in textures.items():
        wanted = NORMAL_MAP_SETTINGS if "_nor_gl_" in name else ("compress/high_quality=true",)
        lacking = [setting for setting in wanted if setting not in text.splitlines()]
        assert not lacking, f"{name}: set {', '.join(lacking)}, reimport and commit its .import (docs/DECISIONS.md)"


def test_the_gpu_texture_encoder_is_off() -> None:
    """It only runs where Godot draws (#532). tests/test_texture_import.py compares the imported files, which takes a
    renderer; this does not."""
    project = (Path(__file__).resolve().parents[1] / "game" / "project.godot").read_text(encoding="utf-8")
    assert "textures/vram_compression/compress_with_gpu=false" in project.splitlines()


def test_aaa_import_fetches_missing_downloads_first(settings: Settings, monkeypatch: pytest.MonkeyPatch) -> None:
    # A fresh clone (2026-12-21): `aaa import` failed every time on the tracked .import files of downloads it never
    # fetched, while every other command fetched first.
    from aaa_platform import assets as asset_module
    from aaa_platform.service import Platform

    calls: list[str] = []
    monkeypatch.setattr(asset_module, "missing", lambda project: ["Lantern_01"])
    monkeypatch.setattr(asset_module.AssetLibrary, "fetch", lambda self: calls.append("fetch") or {"ok": True})
    platform = Platform(settings)
    monkeypatch.setattr(platform.godot, "import_assets", lambda: calls.append("import") or {"ok": True})
    platform.import_assets()
    assert calls == ["fetch", "import"]


def test_a_map_added_to_an_entry_later_counts_as_missing(haven: FakeHaven, tmp_path: Path, settings: Settings) -> None:
    project_settings = _project(tmp_path, settings, [BRICK])
    AssetLibrary(project_settings).fetch()
    assert missing(project_settings.project) == []

    grown = {**BRICK, "maps": ["Diffuse", "nor_gl"]}
    manifest = project_settings.project / assets.MANIFEST
    manifest.write_text(json.dumps({"polyhaven": [grown]}), encoding="utf-8")
    assert missing(project_settings.project) == ["brick"]
