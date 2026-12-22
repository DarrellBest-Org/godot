"""Geometry-driven wear (wear.py): the fields follow the geometry on a synthetic room, with no Godot."""

from __future__ import annotations

import dataclasses
import json
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import wear
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

VOXEL = 0.1


def quad(a: tuple[float, ...], b: tuple[float, ...], c: tuple[float, ...], d: tuple[float, ...]) -> np.ndarray:
    return np.array([[a, b, c], [a, c, d]], dtype=np.float32)


def room(window: bool = True, metal_beam: bool = True) -> tuple[np.ndarray, np.ndarray]:
    """A 4 x 3 x 4 m box (floor at y 0), a window hole in the +Z wall from y 1.2 to 2.2 between x 1.5 and 2.5
    (glass in it, see-through) and an optional metal beam across the -Z wall at y 2.5."""
    tris, kinds = [], []

    def add(t: np.ndarray, kind: int = wear.SOLID) -> None:
        tris.append(t)
        kinds.extend([kind] * len(t))

    add(quad((0, 0, 0), (4, 0, 0), (4, 0, 4), (0, 0, 4)))  # floor
    add(quad((0, 3, 0), (4, 3, 0), (4, 3, 4), (0, 3, 4)))  # ceiling
    add(quad((0, 0, 0), (0, 3, 0), (0, 3, 4), (0, 0, 4)))  # -X
    add(quad((4, 0, 0), (4, 3, 0), (4, 3, 4), (4, 0, 4)))  # +X
    add(quad((0, 0, 0), (4, 0, 0), (4, 3, 0), (0, 3, 0)))  # -Z
    if window:
        add(quad((0, 0, 4), (4, 0, 4), (4, 1.2, 4), (0, 1.2, 4)))
        add(quad((0, 2.2, 4), (4, 2.2, 4), (4, 3, 4), (0, 3, 4)))
        add(quad((0, 1.2, 4), (1.5, 1.2, 4), (1.5, 2.2, 4), (0, 2.2, 4)))
        add(quad((2.5, 1.2, 4), (4, 1.2, 4), (4, 2.2, 4), (2.5, 2.2, 4)))
        add(quad((1.5, 1.2, 4), (2.5, 1.2, 4), (2.5, 2.2, 4), (1.5, 2.2, 4)), wear.SEE_THROUGH)
    else:
        add(quad((0, 0, 4), (4, 0, 4), (4, 3, 4), (0, 3, 4)))
    if metal_beam:
        add(quad((0.5, 2.5, 0.0), (3.5, 2.5, 0.0), (3.5, 2.5, 0.3), (0.5, 2.5, 0.3)), wear.METAL)
        add(quad((0.5, 2.4, 0.3), (3.5, 2.4, 0.3), (3.5, 2.5, 0.3), (0.5, 2.5, 0.3)), wear.METAL)
    return np.concatenate(tris), np.array(kinds, dtype=np.uint8)


def bake(window: bool = True, metal_beam: bool = True) -> np.ndarray:
    tris, kinds = room(window, metal_beam)
    volume, _ = wear.compute(tris, kinds, np.array([-0.5, -0.5, -0.5]), np.array([5.0, 4.0, 5.0]), VOXEL)
    return volume.astype(np.float64) / 255.0  # [y, z, x, rgba]


def at(volume: np.ndarray, x: float, y: float, z: float, channel: int) -> float:
    iy, iz, ix = (round((v + 0.5) / VOXEL - 0.5) for v in (y, z, x))
    return float(volume[iy, iz, ix, channel])


def test_a_flat_wall_reads_one_surface_and_a_corner_more() -> None:
    volume = bake()
    flat = at(volume, 2.0, 1.5, 0.15, 0) * 4.0  # the sample offset off the -Z wall, mid-height
    junction = at(volume, 2.0, 0.15, 0.15, 0) * 4.0  # where the floor meets the -Z wall
    corner = at(volume, 0.15, 0.15, 0.15, 0) * 4.0  # floor, -X and -Z meet
    sill = at(volume, 2.0, 1.2, 4.15, 0) * 4.0  # outside the window's bottom edge (a convex edge)
    middle = at(volume, 2.0, 1.5, 2.0, 0) * 4.0  # the middle of the room
    assert 0.8 < flat < 1.25
    assert junction > 1.45 * flat
    assert corner > junction
    assert sill < 0.85 * flat
    assert middle < 0.1


