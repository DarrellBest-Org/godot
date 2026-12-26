"""Octahedral impostors: a far-away model drawn as one camera-facing quad.

``bake`` runs the platform's ``impostor_bake.gd`` with a renderer: it shoots the model from ``frames`` x ``frames``
directions over the upper hemisphere into an albedo atlas (with alpha) and a normal atlas (depth in its alpha, so
the shader can walk each frame's view ray to the surface: parallax between frames). This module then bleeds
each picture's colours into its clear pixels (so mipmaps and the shader's blend of four frames do not pull dark
fringes in), writes the import settings (mipmaps on, lossless) and an impostor scene: a MeshInstance3D with a quad
and the aaa_render addon's ``impostor_lit.gdshader``. Swap a model for it beyond a distance with Godot's visibility
ranges, or use it alone for things only ever seen far off (trees outside a window).
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image
from scipy import ndimage

from aaa_platform.errors import AaaError
from aaa_platform.godot import Godot

SHADER = "res://addons/aaa_render/shaders/impostor_lit.gdshader"
DEFAULT_FRAMES = 12
DEFAULT_FRAME_SIZE = 256
# Alpha (of 255) below which a texel has too little of the model in it to take its colour from.
MIN_COVER = 24
# A tree of 4 million triangles takes 144 views x 4 passes, each at 4 x the frame's size: up to an hour in llvmpipe.
BAKE_SECONDS = 7200
# With mipmaps: the atlases are read at a distance. The albedo is VRAM-compressed (S3TC/BC3, 1 byte a pixel: a
# 12-frame 256 px atlas is 12.6 MB on the GPU, not 50); the jacaranda tree measured the same either way (IoU
# 0.808-0.940, block colour 0.044-0.071 lossless, 0.044-0.072 compressed). The normal atlas stays lossless: its
# alpha is the parallax depth, and compressing it too put block colour up to 0.080.
IMPORT = """[remap]

importer="texture"
type="CompressedTexture2D"

[params]

