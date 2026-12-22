"""The model comparison the kit tests rest on: blind to how a .glb was written, not to what is in it."""

from __future__ import annotations

import io
import json
import struct
from collections.abc import Callable
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from glb_compare import Glb, glb_differences, picture_differences

PIECE = Path(__file__).resolve().parents[1] / "game" / "kit" / "hall" / "hall_clock.glb"
Edit = Callable[[Glb], None]


def _write(glb: Glb, path: Path) -> Path:
    text = json.dumps(glb.json).encode()
    text += b" " * (-len(text) % 4)
    blob = bytes(glb.blob)
    header = struct.pack("<4sIIII", b"glTF", 2, 28 + len(text) + len(blob), len(text), 0x4E4F534A)
    path.write_bytes(header + text + struct.pack("<II", len(blob), 0x004E4942) + blob)
    return path


def _edited(tmp_path: Path, edit: Edit) -> list[str]:
    glb = Glb(PIECE)
    glb.blob = bytearray(glb.blob)  # type: ignore[assignment]  # so that accessor() hands out writable views
    edit(glb)
    return glb_differences(PIECE, _write(glb, tmp_path / "edited.glb"))


def _attribute(glb: Glb, name: str) -> np.ndarray:
    return glb.accessor(glb.json["meshes"][0]["primitives"][0]["attributes"][name])


def _round_every_float(glb: Glb) -> None:
    rng = np.random.default_rng(1)
    for i, accessor in enumerate(glb.json["accessors"]):
        if accessor["componentType"] == 5126:
            values = glb.accessor(i)
            values[:] = np.nextafter(values, rng.choice(np.float32([-np.inf, np.inf]), values.shape))
    for material in glb.json["materials"]:
        material["pbrMetallicRoughness"]["roughnessFactor"] += 1e-8


def _another_exporter(glb: Glb) -> None:
    glb.json["asset"]["generator"] = "Khronos glTF Blender I/O v9.9.9"


def _another_vertex_order(glb: Glb) -> None:
    primitive = glb.json["meshes"][0]["primitives"][0]
    for index in primitive["attributes"].values():
        values = glb.accessor(index)
        values[:] = values[::-1].copy()
    indices = glb.accessor(primitive["indices"])
    indices[:] = _attribute(glb, "POSITION").shape[0] - 1 - indices


@pytest.mark.parametrize("edit", [_round_every_float, _another_exporter, _another_vertex_order])
def test_the_same_model_written_differently_is_the_same(tmp_path: Path, edit: Edit) -> None:
    assert _edited(tmp_path, edit) == []
    assert (tmp_path / "edited.glb").read_bytes() != PIECE.read_bytes()


def _move_one_vertex_a_tenth_of_a_millimetre(glb: Glb) -> None:
    _attribute(glb, "POSITION")[0, 0] += 1e-4


def _shift_one_uv(glb: Glb) -> None:
    _attribute(glb, "TEXCOORD_0")[0, 0] += 1e-3


def _tilt_one_normal_three_degrees(glb: Glb) -> None:
    x, y, z = _attribute(glb, "NORMAL")[0]
    c, s = np.cos(np.radians(3)), np.sin(np.radians(3))
    _attribute(glb, "NORMAL")[0] = (c * x - s * y, s * x + c * y, z)


def _drop_a_face(glb: Glb) -> None:
    glb.json["accessors"][glb.json["meshes"][0]["primitives"][0]["indices"]]["count"] -= 3


def _turn_a_face_over(glb: Glb) -> None:
    indices = glb.accessor(glb.json["meshes"][0]["primitives"][0]["indices"])
    indices[:3] = indices[:3][::-1].copy()


def _drop_the_uvs(glb: Glb) -> None:
    del glb.json["meshes"][0]["primitives"][0]["attributes"]["TEXCOORD_0"]


def _swap_a_material(glb: Glb) -> None:
    glb.json["meshes"][0]["primitives"][0]["material"] = 1


def _rename_a_material(glb: Glb) -> None:
    glb.json["materials"][0]["name"] = "hall_stone"


def _recolour_a_material(glb: Glb) -> None:
    glb.json["materials"][0]["pbrMetallicRoughness"]["baseColorFactor"][0] += 0.01


def _rename_a_node(glb: Glb) -> None:
    glb.json["nodes"][1]["name"] = "hall_clock_col0"


def _move_a_node(glb: Glb) -> None:
    glb.json["nodes"][0]["translation"] = [0.0, 0.002, 0.0]


@pytest.mark.parametrize(
    "edit",
    [
        _move_one_vertex_a_tenth_of_a_millimetre,
        _shift_one_uv,
        _tilt_one_normal_three_degrees,
        _drop_a_face,
        _turn_a_face_over,
        _drop_the_uvs,
        _swap_a_material,
        _rename_a_material,
        _recolour_a_material,
        _rename_a_node,
        _move_a_node,
    ],
)
def test_a_change_to_the_model_is_found(tmp_path: Path, edit: Edit) -> None:
    assert _edited(tmp_path, edit) != []


def test_pictures_are_compared_by_pixel(tmp_path: Path) -> None:
    pixels = np.random.default_rng(1).integers(0, 250, (16, 16, 3), dtype=np.uint8)

    def model(name: str, picture: np.ndarray, level: int) -> Path:
        png = io.BytesIO()
        Image.fromarray(picture).save(png, "PNG", compress_level=level)
        glb = Glb(PIECE)
        glb.json["bufferViews"].append({"buffer": 0, "byteOffset": len(glb.blob), "byteLength": len(png.getvalue())})
        glb.json["images"] = [{"name": "tile", "bufferView": len(glb.json["bufferViews"]) - 1}]
        glb.blob += png.getvalue()
        return _write(glb, tmp_path / name)

    first = model("first.glb", pixels, 9)
    assert glb_differences(first, model("packed.glb", pixels, 0)) == []
    painted = pixels.copy()
    painted[3, 4] += 5
    assert len(glb_differences(first, model("painted.glb", painted, 9))) == 1


def test_a_picture_file_may_round_one_level_off_and_no_more(tmp_path: Path) -> None:
    pixels = np.random.default_rng(1).integers(0, 250, (16, 16, 4), dtype=np.uint8)
    for name, step in (("drawn", 0), ("rounded", 1), ("painted", 2)):
        pixels[3, 4, 0] = 100 + step
        Image.fromarray(pixels).save(tmp_path / f"{name}.png")
    assert picture_differences(tmp_path / "drawn.png", tmp_path / "rounded.png") == []
    assert len(picture_differences(tmp_path / "drawn.png", tmp_path / "painted.png")) == 1
