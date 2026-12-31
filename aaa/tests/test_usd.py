"""USD import (usd_scene.py, usd_materials.py, usd_gltf.py, usd_import.py; CLI usd-import and usd-compare).

tests/data/usd_reference is a scene written for this by its author.py, with an inventory written by hand
(expected.json) and a source render by Cycles through Blender's own USD importer (source.png)."""

from __future__ import annotations

import dataclasses
import json
import shutil
import struct
import subprocess
import sys
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

pytest.importorskip("pxr", reason="needs usd-core (pip install 'aaa-platform[usd]')")
from pxr import Gf, Sdf, Usd, UsdGeom, UsdShade, UsdUtils

from aaa_platform import cli, usd_gltf, usd_import, usd_scene
from aaa_platform.compare import compare
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
REFERENCE = ROOT / "tests" / "data" / "usd_reference"
SCENE = REFERENCE / "scene.usda"
EXPECTED = json.loads((REFERENCE / "expected.json").read_text(encoding="utf-8"))
ADDON = Path("addons") / "aaa_assets"


def _any(path: Path) -> Path:
    return path


def _read(path: Path) -> usd_scene.Scene:
    return usd_scene.read(path, _any)


def _stage(path: Path, unit: float = 1.0, up: str = "Y") -> Usd.Stage:
    stage = Usd.Stage.CreateNew(str(path))
    UsdGeom.SetStageMetersPerUnit(stage, unit)
    UsdGeom.SetStageUpAxis(stage, up)
    return stage


def _mesh(stage: Usd.Stage, path: str, points: list, sizes: list[int], corners: list[int]) -> UsdGeom.Mesh:
    mesh = UsdGeom.Mesh.Define(stage, path)
    mesh.CreatePointsAttr(points)
    mesh.CreateFaceVertexCountsAttr(sizes)
    mesh.CreateFaceVertexIndicesAttr(corners)
    mesh.CreateSubdivisionSchemeAttr("none")
    return mesh


def _square(stage: Usd.Stage, path: str) -> UsdGeom.Mesh:
    mesh = _mesh(stage, path, [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0)], [4], [0, 1, 2, 3])
    st = UsdGeom.PrimvarsAPI(mesh).CreatePrimvar("st", Sdf.ValueTypeNames.TexCoord2fArray, "vertex")
    st.Set([(0, 0), (1, 0), (1, 1), (0, 1)])
    return mesh


def _material(stage: Usd.Stage, path: str, mesh: UsdGeom.Mesh | None = None) -> UsdShade.Shader:
    material = UsdShade.Material.Define(stage, path)
    surface = UsdShade.Shader.Define(stage, f"{path}/Surface")
    surface.CreateIdAttr("UsdPreviewSurface")
    material.CreateSurfaceOutput().ConnectToSource(surface.ConnectableAPI(), "surface")
    if mesh:
        UsdShade.MaterialBindingAPI.Apply(mesh.GetPrim()).Bind(material)
    return surface


def _texture(surface: UsdShade.Shader, target: str, file: str, channel: str = "rgb", **values: Any) -> None:
    stage, root = surface.GetPrim().GetStage(), surface.GetPath().GetParentPath()
    node = UsdShade.Shader.Define(stage, root.AppendChild(f"T_{target}"))
    node.CreateIdAttr("UsdUVTexture")
    node.CreateInput("file", Sdf.ValueTypeNames.Asset).Set(file)
    for name, value in values.items():
        kind = Sdf.ValueTypeNames.Token if isinstance(value, str) else Sdf.ValueTypeNames.Float4
        node.CreateInput(name, kind).Set(value)
    reader = UsdShade.Shader.Define(stage, root.AppendChild("UV"))
    reader.CreateIdAttr("UsdPrimvarReader_float2")
    reader.CreateInput("varname", Sdf.ValueTypeNames.String).Set("st")
    result = reader.CreateOutput("result", Sdf.ValueTypeNames.Float2)
    node.CreateInput("st", Sdf.ValueTypeNames.Float2).ConnectToSource(result)
    output = Sdf.ValueTypeNames.Float3 if channel == "rgb" else Sdf.ValueTypeNames.Float
    surface.CreateInput(target, output).ConnectToSource(node.CreateOutput(channel, output))


