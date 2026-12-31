"""Authors the USD reference scene of T10: every mesh and material here is known, so an import can be counted.

    python author.py [folder]       (needs usd-core, numpy and pillow; the same files byte for byte every time)

The scene is written the way content tools write it (centimetres, Z up, a referenced asset with a variant set, native
and point instances, face subsets, inherited bindings, primvar readers), not the way glTF would like it. All of it was
made for this repository by this script and is CC0. ``expected.json`` is the inventory, written by hand from the scene
below and not read back from it.
"""

from __future__ import annotations

import json
import math
import sys
from pathlib import Path

import numpy as np
from PIL import Image
from pxr import Gf, Sdf, Usd, UsdGeom, UsdLux, UsdShade, Vt

TOKEN, COLOR, FLOAT = Sdf.ValueTypeNames.Token, Sdf.ValueTypeNames.Color3f, Sdf.ValueTypeNames.Float
FLOAT2, FLOAT3, FLOAT4 = Sdf.ValueTypeNames.Float2, Sdf.ValueTypeNames.Float3, Sdf.ValueTypeNames.Float4
UV = Sdf.ValueTypeNames.TexCoord2fArray

EXPECTED = {
    "licence": "CC0-1.0",
    "author": "DarrellBest-Org/godot contributors",
    "source": "authored by tests/data/usd_reference/author.py",
    "meshes": [
        "/World/Floor",
        "/World/Tower/Bricks",
        "/World/Tower/Cap",
        "/World/TwoTone",
        "/World/Drum",
        "/World/Fern",
        "/World/Panel",
        "/World/Window",
        "/World/Rainbow",
        "/World/Plain",
        "/World/Ball",
        "/World/CrateLeft/Body",
        "/World/CrateRight/Body",
        "/World/CrateMirrored/Body",
        "/World/Pebbles[0]/Pebble",
        "/World/Pebbles[1]/Pebble",
        "/World/Pebbles[2]/Pebble",
    ],
    "excluded": {"/World/Hidden": "invisible", "/World/Proxy": "purpose guide"},
    "materials": {
        "/World/Looks/Tiles": ["/World/Floor"],
        "/World/Looks/Brick": ["/World/Tower/Bricks"],
        "/World/Looks/Stone": ["/World/Tower/Cap", "/World/Pebbles[0]/Pebble", "/World/Pebbles[1]/Pebble",
                               "/World/Pebbles[2]/Pebble"],
        "/World/Looks/RedPlastic": ["/World/TwoTone", "/World/Ball"],
        "/World/Looks/Metal": ["/World/TwoTone", "/World/Drum"],
        "/World/Looks/Leaf": ["/World/Fern"],
        "/World/Looks/Glow": ["/World/Panel"],
        "/World/Looks/Glass": ["/World/Window"],
        "/World/Looks/VertexPaint": ["/World/Rainbow"],
        "/World/CrateLeft/Looks/Paint_blue": ["/World/CrateLeft/Body"],
        "/World/CrateRight/Looks/Paint_green": ["/World/CrateRight/Body", "/World/CrateMirrored/Body"],
    },
    "no_material": ["/World/Plain"],
}  # fmt: skip


def main(folder: Path) -> None:
    folder.mkdir(parents=True, exist_ok=True)
    _textures(folder / "textures")
    _crate(folder / "crate.usda")
    _scene(folder / "scene.usda")
    (folder / "expected.json").write_text(json.dumps(EXPECTED, indent=2) + "\n", encoding="utf-8", newline="\n")


# ---- textures


