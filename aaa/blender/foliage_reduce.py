"""Makes a light game model from a heavy scanned plant: ``aaa foliage-reduce`` (Blender or a bpy Python).

A scanned tree carries every leaf as its own little mesh, millions of triangles in all. Here a seeded share of the
leaves is kept, each scaled up about its own middle so the crown covers about as much sky as before, and each is
rebuilt as a small curved card (a quadratic surface fitted to its scanned shape, so curl and droop survive). Wood is
decimated. The result is one mesh, origin on the ground at the foot of the trunk, with two kinds of material: wood as
scanned, and ``*_leaves`` whose colour texture carries the alpha. Same input and seed, same model.

    python foliage_reduce.py --source tree.gltf --alpha leaves_alpha.png --out tree.glb --leaf-triangles 80000
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

import bpy  # isort: skip  (the bpy module makes bmesh importable, so it comes first)
import bmesh
import numpy as np

COLUMNS, ROWS = 1, 2  # quads across and along one leaf card: 4 triangles
UV_NAME = "UVMap"
WELD = 1e-5  # metres: vertices split at UV seams join again when leaves are told apart


def islands(vertex_count: int, triangles: np.ndarray, positions: np.ndarray) -> np.ndarray:
    """The connected piece each vertex belongs to (0..n-1), welding vertices that share a position."""
    _, welded = np.unique(np.round(positions / WELD).astype(np.int64), axis=0, return_inverse=True)
    welded = welded.reshape(-1)
    label = np.arange(int(welded.max()) + 1)
    edges = np.concatenate([welded[triangles[:, [0, 1]]], welded[triangles[:, [1, 2]]]])
    while True:
        before = label.copy()
        low = np.minimum(label[edges[:, 0]], label[edges[:, 1]])
        np.minimum.at(label, edges[:, 0], low)
        np.minimum.at(label, edges[:, 1], low)
        label = label[label]
        if np.array_equal(before, label):
            break
    _, compact = np.unique(label[welded], return_inverse=True)
    return compact.reshape(-1)[:vertex_count]


def leaf_cards(
    positions: np.ndarray, uvs: np.ndarray, piece: np.ndarray, keep: np.ndarray, scale: float
) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """One curved card per kept piece: position as a quadratic function of UV, least squares over its vertices."""
    chosen = np.flatnonzero(np.isin(piece, keep))
    slot = np.searchsorted(keep, piece[chosen])
    p, t, n = positions[chosen], uvs[chosen], len(keep)
    counts = np.bincount(slot, minlength=n).astype(float)[:, None]
    low, high = np.full((n, 2), np.inf), np.full((n, 2), -np.inf)
    np.minimum.at(low, slot, t)
    np.maximum.at(high, slot, t)
    middle = np.stack([np.bincount(slot, p[:, k], n) for k in range(3)], axis=1) / counts
    local = (t - low[slot]) / np.maximum(high - low, 1e-6)[slot] * 2.0 - 1.0
    u, v = local[:, 0], local[:, 1]
    basis = np.stack([np.ones_like(u), u, v, u * u, u * v, v * v], axis=1)
    normal = np.zeros((n, 6, 6))
    right = np.zeros((n, 6, 3))
    np.add.at(normal, slot, basis[:, :, None] * basis[:, None, :])
    np.add.at(right, slot, basis[:, :, None] * (p - middle[slot])[:, None, :])
    normal += np.diag([1e-6, 1e-6, 1e-6, 1e-2, 1e-2, 1e-2]) * counts[:, :, None]
    fit = np.linalg.solve(normal, right)

    # The card runs its two quads along the leaf's longer side.
    size = np.linalg.norm(fit[:, 1:3], axis=2)
    tall = size[:, 1] >= size[:, 0]
    a, b = np.meshgrid(np.linspace(-1, 1, COLUMNS + 1), np.linspace(-1, 1, ROWS + 1))
    a, b = a.reshape(-1), b.reshape(-1)
    gu = np.where(tall[:, None], a, b)
    gv = np.where(tall[:, None], b, a)
    grid = np.stack([np.ones_like(gu), gu, gv, gu * gu, gu * gv, gv * gv], axis=2)
    corners = np.einsum("nvk,nkd->nvd", grid, fit) * scale + middle[:, None, :]
    corner_uv = low[:, None] + (np.stack([gu, gv], axis=2) * 0.5 + 0.5) * (high - low)[:, None]
    quads = []
    wide = COLUMNS + 1
    for row in range(ROWS):
        for column in range(COLUMNS):
            at = row * wide + column
            quads.append([at, at + 1, at + wide + 1, at + wide])
    faces = (np.asarray(quads)[None] + np.arange(n)[:, None, None] * wide * (ROWS + 1)).reshape(-1, 4)
    # Keep the scanned leaf's front: turn the cards of leaves whose UVs run the other way round.
    turned = np.where(tall, 1.0, -1.0) < 0
    flip = np.repeat(turned, len(quads))
    faces[flip] = faces[flip][:, ::-1]
    return corners.reshape(-1, 3), corner_uv.reshape(-1, 2), faces


def read(obj: bpy.types.Object, material: int) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """World positions, UVs and triangles of one material's faces, one vertex per face corner."""
    mesh = obj.data
    mesh.calc_loop_triangles()
    count = len(mesh.loop_triangles)
    loops, vertices, slots = np.empty(count * 3, int), np.empty(count * 3, int), np.empty(count, int)
    mesh.loop_triangles.foreach_get("loops", loops)
    mesh.loop_triangles.foreach_get("vertices", vertices)
    mesh.loop_triangles.foreach_get("material_index", slots)
    points = np.empty(len(mesh.vertices) * 3, np.float32)
    mesh.vertices.foreach_get("co", points)
    uv = np.empty(len(mesh.loops) * 2, np.float32)
    mesh.uv_layers[0].uv.foreach_get("vector", uv)
    mine = slots == material
    corner = loops.reshape(-1, 3)[mine].reshape(-1)
    matrix = np.asarray(obj.matrix_world)
    world = points.reshape(-1, 3)[vertices.reshape(-1, 3)[mine].reshape(-1)].astype(np.float64)
    world = world @ matrix[:3, :3].T + matrix[:3, 3]
    return world, uv.reshape(-1, 2)[corner].astype(np.float64), np.arange(len(world)).reshape(-1, 3)