def _only(scene: usd_scene.Scene) -> usd_scene.Group:
    (groups,) = scene.meshes.values()
    (group,) = groups
    return group


def _pixel(png: bytes | None) -> tuple[int, ...]:
    import io

    assert png is not None
    pixel = Image.open(io.BytesIO(png)).getpixel((0, 0))
    assert isinstance(pixel, tuple)
    return pixel


def _volume(group: usd_scene.Group) -> float:
    a, b, c = (group.points[group.triangles[:, i]] for i in range(3))
    return float(np.einsum("ij,ij->i", a, np.cross(b, c)).sum() / 6)


# ---- the reference scene


def test_the_reference_scene_is_what_its_script_writes(tmp_path: Path) -> None:
    subprocess.run([sys.executable, str(REFERENCE / "author.py"), str(tmp_path)], check=True)
    written = {path.relative_to(tmp_path): path.read_bytes() for path in tmp_path.rglob("*") if path.is_file()}
    assert len(written) == 9
    for name, data in written.items():
        assert (REFERENCE / name).read_bytes().replace(b"\r\n", b"\n") == data.replace(b"\r\n", b"\n"), name


def test_every_mesh_and_material_of_the_reference_scene_is_read() -> None:
    scene = _read(SCENE)
    assert sorted(mesh["path"] for mesh in scene.inventory) == sorted(EXPECTED["meshes"])
    users: dict[str, list[str]] = {}
    for mesh in scene.inventory:
        for material in mesh["materials"]:
            users.setdefault(material, []).append(mesh["path"])
    assert {k: sorted(v) for k, v in users.items()} == {k: sorted(v) for k, v in EXPECTED["materials"].items()}
    assert [mesh["path"] for mesh in scene.inventory if not mesh["materials"]] == EXPECTED["no_material"]
    assert scene.excluded == EXPECTED["excluded"]
    assert scene.unread_materials == {} and scene.warnings == []


def test_meshes_land_where_usd_puts_them() -> None:
    """World bounds against Pixar's own, in metres with Y up: units, axes, nesting, mirrors and references."""
    stage = Usd.Stage.Open(str(SCENE))
    cache = UsdGeom.BBoxCache(Usd.TimeCode.Default(), ["default"])
    scene = _read(SCENE)
    ours: dict[str, tuple[np.ndarray, np.ndarray]] = {}

    def walk(node: usd_scene.Node, above: np.ndarray) -> None:
        world = node.matrix @ above
        if node.mesh:
            points = np.concatenate([group.points for group in scene.meshes[node.mesh]])
            placed = points @ world[:3, :3] + world[3, :3]
            ours[node.path] = placed.min(axis=0), placed.max(axis=0)
        for child in node.children:
            walk(child, world)

    for root in scene.roots:
        walk(root, np.identity(4))
    checked = 0
    for path, (low, high) in ours.items():
        if "[" in path:
            continue
        # Exact points, not the turned box of the local bounds that BBoxCache gives.
        prim = stage.GetPrimAtPath(path)
        if not prim.IsA(UsdGeom.Mesh):
            continue
        matrix = np.array(UsdGeom.XformCache().GetLocalToWorldTransform(prim))
        points = np.array(UsdGeom.Mesh(prim).GetPointsAttr().Get()) @ matrix[:3, :3] + matrix[3, :3]
        turned = np.column_stack([points[:, 0], points[:, 2], -points[:, 1]]) * 0.01
        assert np.allclose(low, turned.min(axis=0), atol=1e-6) and np.allclose(high, turned.max(axis=0), atol=1e-6)
        checked += 1
    assert checked == 13
    pebbles = cache.ComputeWorldBound(stage.GetPrimAtPath("/World/Pebbles")).ComputeAlignedRange()
    top = max(high[1] for path, (_, high) in ours.items() if "Pebbles[" in path)
    assert top == pytest.approx(pebbles.GetMax()[2] * 0.01, abs=1e-6)


