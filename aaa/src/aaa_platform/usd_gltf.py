"""Writes a scene read from USD (usd_scene.py) as a binary glTF. Every node carries its prim path in ``extras``, which
Godot keeps as the node's ``extras`` metadata, so an import can be checked prim by prim."""

from __future__ import annotations

import json
import struct
from pathlib import Path
from typing import Any

import numpy as np

from aaa_platform.usd_materials import Look
from aaa_platform.usd_scene import Group, Node, Scene

FLOAT, UINT = 5126, 5125


def write(path: Path, scene: Scene, copyright_line: str) -> dict[str, str]:
    """Writes the file and returns the prim path behind each material name in it."""
    writer = _Writer()
    writer.name_materials([group.look for groups in scene.meshes.values() for group in groups if group.look])
    for key, groups in scene.meshes.items():
        writer.mesh(key, groups)
    roots = [writer.node(node) for node in scene.roots]
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(writer.document(roots, copyright_line))
    return {name: source for source, name in writer.names.items()}


class _Writer:
    def __init__(self) -> None:
        self.blob = bytearray()
        self.lists: dict[str, list[Any]] = {
            name: []
            for name in ("bufferViews", "accessors", "images", "samplers", "textures", "materials", "meshes",
                         "cameras", "nodes")
        }  # fmt: skip
        self.names: dict[str, str] = {}
        self.seen: dict[Any, int] = {}
        self.mesh_index: dict[str, int] = {}
        self.extensions: set[str] = set()

    def name_materials(self, looks: list[Look]) -> None:
        """Names stay as they are in USD, unless two different materials share one."""
        taken: set[str] = set()
        for look in looks:
            if look.path not in self.names:
                name, number = look.name, 2
                while name in taken:
                    name, number = f"{look.name}_{number}", number + 1
                taken.add(name)
                self.names[look.path] = name

    def _add(self, kind: str, entry: Any, key: Any = None) -> int:
        """The entry's index; the same ``key`` twice is one entry."""
        if key is not None and (kind, key) in self.seen:
            return self.seen[kind, key]
        self.lists[kind].append(entry)
        index = len(self.lists[kind]) - 1
        if key is not None:
            self.seen[kind, key] = index
        return index

    def _view(self, raw: bytes) -> int:
        self.blob.extend(b"\0" * (-len(self.blob) % 4))
        entry = {"buffer": 0, "byteOffset": len(self.blob), "byteLength": len(raw)}
        self.blob.extend(raw)
        return self._add("bufferViews", entry)

    def _accessor(self, data: np.ndarray, kind: str, component: int, **more: Any) -> int:
        entry = {"bufferView": self._view(data.tobytes()), "componentType": component, "count": len(data), "type": kind}
        return self._add("accessors", {**entry, **more})

    def _texture(self, png: bytes, wrap: tuple[int, int], name: str) -> dict[str, int]:
        if ("images", png) not in self.seen:  # Godot names the texture files it extracts after these
            self._add("images", {"name": name, "mimeType": "image/png", "bufferView": self._view(png)}, png)
        sampler = {"wrapS": wrap[0], "wrapT": wrap[1], "magFilter": 9729, "minFilter": 9987}
        entry = {"source": self.seen["images", png], "sampler": self._add("samplers", sampler, wrap)}
        return {"index": self._add("textures", entry, tuple(entry.values()))}

    def _material(self, look: Look) -> int:
        key = (look.path, look.double_sided)
        if ("materials", key) in self.seen:
            return self.seen["materials", key]
        name, wrap = self.names[look.path], look.wrap
        surface: dict[str, Any] = {
            "baseColorFactor": list(look.base_factor),
            "metallicFactor": look.metallic,
            "roughnessFactor": look.roughness,
        }
        entry: dict[str, Any] = {"name": name, "pbrMetallicRoughness": surface}
        if look.base_image:
            surface["baseColorTexture"] = self._texture(look.base_image, wrap, f"{name}_base")
        if look.orm_image:
            surface["metallicRoughnessTexture"] = self._texture(look.orm_image, wrap, f"{name}_orm")
            if look.occlusion:
                entry["occlusionTexture"] = self._texture(look.orm_image, wrap, f"{name}_orm")
        if look.normal_image:
            entry["normalTexture"] = self._texture(look.normal_image, wrap, f"{name}_normal")
        if any(look.emissive):
            strength = max(1.0, *look.emissive)
            entry["emissiveFactor"] = [value / strength for value in look.emissive]
            if strength > 1:
                self.extensions.add("KHR_materials_emissive_strength")
                entry["extensions"] = {"KHR_materials_emissive_strength": {"emissiveStrength": strength}}
            if look.emissive_image:
                entry["emissiveTexture"] = self._texture(look.emissive_image, wrap, f"{name}_emission")
        if look.alpha_mode != "OPAQUE":
            entry["alphaMode"] = look.alpha_mode
        if look.alpha_mode == "MASK":
            entry["alphaCutoff"] = look.alpha_cutoff
        if look.double_sided:
            entry["doubleSided"] = True
        return self._add("materials", entry, key)

    def mesh(self, key: str, groups: list[Group]) -> None:
        primitives = []
        for group in groups:
            points = group.points.astype(np.float32)
            bounds = {"min": points.min(axis=0).tolist(), "max": points.max(axis=0).tolist()}
            attributes = {
                "POSITION": self._accessor(points, "VEC3", FLOAT, **bounds),
                "NORMAL": self._accessor(group.normals.astype(np.float32), "VEC3", FLOAT),
            }
            if group.uvs is not None:
                attributes["TEXCOORD_0"] = self._accessor(group.uvs.astype(np.float32), "VEC2", FLOAT)
            if group.colors is not None:
                attributes["COLOR_0"] = self._accessor(group.colors.astype(np.float32), "VEC3", FLOAT)
            triangles = group.triangles.astype(np.uint32).reshape(-1)
            primitive = {"attributes": attributes, "indices": self._accessor(triangles, "SCALAR", UINT)}
            if group.look:
                primitive["material"] = self._material(group.look)
            primitives.append(primitive)
        name = key.split("|", 1)[0].rsplit("/", 1)[-1]
        self.mesh_index[key] = self._add("meshes", {"name": name, "primitives": primitives})

    def node(self, node: Node) -> int:
        entry: dict[str, Any] = {"name": node.name, "extras": {"usd_path": node.path}}
        if not np.array_equal(node.matrix, np.identity(4)):
            entry["matrix"] = node.matrix.reshape(-1).tolist()
        if node.mesh is not None:
            entry["mesh"] = self.mesh_index[node.mesh]
        if node.camera is not None:
            lens = {"yfov": node.camera.yfov, "aspectRatio": node.camera.aspect}
            lens |= {"znear": node.camera.near, "zfar": node.camera.far}
            entry["camera"] = self._add("cameras", {"type": "perspective", "perspective": lens})
        if node.children:
            entry["children"] = [self.node(child) for child in node.children]
        return self._add("nodes", entry)

    def document(self, roots: list[int], copyright_line: str) -> bytes:
        self.blob.extend(b"\0" * (-len(self.blob) % 4))
        asset = {"version": "2.0", "generator": "aaa usd-import"}
        if copyright_line:
            asset["copyright"] = copyright_line
        document: dict[str, Any] = {"asset": asset, "scene": 0, "scenes": [{"nodes": roots}]}
        document |= {name: entries for name, entries in self.lists.items() if entries}
        document["buffers"] = [{"byteLength": len(self.blob)}]
        if self.extensions:
            document["extensionsUsed"] = sorted(self.extensions)
        text = json.dumps(document, separators=(",", ":")).encode()
        text += b" " * (-len(text) % 4)
        total = 12 + 8 + len(text) + 8 + len(self.blob)
        header = struct.pack("<4sII", b"glTF", 2, total)
        return b"".join(
            [
                header,
                struct.pack("<II", len(text), 0x4E4F534A),
                text,
                struct.pack("<II", len(self.blob), 0x004E4942),
                self.blob,
            ]
        )
