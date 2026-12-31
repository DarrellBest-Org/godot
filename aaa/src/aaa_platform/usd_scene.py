"""Reads a USD stage as a tree of nodes, meshes and materials in glTF's space (metres, Y up).

Composition is Pixar's own (the ``usd-core`` package): references, payloads, variants, inherits and instances arrive
resolved. This module decides what is drawn (visible, purpose default or render), turns every shape into triangles with
one vertex per different corner, and keeps the prim path on every node so that nothing can go missing unnoticed.
"""

from __future__ import annotations

import math
import re
from collections import Counter
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import numpy as np
from numpy.typing import NDArray
from pxr import Gf, Tf, Usd, UsdGeom, UsdLux, UsdShade

from aaa_platform.errors import AaaError
from aaa_platform.usd_materials import Look, MaterialReader, has_preview_surface, with_sides

Floats = NDArray[np.float64]
Ints = NDArray[np.int64]
TIME = Usd.TimeCode.EarliestTime()
SEGMENTS = 48  # round a sphere, cylinder, cone or capsule: 0.2 % off a true circle
DRAWN = (UsdGeom.Tokens.default_, UsdGeom.Tokens.render)
Y_UP = np.identity(4)
Z_UP = np.array([[1.0, 0, 0, 0], [0, 0, -1, 0], [0, 1, 0, 0], [0, 0, 0, 1]])  # row vectors: (x, y, z) -> (x, z, -y)


@dataclass
class Group:
    """The triangles of a mesh that share a material; every array has one row per vertex."""

    look: Look | None
    points: Floats
    normals: Floats
    uvs: Floats | None
    colors: Floats | None
    triangles: Ints


@dataclass
class Camera:
    yfov: float
    aspect: float
    near: float
    far: float


@dataclass
class Node:
    path: str
    name: str
    matrix: Floats
    children: list[Node] = field(default_factory=list)
    mesh: str | None = None
    camera: Camera | None = None


@dataclass
class Scene:
    roots: list[Node]
    meshes: dict[str, list[Group]]
    inventory: list[dict[str, Any]]  # every drawn mesh: path, triangles, materials, surfaces
    materials: list[str]
    unread_materials: dict[str, str]
    excluded: dict[str, str]  # meshes left out on purpose, and why
    skipped: dict[str, int]  # prim types this importer does not carry, and how many
    warnings: list[str]
    layers: list[str]


@dataclass
class _Shape:
    """A gprim as polygons: values per corner, and the face each triangle came from."""

    points: Floats
    normals: Floats
    triangles: Ints  # rows of three corner numbers
    face_of: Ints
    corner_points: Ints
    corner_faces: Ints
    faces: int
    uvs: Floats | None = None


@dataclass
class Sight:
    """How the file itself says to look at it: its cameras and its distant lights, in glTF's space."""

    cameras: dict[str, float]  # prim path: width over height
    lights: list[dict[str, Any]]
    extent: float  # the diagonal of everything drawn, in metres


def read(path: Path, readable: Callable[[Path], Path]) -> Scene:
    stage, layers = _open(path, readable)
    return _Reader(stage, MaterialReader(readable)).run(layers)


def sight(path: Path, readable: Callable[[Path], Path]) -> Sight:
    stage, _ = _open(path, readable)
    reader = _Reader(stage, MaterialReader(readable))
    cameras, lights = {}, []
    for prim in stage.Traverse():
        if prim.IsA(UsdGeom.Camera) and (camera := reader._camera(prim)):
            cameras[str(prim.GetPath())] = camera.aspect
        elif prim.IsA(UsdLux.DistantLight):
            light = UsdLux.DistantLight(prim)
            toward = np.array(reader.world.GetLocalToWorldTransform(prim))[2, :3] @ reader.turn[:3, :3]
            strength = light.GetIntensityAttr().Get(TIME) * 2.0 ** light.GetExposureAttr().Get(TIME)
            color = [float(value) for value in light.GetColorAttr().Get(TIME)]
            lights.append({"toward": _unit(toward).tolist(), "color": color, "irradiance": strength})
    box = UsdGeom.BBoxCache(TIME, list(DRAWN)).ComputeWorldBound(stage.GetPseudoRoot()).ComputeAlignedRange()
    return Sight(cameras, lights, float(box.GetSize().GetLength()) * reader.unit)