def test_a_model_is_the_same_bytes_every_time(tmp_path: Path) -> None:
    for name in ("a.glb", "b.glb"):
        usd_gltf.write(tmp_path / name, _read(SCENE), "")
    assert (tmp_path / "a.glb").read_bytes() == (tmp_path / "b.glb").read_bytes()


# ---- shapes


def test_a_dented_face_is_cut_without_leaving_its_outline(tmp_path: Path) -> None:
    stage = _stage(tmp_path / "s.usda")
    arrow = [(0, 0, 0), (4, 0, 0), (4, 4, 0), (2, 1, 0), (0, 4, 0)]  # a fan from any corner but the dent overlaps
    _mesh(stage, "/Arrow", arrow, [5], [1, 2, 3, 4, 0])
    stage.Save()
    group = _only(_read(tmp_path / "s.usda"))
    a, b, c = (group.points[group.triangles[:, i]] for i in range(3))
    areas = np.cross(b - a, c - a)[:, 2] / 2
    assert (areas > 0).all() and areas.sum() == pytest.approx(16 - 6)
    assert np.allclose(group.normals, (0, 0, 1))


VOLUMES = {"Cube": 8.0, "Sphere": 4.18879, "Cylinder": 6.28319, "Cone": 2.09440, "Capsule": 10.47198}


@pytest.mark.parametrize("axis", ["X", "Y", "Z"])
@pytest.mark.parametrize(("kind", "volume"), VOLUMES.items())
def test_shapes_without_points_are_closed_and_face_outwards(
    tmp_path: Path, kind: str, volume: float, axis: str
) -> None:
    stage = _stage(tmp_path / "s.usda")
    prim = stage.DefinePrim("/Shape", kind)
    if kind not in ("Cube", "Sphere"):
        for name, value in (("height", 2.0), ("radius", 1.0), ("axis", axis)):
            prim.GetAttribute(name).Set(value)
    stage.Save()
    group = _only(_read(tmp_path / "s.usda"))
    assert _volume(group) == pytest.approx(volume, rel=0.01)
    a, b, c = (group.points[group.triangles[:, i]] for i in range(3))
    facing = np.einsum("ij,ij->i", np.cross(b - a, c - a), group.normals[group.triangles].sum(axis=1))
    assert (facing > 0).all()
    if kind == "Capsule":
        assert np.ptp(group.points, axis=0)["XYZ".index(axis)] == pytest.approx(4.0)


def test_a_left_handed_mesh_is_turned_the_right_way_round() -> None:
    scene = _read(SCENE)
    drum = next(groups for key, groups in scene.meshes.items() if key.startswith("/World/Drum"))
    assert _volume(drum[0]) == pytest.approx(np.pi * 0.38**2 * 0.95, rel=0.01)


def test_values_per_face_and_per_point_reach_the_right_corners(tmp_path: Path) -> None:
    stage = _stage(tmp_path / "s.usda")
    points = [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0), (2, 0, 0), (2, 1, 0)]
    mesh = _mesh(stage, "/Two", points, [4, 4], [0, 1, 2, 3, 1, 4, 5, 2])
    colour = UsdGeom.PrimvarsAPI(mesh).CreatePrimvar("displayColor", Sdf.ValueTypeNames.Color3fArray, "uniform")
    colour.Set([(1, 0, 0), (0, 0, 1)])
    stage.Save()
    group = _only(_read(tmp_path / "s.usda"))
    assert group.colors is not None
    middle = group.points[group.triangles].mean(axis=1)[:, 0]
    seen = group.colors[group.triangles].mean(axis=1)
    assert np.allclose(seen[middle < 1], (1, 0, 0)) and np.allclose(seen[middle > 1], (0, 0, 1))