def card_object(
    points: np.ndarray, uvs: np.ndarray, faces: np.ndarray, material: bpy.types.Material
) -> bpy.types.Object:
    mesh = bpy.data.meshes.new("leaves")
    mesh.from_pydata(points.tolist(), [], faces.tolist())
    layer = mesh.uv_layers.new(name=UV_NAME)
    layer.uv.foreach_set("vector", uvs[faces.reshape(-1)].astype(np.float32).reshape(-1))
    mesh.materials.append(material)
    mesh.shade_smooth()
    obj = bpy.data.objects.new("leaves", mesh)
    bpy.context.collection.objects.link(obj)
    return obj


def with_alpha(material: bpy.types.Material, alpha_path: str, name: str, folder: Path) -> None:
    """Puts the separate alpha map into the colour image (Poly Haven's glTF leaves it out) and bleeds leaf colour
    into the empty texels, so mips do not pull the background's colour into leaf edges."""
    shader = next(node for node in material.node_tree.nodes if node.type == "BSDF_PRINCIPLED")
    source = shader.inputs["Base Color"].links[0].from_node
    while source.type != "TEX_IMAGE":
        source = next(i for i in source.inputs if i.type == "RGBA" and i.is_linked).links[0].from_node
    image = source.image
    width, height = image.size
    pixels = np.empty(width * height * 4, np.float32)
    image.pixels.foreach_get(pixels)
    pixels = pixels.reshape(height, width, 4)
    if alpha_path:
        mask = bpy.data.images.load(str(Path(alpha_path).resolve()))
        mask.scale(width, height)
        values = np.empty(width * height * 4, np.float32)
        mask.pixels.foreach_get(values)
        pixels[:, :, 3] = values.reshape(height, width, 4)[:, :, 0]
    solid = pixels[:, :, 3] > 0.6
    colour, filled = np.where(solid[:, :, None], pixels[:, :, :3], 0.0), solid.astype(np.float32)
    for _ in range(12):
        total, weight = colour * filled[:, :, None], filled.copy()
        spread, share = total.copy(), weight.copy()
        for axis, step in ((0, 1), (0, -1), (1, 1), (1, -1)):
            spread += np.roll(total, step, axis)
            share += np.roll(weight, step, axis)
        grown = (filled == 0) & (share > 0)
        colour[grown] = spread[grown] / share[grown][:, None]
        filled[grown] = 1.0
    colour[filled == 0] = pixels[:, :, :3][solid].mean(axis=0) if solid.any() else 0.3
    pixels[:, :, :3] = colour
    out = bpy.data.images.new(name, width, height, alpha=True)
    out.colorspace_settings.name = image.colorspace_settings.name
    out.alpha_mode = "CHANNEL_PACKED"
    out.pixels.foreach_set(pixels.reshape(-1))
    out.filepath_raw = str(folder / f"{name}.png")
    out.file_format = "PNG"
    out.save()
    source.image = bpy.data.images.load(out.filepath_raw)
    source.image.name = name
    links = material.node_tree.links
    for link in list(shader.inputs["Base Color"].links):
        links.remove(link)
    links.new(source.outputs["Color"], shader.inputs["Base Color"])
    links.new(source.outputs["Alpha"], shader.inputs["Alpha"])