def _open(path: Path, readable: Callable[[Path], Path]) -> tuple[Usd.Stage, list[str]]:
    try:
        stage = Usd.Stage.Open(str(path))
    except Tf.ErrorException as error:
        raise AaaError("bad_usd", f"Cannot open {path}: {_first_line(error)}") from None
    layers = [Path(layer.realPath) for layer in stage.GetUsedLayers() if layer.realPath]
    for layer in layers:
        readable(layer)
    # A reference that does not resolve is a piece of the scene that would vanish without a word. MaterialX files are
    # the exception: usd-core cannot open them, and their materials are counted as lost one by one (_unresolved).
    broken = [str(error) for error in stage.GetCompositionErrors() if ".mtlx@" not in str(error)]
    if broken:
        raise AaaError("usd_incomplete", f"{path.name} refers to things that cannot be found.", errors=broken[:20])
    return stage, [str(layer) for layer in layers]


class _Reader:
    def __init__(self, stage: Usd.Stage, materials: MaterialReader) -> None:
        self.stage = stage
        self.reader = materials
        self.unit = UsdGeom.GetStageMetersPerUnit(stage)
        self.turn = Z_UP if UsdGeom.GetStageUpAxis(stage) == UsdGeom.Tokens.z else Y_UP
        self.world = UsdGeom.XformCache(TIME)
        self.meshes: dict[str, list[Group]] = {}
        self.looks: dict[tuple[str, bool], Look] = {}
        self.first_path: dict[str, str] = {}  # a material shared by instances: its path in the first of them
        self.inventory: list[dict[str, Any]] = []
        self.excluded: dict[str, str] = {}
        self.skipped: Counter[str] = Counter()
        self.subdivided: list[str] = []
        self.warnings: list[str] = []

    def run(self, layers: list[str]) -> Scene:
        roots = [node for prim in self.stage.GetPseudoRoot().GetChildren() if (node := self._node(prim, ""))]
        if self.subdivided:
            count, first = len(self.subdivided), ", ".join(self.subdivided[:3])
            self.warnings.append(f"{count} subdivision surfaces come in as their control mesh, not subdivided: {first}")
        if self.stage.GetEndTimeCode() > self.stage.GetStartTimeCode():
            self.warnings.append("the scene is animated: only its first frame is imported")
        return Scene(
            roots=roots,
            meshes=self.meshes,
            inventory=self.inventory,
            materials=sorted({material for mesh in self.inventory for material in mesh["materials"]}),
            unread_materials=self.reader.unread,
            excluded=self.excluded,
            skipped=dict(self.skipped),
            warnings=list(dict.fromkeys(self.warnings + self.reader.warnings)),
            layers=layers,
        )

    # ---- the tree

    def _node(self, prim: Usd.Prim, parent: str, placed: Floats | None = None) -> Node | None:
        """The prim and what is drawn below it, or None when that is nothing."""
        path = f"{parent}/{prim.GetName()}"
        why = _hidden(prim)
        if why == "invisible" or not prim.IsActive():
            self._exclude(prim, path, why)
            return None
        node = Node(path, prim.GetName(), self._local(prim) if placed is None else placed)
        if why is None and prim.IsA(UsdGeom.Gprim):
            self._gprim(prim, node)
        elif why is not None and prim.IsA(UsdGeom.Gprim):
            self.excluded[path] = why
        elif prim.IsA(UsdGeom.Camera):
            node.camera = self._camera(prim)
            node.matrix = self.turn @ node.matrix
        elif not (prim.IsA(UsdGeom.Xform) or prim.IsA(UsdGeom.Scope) or prim.IsA(UsdGeom.PointInstancer)):
            kind = str(prim.GetTypeName())
            if kind and kind not in ("Material", "GeomSubset"):
                self.skipped[kind] += 1
        if prim.IsA(UsdGeom.PointInstancer):
            node.children = self._instances(UsdGeom.PointInstancer(prim), path)
        elif not prim.IsA(UsdShade.Material):
            below = prim.GetFilteredChildren(Usd.TraverseInstanceProxies())
            node.children = [child for each in below if (child := self._node(each, path))]
        return node if node.children or node.mesh or node.camera else None

    def _exclude(self, prim: Usd.Prim, path: str, why: str | None) -> None:
        for each in Usd.PrimRange(prim, Usd.TraverseInstanceProxies()):
            if each.IsA(UsdGeom.Gprim):
                self.excluded[path + str(each.GetPath())[len(str(prim.GetPath())) :]] = why or "inactive"

    def _local(self, prim: Usd.Prim) -> Floats:
        if not prim.IsA(UsdGeom.Xformable):
            return np.identity(4)
        local, resets = self.world.GetLocalTransformation(prim)
        if resets:
            local = self.world.GetLocalToWorldTransform(prim) * self.world.GetParentToWorldTransform(prim).GetInverse()
        return self._matrix(local)

    def _matrix(self, matrix: Gf.Matrix4d) -> Floats:
        """In metres with Y up: the change of space is taken into the points, so nodes keep a scale of 1."""
        result: Floats = self.turn.T @ np.array(matrix) @ self.turn
        result[3, :3] *= self.unit
        return result

    def _camera(self, prim: Usd.Prim) -> Camera | None:
        frustum = UsdGeom.Camera(prim).GetCamera(TIME).frustum
        if frustum.projectionType != Gf.Frustum.Perspective:
            self.skipped["orthographic Camera"] += 1
            return None
        size, near = frustum.window.GetSize(), frustum.nearFar
        return Camera(2 * math.atan(size[1] / 2), size[0] / size[1], near.min * self.unit, near.max * self.unit)

    def _instances(self, instancer: UsdGeom.PointInstancer, path: str) -> list[Node]:
        prototypes = instancer.GetPrototypesRel().GetForwardedTargets()
        chosen = instancer.GetProtoIndicesAttr().Get(TIME) or []
        places = instancer.ComputeInstanceTransformsAtTime(
            TIME, TIME, UsdGeom.PointInstancer.ExcludeProtoXform, UsdGeom.PointInstancer.IgnoreMask
        )
        shown = instancer.ComputeMaskAtTime(TIME) or [True] * len(chosen)
        nodes = []
        for index, (which, place, visible) in enumerate(zip(chosen, places, shown, strict=True)):
            label = f"{path}[{index}]"
            prototype = self.stage.GetPrimAtPath(prototypes[which])
            if not visible or not prototype:
                self.excluded[f"{label}/{prototypes[which].name}"] = "masked instance" if prototype else "no prototype"
                continue
            child = self._node(prototype, label)
            if child:
                nodes.append(Node(label, f"{instancer.GetPrim().GetName()}_{index}", self._matrix(place), [child]))
        return nodes

    # ---- shapes

    def _gprim(self, prim: Usd.Prim, node: Node) -> None:
        polygons = UsdGeom.Mesh(prim) if prim.IsA(UsdGeom.Mesh) else None
        shape = self._mesh_shape(polygons, node.path) if polygons else _solid(prim)
        if shape is None or not len(shape.triangles):
            self.skipped[str(prim.GetTypeName())] += 1
            return
        sides = bool(UsdGeom.Gprim(prim).GetDoubleSidedAttr().Get(TIME))
        looks = self._looks(prim, shape, sides)
        source = prim.GetPrimInPrototype().GetPath() if prim.IsInstanceProxy() else prim.GetPath()
        key = "|".join([str(source), *(f"{look.path}:{sides}" if look else "" for _, look in looks)])
        if key not in self.meshes:
            self.meshes[key] = [self._group(prim, shape, faces, look, node.path) for faces, look in looks]
        node.mesh = key
        self.inventory.append(
            {
                "path": node.path,
                "triangles": len(shape.triangles),
                "materials": [look.path for _, look in looks if look and look.path not in _DISPLAY],
                "surfaces": [
                    {"material": look.path if look else None, "triangles": int(np.isin(shape.face_of, faces).sum())}
                    for faces, look in looks
                ],
            }
        )

    def _looks(self, prim: Usd.Prim, shape: _Shape, sides: bool) -> list[tuple[Ints, Look | None]]:
        """The faces of each material: the bound subsets, then whatever they leave to the mesh's own. Faces without a
        triangle (holes, lines) draw nothing, so they ask for no material."""
        faces = shape.faces
        left = np.zeros(faces, dtype=bool)
        left[shape.face_of] = True
        found: list[tuple[Ints, Look | None]] = []
        for subset in UsdShade.MaterialBindingAPI(prim).GetMaterialBindSubsets():
            chosen = np.array(subset.GetIndicesAttr().Get(TIME) or [], dtype=np.int64)
            chosen = chosen[(chosen >= 0) & (chosen < faces)]
            chosen = chosen[left[chosen]]
            if chosen.size:
                found.append((chosen, self._look(subset.GetPrim(), sides)))
            left[chosen] = False
        if left.any():
            found.append((np.flatnonzero(left), self._look(prim, sides) or self._display(prim, sides)))
        return found

    def _look(self, prim: Usd.Prim, sides: bool) -> Look | None:
        binding = UsdShade.MaterialBindingAPI(prim)
        material = binding.ComputeBoundMaterial(UsdShade.Tokens.full)[0]
        if not material:
            return self._unresolved(prim, sides)
        if not has_preview_surface(material):  # a renderer's own network: there may be a preview beside it
            preview = binding.ComputeBoundMaterial(UsdShade.Tokens.preview)[0]
            material = preview if preview and has_preview_surface(preview) else material
        owner = material.GetPrim()
        source = str(owner.GetPrimInPrototype().GetPath() if owner.IsInstanceProxy() else owner.GetPath())
        path = self.first_path.setdefault(source, str(owner.GetPath()))
        if (path, sides) not in self.looks:
            other = self.looks.get((path, not sides))
            self.looks[path, sides] = with_sides(other or self.reader.read(material, path), sides)
        return self.looks[path, sides]

    def _unresolved(self, prim: Usd.Prim, sides: bool) -> Look | None:
        """A stand-in for a material that is bound but not there: it has to count as lost, not as no material."""
        while prim and not prim.IsPseudoRoot():
            targets = UsdShade.MaterialBindingAPI(prim).GetDirectBindingRel().GetTargets()
            if targets:
                path = str(targets[0])
                self.reader.unread[path] = "bound to a mesh, but not in the file or in a MaterialX file"
                return self.looks.setdefault((path, sides), Look(path, targets[0].name, double_sided=sides))
            prim = prim.GetParent()
        return None

    def _display(self, prim: Usd.Prim, sides: bool) -> Look | None:
        """A mesh without a material is drawn in its display colour."""
        colour = UsdGeom.PrimvarsAPI(prim).FindPrimvarWithInheritance("displayColor")
        if not colour or not colour.HasAuthoredValue():
            return None
        return self.looks.setdefault(
            (_DISPLAY[0], sides),
            Look(_DISPLAY[0], "display_color", roughness=0.8, color_primvar="displayColor", double_sided=sides),
        )

    def _group(self, prim: Usd.Prim, shape: _Shape, faces: Ints, look: Look | None, path: str) -> Group:
        chosen = np.zeros(shape.faces, dtype=bool)
        chosen[faces] = True
        corners = shape.triangles[chosen[shape.face_of]].reshape(-1)
        points = shape.points[shape.corner_points[corners]]
        columns = [points, shape.normals[corners]]
        uvs = colors = None
        if shape.uvs is not None:
            uvs = shape.uvs[corners]
        else:
            uvs = self._primvar(prim, look.uv_name if look else "st", shape, corners, 2)
        if uvs is None and look and look.textured:
            self.warnings.append(f"{path}: no UVs named {look.uv_name} for its textured material {look.path}")
        if uvs is not None:
            if look:
                uvs = np.column_stack([uvs, np.ones(len(uvs))]) @ look.uv_matrix[:, :2]
            uvs = np.column_stack([uvs[:, 0], 1.0 - uvs[:, 1]])  # USD counts up from the bottom row, glTF down
            columns.append(uvs)
        if look and look.color_primvar:
            colors = self._primvar(prim, look.color_primvar, shape, corners, 3)
            if colors is None:
                self.warnings.append(f"{path}: no primvar {look.color_primvar} for its material {look.path}")
                colors = np.full((len(corners), 3), 0.18)
            columns.append(colors)
        rows = np.column_stack(columns).astype(np.float32)
        _, first, vertex = np.unique(rows, axis=0, return_index=True, return_inverse=True)
        return Group(
            look=look,
            points=(points[first] @ self.turn[:3, :3]) * self.unit,
            normals=shape.normals[corners][first] @ self.turn[:3, :3],
            uvs=None if uvs is None else uvs[first],
            colors=None if colors is None else np.clip(colors[first], 0.0, 1.0),
            triangles=vertex.reshape(-1, 3),
        )

    def _primvar(self, prim: Usd.Prim, name: str, shape: _Shape, corners: Ints, width: int) -> Floats | None:
        primvar = UsdGeom.PrimvarsAPI(prim).FindPrimvarWithInheritance(name)
        if not primvar or not primvar.HasAuthoredValue():
            return None
        values = np.array(primvar.ComputeFlattened(TIME), dtype=np.float64)
        spread = _per_corner(values.reshape(len(values), -1) if values.ndim else values.reshape(1, 1), shape,
                             str(primvar.GetInterpolation()))  # fmt: skip
        if spread is None or spread.shape[1] < width:
            self.warnings.append(f"{prim.GetPath()}: primvar {name} does not fit its mesh and is ignored")
            return None
        return spread[corners, :width]

    def _mesh_shape(self, mesh: UsdGeom.Mesh, path: str) -> _Shape | None:
        points = np.array(mesh.GetPointsAttr().Get(TIME) or [], dtype=np.float64).reshape(-1, 3)
        sizes = np.array(mesh.GetFaceVertexCountsAttr().Get(TIME) or [], dtype=np.int64)
        corners = np.array(mesh.GetFaceVertexIndicesAttr().Get(TIME) or [], dtype=np.int64)
        if not len(points) or not len(sizes):
            self.warnings.append(f"{path}: an empty mesh")
            return None
        if sizes.sum() != len(corners) or corners.min() < 0 or corners.max() >= len(points) or sizes.min() < 0:
            raise AaaError("bad_usd", f"{path} has faces that point at missing points.")
        triangles, face_of = _triangulate(points, sizes, corners)
        holes = np.array(mesh.GetHoleIndicesAttr().Get(TIME) or [], dtype=np.int64)
        kept = ~np.isin(face_of, holes)
        triangles, face_of = triangles[kept], face_of[kept]
        if mesh.GetOrientationAttr().Get(TIME) == UsdGeom.Tokens.leftHanded:
            triangles = triangles[:, ::-1]
        shape = _Shape(
            points, np.empty((0, 3)), triangles, face_of, corners, np.repeat(np.arange(len(sizes)), sizes), len(sizes)
        )
        normals = self._authored_normals(mesh, shape)
        smooth = mesh.GetSubdivisionSchemeAttr().Get(TIME) != UsdGeom.Tokens.none
        if smooth:
            self.subdivided.append(path)
        shape.normals = _face_normals(shape, smooth) if normals is None else normals
        return shape

    def _authored_normals(self, mesh: UsdGeom.Mesh, shape: _Shape) -> Floats | None:
        primvar = UsdGeom.PrimvarsAPI(mesh).GetPrimvar("normals")
        if primvar and primvar.HasAuthoredValue():
            values, interpolation = primvar.ComputeFlattened(TIME), primvar.GetInterpolation()
        else:
            values, interpolation = mesh.GetNormalsAttr().Get(TIME), mesh.GetNormalsInterpolation()
        if not values:
            return None
        rows = np.atleast_1d(np.array(values, dtype=np.float64))
        spread = _per_corner(rows, shape, str(interpolation)) if rows.shape[1:] == (3,) else None
        if spread is None:
            self.warnings.append(f"{mesh.GetPath()}: its normals do not fit its faces and are worked out anew")
            return None
        return _unit(spread)