def test_hidden_instances_and_holes_are_left_out(tmp_path: Path) -> None:
    stage = _stage(tmp_path / "s.usda")
    instancer = UsdGeom.PointInstancer.Define(stage, "/Field")
    square = _square(stage, "/Field/Tile")
    square.CreateFaceVertexCountsAttr([4, 4])
    square.CreateFaceVertexIndicesAttr([0, 1, 2, 3, 0, 1, 2, 3])
    square.CreateHoleIndicesAttr([1])
    instancer.CreatePrototypesRel().SetTargets(["/Field/Tile"])
    instancer.CreateProtoIndicesAttr([0, 0, 0])
    instancer.CreatePositionsAttr([(0, 0, 0), (5, 0, 0), (9, 0, 0)])
    instancer.CreateInvisibleIdsAttr([1])
    stage.Save()
    scene = _read(tmp_path / "s.usda")
    assert [mesh["path"] for mesh in scene.inventory] == ["/Field[0]/Tile", "/Field[2]/Tile"]
    assert scene.excluded == {"/Field[1]/Tile": "masked instance"}
    assert [mesh["triangles"] for mesh in scene.inventory] == [2, 2] and len(scene.meshes) == 1


# ---- materials


def test_textures_are_evaluated_as_the_network_says(tmp_path: Path) -> None:
    Image.new("RGB", (4, 4), (128, 64, 255)).save(tmp_path / "map.png")
    Image.new("L", (2, 2), 51).save(tmp_path / "grey.png")
    stage = _stage(tmp_path / "s.usda")
    surface = _material(stage, "/Look", _square(stage, "/Square"))
    _texture(surface, "diffuseColor", "./map.png", scale=Gf.Vec4f(0.5, 0.25, 1, 1), sourceColorSpace="sRGB")
    # A DirectX normal map: green runs the other way, which the network says with a negative scale.
    flip = {"scale": Gf.Vec4f(2, -2, 2, 1), "bias": Gf.Vec4f(-1, 1, -1, 0)}
    _texture(surface, "normal", "./map.png", sourceColorSpace="raw", **flip)
    _texture(surface, "roughness", "./grey.png", "r", sourceColorSpace="raw")
    _texture(surface, "metallic", "./map.png", "g", sourceColorSpace="raw")
    stage.Save()
    scene = _read(tmp_path / "s.usda")
    look = _only(scene).look
    assert look is not None and scene.warnings == []
    assert look.base_factor == pytest.approx((0.5, 0.25, 1, 1)) and _pixel(look.base_image) == (128, 64, 255)
    assert _pixel(look.orm_image) == (255, 51, 64) and (look.roughness, look.metallic) == (1.0, 1.0)
    x, y, z = (value / 127.5 - 1 for value in _pixel(look.normal_image))
    assert y > 0.3 and z > 0.8 and abs(x) < 0.02  # 64 of 255 points down, so up once green is turned


def test_opacity_becomes_a_cut_out_or_a_blend(tmp_path: Path) -> None:
    stage = _stage(tmp_path / "s.usda")
    for name, opacity, threshold in (("solid", 1.0, 0.0), ("blend", 0.3, 0.0), ("mask", 0.3, 0.2)):
        surface = _material(stage, f"/{name}", _square(stage, f"/{name}_mesh"))
        surface.CreateInput("opacity", Sdf.ValueTypeNames.Float).Set(opacity)
        surface.CreateInput("opacityThreshold", Sdf.ValueTypeNames.Float).Set(threshold)
    stage.Save()
    looks = [group.look for groups in _read(tmp_path / "s.usda").meshes.values() for group in groups]
    modes = {look.name: (look.alpha_mode, look.base_factor[3]) for look in looks if look}
    assert modes == {
        "solid": ("OPAQUE", 1.0),
        "blend": ("BLEND", pytest.approx(0.3)),
        "mask": ("MASK", pytest.approx(0.3)),
    }


