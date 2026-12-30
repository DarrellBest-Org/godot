"""Import settings for the files of heads and bodies, so a folder that build_head.py or build_body.py wrote works in any
Godot project as it is."""

from __future__ import annotations

from pathlib import Path

HEAD = {
    "nodes/root_type": '""',
    "meshes/ensure_tangents": "true",
    "meshes/generate_lods": "true",
    "meshes/create_shadow_meshes": "true",
    "meshes/light_baking": "3",  # dynamic: a lightmap unwrap drops thin triangles at the eyelids and ears
    "meshes/force_disable_compression": "true",  # UV2 holds triangle numbers, which it would round
    "gltf/naming_version": "2",
}
MAP = {
    "compress/mode": "2",
    "compress/high_quality": "true",
    "mipmaps/generate": "true",
    "detect_3d/compress_to": "0",
}


def write(folder: Path) -> None:
    """An ``.import`` file beside each file that has none yet; Godot fills in the rest and keeps these."""
    for path in sorted(folder.iterdir()):
        kind, settings = {".glb": ("scene", HEAD), ".jpg": ("texture", MAP), ".png": ("texture", MAP)}.get(
            path.suffix, ("", {})
        )
        target = path.with_name(path.name + ".import")
        if not kind or target.exists():
            continue
        if kind == "scene" and path.stem[-2:-1] == "_" and path.stem[-1].isdigit():  # is a level of detail itself
            settings = settings | {"meshes/generate_lods": "false"}
        if path.stem.endswith("_normal"):
            settings = settings | {"compress/normal_map": "1"}
        lines = [f"{key}={value}" for key, value in settings.items()]
        target.write_text(f'[remap]\n\nimporter="{kind}"\n\n[params]\n\n' + "\n".join(lines) + "\n", encoding="utf-8")