_DISPLAY = ("displayColor",)


def _hidden(prim: Usd.Prim) -> str | None:
    imageable = UsdGeom.Imageable(prim)
    if not imageable:
        return None
    if imageable.GetVisibilityAttr().Get(TIME) == UsdGeom.Tokens.invisible:
        return "invisible"
    purpose = imageable.ComputePurpose()
    return None if purpose in DRAWN else f"purpose {purpose}"


def _per_corner(values: Floats, shape: _Shape, interpolation: str) -> Floats | None:
    """Values given once, per face, per point or per corner, as one row per corner; None when the count is wrong."""
    index = {
        "constant": np.zeros(len(shape.corner_points), dtype=np.int64),
        "uniform": shape.corner_faces,
        "varying": shape.corner_points,
        "vertex": shape.corner_points,
        "faceVarying": np.arange(len(shape.corner_points)),
    }[interpolation]
    expected = {"constant": 1, "uniform": shape.faces, "faceVarying": len(index)}.get(interpolation, len(shape.points))
    return values[index] if len(values) == expected else None


def _unit(vectors: Floats) -> Floats:
    result: Floats = vectors / np.maximum(np.linalg.norm(vectors, axis=-1, keepdims=True), 1e-12)
    return result


def _face_normals(shape: _Shape, smooth: bool) -> Floats:
    """Flat normals per corner, or each point's average weighted by the area round it."""
    a, b, c = (shape.points[shape.corner_points[shape.triangles[:, i]]] for i in range(3))
    areas = np.cross(b - a, c - a)
    if smooth:
        target, rows = shape.corner_points[shape.triangles], len(shape.points)
    else:
        target, rows = np.repeat(shape.face_of[:, None], 3, axis=1), shape.faces
    total = np.zeros((rows, 3))
    for i in range(3):
        np.add.at(total, target[:, i], areas)
    return _unit(total)[shape.corner_points if smooth else shape.corner_faces]