def test_what_a_material_loses_is_said(tmp_path: Path) -> None:
    stage = _stage(tmp_path / "s.usda")
    surface = _material(stage, "/Coated", _square(stage, "/A"))
    surface.CreateInput("clearcoat", Sdf.ValueTypeNames.Float).Set(1.0)
    _texture(surface, "diffuseColor", "./gone.png", fallback=Gf.Vec4f(0.1, 0.2, 0.3, 1))
    foreign = UsdShade.Material.Define(stage, "/Foreign")
    shader = UsdShade.Shader.Define(stage, "/Foreign/Shader")
    shader.CreateIdAttr("ND_standard_surface_surfaceshader")
    foreign.CreateSurfaceOutput().ConnectToSource(shader.ConnectableAPI(), "surface")
    UsdShade.MaterialBindingAPI.Apply(_square(stage, "/B").GetPrim()).Bind(foreign)
    # A MaterialX file, which usd-core cannot open: the mesh is there, bound to a material that is not.
    stage.DefinePrim("/Library").GetReferences().AddReference("./look.mtlx")
    (tmp_path / "look.mtlx").write_text("<materialx/>")
    third = UsdShade.MaterialBindingAPI.Apply(_square(stage, "/C").GetPrim())
    third.GetPrim().CreateRelationship("material:binding").SetTargets(["/Library/Brass"])
    stage.SetEndTimeCode(24)
    stage.Save()
    scene = _read(tmp_path / "s.usda")
    assert sorted(scene.unread_materials) == ["/Coated", "/Foreign", "/Library/Brass"]
    assert set(scene.unread_materials) <= set(scene.materials) and "gone.png" in scene.unread_materials["/Coated"]
    assert any("animated" in warning for warning in scene.warnings)
    assert any("clearcoat" in warning for warning in scene.warnings)
    coated = next(g.look for groups in scene.meshes.values() for g in groups if g.look and g.look.name == "Coated")
    assert coated.base_factor[:3] == pytest.approx((0.1, 0.2, 0.3))


def test_two_materials_of_one_name_stay_two(tmp_path: Path) -> None:
    stage = _stage(tmp_path / "s.usda")
    for side in ("left", "right"):
        _material(stage, f"/{side}/Paint", _square(stage, f"/{side}/Mesh"))
    stage.Save()
    names = usd_gltf.write(tmp_path / "s.glb", _read(tmp_path / "s.usda"), "")
    assert names == {"Paint": "/left/Paint", "Paint_2": "/right/Paint"}


def test_a_package_reads_like_its_folder(tmp_path: Path) -> None:
    package = tmp_path / "scene.usdz"
    assert UsdUtils.CreateNewUsdzPackage(str(SCENE), str(package))
    for source, name in ((SCENE, "folder.glb"), (package, "package.glb")):
        usd_gltf.write(tmp_path / name, _read(source), "")
    assert (tmp_path / "folder.glb").read_bytes() == (tmp_path / "package.glb").read_bytes()


# ---- what is refused


def test_a_reference_that_is_not_there_is_an_error(tmp_path: Path) -> None:
    stage = _stage(tmp_path / "s.usda")
    _square(stage, "/Square")
    stage.DefinePrim("/Crate").GetReferences().AddReference("./gone.usda")
    stage.Save()
    with pytest.raises(AaaError) as error:
        _read(tmp_path / "s.usda")
    assert error.value.code == "usd_incomplete"


def test_layers_and_textures_outside_the_scope_are_refused(tmp_path: Path) -> None:
    inside, outside = tmp_path / "in", tmp_path / "out"
    inside.mkdir()
    outside.mkdir()
    secret = _stage(outside / "secret.usda")
    secret.SetDefaultPrim(_square(secret, "/Secret").GetPrim())
    secret.Save()
    Image.new("RGB", (4, 4)).save(outside / "secret.png")

    def readable(path: Path) -> Path:
        if not path.resolve().is_relative_to(inside.resolve()):
            raise AaaError("bad_path", str(path))
        return path

    layered = _stage(inside / "layer.usda")
    layered.DefinePrim("/A").GetReferences().AddReference("../out/secret.usda")
    layered.Save()
    textured = _stage(inside / "texture.usda")
    _texture(_material(textured, "/Look", _square(textured, "/A")), "diffuseColor", "../out/secret.png")
    textured.Save()
    for name in ("layer.usda", "texture.usda"):
        with pytest.raises(AaaError) as error:
            usd_scene.read(inside / name, readable)
        assert error.value.code == "bad_path"


@pytest.mark.parametrize(("name", "text", "code"), [("a.txt", "", "bad_request"), ("a.usda", "nonsense", "bad_usd")])
def test_files_that_are_not_usd_are_refused(tmp_path: Path, name: str, text: str, code: str) -> None:
    (tmp_path / name).write_text(text)
    with pytest.raises(AaaError) as error:
        usd_import.require_usd(tmp_path / name)
        _read(tmp_path / name)
    assert error.value.code == code