compress/mode={mode}
compress/high_quality=false
mipmaps/generate=true
process/fix_alpha_border=false
detect_3d/compress_to=0
"""


def bake(
    godot: Godot,
    model: str,
    out: str,
    frames: int = DEFAULT_FRAMES,
    frame_size: int = DEFAULT_FRAME_SIZE,
    shade_density: float = 0.0,
) -> dict[str, Any]:
    """Bakes ``model`` (a res:// scene or mesh) to ``out`` (a res:// prefix): ``<out>_albedo.png``,
    ``<out>_normal.png`` and ``<out>.tscn``. ``shade_density``: for a crown, how fast light dies behind its first
    leaves (the shader's ``self_shadow_density``); 0 leaves it unset. Returns the bounding sphere, file paths and
    coverage per frame."""
    settings = godot.settings
    settings.inside_project(model)
    if not out.startswith("res://"):
        raise AaaError("bad_path", f"The impostor prefix must be a res:// path, got {out!r}.")
    target = settings.inside_project(out)
    if not 2 <= frames <= 32 or not 8 <= frame_size <= 2048:
        raise AaaError("bad_argument", "frames must be 2-32 and frame_size 8-2048 pixels.")
    if not 0.0 <= shade_density <= 20.0:
        raise AaaError("bad_argument", "shade_density must be 0-20.")
    result = godot.run_tool("impostor_bake", [model, out, str(frames), str(frame_size)], BAKE_SECONDS, rendered=True)
    line = next((line for line in result["lines"] if line.startswith("BUILD IMPOSTOR ")), None)
    if line is None or result["errors"]:
        raise AaaError(
            "impostor_failed", f"The impostor bake of {model} failed.", errors=result["errors"][:20], log=result["log"]
        )
    report: dict[str, Any] = json.loads(line[len("BUILD IMPOSTOR ") :])
    albedo_path = target.with_name(target.name + "_albedo.png")
    normal_path = target.with_name(target.name + "_normal.png")
    raw_path = target.with_name(target.name + "_albedo.raw")
    albedo, alpha = _albedo(np.fromfile(raw_path, "<f2").reshape(frames * frame_size, frames * frame_size, 4))
    raw_path.unlink()
    normal = np.asarray(Image.open(normal_path).convert("RGBA"))
    depth_path = target.with_name(target.name + "_depth.png")
    depth = np.asarray(Image.open(depth_path).convert("RGBA"))
    depth_path.unlink()
    # The baker's averages are premultiplied. A texel with any of the model in it has a colour worth keeping.
    covered = alpha > MIN_COVER
    normal, depth = (_unpremultiply(atlas, atlas[..., 3]) for atlas in (normal, depth))
    Image.fromarray(np.dstack([bleed(albedo, covered), alpha])).save(albedo_path)
    # Depth rides in the normal atlas's alpha (the shader's parallax step reads it with the normal).
    Image.fromarray(np.dstack([bleed(normal, covered), bleed(depth[..., :1], covered)])).save(normal_path)
    images = [(albedo_path, 2), (normal_path, 0)]
    if report["leaves"]:
        # Which texels are leaves (red), for the shader's leaf tint and light, and how much of the sky the crown hides
        # from them (green): soft data, so half the size is plenty.
        leaf_path = target.with_name(target.name + "_leaf.png")
        mask = np.asarray(Image.open(leaf_path).convert("RGBA"))
        leaf = Image.fromarray(bleed(_unpremultiply(mask, mask[..., 3]), covered))
        leaf.resize((leaf.width // 2, leaf.height // 2), Image.Resampling.BOX).save(leaf_path)
        images.append((leaf_path, 2))
    for path, mode in images:  # 2: VRAM compressed, 0: lossless
        path.with_name(path.name + ".import").write_text(IMPORT.format(mode=mode), encoding="utf-8")
    scene_path = target.with_name(target.name + ".tscn")
    scene_path.write_text(scene(out, report, shade_density), encoding="utf-8")
    per_frame: np.ndarray = (alpha > 127).reshape(frames, frame_size, frames, frame_size).mean(axis=(1, 3))
    report.update(
        scene=out + ".tscn",
        albedo=out + "_albedo.png",
        normal=out + "_normal.png",
        coverage_min=round(float(np.min(per_frame)), 4),
        coverage_max=round(float(np.max(per_frame)), 4),
        log=result["log"],
    )
    return report


def _albedo(linear: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """The sRGB bytes and the alpha bytes of a linear, premultiplied RGBA picture."""
    share = np.clip(linear[..., 3:].astype(np.float32), 0.0, 1.0)
    colour = np.clip(linear[..., :3] / np.maximum(share, 1e-3), 0.0, 1.0)
    srgb = np.where(colour <= 0.0031308, colour * 12.92, 1.055 * np.maximum(colour, 0.0031308) ** (1 / 2.4) - 0.055)
    return np.rint(srgb * 255).astype(np.uint8), np.rint(share[..., 0] * 255).astype(np.uint8)


def _unpremultiply(atlas: np.ndarray, alpha: np.ndarray) -> np.ndarray:
    """The RGB of a premultiplied RGBA picture."""
    colour = atlas[..., :3].astype(np.float32) * 255.0 / np.maximum(alpha, 1)[..., None]
    out: np.ndarray = np.clip(np.rint(colour), 0, 255).astype(np.uint8)
    return out


def bleed(rgb: np.ndarray, covered: np.ndarray) -> np.ndarray:
    """Each uncovered pixel takes the colour of the nearest covered one (all black if nothing is covered)."""
    if not covered.any():
        return np.zeros_like(rgb)
    _, (rows, columns) = ndimage.distance_transform_edt(~covered, return_indices=True)
    out: np.ndarray = rgb[rows, columns]
    return out


def scene(out: str, report: dict[str, Any], shade_density: float = 0.0) -> str:
    """The impostor scene: a size-2 quad (the shader places and turns it) with the model's own bounds for culling."""
    name = Path(out[len("res://") :]).name
    x, y, z = report["center"]
    leaf_file = f'[ext_resource type="Texture2D" path="{out}_leaf.png" id="4_leaf"]\n' if report["leaves"] else ""
    leaf_use = 'shader_parameter/leaf_atlas = ExtResource("4_leaf")\n' if report["leaves"] else ""
    shade = f"shader_parameter/self_shadow_density = {shade_density:.3g}\n" if shade_density else ""
    box = ", ".join(f"{value:.6g}" for value in report["aabb"])
    return f"""[gd_scene format=3]

[ext_resource type="Shader" path="{SHADER}" id="1_shader"]
[ext_resource type="Texture2D" path="{out}_albedo.png" id="2_albedo"]
[ext_resource type="Texture2D" path="{out}_normal.png" id="3_normal"]
{leaf_file}
[sub_resource type="ShaderMaterial" id="ShaderMaterial_impostor"]
render_priority = 0
shader = ExtResource("1_shader")
shader_parameter/albedo_atlas = ExtResource("2_albedo")
shader_parameter/normal_atlas = ExtResource("3_normal")
{leaf_use}shader_parameter/frames = {report["frames"]}
shader_parameter/center = Vector3({x:.6g}, {y:.6g}, {z:.6g})
shader_parameter/radius = {report["radius"]:.6g}
shader_parameter/roughness = {report["roughness"]:.3g}
{shade}
[sub_resource type="QuadMesh" id="QuadMesh_impostor"]
material = SubResource("ShaderMaterial_impostor")
size = Vector2(2, 2)

[node name="{name}" type="MeshInstance3D"]
custom_aabb = AABB({box})
mesh = SubResource("QuadMesh_impostor")
"""