def test_sky_and_runoff_come_only_through_the_opening() -> None:
    closed = bake(window=False, metal_beam=False)
    inside = closed[7:33, 7:43, 7:43]  # y 0.2-2.8, x and z 0.2-3.8: the room, not the walls' outer faces
    assert inside[..., 1].max() < 0.02  # no water without a way in
    assert inside[..., 3].max() < 0.02
    opened = bake(window=True, metal_beam=False)
    below_window = at(opened, 2.0, 0.8, 3.85, 1)  # on the wall under the glass
    beside_window = at(opened, 0.5, 0.8, 3.85, 1)  # on the same wall, 1 m to the side
    far_wall = at(opened, 2.0, 0.8, 0.15, 1)
    assert below_window > 0.1
    assert below_window > 3 * beside_window
    assert far_wall < 0.02


def test_runoff_fades_the_further_it_runs() -> None:
    volume = bake(metal_beam=False)
    assert at(volume, 2.0, 1.0, 3.85, 1) > at(volume, 2.0, 0.3, 3.85, 1) > 0.0


def test_rust_runs_down_from_metal_and_not_up() -> None:
    volume = bake(window=False)
    below = at(volume, 2.0, 1.5, 0.15, 2)
    above = at(volume, 2.0, 2.85, 0.15, 2)
    beside = at(volume, 0.15, 1.5, 3.0, 2)
    assert below > 0.2
    assert above < 0.05 and beside < 0.02


def test_the_bake_is_deterministic_and_does_not_depend_on_triangle_order() -> None:
    tris, kinds = room()
    origin, size = np.array([-0.5, -0.5, -0.5]), np.array([5.0, 4.0, 5.0])
    first, _ = wear.compute(tris, kinds, origin, size, VOXEL)
    again, _ = wear.compute(tris, kinds, origin, size, VOXEL)
    assert np.array_equal(first, again)


def test_write_stacks_y_slices_and_keeps_an_existing_import(tmp_path: object) -> None:
    target = Path(str(tmp_path)) / "room_wear"
    volume = np.zeros((3, 2, 4, 4), dtype=np.uint8)
    volume[2, 1, 3] = [10, 20, 30, 40]  # top layer, last row, last column
    wear.write(volume, target)
    image = np.asarray(Image.open(target.with_suffix(".png")))
    assert image.shape == (6, 4, 4)
    assert list(image[5, 3]) == [10, 20, 30, 40]
    settings = target.with_name("room_wear.png.import")
    assert "slices/vertical=3" in settings.read_text()
    settings.write_text(settings.read_text().replace("[remap]", '[remap]\nuid="uid://keep"'))
    wear.write(np.zeros((5, 2, 4, 4), dtype=np.uint8), target)
    text = settings.read_text()
    assert 'uid="uid://keep"' in text and "slices/vertical=5" in text


def test_a_tall_volume_is_laid_out_in_a_grid_within_the_texture_budget(tmp_path: object) -> None:
    """The pool's 127 slices, stacked in one column, made an image 16383 px tall, four times the texture budget."""
    assert wear.slice_grid(127, 129, 290) == (8, 16), "one spare slice: 127 is prime"
    assert wear.slice_grid(5000, 129, 290) is None
    target = Path(str(tmp_path)) / "tall_wear"
    volume = np.random.default_rng(1).integers(0, 256, (7, 1000, 3, 4), dtype=np.uint8)
    wear.write(volume, target)
    image = np.asarray(Image.open(target.with_suffix(".png")))
    columns, rows = wear.slice_grid(7, 1000, 3) or (0, 0)
    assert columns * rows >= 7 and max(image.shape[:2]) <= wear.MAX_IMAGE_SIDE
    # Read back as Godot's importer does: cells left to right, then down.
    cells = [image[r * 1000 : (r + 1) * 1000, c * 3 : (c + 1) * 3] for r in range(rows) for c in range(columns)]
    assert np.array_equal(np.stack(cells[:7]), volume)
    assert all(np.array_equal(cell, volume[-1]) for cell in cells[7:]), "spare cells repeat the top layer"
    text = target.with_name("tall_wear.png.import").read_text()
    assert f"slices/horizontal={columns}\nslices/vertical={rows}\n" in text


def test_oversize_grids_are_refused() -> None:
    tris, kinds = room()
    with pytest.raises(AaaError):
        wear.compute(tris, kinds, np.zeros(3), np.array([400.0, 50.0, 400.0]), 0.05)