# ---- in the engine


def _game(folder: Path, addon: bool = True) -> Platform:
    """A game of nothing but the add-on, with the kit importer's defaults that would swap materials by name."""
    game = folder / "game"
    game.mkdir()
    lines = ["config_version=5", "[application]", 'config/name="usd"', "[rendering]"]
    lines += ['renderer/rendering_method="forward_plus"']
    if addon:
        shutil.copytree(ROOT / "game" / ADDON, game / ADDON)
        lines += [
            "[importer_defaults]",
            "scene={",
            '"import_script/path": "res://addons/aaa_assets/kit_post_import.gd"',
        ]
        lines += ["}"]
    (game / "project.godot").write_text("\n".join(lines) + "\n", encoding="utf-8")
    settings = Settings.load()
    return Platform(dataclasses.replace(settings, project=game, artifacts=folder))


@pytest.mark.godot
def test_the_engine_holds_every_mesh_and_material(tmp_path: Path) -> None:
    platform = _game(tmp_path)
    report = platform.usd_import(str(SCENE), "res://usd/scene.glb", author="us", licence="CC0 1.0")
    assert report["ok"], report["faults"]
    whole = len(EXPECTED["meshes"])
    nothing: dict[str, Any] = {"lost": [], "unexpected": [], "repeated": {}}
    assert report["meshes"] == {"expected": whole, "imported": whole, **nothing}
    count = len(EXPECTED["materials"])
    assert report["materials"] == {"expected": count, "imported": count, "lost": []}
    record = json.loads(Path(report["report"]).read_text(encoding="utf-8"))
    assert record["provenance"]["licence"] == "CC0 1.0"
    # Again over the same model, with a mesh fewer: the engine must show the new one, not the copy it had.
    (tmp_path / "fewer.usda").write_text(
        f'#usda 1.0\n(\n    subLayers = [@{SCENE.as_posix()}@]\n    metersPerUnit = 0.01\n    upAxis = "Z"\n)\n'
        'over "World"\n{\n    over "Drum" (active = false)\n    {\n    }\n}\n',
        encoding="utf-8",
    )
    fewer = platform.usd_import(str(tmp_path / "fewer.usda"), "res://usd/scene.glb")
    assert fewer["ok"] and fewer["meshes"]["imported"] == len(EXPECTED["meshes"]) - 1


@pytest.mark.godot
def test_names_that_mean_something_to_godot_stay_names(tmp_path: Path) -> None:
    """Godot turns a mesh called hull_col into a collision shape and drops one called hull_noimp, and the project's kit
    script swaps a material called like one of its own."""
    stage = _stage(tmp_path / "s.usda")
    for name in ("hull_col", "hull_noimp", "hull_convcolonly"):
        _material(stage, f"/Looks/{name}_glass", _square(stage, f"/{name}"))
    stage.Save()
    report = _game(tmp_path).usd_import(str(tmp_path / "s.usda"), "res://s.glb")
    assert report["ok"] and report["meshes"]["imported"] == 3, report


@pytest.mark.godot
def test_a_part_the_engine_does_not_show_is_reported(tmp_path: Path) -> None:
    """Without the add-on, Godot 4.7.2 leaves vertex colours unused: a real fault, and the count must see it."""
    report = _game(tmp_path, addon=False).usd_import(str(SCENE), "res://scene.glb")
    assert not report["ok"] and report["materials"]["lost"] == ["/World/Looks/VertexPaint"]


def _held(expected: dict[str, Any]) -> list[dict[str, Any]]:
    """What usd_check.gd prints when everything arrived."""
    names = {path: name for name, path in expected["material_names"].items()}
    return [
        {
            "usd_path": mesh["path"],
            "triangles": mesh["triangles"],
            "surfaces": [
                {
                    "material": names.get(surface["material"], "scene_1"),
                    "used": list(expected["material_parts"].get(names.get(surface["material"], ""), [])),
                    "triangles": surface["triangles"],
                }
                for surface in mesh["surfaces"]
            ],
        }
        for mesh in expected["inventory"]
    ]


