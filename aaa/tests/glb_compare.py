"""What two .glb files or pictures hold, compared instead of their bytes.

Another Blender writes the same piece with another ``asset.generator`` string, and may round a float differently or
split a vertex the other way. None of that is a change to the model, so files are compared decoded: names, nodes and
materials from the JSON, triangles corner by corner in face order, pictures by pixel. Another diagonal through a quad
or another UV axis is a difference, whatever caused it.
"""

from __future__ import annotations

import io
import json
import math
import struct
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image

# Positions and UVs are float32 metres up to about 8, where one rounding step is 5e-7: this allows twenty, and is
# still a hundredth of a millimetre. A normal comes from differences of positions, so slivers magnify a step:
# rounding every coordinate of the hall kits the other way turned some by 0.012 (measured). 0.02 is one degree.
TOLERANCE = {"POSITION": 1e-5, "NORMAL": 0.02}
OTHER = 1e-5
# Of 255. NumPy without AVX-512 takes other code paths, which round one pixel in a drawn decal one level off.
PIXEL = 1

COMPONENTS = {5120: "<i1", 5121: "<u1", 5122: "<i2", 5123: "<u2", 5125: "<u4", 5126: "<f4"}
WIDTH = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}
# How the content is packed. The decoded triangles and pictures stand in for these.
PACKING = ("accessors", "bufferViews", "buffers", "images", "meshes")


class Glb:
    def __init__(self, path: Path) -> None:
        data = path.read_bytes()
        length = struct.unpack_from("<I", data, 12)[0]
        self.json: dict[str, Any] = json.loads(data[20 : 20 + length])
        self.blob = data[28 + length :]

    def accessor(self, index: int) -> np.ndarray:
        accessor = self.json["accessors"][index]
        assert "sparse" not in accessor, "sparse accessors are not read here"
        view = self.json["bufferViews"][accessor["bufferView"]]
        assert "byteStride" not in view, "interleaved buffers are not read here"
        start = view.get("byteOffset", 0) + accessor.get("byteOffset", 0)
        shape = (accessor["count"], WIDTH[accessor["type"]])
        return np.frombuffer(self.blob, COMPONENTS[accessor["componentType"]], shape[0] * shape[1], start).reshape(
            shape
        )

    def corners(self, primitive: dict[str, Any]) -> dict[str, np.ndarray]:
        """Every attribute at every triangle corner, so neither vertex order nor vertex splits matter."""
        indices = self.accessor(primitive["indices"])[:, 0]
        return {name: self.accessor(i)[indices].astype(np.float64) for name, i in primitive["attributes"].items()}

    def picture(self, image: dict[str, Any]) -> np.ndarray:
        view = self.json["bufferViews"][image["bufferView"]]
        start = view.get("byteOffset", 0)
        with Image.open(io.BytesIO(self.blob[start : start + view["byteLength"]])) as picture:
            return np.asarray(picture.convert("RGBA"))

    def described(self) -> dict[str, Any]:
        """The JSON without how it is packed and which exporter wrote it."""
        kept = {key: value for key, value in self.json.items() if key not in PACKING}
        kept["asset"] = {key: value for key, value in self.json["asset"].items() if key != "generator"}
        kept["images"] = [_without(image, "bufferView") for image in self.json.get("images", [])]
        kept["meshes"] = [
            {**mesh, "primitives": [_without(p, "attributes", "indices") for p in mesh["primitives"]]}
            for mesh in self.json.get("meshes", [])
        ]
        return kept


def glb_differences(first: Path, second: Path) -> list[str]:
    """How the two models differ, one line each; empty when they are the same model."""
    a, b = Glb(first), Glb(second)
    found = _json_differences(a.described(), b.described(), "")
    if found:  # the lists below may not pair up
        return found
    for mesh_a, mesh_b in zip(a.json.get("meshes", []), b.json.get("meshes", []), strict=True):
        for i, (one, two) in enumerate(zip(mesh_a["primitives"], mesh_b["primitives"], strict=True)):
            where = f"{mesh_a['name']}[{i}]"
            corners_a, corners_b = a.corners(one), b.corners(two)
            if corners_a.keys() != corners_b.keys():
                found.append(f"{where}: attributes {sorted(corners_a)} != {sorted(corners_b)}")
                continue
            for name, values in corners_a.items():
                found += _array_differences(values, corners_b[name], TOLERANCE.get(name, OTHER), f"{where} {name}")
    for i, (one, two) in enumerate(zip(a.json.get("images", []), b.json.get("images", []), strict=True)):
        found += _pixel_differences(a.picture(one), b.picture(two), f"image {one.get('name', i)}")
    return found


def picture_differences(first: Path, second: Path) -> list[str]:
    """How the pixels of two picture files differ; empty when no channel is off by more than ``PIXEL``."""
    with Image.open(first) as a, Image.open(second) as b:
        if a.mode != b.mode:
            return [f"mode {a.mode} != {b.mode}"]
        return _pixel_differences(np.asarray(a), np.asarray(b), first.name)


def _pixel_differences(a: np.ndarray, b: np.ndarray, where: str) -> list[str]:
    return _array_differences(a.astype(int), b.astype(int), PIXEL, where)


def _without(item: dict[str, Any], *keys: str) -> dict[str, Any]:
    return {key: value for key, value in item.items() if key not in keys}


def _array_differences(a: np.ndarray, b: np.ndarray, tolerance: float, where: str) -> list[str]:
    if a.shape != b.shape:
        return [f"{where}: shape {a.shape} != {b.shape}"]
    off = np.abs(a - b)
    wrong = ~(off <= tolerance)  # this way round a NaN is wrong too
    return [f"{where}: {int(wrong.sum())} values off, the worst by {off.max():.3g}"] if wrong.any() else []


def _json_differences(a: Any, b: Any, where: str) -> list[str]:
    if isinstance(a, dict) and isinstance(b, dict) and a.keys() == b.keys():
        return [line for key in a for line in _json_differences(a[key], b[key], f"{where}/{key}")]
    if isinstance(a, list) and isinstance(b, list) and len(a) == len(b):
        return [
            line for i, pair in enumerate(zip(a, b, strict=True)) for line in _json_differences(*pair, f"{where}/{i}")
        ]
    if isinstance(a, float | int) and isinstance(b, float | int):
        return [] if math.isclose(a, b, rel_tol=0, abs_tol=OTHER) else [f"{where}: {a} != {b}"]
    return [] if a == b else [f"{where}: {a} != {b}"]
