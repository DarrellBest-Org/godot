"""The aaa_character add-on (skin scattering, strand hair, AaaHead) and the Blender-side code that makes its heads."""

from __future__ import annotations

import json
import struct
import sys
from pathlib import Path

import numpy as np
import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "blender" / "character"))

import groom  # noqa: E402
import scan_maps  # noqa: E402

HEAD = "res://slices/portrait/head"


def _edge_response(at_mm: np.ndarray, width: float) -> np.ndarray:
    """How bright a lit half-plane is ``at_mm`` from its edge when light spreads by Burley's diffusion profile, for a
    diffusion width in millimetres: found by scattering many photons, independently of the shader."""
    rng = np.random.default_rng(0)
    count = 400_000
    # Burley's radial density is a quarter exp(-r/d) and three quarters exp(-r/3d), each uniform in angle.
    radius = np.where(rng.random(count) < 0.25, rng.exponential(1.0, count), rng.exponential(3.0, count))
    offset = np.sort(radius * np.cos(rng.random(count) * 2.0 * np.pi))
    return np.searchsorted(offset, at_mm / width) / count


@pytest.mark.godot
@pytest.mark.render
def test_skin_scatters_by_its_profile(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build("res://addons/aaa_character/skin_check.gd", [str(tmp_path)], rendered=True)[
        "lines"
    ]
    report = json.loads(next(line for line in lines if line.startswith("BUILD SKIN "))[len("BUILD SKIN ") :])
    width, height = report["size"]
    frames = {
        Path(name).stem: np.fromfile(tmp_path / name, np.float32).reshape(height, width, 4)[..., :3]
        for name in report["files"]
    }
    rows = {name: frame.mean(axis=0) for name, frame in frames.items()}
    at = (np.arange(width) + 0.5 - width / 2) / report["pixels_per_mm"]
    sharp = rows["plain"]
    assert sharp[at < 0].max() < 0.001 and abs(sharp[at > 0] - 0.5).max() < 0.002, "not skin: the edge stays sharp"

    for name in ("edge", "far"):  # the same millimetres on the skin, however far away the camera is
        errors = [
            float(np.sqrt(np.mean((rows[name][:, c] - 0.5 * _edge_response(at, d)) ** 2)))
            for c, d in enumerate(report["profile_mm"])
        ]
        print(json.dumps({name: errors}))
        assert max(errors) < 0.015, (name, errors)
    dark_side = rows["edge"][np.searchsorted(at, -1.0)]
    assert dark_side[0] > dark_side[1] > dark_side[2] > 0.0, "red light goes farthest"

    assert np.abs(rows["step"][at < -0.2]).max() < 0.004, "no light jumps a 3 cm gap in depth"
    lit = frames["texture"][:, at > 6.0, 1]
    assert lit.max() / max(lit.min(), 1e-6) > 2.5, "light is blurred, the skin's own texture is not"


def _strands(count: int = 40) -> groom.Strands:
    rng = np.random.default_rng(1)
    root = rng.uniform(-8.0, 8.0, (count, 1, 3))
    points = root + np.linspace(0.0, 1.0, groom.POINTS)[None, :, None] * rng.normal(0.0, 1.0, (count, 1, 3))
    normals = rng.normal(size=(count, 3))
    return groom.Strands(points, groom._unit(normals), rng.uniform(0.01, 0.6, (count, 3)))


def test_groom_file_round_trip(tmp_path: Path) -> None:
    strands = _strands()
    groom.write(tmp_path / "a.hair", strands)
    points, normals, colours = groom.read(tmp_path / "a.hair")
    assert np.abs(points - strands.points * 0.01).max() < 5e-6  # centimetres in, metres out, 16 bits
    assert np.abs(normals - strands.normals).max() < 0.005
    assert np.abs(colours - strands.colours).max() < 0.01


@pytest.mark.godot
def test_head_is_put_together(settings: Settings, tmp_path: Path) -> None:
    good = tmp_path / "good.hair"
    groom.write(good, _strands(40))
    result = Platform(settings).build("res://addons/aaa_character/head_check.gd", [HEAD, str(good)])
    line = next(line for line in result["lines"] if line.startswith("BUILD HEAD "))
    report = json.loads(line[len("BUILD HEAD ") :])

    assert report["meshes"]["Skin"] == ["skin.gdshader", "skin.gdshader"]
    assert report["meshes"]["EyeL"] == report["meshes"]["EyeR"] == ["eye.gdshader"]
    assert report["meshes"]["Garment"] == ["cloth.gdshader"]
    assert set(report["hair"]) == {"Scalp", "Beard", "Brows", "Fuzz", "Lashes"}
    folder = settings.project / "slices" / "portrait" / "head"
    for name, triangles in report["hair"].items():
        strands, points = struct.unpack_from("<II", (folder / f"{name.lower()}.hair").read_bytes(), 4)
        assert triangles == strands * (points - 1) * 2, name
    assert report["children_after_rebuild"] == report["children"] == 1, "building again replaces the head"

    whole = 40 * (groom.POINTS - 1) * 2
    assert report["grooms"] == [[whole, whole // 2]]


@pytest.mark.godot
@pytest.mark.parametrize(("damage", "complaint"), [("short", "is damaged"), ("alien", "is not a groom")])
def test_bad_grooms_are_refused(settings: Settings, tmp_path: Path, damage: str, complaint: str) -> None:
    path = tmp_path / "bad.hair"
    groom.write(path, _strands(40))
    data = path.read_bytes()
    path.write_bytes(data[:-6] if damage == "short" else b"NOPE" + data[4:])
    with pytest.raises(AaaError) as refused:
        Platform(settings).build("res://addons/aaa_character/head_check.gd", [HEAD, str(path)])
    assert complaint in json.dumps(refused.value.to_dict())


def test_delight_takes_the_light_out_of_a_photo() -> None:
    rng = np.random.default_rng(2)
    normal = rng.normal(size=(200, 200, 3))
    normal[..., 2] = np.abs(normal[..., 2])
    normal /= np.linalg.norm(normal, axis=-1, keepdims=True)
    # Even skin, lit warm from the upper left: an uneven, orange photo.
    shading = np.exp(0.5 * normal @ np.array([-0.6, 0.6, 0.5]))[..., None]
    photo = (scan_maps.SKIN_ALBEDO * np.array([1.5, 0.9, 0.5]) * shading).astype(np.float32)
    light = scan_maps.fit_light(photo, normal, np.ones((200, 200), bool))
    out = scan_maps.delight(photo, normal, light)

    def spread(image: np.ndarray) -> float:
        return float(np.log2(image.mean(-1)).std())

    assert spread(out) < 0.15 * spread(photo), (spread(out), spread(photo))
    assert np.allclose(np.median(out, axis=(0, 1)), scan_maps.SKIN_ALBEDO, rtol=0.05)