@pytest.fixture
def expected(tmp_path: Path) -> dict[str, Any]:
    return usd_import.convert(SCENE, tmp_path / "s.glb", _any, {})


def test_a_lost_mesh_triangle_or_material_is_not_ok(expected: dict[str, Any]) -> None:
    assert usd_import.judge(expected, _held(expected))["ok"]
    lost = usd_import.judge(expected, _held(expected)[1:])
    assert not lost["ok"] and lost["meshes"]["lost"] == ["/World/Floor"]
    assert lost["materials"]["lost"] == ["/World/Looks/Tiles"]
    torn, bare = _held(expected), _held(expected)
    torn[4]["surfaces"][0]["triangles"] -= 1
    bare[1]["surfaces"][0]["used"] = ["base_image"]
    assert not usd_import.judge(expected, torn)["ok"]
    assert usd_import.judge(expected, bare)["materials"]["lost"] == ["/World/Looks/Brick"]


@pytest.mark.parametrize("path", ["/World/Extra", ""])
def test_a_mesh_the_stage_does_not_have_is_not_ok(expected: dict[str, Any], path: str) -> None:
    report = usd_import.judge(expected, [*_held(expected), {**_held(expected)[0], "usd_path": path}])
    assert not report["ok"] and report["meshes"]["unexpected"] == [path or "(no prim path)"]


def test_a_mesh_that_is_there_twice_is_not_ok(expected: dict[str, Any]) -> None:
    held = _held(expected)
    report = usd_import.judge(expected, [*held, held[0]])
    assert not report["ok"] and report["meshes"]["repeated"] == {"/World/Floor": 2}
    # A broken copy is not hidden by a good one, whichever comes first.
    broken = {**held[0], "surfaces": []}
    for found in ([broken, *held], [*held, broken]):
        assert any("/World/Floor: 1 missing surface" in fault for fault in usd_import.judge(expected, found)["faults"])


def test_a_surface_repeated_or_gone_is_not_ok(expected: dict[str, Any]) -> None:
    twice, fewer, stray = _held(expected), _held(expected), _held(expected)
    two_tone = next(index for index, mesh in enumerate(twice) if mesh["usd_path"] == "/World/TwoTone")
    twice[two_tone]["surfaces"].append(twice[two_tone]["surfaces"][0])
    fewer[two_tone]["surfaces"].pop()
    stray[two_tone]["surfaces"].append({"material": "scene_9", "used": [], "triangles": 2})
    assert "1 unexpected surface(s)" in usd_import.judge(expected, twice)["faults"][0]
    assert "1 missing surface(s)" in usd_import.judge(expected, fewer)["faults"][0]
    assert "with no material" in usd_import.judge(expected, stray)["faults"][0]


def _repeats(path: Path) -> None:
    """Two subsets with one material, an empty subset, and faces that no material claims."""
    stage = _stage(path)
    points = [(x, y, 0) for y in (0, 1) for x in range(5)]
    quads = [corner for x in range(4) for corner in (x, x + 1, x + 6, x + 5)]
    mesh = _mesh(stage, "/Strip", points, [4] * 4, quads)
    _material(stage, "/Red")
    _material(stage, "/Unused")
    for name, faces, look in (("a", [0], "/Red"), ("b", [2], "/Red"), ("none", [], "/Unused")):
        subset = UsdShade.MaterialBindingAPI.Apply(mesh.GetPrim()).CreateMaterialBindSubset(name, faces)
        material = UsdShade.Material(stage.GetPrimAtPath(look))
        UsdShade.MaterialBindingAPI.Apply(subset.GetPrim()).Bind(material)
    stage.Save()


@pytest.mark.godot
def test_the_engine_keeps_two_surfaces_of_one_material(tmp_path: Path) -> None:
    _repeats(tmp_path / "s.usda")
    report = _game(tmp_path).usd_import(str(tmp_path / "s.usda"), "res://s.glb")
    assert report["ok"], report["faults"]
    (strip,) = report["inventory"]
    assert [surface["material"] for surface in strip["surfaces"]] == ["/Red", "/Red", None]
    assert [surface["triangles"] for surface in strip["surfaces"]] == [2, 2, 4]


