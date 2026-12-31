"""Writes a binary glTF of a few textured parts, and checks one for contents no model should have.

Small on purpose: positions, normals, UVs, embedded images."""

from __future__ import annotations

import io
import json
import struct
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image

FLOAT, UINT = 5126, 5125
WIDTHS = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT2": 4, "MAT3": 9, "MAT4": 16}


@dataclass(frozen=True)
class Part:
    """One material's triangles, a vertex per row."""

    points: np.ndarray
    normals: np.ndarray
    uvs: np.ndarray
    triangles: np.ndarray
    second_uvs: np.ndarray | None = None


@dataclass(frozen=True)
class Surface:
    """A part and what it is made of."""

    name: str
    part: Part
    albedo: Image.Image
    normal: Image.Image
    roughness: float = 0.85
    cut_out: bool = False


def write(path: Path, name: str, surfaces: list[Surface]) -> None:
    blob = bytearray()
    views: list[dict[str, Any]] = []
    accessors: list[dict[str, Any]] = []
    images: list[dict[str, Any]] = []

    def view(raw: bytes) -> int:
        blob.extend(b"\0" * (-len(blob) % 4))
        views.append({"buffer": 0, "byteOffset": len(blob), "byteLength": len(raw)})
        blob.extend(raw)
        return len(views) - 1

    def add(data: np.ndarray, kind: str, component: int, **more: Any) -> int:
        entry = {"bufferView": view(data.tobytes()), "componentType": component, "type": kind}
        accessors.append({**entry, "count": data.size if kind == "SCALAR" else len(data), **more})
        return len(accessors) - 1

    def picture(image: Image.Image, label: str) -> int:
        out = io.BytesIO()
        if image.mode == "RGBA":
            image.save(out, "PNG", optimize=True)
        else:
            image.convert("RGB").save(out, "JPEG", quality=92, subsampling=0)
        kind = "image/png" if image.mode == "RGBA" else "image/jpeg"
        images.append({"name": label, "mimeType": kind, "bufferView": view(out.getvalue())})
        return len(images) - 1

    primitives, materials = [], []
    for index, surface in enumerate(surfaces):
        points = surface.part.points.astype(np.float32)
        bounds = {"min": points.min(axis=0).tolist(), "max": points.max(axis=0).tolist()}
        attributes = {
            "POSITION": add(points, "VEC3", FLOAT, **bounds),
            "NORMAL": add(surface.part.normals.astype(np.float32), "VEC3", FLOAT),
            "TEXCOORD_0": add(surface.part.uvs.astype(np.float32), "VEC2", FLOAT),
        }
        if surface.part.second_uvs is not None:
            attributes["TEXCOORD_1"] = add(surface.part.second_uvs.astype(np.float32), "VEC2", FLOAT)
        primitives.append(
            {
                "attributes": attributes,
                "indices": add(surface.part.triangles.astype(np.uint32).reshape(-1), "SCALAR", UINT),
                "material": index,
            }
        )
        look: dict[str, Any] = {
            "name": surface.name,
            "pbrMetallicRoughness": {
                "baseColorTexture": {"index": picture(surface.albedo, f"{surface.name}_albedo")},
                "metallicFactor": 0.0,
                "roughnessFactor": surface.roughness,
            },
            "normalTexture": {"index": picture(surface.normal, f"{surface.name}_normal")},
        }
        if surface.cut_out:
            look |= {"alphaMode": "MASK", "alphaCutoff": 0.5, "doubleSided": True}
        materials.append(look)
    blob.extend(b"\0" * (-len(blob) % 4))
    document = {
        "asset": {"version": "2.0", "generator": "aaa grow-tree"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0, "name": name}],
        "meshes": [{"name": name, "primitives": primitives}],
        "materials": materials,
        "samplers": [{"wrapS": 10497, "wrapT": 10497}],
        "textures": [{"source": index, "sampler": 0} for index in range(len(images))],
        "images": images,
        "buffers": [{"byteLength": len(blob)}],
        "bufferViews": views,
        "accessors": accessors,
    }
    text = json.dumps(document, separators=(",", ":")).encode()
    text += b" " * (-len(text) % 4)
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as file:
        file.write(struct.pack("<4sII", b"glTF", 2, 12 + 8 + len(text) + 8 + len(blob)))
        file.write(struct.pack("<II", len(text), 0x4E4F534A) + text)
        file.write(struct.pack("<II", len(blob), 0x004E4942) + bytes(blob))


def problems(path: Path) -> list[str]:
    """What is wrong with a .glb that Godot 4.7.2 may still import without an error: a mesh without triangles, or
    vertex data that is not finite. Also says when the file cannot be read at all."""
    data = path.read_bytes()
    try:
        magic, _, total = struct.unpack_from("<4sII", data)
        length = struct.unpack_from("<I", data, 12)[0]
        if magic != b"glTF" or total != len(data):
            return [f"not a whole binary glTF file ({len(data)} bytes)"]
        gltf = json.loads(data[20 : 20 + length])
        blob = data[28 + length :]
        meshes = [gltf["meshes"][node["mesh"]] for node in gltf.get("nodes", []) if "mesh" in node]
        if not meshes:
            return ["no mesh"]
        found = []
        for mesh in meshes:
            for primitive in mesh["primitives"]:
                attributes = primitive["attributes"]
                corners = gltf["accessors"][primitive.get("indices", attributes["POSITION"])]["count"]
                if corners < 3:
                    found.append(f"{mesh.get('name', 'a mesh')} has a part without triangles")
                found += [
                    f"{mesh.get('name', 'a mesh')} has {name} values that are not finite numbers"
                    for name, index in attributes.items()
                    if not _finite(gltf, blob, index)
                ]
        return found
    except (struct.error, ValueError, KeyError, IndexError, TypeError) as error:
        return [f"unreadable: {error!r}"]


def _finite(gltf: dict[str, Any], blob: bytes, index: int) -> bool:
    accessor = gltf["accessors"][index]
    if accessor["componentType"] != FLOAT:
        return True
    view = gltf["bufferViews"][accessor["bufferView"]]
    start = view.get("byteOffset", 0) + accessor.get("byteOffset", 0)
    width = WIDTHS[accessor["type"]]
    values = np.ndarray(
        (accessor["count"], width), "<f4", blob, start, (view.get("byteStride", 4 * width), 4)
    )  # raises TypeError when the buffer is too short
    return bool(np.isfinite(values).all())