# ---- triangles


def _triangulate(points: Floats, sizes: Ints, corners: Ints) -> tuple[Ints, Ints]:
    """Rows of three corner numbers and the face of each. Convex faces are cut as fans, all of a size at once; a face
    with a dent is cut ear by ear."""
    starts = np.cumsum(sizes) - sizes
    triangles, faces = [np.empty((0, 3), np.int64)], [np.empty(0, np.int64)]
    for size in np.unique(sizes[sizes >= 3]).tolist():
        these = np.flatnonzero(sizes == size)
        polygon = points[corners[starts[these][:, None] + np.arange(size)]]
        after = np.roll(polygon, -1, axis=1)
        normal = np.cross(polygon, after).sum(axis=1)
        turns = np.einsum("fcx,fx->fc", np.cross(polygon - np.roll(polygon, 1, axis=1), after - polygon), normal)
        dented = (turns < -1e-9 * np.abs(turns).max(axis=1, keepdims=True)).any(axis=1) & (size > 3)
        fan = np.column_stack([np.zeros(size - 2, np.int64), np.arange(1, size - 1), np.arange(2, size)])
        convex = these[~dented]
        triangles.append((starts[convex][:, None, None] + fan).reshape(-1, 3))
        faces.append(np.repeat(convex, size - 2))
        for face, outline, up in zip(these[dented], polygon[dented], normal[dented], strict=True):
            ears = _ears(outline, up)
            triangles.append(starts[face] + ears)
            faces.append(np.full(len(ears), face))
    joined, owner = np.concatenate(triangles), np.concatenate(faces)
    order = np.argsort(owner, kind="stable")
    return joined[order], owner[order]