def _textures(folder: Path) -> None:
    folder.mkdir(exist_ok=True)
    rows, columns = np.mgrid[0:128, 0:128]
    # Four tiles of different colours and an arrow-like corner: a flipped, turned or unscaled map shows.
    tile = np.array([[(196, 178, 150), (92, 118, 128)], [(140, 92, 74), (212, 208, 196)]], np.uint8)
    tiles = tile[rows // 64, columns // 64]
    tiles[(rows % 64 < 3) | (columns % 64 < 3)] = (60, 58, 56)
    tiles[(rows + columns < 40) & (rows > 4) & (columns > 4)] = (230, 160, 30)
    _save(folder / "tiles.png", tiles)

    course = rows // 32
    along = (columns + 32 * (course % 2)) % 128
    mortar = (rows % 32 < 4) | (along % 64 < 4)
    shade = np.array([0.8, 1.0, 0.9, 1.1])[(course + along // 64 * 2) % 4]
    brick = np.clip(np.array([168, 82, 58])[None, None] * shade[..., None], 0, 255).astype(np.uint8)
    brick[mortar] = (190, 184, 172)
    _save(folder / "brick_color.png", brick)
    # Occlusion, roughness and metallic packed in red, green and blue, as most tools pack them.
    packed = np.zeros((128, 128, 3), np.uint8)
    packed[..., 0] = 255
    packed[..., 1] = np.where(mortar, 242, 140)
    _save(folder / "brick_orm.png", packed)
    height = np.where(mortar, 0.0, 1.0)
    for _ in range(3):
        height = sum(np.roll(height, shift, axis) for shift in (-1, 0, 1) for axis in (0, 1)) / 6
    # OpenGL convention, +Y up the image, as UsdPreviewSurface and glTF both want.
    slope = np.dstack([np.roll(height, 1, 1) - np.roll(height, -1, 1), np.roll(height, -1, 0) - np.roll(height, 1, 0)])
    normal = np.dstack([slope * 1.0, np.ones(height.shape)])
    normal /= np.linalg.norm(normal, axis=2, keepdims=True)
    _save(folder / "brick_normal.png", np.round((normal * 0.5 + 0.5) * 255).astype(np.uint8))

    x, y = (columns - 63.5) / 64, (63.5 - rows) / 64
    leaf = np.zeros((128, 128, 4), np.uint8)
    leaf[..., :3] = np.where((np.abs(x) < 0.05)[..., None], (150, 190, 90), (54, 120, 40))
    leaf[..., 3] = np.where(np.abs(x) < 0.75 * (1 - y) / 2 * (0.75 + 0.25 * np.cos(y * 18)), 255, 0)
    _save(folder / "leaf.png", leaf)

    planks = np.zeros((64, 64, 3), np.uint8)
    planks[...] = 235
    planks[(rows[:64, :64] % 16) < 2] = 120
    planks[8:24, 8:24] = (250, 250, 250)
    planks[40:56, 40:44] = 40
    _save(folder / "planks.png", planks)


def _save(path: Path, pixels: np.ndarray) -> None:
    Image.fromarray(pixels).save(path, optimize=False)


# ---- shapes: points, face sizes, face corners and one UV per corner


def _box(sx: float, sy: float, sz: float, tile: float = 1.0) -> tuple:
    """A box standing on its origin. ``tile``: metres of texture per repeat are left to the material."""
    x, y = sx / 2, sy / 2
    points = [(-x, -y, 0), (x, -y, 0), (x, y, 0), (-x, y, 0), (-x, -y, sz), (x, -y, sz), (x, y, sz), (-x, y, sz)]
    faces = [(0, 1, 5, 4), (1, 2, 6, 5), (2, 3, 7, 6), (3, 0, 4, 7), (4, 5, 6, 7), (3, 2, 1, 0)]
    uvs = [(0, 0), (tile, 0), (tile, tile), (0, tile)] * 6
    return points, [4] * 6, [corner for face in faces for corner in face], uvs


def _drum(radius: float, height: float, sides: int) -> tuple:
    """Quads round the side and one many-sided face for each cap."""
    ring = [
        (radius * math.cos(2 * math.pi * i / sides), radius * math.sin(2 * math.pi * i / sides)) for i in range(sides)
    ]
    points = [(x, y, 0) for x, y in ring] + [(x, y, height) for x, y in ring]
    faces = [(i, (i + 1) % sides, sides + (i + 1) % sides, sides + i) for i in range(sides)]
    faces += [tuple(range(sides, 2 * sides)), tuple(reversed(range(sides)))]
    uvs = [
        uv for i in range(sides) for uv in ((i / sides, 0), ((i + 1) / sides, 0), ((i + 1) / sides, 1), (i / sides, 1))
    ]
    uvs += [(x / radius / 2 + 0.5, y / radius / 2 + 0.5) for x, y in ring] * 2
    return points, [len(face) for face in faces], [corner for face in faces for corner in face], uvs


def _mesh(stage: Usd.Stage, path: str, shape: tuple, at: tuple = (0, 0, 0), turn: float = 0.0) -> UsdGeom.Mesh:
    points, sizes, corners, uvs = shape
    mesh = UsdGeom.Mesh.Define(stage, path)
    mesh.CreatePointsAttr([Gf.Vec3f(*point) for point in points])
    mesh.CreateFaceVertexCountsAttr(sizes)
    mesh.CreateFaceVertexIndicesAttr(corners)
    mesh.CreateSubdivisionSchemeAttr(UsdGeom.Tokens.none)
    mesh.CreateExtentAttr(UsdGeom.PointBased.ComputeExtent(mesh.GetPointsAttr().Get()))
    st = UsdGeom.PrimvarsAPI(mesh).CreatePrimvar("st", UV, UsdGeom.Tokens.faceVarying)
    st.Set([Gf.Vec2f(*uv) for uv in uvs])
    flat, start = [], 0
    for size in sizes:
        a, b, c = (Gf.Vec3f(*points[corner]) for corner in corners[start : start + 3])
        flat += [Gf.Cross(b - a, c - a).GetNormalized()] * size
        start += size
    mesh.CreateNormalsAttr(Vt.Vec3fArray(flat))
    mesh.SetNormalsInterpolation(UsdGeom.Tokens.faceVarying)
    _place(mesh, at, turn)
    return mesh


def _place(prim: UsdGeom.Xformable, at: tuple, turn: float = 0.0) -> None:
    if any(at):
        prim.AddTranslateOp().Set(Gf.Vec3d(*at))
    if turn:
        prim.AddRotateZOp().Set(turn)


def _smooth_side(mesh: UsdGeom.Mesh, sides: int) -> None:
    """Authored normals: round on the side, flat on the caps."""
    points = mesh.GetPointsAttr().Get()
    normals = [Gf.Vec3f(points[i][0], points[i][1], 0).GetNormalized() for i in range(sides)]
    side = [
        n for i in range(sides) for n in (normals[i], normals[(i + 1) % sides], normals[(i + 1) % sides], normals[i])
    ]
    mesh.CreateNormalsAttr(Vt.Vec3fArray(side + [Gf.Vec3f(0, 0, 1)] * sides + [Gf.Vec3f(0, 0, -1)] * sides))
    mesh.SetNormalsInterpolation(UsdGeom.Tokens.faceVarying)


# ---- materials: UsdPreviewSurface


def _material(stage: Usd.Stage, path: str, **inputs: object) -> UsdShade.Shader:
    material = UsdShade.Material.Define(stage, path)
    surface = UsdShade.Shader.Define(stage, f"{path}/Surface")
    surface.CreateIdAttr("UsdPreviewSurface")
    for name, value in inputs.items():
        surface.CreateInput(name, COLOR if "Color" in name else FLOAT).Set(value)
    material.CreateSurfaceOutput().ConnectToSource(surface.ConnectableAPI(), "surface")
    return surface


def _texture(
    surface: UsdShade.Shader,
    name: str,
    file: str,
    wires: dict[str, str],
    *,
    data: bool = False,
    tiling: tuple[float, float] | None = None,
    offset: tuple[float, float] = (0, 0),
) -> UsdShade.Shader:
    stage, root = surface.GetPrim().GetStage(), surface.GetPath().GetParentPath()
    reader = UsdShade.Shader.Define(stage, root.AppendChild("ReadUV"))
    reader.CreateIdAttr("UsdPrimvarReader_float2")
    reader.CreateInput("varname", Sdf.ValueTypeNames.String).Set("st")
    coordinates = reader.CreateOutput("result", FLOAT2)
    if tiling is not None:
        moved = UsdShade.Shader.Define(stage, root.AppendChild("MoveUV"))
        moved.CreateIdAttr("UsdTransform2d")
        moved.CreateInput("in", FLOAT2).ConnectToSource(coordinates)
        moved.CreateInput("scale", FLOAT2).Set(Gf.Vec2f(*tiling))
        moved.CreateInput("translation", FLOAT2).Set(Gf.Vec2f(*offset))
        coordinates = moved.CreateOutput("result", FLOAT2)
    texture = UsdShade.Shader.Define(stage, root.AppendChild(name))
    texture.CreateIdAttr("UsdUVTexture")
    texture.CreateInput("file", Sdf.ValueTypeNames.Asset).Set(file)
    texture.CreateInput("st", FLOAT2).ConnectToSource(coordinates)
    texture.CreateInput("sourceColorSpace", TOKEN).Set("raw" if data else "sRGB")
    for side in ("wrapS", "wrapT"):
        texture.CreateInput(side, TOKEN).Set("repeat")
    for target, channel in wires.items():
        kind = COLOR if "Color" in target else Sdf.ValueTypeNames.Normal3f if target == "normal" else FLOAT
        source = texture.CreateOutput(channel, FLOAT3 if channel == "rgb" else FLOAT)
        surface.CreateInput(target, kind).ConnectToSource(source)
    return texture


def _bind(prim: Usd.Prim, material: str) -> None:
    look = UsdShade.Material(prim.GetStage().GetPrimAtPath(material))
    UsdShade.MaterialBindingAPI.Apply(prim).Bind(look)


# ---- the files


def _crate(path: Path) -> None:
    """The referenced asset: one mesh whose paint is chosen by a variant set."""
    stage = _stage(path)
    root = UsdGeom.Xform.Define(stage, "/Crate").GetPrim()
    stage.SetDefaultPrim(root)
    UsdGeom.Scope.Define(stage, "/Crate/Looks")
    _mesh(stage, "/Crate/Body", _box(60, 60, 60))
    paints = root.GetVariantSets().AddVariantSet("paint")
    for name, colour in {"blue": (0.05, 0.16, 0.5), "green": (0.06, 0.35, 0.1)}.items():
        paints.AddVariant(name)
        paints.SetVariantSelection(name)
        with paints.GetVariantEditContext():
            surface = _material(stage, f"/Crate/Looks/Paint_{name}", roughness=0.6)
            texture = _texture(surface, "Planks", "./textures/planks.png", {"diffuseColor": "rgb"})
            texture.CreateInput("scale", FLOAT4).Set(Gf.Vec4f(*colour, 1))
            _bind(stage.GetPrimAtPath("/Crate/Body"), f"/Crate/Looks/Paint_{name}")
    paints.SetVariantSelection("blue")
    stage.GetRootLayer().Save()


def _stage(path: Path) -> Usd.Stage:
    path.unlink(missing_ok=True)
    stage = Usd.Stage.CreateNew(str(path))
    UsdGeom.SetStageUpAxis(stage, UsdGeom.Tokens.z)
    UsdGeom.SetStageMetersPerUnit(stage, 0.01)
    return stage


def _scene(path: Path) -> None:
    stage = _stage(path)
    stage.SetDefaultPrim(UsdGeom.Xform.Define(stage, "/World").GetPrim())
    UsdGeom.Scope.Define(stage, "/World/Looks")
    looks = "/World/Looks"

    tiles = _material(stage, f"{looks}/Tiles", roughness=0.9)
    _texture(tiles, "Color", "./textures/tiles.png", {"diffuseColor": "rgb"}, tiling=(4, 3), offset=(0.25, 0))
    brick = _material(stage, f"{looks}/Brick")
    _texture(brick, "Color", "./textures/brick_color.png", {"diffuseColor": "rgb"})
    _texture(
        brick, "Packed", "./textures/brick_orm.png", {"occlusion": "r", "roughness": "g", "metallic": "b"}, data=True
    )
    normal = _texture(brick, "Normal", "./textures/brick_normal.png", {"normal": "rgb"}, data=True)
    normal.CreateInput("scale", FLOAT4).Set(Gf.Vec4f(2, 2, 2, 1))
    normal.CreateInput("bias", FLOAT4).Set(Gf.Vec4f(-1, -1, -1, 0))
    _material(stage, f"{looks}/Stone", diffuseColor=Gf.Vec3f(0.42, 0.4, 0.36), roughness=0.95)
    _material(stage, f"{looks}/RedPlastic", diffuseColor=Gf.Vec3f(0.55, 0.03, 0.02), roughness=0.35)
    _material(stage, f"{looks}/Metal", diffuseColor=Gf.Vec3f(0.8, 0.6, 0.3), roughness=0.5, metallic=1.0)
    leaf = _material(stage, f"{looks}/Leaf", roughness=0.8, opacityThreshold=0.5)
    _texture(leaf, "Color", "./textures/leaf.png", {"diffuseColor": "rgb", "opacity": "a"})
    _material(
        stage, f"{looks}/Glow", diffuseColor=Gf.Vec3f(0, 0, 0), emissiveColor=Gf.Vec3f(0.1, 0.5, 0.6), roughness=1.0
    )
    _material(stage, f"{looks}/Glass", diffuseColor=Gf.Vec3f(0.2, 0.5, 0.35), opacity=0.4, roughness=0.6)
    paint = _material(stage, f"{looks}/VertexPaint", roughness=0.8)
    reader = UsdShade.Shader.Define(stage, f"{looks}/VertexPaint/ReadColor")
    reader.CreateIdAttr("UsdPrimvarReader_float3")
    reader.CreateInput("varname", Sdf.ValueTypeNames.String).Set("displayColor")
    paint.CreateInput("diffuseColor", COLOR).ConnectToSource(reader.CreateOutput("result", FLOAT3))

    floor = (
        [(-320, -140, 0), (320, -140, 0), (320, 240, 0), (-320, 240, 0)],
        [4],
        [0, 1, 2, 3],
        [(0, 0), (1, 0), (1, 1), (0, 1)],
    )
    _bind(_mesh(stage, "/World/Floor", floor).GetPrim(), f"{looks}/Tiles")

    # The tower's stone is bound on the parent: the cap inherits it, the bricks override it.
    tower = UsdGeom.Xform.Define(stage, "/World/Tower")
    _place(tower, (-190, 90, 0), 25)
    _bind(tower.GetPrim(), f"{looks}/Stone")
    _bind(_mesh(stage, "/World/Tower/Bricks", _box(90, 90, 150)).GetPrim(), f"{looks}/Brick")
    _mesh(stage, "/World/Tower/Cap", _box(110, 110, 18), (0, 0, 150))

    two = _mesh(stage, "/World/TwoTone", _box(70, 70, 70), (-60, -20, 0), -20)
    for name, faces, look in (("low", [0, 1, 5], "RedPlastic"), ("high", [2, 3, 4], "Metal")):
        subset = UsdShade.MaterialBindingAPI(two).CreateMaterialBindSubset(name, faces)
        _bind(subset.GetPrim(), f"{looks}/{look}")

    # A left-handed mesh: its corners run clockwise seen from outside.
    points, sizes, corners, uvs = _drum(38, 95, 32)
    drum = _mesh(stage, "/World/Drum", (points, sizes, corners, uvs), (40, 100, 0))
    _smooth_side(drum, 32)
    _reverse_faces(drum)
    drum.CreateOrientationAttr(UsdGeom.Tokens.leftHanded)
    _bind(drum.GetPrim(), f"{looks}/Metal")

    card = ([(-45, 0, 0), (45, 0, 0), (45, 0, 110), (-45, 0, 110)], [4], [0, 1, 2, 3], [(0, 0), (1, 0), (1, 1), (0, 1)])
    fern = _mesh(stage, "/World/Fern", card, (-60, 120, 0), 200)  # turned away: only a two-sided leaf shows
    fern.CreateDoubleSidedAttr(True)
    _bind(fern.GetPrim(), f"{looks}/Leaf")
    _bind(_mesh(stage, "/World/Panel", _box(70, 8, 50), (150, 190, 70)).GetPrim(), f"{looks}/Glow")
    window = _mesh(stage, "/World/Window", card, (125, 30, 0), 10)
    window.CreateDoubleSidedAttr(True)
    _bind(window.GetPrim(), f"{looks}/Glass")

    rainbow = _mesh(stage, "/World/Rainbow", _box(50, 50, 50), (45, -60, 0), 30)
    corners8 = [(0.8, 0.1, 0.1), (0.1, 0.7, 0.1), (0.1, 0.2, 0.8), (0.8, 0.7, 0.1)] * 2
    colours = UsdGeom.PrimvarsAPI(rainbow).CreatePrimvar("displayColor", Sdf.ValueTypeNames.Color3fArray, "vertex")
    colours.Set([Gf.Vec3f(*colour) for colour in corners8])
    _bind(rainbow.GetPrim(), f"{looks}/VertexPaint")
    # No material at all: its colour is the plain display colour.
    plain = _mesh(stage, "/World/Plain", _box(40, 40, 40), (-160, -70, 0), 15)
    plain.CreateDisplayColorAttr([Gf.Vec3f(0.6, 0.45, 0.1)])
    # A shape without points of its own (UsdGeomSphere).
    ball = UsdGeom.Sphere.Define(stage, "/World/Ball")
    ball.CreateRadiusAttr(24.0)
    ball.CreateExtentAttr([Gf.Vec3f(-24), Gf.Vec3f(24)])
    _place(ball, (-10, -90, 24))
    _bind(ball.GetPrim(), f"{looks}/RedPlastic")

    for name, paint_name, at, scale in (
        ("CrateLeft", "blue", (130, -40, 0), (1, 1, 1)),
        ("CrateRight", "green", (220, -30, 0), (1, 1, 1.3)),
        ("CrateMirrored", "green", (215, 80, 0), (-1, 1, 1)),
    ):
        crate = UsdGeom.Xform.Define(stage, f"/World/{name}")
        crate.GetPrim().GetReferences().AddReference("./crate.usda")
        crate.GetPrim().GetVariantSets().GetVariantSet("paint").SetVariantSelection(paint_name)
        crate.GetPrim().SetInstanceable(True)
        crate.AddTranslateOp().Set(Gf.Vec3d(*at))
        crate.AddRotateZOp().Set(12.0)
        crate.AddScaleOp().Set(Gf.Vec3f(*scale))

    pebbles = UsdGeom.PointInstancer.Define(stage, "/World/Pebbles")
    _bind(_mesh(stage, "/World/Pebbles/Pebble", _box(20, 26, 12)).GetPrim(), f"{looks}/Stone")
    pebbles.CreatePrototypesRel().SetTargets(["/World/Pebbles/Pebble"])
    pebbles.CreateProtoIndicesAttr([0, 0, 0])
    pebbles.CreatePositionsAttr([Gf.Vec3f(-100, -100, 0), Gf.Vec3f(-62, -112, 0), Gf.Vec3f(90, -110, 0)])
    pebbles.CreateOrientationsAttr([Gf.Quath(1, 0, 0, 0), Gf.Quath(0.924, 0, 0, 0.383), Gf.Quath(0.707, 0, 0, 0.707)])
    pebbles.CreateScalesAttr([Gf.Vec3f(1), Gf.Vec3f(1.2, 1, 2), Gf.Vec3f(1.5)])

    _mesh(stage, "/World/Hidden", _box(80, 80, 200), (0, 0, 0)).CreateVisibilityAttr("invisible")
    _mesh(stage, "/World/Proxy", _box(300, 200, 120), (0, 0, 0)).CreatePurposeAttr("guide")

    camera = UsdGeom.Camera.Define(stage, "/World/Camera")
    camera.CreateFocalLengthAttr(35.0)
    camera.CreateHorizontalApertureAttr(36.0)
    camera.CreateVerticalApertureAttr(20.25)
    camera.CreateClippingRangeAttr(Gf.Vec2f(5, 5000))
    view = Gf.Matrix4d().SetLookAt(Gf.Vec3d(90, -620, 330), Gf.Vec3d(5, 20, 45), Gf.Vec3d(0, 0, 1))
    camera.AddTransformOp().Set(view.GetInverse())
    for name, at, strength in (("Key", (35, 25), 2.2), ("Fill", (55, -50), 0.9)):
        light = UsdLux.DistantLight.Define(stage, f"/World/{name}")
        light.CreateIntensityAttr(strength)
        light.CreateAngleAttr(0.0)
        light.AddRotateZOp().Set(float(at[1]))
        light.AddRotateXOp().Set(float(at[0]))
    stage.GetRootLayer().Save()


def _reverse_faces(mesh: UsdGeom.Mesh) -> None:
    """Runs every face the other way round, with its per-corner values."""
    sizes = mesh.GetFaceVertexCountsAttr().Get()
    order, start = [], 0
    for size in sizes:
        order += list(range(start + size - 1, start - 1, -1))
        start += size
    st = UsdGeom.PrimvarsAPI(mesh).GetPrimvar("st")
    for attribute in (mesh.GetFaceVertexIndicesAttr(), mesh.GetNormalsAttr(), st.GetAttr()):
        values = attribute.Get()
        attribute.Set(type(values)([values[i] for i in order]))


if __name__ == "__main__":
    main(Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent)
