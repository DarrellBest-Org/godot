"""Level blockout baking (`aaa blockout bake`): turns `AaaBlockout` nodes in a scene into one static
`MeshInstance3D` with `ConcavePolygonShape3D` collision, non-overlapping lightmap UV2 and level-metre UV1."""

from __future__ import annotations

import json
import math
from typing import TYPE_CHECKING, Any

from aaa_platform.errors import AaaError

if TYPE_CHECKING:
    from aaa_platform.godot import Godot

DEFAULT_TEXEL_SIZE = 0.1
MIN_TEXEL_SIZE = 0.02
MAX_TEXEL_SIZE = 2.0


def validate_bake_args(scene: str, out: str | None, texel_size: float) -> tuple[str, str, float]:
    """Validates `aaa blockout bake` arguments before starting Godot."""
    if not scene.startswith("res://") or not scene.endswith((".tscn", ".scn")):
        raise AaaError("bad_path", f"scene must be a res:// .tscn or .scn path, got {scene!r}.")
    target = out if out is not None else scene
    if not target.startswith("res://") or not target.endswith((".tscn", ".scn")):
        raise AaaError("bad_path", f"out must be a res:// .tscn or .scn path, got {target!r}.")
    if not math.isfinite(texel_size) or not MIN_TEXEL_SIZE <= texel_size <= MAX_TEXEL_SIZE:
        raise AaaError(
            "bad_texel_scale",
            f"texel_size must be between {MIN_TEXEL_SIZE} and {MAX_TEXEL_SIZE} metres, got {texel_size!r}.",
        )
    return scene, target, texel_size


def bake(
    godot: Godot,
    scene: str,
    out: str | None = None,
    *,
    node: str = "",
    texel_size: float = DEFAULT_TEXEL_SIZE,
) -> dict[str, Any]:
    """Bakes `AaaBlockout` nodes in `scene` into one static mesh with collision, lightmap UVs and level metres."""
    src, dst, safe_texel = validate_bake_args(scene, out, texel_size)
    settings = godot.settings
    settings.inside_project(src)
    settings.writable(settings.inside_project(dst))
    args = [src, dst, f"{safe_texel:.6f}"]
    if node:
        args.append(node)
    try:
        result = godot.run_tool("blockout_bake", args)
    except AaaError as error:
        if error.code == "script_failed":
            tail = str(error.details.get("tail", ""))
            line = next((entry for entry in tail.splitlines() if entry.startswith("BUILD BLOCKOUT_BAKE ")), None)
            if line is not None:
                payload_err: dict[str, Any] = json.loads(line[len("BUILD BLOCKOUT_BAKE ") :])
                raise AaaError(
                    "blockout_bake_failed",
                    str(payload_err.get("error", error.message)),
                    log=str(error.details.get("log", "")),
                ) from None
        raise
    line = next((entry for entry in result["lines"] if entry.startswith("BUILD BLOCKOUT_BAKE ")), None)
    if line is None:
        raise AaaError(
            "blockout_bake_failed",
            f"Blockout bake of {src} produced no result.",
            errors=result["errors"][:20],
            log=result["log"],
        )
    payload: dict[str, Any] = json.loads(line[len("BUILD BLOCKOUT_BAKE ") :])
    if not payload.get("ok"):
        raise AaaError(
            "blockout_bake_failed",
            str(payload.get("error", "blockout bake failed")),
            log=result["log"],
        )
    return {**payload, "log": result["log"]}