# ---- the pictures


WRONG = {
    "a mesh is gone": 'over "TwoTone" (active = false)\n    {\n    }',
    "its texture is laid out wrong": 'over "Looks"\n    {\n        over "Tiles"\n        {\n            over "MoveUV"\n'
    "            {\n                float2 inputs:scale = (4, -3)\n            }\n        }\n    }",
    "another paint": 'over "CrateLeft" (variants = { string paint = "green" })\n    {\n    }',
}


@pytest.mark.render
def test_the_import_looks_like_the_source(tmp_path: Path) -> None:
    """SSIM 0.95 or more against the path-traced source, and less than it takes for an import with one thing wrong."""
    platform = _game(tmp_path)

    def look(source: Path, name: str) -> dict[str, Any]:
        assert platform.usd_import(str(source), f"res://{name}.glb")["ok"]
        picture = str(REFERENCE / "source.png")
        return platform.usd_compare(str(SCENE), f"res://{name}.glb", reference=picture, width=960)

    right = look(SCENE, "right")
    assert right["passed"] and right["ssim"] >= 0.95, right
    for index, (what, change) in enumerate(WRONG.items()):
        altered = tmp_path / f"wrong{index}.usda"
        altered.write_text(
            f'#usda 1.0\n(\n    subLayers = [@{SCENE.as_posix()}@]\n    metersPerUnit = 0.01\n    upAxis = "Z"\n)\n'
            f'over "World"\n{{\n    {change}\n}}\n',
            encoding="utf-8",
        )
        wrong = look(altered, f"wrong{index}")
        print(what, wrong["ssim"], wrong["worst_tiles"][0], wrong["flip"])
        assert not wrong["passed"], (what, wrong["ssim"], wrong["worst_tiles"][0])


@pytest.mark.blender
def test_the_committed_source_render_is_what_blender_draws(tmp_path: Path) -> None:
    config = {"camera": "/World/Camera", "size": [960, 540], "background": [usd_import.BACKGROUND] * 3}
    config["lights"] = usd_import._exposed(usd_scene.sight(SCENE, _any).lights, reach=20.0)
    (tmp_path / "view.json").write_text(json.dumps(config), encoding="utf-8")
    picture = tmp_path / "source.png"
    usd_import.render_source(Platform(Settings.load()).blender, SCENE, picture, tmp_path / "view.json")
    assert compare(REFERENCE / "source.png", picture, tmp_path / "out")["ssim"] > 0.99


# ---- the command line


def test_the_commands_reach_the_service(monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]) -> None:
    calls: list[tuple[Any, ...]] = []
    monkeypatch.setattr(Platform, "usd_import", lambda self, *args: calls.append(args) or {"ok": True})
    monkeypatch.setattr(Platform, "usd_compare", lambda self, *a, **k: calls.append((a, k)) or {"ok": True})
    assert cli.main(["usd-import", "a.usda", "res://a.glb", "--author", "Me", "--licence", "CC0 1.0"]) == 0
    assert cli.main(["usd-compare", "a.usda", "res://a.glb", "--width", "640"]) == 0
    assert calls[0] == ("a.usda", "res://a.glb", "", "Me", "CC0 1.0")
    assert calls[1][0] == ("a.usda", "res://a.glb", None) and calls[1][1]["width"] == 640
    capsys.readouterr()


def test_a_model_is_a_readable_glb(tmp_path: Path) -> None:
    usd_gltf.write(tmp_path / "s.glb", _read(SCENE), "us, CC0 1.0")
    data = (tmp_path / "s.glb").read_bytes()
    assert struct.unpack_from("<4sII", data) == (b"glTF", 2, len(data))
    document = json.loads(data[20 : 20 + struct.unpack_from("<I", data, 12)[0]])
    assert document["asset"]["copyright"] == "us, CC0 1.0"
    assert document["nodes"][0]["extras"] == {"usd_path": "/World/Floor"}