def plain_roughness(material: bpy.types.Material) -> None:
    """Drops the roughness and metal maps for a constant: bark and leaves are rough all over, and at a tree's viewing
    distance the maps cost a third of the file for nothing visible."""
    for node in material.node_tree.nodes:
        if node.type == "BSDF_PRINCIPLED":
            for name, value in (("Roughness", 0.85), ("Metallic", 0.0)):
                for link in list(node.inputs[name].links):
                    material.node_tree.links.remove(link)
                node.inputs[name].default_value = value


def one_uv_set(obj: bpy.types.Object) -> None:
    """Leaves one UV set, holding for each face the one its material reads. A model may keep a material's coordinates in
    a second set (glTF's texCoord 1); Godot reads the first whatever the material says, and an unused set costs memory
    and a shader variant of its own."""
    layers = obj.data.uv_layers
    if not layers:
        return
    count = len(obj.data.loops)
    sets = {}
    for layer in layers:
        values = np.empty(count * 2, np.float32)
        layer.uv.foreach_get("vector", values)
        sets[layer.name] = values.reshape(-1, 2)
    first = layers[0].name
    slots = np.empty(len(obj.data.polygons), int)
    sizes = np.empty(len(obj.data.polygons), int)
    obj.data.polygons.foreach_get("material_index", slots)
    obj.data.polygons.foreach_get("loop_total", sizes)
    corner_slot = np.repeat(slots, sizes)
    merged = sets[first].copy()
    for index, slot in enumerate(obj.material_slots):
        nodes = slot.material.node_tree.nodes if slot.material and slot.material.node_tree else []
        named = [node.uv_map for node in nodes if node.type == "UVMAP" and node.uv_map in sets]
        if named:
            mine = corner_slot == index
            merged[mine] = sets[named[0]][mine]
    while layers:
        layers.remove(layers[0])
    layers.new(name=UV_NAME).uv.foreach_set("vector", merged.reshape(-1))


