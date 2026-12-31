"""Generated textures under ``aaa validate``: the provenance record each needs and the seam it may not have (T14).

The good cases are two small sets from ``aaa tile-wear``; the bad ones break one thing each."""

from __future__ import annotations

import json
import shutil
from collections.abc import Callable
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import cli, provenance, texture_seams, tilewear
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import project_files
from aaa_platform.service import Platform
from aaa_platform.validate import AssetValidator, Issue

FOLDER = "res://textures/generated"
SEEDS = (1, 2)
# Revisions that name nothing, or that can point somewhere else tomorrow.
UNPINNED = ("", "unknown", "latest", "1.0", "git:main", "git:238c9c95", "sha256:0", "snapshot:image-model", None)


@pytest.fixture(scope="module")
def made(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """A project whose generated folder holds two small sets."""
    project = tmp_path_factory.mktemp("made") / "game"
    folder = project / "textures/generated"
    folder.mkdir(parents=True)
    (project / "project.godot").write_text('config_version=5\n\n[application]\n\nconfig/name="t14"\n', encoding="utf-8")
    (project / provenance.GENERATED_FOLDERS).write_text(json.dumps({"folders": [FOLDER]}), encoding="utf-8")
    for seed in SEEDS:
        tilewear.generate(folder / f"worn_{seed}", seed, 64, 256, author="Test Studio", licence="CC BY 4.0")
    return project


@pytest.fixture
def project(made: Path, tmp_path: Path) -> Path:
    """A copy to break."""
    return Path(shutil.copytree(made, tmp_path / "game"))


def _check(project: Path) -> tuple[list[dict[str, Any]], list[Issue]]:
    return AssetValidator._generated_textures(project, list(project_files(project)))


def _edit_record(project: Path, change: Callable[[dict[str, Any]], None]) -> None:
    path = project / "textures/generated" / f"worn_1{provenance.RECORD_SUFFIX}"
    record = json.loads(path.read_text(encoding="utf-8"))
    change(record)
    path.write_text(json.dumps(record), encoding="utf-8")


def _cut(project: Path, pixels: int = 200) -> None:
    """Crops the first grime map, so it no longer tiles, and updates its record: only the seam is wrong."""
    path = project / "textures/generated/worn_1_grime.png"
    Image.open(path).crop((0, 0, pixels, 256)).save(path)
    _edit_record(project, lambda r: r["files"][path.name].update(sha256=provenance.file_sha256(path)))


# --- the gate ---------------------------------------------------------------------------------------------------


@pytest.mark.godot
def test_generated_sets_validate_and_each_negative_control_fails(
    project: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("AAA_PROJECT", str(project))
    result = Platform(Settings.load()).validate()
    assert result["ok"], result["issues"]
    seams = {entry["path"]: entry["seam"] for entry in result["generated"]}
    assert len(seams) == 3 * len(SEEDS)
    for seed in SEEDS:
        assert seams[f"{FOLDER}/worn_{seed}_grime.png"]["ssim"] >= 0.98
        assert seams[f"{FOLDER}/worn_{seed}_shape.png"] is None, "a sheet of tiles does not repeat"
    assert cli.main(["validate"]) == 0

    _cut(project)
    (project / f"textures/generated/worn_2{provenance.RECORD_SUFFIX}").unlink()
    result = Platform(Settings.load()).validate()
    errors = {(issue["kind"], issue["path"]) for issue in result["issues"] if issue["severity"] == "error"}
    assert errors == {("texture_seam", f"{FOLDER}/worn_1_grime.png")} | {
        ("missing_provenance", f"{FOLDER}/worn_2_{name}.png") for name in ("shape", "look", "grime")
    }
    assert cli.main(["validate"]) == 1


def test_a_record_says_what_made_the_texture(made: Path) -> None:
    record = json.loads((made / f"textures/generated/worn_2{provenance.RECORD_SUFFIX}").read_text(encoding="utf-8"))
    assert record["generator"] == {
        "name": "aaa tile-wear",
        "source": "aaa_platform.tilewear",
        "revision": provenance.source_revision(tilewear.__file__),
    }
    assert record["seed"] == 2 and (record["author"], record["licence"]) == ("Test Studio", "CC BY 4.0")
    assert record["parameters"] == {"tile_pixels": 64, "grime_pixels": 256}
    assert {name: entry["tiles"] for name, entry in record["files"].items()} == {
        "worn_2_shape.png": "none",
        "worn_2_look.png": "none",
        "worn_2_grime.png": "both",
    }


@pytest.mark.parametrize(
    ("author", "licence", "error"),
    [("Test Studio", "CC BY-NC 4.0", "only CC0 and CC BY"), ("unknown", "CC0", "who holds the rights")],
)
def test_rights_we_cannot_ship_write_nothing(
    settings: Settings, tmp_path: Path, author: str, licence: str, error: str
) -> None:
    with pytest.raises(AaaError, match=error):
        Platform(settings).tile_wear(str(tmp_path / "set/x"), 0, 64, 256, author=author, licence=licence)
    assert not (tmp_path / "set").exists()


@pytest.mark.parametrize(
    ("change", "detail"),
    [
        (lambda r: r["generator"].pop("name"), "generator.name is missing"),
        (lambda r: r["generator"].update(name="Unknown"), "generator.name is missing"),
        (lambda r: r["generator"].update(source="n/a"), "generator.source is missing"),
        (lambda r: r.pop("author"), "author is missing"),
        (lambda r: r.update(author="<unknown>"), "author is missing"),
        *((lambda r, v=v: r["generator"].update(revision=v), "generator.revision must be") for v in UNPINNED),
        (lambda r: r.pop("seed"), "seed is missing"),
        (lambda r: r.update(seed=True), "seed is missing"),
        (lambda r: r.pop("licence"), "licence is missing"),
        (lambda r: r.update(licence="CC BY-NC 4.0"), "only CC0 and CC BY"),
        (lambda r: r["files"]["worn_1_look.png"].update(tiles="sideways"), "tiles must be one of"),
        (lambda r: r["files"]["worn_1_look.png"].update(tiles=["both"]), "tiles must be one of"),
        (lambda r: r["files"]["worn_1_look.png"].pop("sha256"), "sha256 is missing"),
        (lambda r: r["files"]["worn_1_look.png"].update(sha256="0"), "sha256 is missing"),
        (lambda r: r["files"].update({"../x.png": {"tiles": "none", "sha256": "0" * 64}}), "is not a file name"),
        (lambda r: r["files"].update({"gone.png": {"tiles": "none", "sha256": "0" * 64}}), "does not exist"),
        (lambda r: r.update(files={}), "files is missing or empty"),
    ],
)
def test_an_incomplete_record_fails(project: Path, change: Callable[[dict[str, Any]], None], detail: str) -> None:
    _edit_record(project, change)
    bad = [issue for issue in _check(project)[1] if issue.kind == "bad_provenance"]
    assert len(bad) == 1 and detail in bad[0].detail and bad[0].severity == "error", bad


@pytest.mark.parametrize("text", ["{", "[]", "\udcff"])
def test_a_record_that_is_not_a_record_fails(project: Path, text: str) -> None:
    path = project / f"textures/generated/worn_1{provenance.RECORD_SUFFIX}"
    path.write_bytes(text.encode("utf-8", "surrogateescape"))
    assert "bad_provenance" in {issue.kind for issue in _check(project)[1]}


def test_a_texture_edited_after_its_record_fails(project: Path) -> None:
    path = project / "textures/generated/worn_1_look.png"
    Image.open(path).transpose(Image.Transpose.FLIP_LEFT_RIGHT).save(path)
    assert [(issue.kind, issue.path) for issue in _check(project)[1]] == [
        ("provenance_mismatch", f"{FOLDER}/worn_1_look.png")
    ]


def test_only_declared_folders_need_records(project: Path) -> None:
    Image.new("RGB", (8, 8)).save(project / "textures/photo.png")
    assert _check(project)[1] == []
    declaration = project / provenance.GENERATED_FOLDERS
    declaration.write_text(json.dumps({"folders": ["res://textures"]}), encoding="utf-8")
    assert [issue.path for issue in _check(project)[1]] == ["res://textures/photo.png"]
    for bad in ({"folders": ["res://gone"]}, {"folders": ["res://../.."]}, {"folders": [3]}, {}, []):
        declaration.write_text(json.dumps(bad), encoding="utf-8")
        assert [(i.kind, i.path) for i in _check(project)[1]] == [("bad_provenance", "res://aaa_generated.json")], bad


@pytest.mark.parametrize("revision", ["git:" + "a" * 40, "snapshot:image-model-2026-10-01"])
def test_other_pinned_revisions_pass(project: Path, revision: str) -> None:
    _edit_record(
        project, lambda r: r["generator"].update(name="image-model", source="https://x.test", revision=revision)
    )
    assert _check(project)[1] == []


# --- the measure ------------------------------------------------------------------------------------------------


def _score(pixels: np.ndarray, tiling: str = "both") -> texture_seams.Seam:
    seam = texture_seams.measure(Image.fromarray(pixels), tiling)
    assert seam is not None
    return seam


def _field(seed: int, size: int = 256) -> np.ndarray:
    """Smooth noise that wraps, in 0..1."""
    field = tilewear.wrapped(np.random.default_rng(seed), size, 6, 4)
    return np.asarray((field - field.min()) / np.ptp(field))


def test_tiling_textures_pass_and_cut_ones_fail() -> None:
    for seed in range(6):
        for whole in (tilewear.grime(seed, 256), tilewear.to_bytes(_field(seed))):
            assert _score(whole).ssim > 0.97
            assert _score(whole[:, :200]).ssim < 0.8
            assert _score(whole[:, :200]).axis == "horizontal"
            assert _score(whole[:200], "vertical").axis == "vertical"
            assert _score(whole[:200], "horizontal").ssim > 0.97, "only the axis that repeats is judged"


def test_noise_that_tiles_is_not_taken_for_a_seam() -> None:
    # Neighbouring lines of white noise have nothing in common, so comparing the edge lines would fail it.
    noise = np.random.default_rng(0).integers(0, 256, (256, 256), np.uint8)
    seam = _score(noise)
    assert seam.raw < texture_seams.MIN_SEAM_SSIM < seam.ssim


def test_hard_edges_at_the_wrap_pass_if_the_pattern_has_them_elsewhere() -> None:
    y, x = np.mgrid[:256, :256]
    for offset in range(0, 32, 3):
        row = (y + offset) % 256 // 32
        mortar = ((y + offset) % 32 < 3) | ((x + row % 2 * 32) % 64 < 3)
        assert _score(np.where(mortar, 190, 90).astype(np.uint8)).ssim > 0.97, offset


def test_one_bad_channel_fails_the_texture() -> None:
    pixels = np.stack([tilewear.to_bytes(_field(seed)) for seed in range(4)], -1)
    pixels[..., 3] = np.linspace(0, 255, 256).astype(np.uint8)  # left to right: black meets white
    seam = _score(pixels)
    assert seam.ssim < 0.5 and (seam.axis, seam.channel) == ("horizontal", 3)


def test_the_bit_depth_does_not_change_the_verdict() -> None:
    field = _field(3)
    eight, sixteen = tilewear.to_bytes(field), np.round(field * 65535).astype(np.uint16)
    for size in (256, 200):
        assert _score(sixteen[:, :size]).ssim == pytest.approx(_score(eight[:, :size]).ssim, abs=0.02)


def test_what_cannot_be_measured_is_an_error_not_a_pass(project: Path) -> None:
    with pytest.raises(AaaError, match="too small"):
        texture_seams.measure(Image.new("L", (16, 64)), "both")
    assert texture_seams.measure(Image.new("L", (16, 64)), "none") is None
    path = project / "textures/generated/worn_1_grime.png"
    path.write_bytes(b"version https://git-lfs.github.com/spec/v1\n")
    kinds = [issue.kind for issue in _check(project)[1]]
    assert sorted(kinds) == ["provenance_mismatch", "texture_seam"]