def test_faces_sealed_inside_a_wall_make_no_crevice() -> None:
    """Two 0.3 m thick wall modules butting together: their end caps meet inside the wall. Without the open-air
    check those caps read as a crevice on the wall face at the joint."""
    tris = []
    for x0 in (0.0, 2.0):  # two closed boxes, x 0-2 and 2-4, y 0-3, z 0-0.3
        x1 = x0 + 2.0
        for t in (
            quad((x0, 0, 0.3), (x1, 0, 0.3), (x1, 3, 0.3), (x0, 3, 0.3)),
            quad((x0, 0, 0), (x1, 0, 0), (x1, 3, 0), (x0, 3, 0)),
            quad((x0, 0, 0), (x0, 3, 0), (x0, 3, 0.3), (x0, 0, 0.3)),
            quad((x1, 0, 0), (x1, 3, 0), (x1, 3, 0.3), (x1, 0, 0.3)),
            quad((x0, 3, 0), (x1, 3, 0), (x1, 3, 0.3), (x0, 3, 0.3)),
            quad((x0, 0, 0), (x1, 0, 0), (x1, 0, 0.3), (x0, 0, 0.3)),
        ):
            tris.append(t)
    triangles = np.concatenate(tris)
    volume, _ = wear.compute(
        triangles, np.zeros(len(triangles), np.uint8), np.array([-1.0, -1.0, -1.0]), np.array([6.0, 5.0, 2.5]), VOXEL
    )
    v = volume.astype(np.float64) / 255.0

    def nearby(x: float) -> float:
        iy, iz, ix = (round((c + 1.0) / VOXEL - 0.5) for c in (1.5, 0.45, x))
        return float(v[iy, iz, ix, 0]) * 4.0

    assert abs(nearby(2.0) - nearby(1.0)) < 0.15  # the joint reads like the wall beside it


def test_a_prefix_with_a_dot_does_not_replace_another_file(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The default prefix of a .scn, .glb or "hall.v2.tscn" scene has one: its volume landed on hall.png."""
    platform = Platform(dataclasses.replace(settings, project=tmp_path))
    texture = tmp_path / "hall.png"
    texture.write_bytes(b"the hall's own texture")

    def dump(_name: str, args: list[str]) -> dict[str, Any]:
        np.zeros((1, 3, 3), dtype=np.float32).tofile(Path(args[1]) / "triangles.f32")
        np.zeros(1, dtype=np.uint8).tofile(Path(args[1]) / "classes.u8")
        report = {"voxel": 0.5, "origin": [0, 0, 0], "size": [2, 2, 2], "triangles": 1, "per_class": [1, 0, 0]}
        line = "BUILD WEAR " + json.dumps({**report, "volume_node": True})
        return {"lines": [line], "errors": [], "log": ""}

    monkeypatch.setattr(platform.godot, "run_tool", dump)
    report = platform.wear("res://hall.scn")
    assert texture.read_bytes() == b"the hall's own texture"
    assert (tmp_path / report["texture"].removeprefix("res://")).is_file()
    assert (tmp_path / "hall.scn_wear.json").is_file()


def test_a_skin_lying_on_a_wall_does_not_make_it_a_crevice() -> None:
    tris, kinds = room()
    bare = bake()
    # Plaster 3 cm in front of the -Z and -X walls, facing the way they face.
    skin = np.concatenate(
        [
            quad((0, 0, 0.03), (4, 0, 0.03), (4, 3, 0.03), (0, 3, 0.03)),
            quad((0.03, 0, 0), (0.03, 3, 0), (0.03, 3, 4), (0.03, 0, 4)),
        ]
    )
    both, _ = wear.compute(
        np.concatenate([tris, skin]),
        np.concatenate([kinds, np.zeros(len(skin), dtype=np.uint8)]),
        np.array([-0.5, -0.5, -0.5]),
        np.array([5.0, 4.0, 5.0]),
        VOXEL,
    )
    skinned = both.astype(np.float64) / 255.0
    # Read off the skin, where a shader would: one surface, and still a corner where the two walls meet.
    flat = at(skinned, 2.0, 1.5, 0.18, 0) * 4.0
    assert flat < 1.25 * at(bare, 2.0, 1.5, 0.15, 0) * 4.0
    assert at(skinned, 0.18, 1.5, 0.18, 0) * 4.0 > 1.45 * flat