def _ears(outline: Floats, normal: Floats) -> Ints:
    drop = int(np.argmax(np.abs(normal)))
    flat = np.delete(outline, drop, axis=1) * np.array([1.0, 1.0 if (normal[drop] > 0) == (drop != 1) else -1.0])

    def cross(a: int, b: int, c: int) -> float:
        (ax, ay), (bx, by), (cx, cy) = flat[a], flat[b], flat[c]
        return float((bx - ax) * (cy - ay) - (by - ay) * (cx - ax))

    left, ears = list(range(len(flat))), []
    while len(left) > 3:
        for i in range(len(left)):
            a, b, c = left[i - 1], left[i], left[(i + 1) % len(left)]
            if cross(a, b, c) <= 0:
                continue
            inside = (min(cross(a, b, p), cross(b, c, p), cross(c, a, p)) >= 0 for p in left if p not in (a, b, c))
            if not any(inside):
                break
        else:  # a face that crosses itself has no clean cut: close it as it comes
            i, (a, b, c) = 1, left[:3]
        ears.append((a, b, c))
        del left[i]
    return np.array([*ears, tuple(left)], dtype=np.int64)


# ---- shapes without points of their own


def _solid(prim: Usd.Prim) -> _Shape | None:
    """Cube, Sphere, Cylinder, Cone and Capsule; None for anything else."""
    kind = str(prim.GetTypeName())

    def size(name: str) -> float:
        return float(prim.GetAttribute(name).Get(TIME))

    if kind == "Cube":
        half = size("size") / 2
        signs = np.array([[x, y, z] for x in (-1, 1) for y in (-1, 1) for z in (-1, 1)], dtype=np.float64)
        faces = np.array([[0, 1, 3, 2], [4, 6, 7, 5], [0, 4, 5, 1], [2, 3, 7, 6], [0, 2, 6, 4], [1, 5, 7, 3]])
        shape = _polygons(signs * half, faces)
        shape.normals = _face_normals(shape, smooth=False)
        shape.uvs = np.tile([[0.0, 0.0], [1.0, 0.0], [1.0, 1.0], [0.0, 1.0]], (6, 1))
        return shape
    if kind not in ("Sphere", "Cylinder", "Cone", "Capsule"):
        return None
    radius = size("radius")
    height = 2 * radius if kind == "Sphere" else size("height")
    axis = "Z" if kind == "Sphere" else str(prim.GetAttribute("axis").Get(TIME))
    # Profile from bottom to top: distance from the axis, height, and the normal's two parts.
    if kind in ("Sphere", "Capsule"):
        angles = np.linspace(-math.pi / 2, math.pi / 2, SEGMENTS // 2 + 1)
        middle = 0.0 if kind == "Sphere" else height / 2
        lift = np.where(angles < 0, -middle, middle)
        profile = np.column_stack(
            [np.cos(angles) * radius, np.sin(angles) * radius + lift, np.cos(angles), np.sin(angles)]
        )
        if middle:
            equator = np.array([[radius, -middle, 1.0, 0.0]])
            profile = np.insert(profile, len(angles) // 2, equator, axis=0)
        bands = [profile]
    else:
        top = radius if kind == "Cylinder" else 0.0
        slope = np.array([height, radius - top]) / math.hypot(height, radius - top)
        side = np.array([[radius, -height / 2, *slope], [top, height / 2, *slope]])
        bands = [np.array([[0, -height / 2, 0, -1.0], [radius, -height / 2, 0, -1.0]]), side]
        if top:
            bands.append(np.array([[top, height / 2, 0, 1.0], [0, height / 2, 0, 1.0]]))
    return _lathe(bands, axis)


def _polygons(points: Floats, faces: Ints) -> _Shape:
    count, size = faces.shape
    corners = faces.reshape(-1)
    triangles, face_of = _triangulate(points, np.full(count, size), corners)
    return _Shape(points, np.empty((0, 3)), triangles, face_of, corners, np.repeat(np.arange(count), size), count)


def _lathe(bands: list[Floats], axis: str) -> _Shape:
    turn = np.linspace(0, 2 * math.pi, SEGMENTS + 1)
    turn[-1] = 0.0  # the seam's two sides are one place with two U values
    points, normals, uvs, quads, start = [], [], [], [], 0
    for band in bands:
        rows = len(band)
        around = np.column_stack([np.cos(turn), np.sin(turn)])
        points.append(
            np.dstack([band[:, :1, None] * around[None], np.repeat(band[:, 1:2, None], len(turn), 1)]).reshape(-1, 3)
        )
        normals.append(
            np.dstack([band[:, 2:3, None] * around[None], np.repeat(band[:, 3:4, None], len(turn), 1)]).reshape(-1, 3)
        )
        u, v = np.meshgrid(np.linspace(0, 1, len(turn)), np.linspace(0, 1, rows))
        uvs.append(np.column_stack([u.ravel(), v.ravel()]))
        for row in range(rows - 1):
            low = start + row * len(turn) + np.arange(SEGMENTS)
            quads.append(np.column_stack([low, low + 1, low + len(turn) + 1, low + len(turn)]))
        start += rows * len(turn)
    # The axes X, Y and Z of USD's shapes are turns of one another, so nothing is mirrored.
    order = {"Z": [0, 1, 2], "X": [2, 0, 1], "Y": [1, 2, 0]}[axis]
    placed, faces = np.concatenate(points)[:, order], np.concatenate(quads)
    shape = _polygons(placed, faces)
    a, b, c = (shape.points[shape.corner_points[shape.triangles[:, i]]] for i in range(3))
    kept = np.linalg.norm(np.cross(b - a, c - a), axis=1) > 1e-12 * np.ptp(placed, axis=0).max() ** 2  # at the poles
    shape.triangles, shape.face_of = shape.triangles[kept], shape.face_of[kept]
    shape.normals = np.concatenate(normals)[:, order][shape.corner_points]
    shape.uvs = np.concatenate(uvs)[shape.corner_points]
    return shape


def _first_line(error: Exception) -> str:
    """What went wrong, from between the quotes that follow Pixar's source line."""
    found = re.search(r" : '(.+)", str(error))
    return found[1].strip("' ") if found else "not a USD file"