def main() -> None:
    argv = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--alpha", default="", help="the leaves' alpha map, when the source's colour has none")
    parser.add_argument("--object", default="", help="only the objects whose name contains this")
    parser.add_argument("--leaves", default="leaves", help="a leaf material's name contains this")
    parser.add_argument("--leaf-triangles", type=int, default=80000)
    parser.add_argument("--wood-triangles", type=int, default=30000)
    parser.add_argument("--cover", type=float, default=0.6, help="share of the lost leaf area made up by scaling")
    parser.add_argument("--seed", type=int, default=0)
    args = parser.parse_args(argv)

    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.ops.import_scene.gltf(filepath=str(Path(args.source).resolve()))
    every = [o for o in bpy.context.scene.objects if o.type == "MESH"]
    chosen = [o for o in every if args.object in o.name]
    if not chosen:
        raise SystemExit(f"Error: no object named like {args.object!r}; found {[o.name for o in every]}")
    out = Path(args.out).resolve()
    out.parent.mkdir(parents=True, exist_ok=True)
    rng = np.random.default_rng(args.seed)

    leaf_parts: dict[str, list[tuple[np.ndarray, np.ndarray]]] = {}
    wood: list[bpy.types.Object] = []
    before = {"leaves": 0, "wood": 0}
    for obj in chosen:
        materials = [slot.material for slot in obj.material_slots]
        leafy = [i for i, m in enumerate(materials) if m and args.leaves in m.name]
        for index in leafy:
            points, uvs, triangles = read(obj, index)
            before["leaves"] += len(triangles)
            leaf_parts.setdefault(materials[index].name, []).append((points, uvs))
        if leafy:
            edit = bmesh.new()
            edit.from_mesh(obj.data)
            leaf_faces = [face for face in edit.faces if face.material_index in leafy]
            bmesh.ops.delete(edit, geom=leaf_faces, context="FACES")
            edit.to_mesh(obj.data)
            edit.free()
        before["wood"] += len(obj.data.polygons)
        if len(obj.data.polygons):
            wood.append(obj)
    for obj in every:
        if obj not in wood:
            bpy.data.objects.remove(obj)
    for obj in wood:
        one_uv_set(obj)
    for material in {slot.material for obj in wood for slot in obj.material_slots if slot.material}:
        for node in material.node_tree.nodes:
            if node.type == "UVMAP":
                node.uv_map = UV_NAME
    for obj in wood:
        ratio = min(1.0, args.wood_triangles / max(before["wood"], 1))
        if ratio < 1.0:
            bpy.context.view_layer.objects.active = obj
            weld = obj.modifiers.new("weld", "WELD")
            weld.merge_threshold = 1e-5
            cut = obj.modifiers.new("cut", "DECIMATE")
            cut.ratio = ratio
            bpy.ops.object.modifier_apply(modifier="weld")
            bpy.ops.object.modifier_apply(modifier="cut")

    cards = []
    kept = whole = 0
    scale = 1.0
    total = sum(len(points) for parts in leaf_parts.values() for points, _ in parts)
    for name, parts in leaf_parts.items():
        points = np.concatenate([p for p, _ in parts])
        uvs = np.concatenate([t for _, t in parts])
        piece = islands(len(points), np.arange(len(points)).reshape(-1, 3), points)
        count = int(piece.max()) + 1
        room = max(1, int(args.leaf_triangles * len(points) / total / (COLUMNS * ROWS * 2)))
        keep = np.sort(rng.permutation(count)[:room])
        scale = (count / len(keep)) ** (0.5 * args.cover)
        with_alpha(bpy.data.materials[name], args.alpha, f"{out.stem}_leaves", out.parent)
        cards.append(card_object(*leaf_cards(points, uvs, piece, keep, scale), bpy.data.materials[name]))
        kept, whole = kept + len(keep), whole + count

    for obj in wood + cards:
        for slot in obj.material_slots:
            plain_roughness(slot.material)

    # Origin: on the ground, at the middle of the wood within the lowest 5 % of its height.
    parts_out = wood + cards
    bpy.context.view_layer.update()
    base = np.concatenate([np.asarray([o.matrix_world @ v.co for v in o.data.vertices]) for o in (wood or cards)])
    floor, top = base[:, 2].min(), base[:, 2].max()
    foot = base[base[:, 2] < floor + (top - floor) * 0.05]
    bpy.ops.object.select_all(action="DESELECT")
    for obj in parts_out:
        obj.select_set(True)
    bpy.context.view_layer.objects.active = parts_out[0]
    if len(parts_out) > 1:
        bpy.ops.object.join()
    model = bpy.context.view_layer.objects.active
    bpy.ops.object.transform_apply(location=True, rotation=True, scale=True)
    shift = np.array([(foot[:, 0].min() + foot[:, 0].max()) / 2, (foot[:, 1].min() + foot[:, 1].max()) / 2, floor])
    points = np.empty(len(model.data.vertices) * 3, np.float32)
    model.data.vertices.foreach_get("co", points)
    points = (points.reshape(-1, 3) - shift).astype(np.float32)
    model.data.vertices.foreach_set("co", points.reshape(-1))
    model.data.update()
    model.name = model.data.name = out.stem
    model.data.calc_loop_triangles()
    bpy.ops.export_scene.gltf(filepath=str(out), export_format="GLB", use_selection=True, export_image_format="AUTO")
    # The colour sheet travels inside the GLB; the loose copy was only for Blender to load.
    (out.parent / f"{out.stem}_leaves.png").unlink(missing_ok=True)
    high = points.max(axis=0)
    print(
        f"ASSET {out.name} triangles={len(model.data.loop_triangles)} from={before['leaves'] + before['wood']} "
        f"leaves={kept} of={whole} leaf_scale={scale:.3f} height={high[2]:.3f}"
    )


if __name__ == "__main__":
    main()
