"""The pool's sky panorama is turned so the sun in the photo sits where the scene's Sun light comes from.

Godot looks a world direction d up in a panorama at the direction L = R(sky_rotation)^-1 d (sky.cpp inverts the
sky orientation) and reads u = atan2(L.x, -L.z) / TAU, wrapped to [0, 1) (sky.glsl, panorama_coords). The pool had
the sky half a turn and a sign off (photo sun behind the player, 2026-12-21: found by `aaa reference` on a
sky-only scene; this formula then put the photo's sun on the expected pixel, 450,105 against 450,107).
Offline: reads the committed scene and the builder's constants, no Godot needed. It encodes the convention as
read from the engine source; the convention itself was checked by a render (the pixel numbers above), not here.
"""

from __future__ import annotations

import math
import re
from pathlib import Path

GAME = Path(__file__).resolve().parents[1] / "game"


def _constant(text: str, name: str) -> float:
    match = re.search(rf"^const {name} := ([-0-9.]+)", text, re.M)
    assert match, name
    return float(match.group(1))


def test_the_photo_sun_lines_up_with_the_sun_light() -> None:
    builder = (GAME / "slices" / "pool" / "build_pool.gd").read_text(encoding="utf-8")
    scene = (GAME / "slices" / "pool" / "pool.tscn").read_text(encoding="utf-8")
    sun_u = _constant(builder, "SKY_SUN_U")
    rotation = re.search(r"sky_rotation = Vector3\(0, ([-0-9.e]+), 0\)", scene)
    assert rotation
    yaw = float(rotation.group(1))
    sun = scene[scene.index('[node name="Sun" type="DirectionalLight3D"') :]
    basis = [float(v) for v in re.search(r"transform = Transform3D\(([^)]*)\)", sun).group(1).split(",")[:9]]  # type: ignore[union-attr]
    toward_light = (basis[2], basis[5], basis[8])  # the basis z column (rows are written out)
    light_azimuth = math.atan2(toward_light[0], -toward_light[2])
    # L has azimuth sun_u * TAU; d = R_y(yaw) L, and turning by yaw about +Y lowers atan2(x, -z) by yaw.
    photo_azimuth = sun_u * math.tau - yaw
    off = math.degrees(math.remainder(photo_azimuth - light_azimuth, math.tau))
    print(f"photo sun is {off:+.2f} degrees from the Sun light")
    assert abs(off) < 1.0
